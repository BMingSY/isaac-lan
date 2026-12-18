local bridge = assert(_IsaacLanModules)["api/public"]
local native, wrapping = assert(_IsaacLan), _IsaacLanModules["compat/mods/wrapping"]
local registry = {}
bridge.registry = registry
local definitions, targets, exports, sourceCache = {}, {}, {}, {}
local pendingSources = {}
local syncModes = _IsaacLanModules["api/sync_modes"]
local function identify(source)
    if not sourceCache[source] then
        sourceCache[source] = native.api_mod_info(source, false) or false
    end
    return sourceCache[source] or nil
end
local function setState(entry, state, reason)
    if entry.state ~= state or entry.reason ~= reason then
        bridge.log(
            entry.definition.id
                .. " state="
                .. state
                .. " reason="
                .. (reason or "")
                .. (entry.target and " source=" .. entry.target.sourceHash or "")
        )
    end
    entry.state, entry.reason = state, reason
end
local function match(definition, target)
    for _, candidate in ipairs(definition.targets) do
        if
            candidate.workshopId == target.workshopId
            and (candidate.metadataVersion == nil or candidate.metadataVersion == target.metadataVersion)
            and (candidate.sourceHash == nil or candidate.sourceHash == target.sourceHash)
        then
            return true
        end
    end
    return false
end
local function uninstall(entry)
    if entry.cleanup then
        local ok, reason = pcall(entry.cleanup)
        if not ok then
            bridge.log(entry.definition.id .. " cleanup_error=" .. tostring(reason))
        end
        entry.cleanup = nil
    end
end
local function probe(entry)
    if entry.state ~= "pending" or not entry.enabled then
        return
    end
    if bridge.modHandles[entry.target.mod] and not bridge.modHandles[entry.target.mod].builtin then
        setState(entry, "disabled", "native_integration")
        return
    end
    local ok, state, reason = pcall(entry.definition.probe, entry.target)
    if not ok then
        setState(entry, "error", tostring(state))
        return
    end
    if state == "unsupported" then
        setState(entry, state, reason)
        return
    end
    if state ~= "ready" then
        return
    end
    local cleanups = {}
    entry.target.addCleanup = function(fn)
        cleanups[#cleanups + 1] = fn
    end
    local previous = bridge.compatibilityInstalling
    bridge.compatibilityInstalling = entry
    local installed, cleanup = pcall(entry.definition.install, entry.target, bridge.api)
    bridge.compatibilityInstalling = previous
    if installed and (type(cleanup) == "function" or (cleanup == nil and #cleanups > 0)) then
        if cleanup then
            cleanups[#cleanups + 1] = cleanup
        end
        entry.cleanup = function()
            wrapping.cleanup(cleanups)
        end
        setState(entry, "active", "installed")
    else
        wrapping.cleanup(cleanups)
        setState(entry, "error", installed and "missing_cleanup" or tostring(cleanup))
    end
end
local function attach(entry, target)
    if entry.state == "error" then
        return
    end
    if entry.target then
        -- A second registration (including another Mod using the same display
        -- name) must not deactivate the instance already matched and probed.
        return
    end
    if not entry.enabled or not entry.allowed then
        return
    end
    local source = pendingSources[target]
    if source then
        local full = native.api_mod_info(source)
        target.sourceHash = full and full.sourceHash or ""
        pendingSources[target] = nil
    end
    if not match(entry.definition, target) then
        setState(entry, "unsupported", "source_or_version_mismatch")
        return
    end
    entry.target = target
    setState(entry, "pending", "initializing")
    if entry.definition.dispatch then
        entry.callbackCleanup = wrapping.callbacks(target, function(record, ...)
            probe(entry)
            if entry.state == "active" and entry.enabled then
                return entry.definition.dispatch(target, record, ...)
            end
            return record.original(...)
        end, entry.callbackIds)
    end
    probe(entry)
end
function registry.observeMod(mod, source)
    local info = identify(source)
    if not info then
        return
    end
    local target = bridge.copy(info)
    target.mod, target.modules = mod, exports[info.directory] or {}
    exports[info.directory] = target.modules
    targets[#targets + 1] = target
    pendingSources[target] = source
    for _, entry in pairs(definitions) do
        if entry.definition.modName == mod.Name then
            attach(entry, target)
        end
    end
end
function registry.observeRequire(source, name, value)
    local info = identify(source)
    if not info then
        return
    end
    local loaded = exports[info.directory] or {}
    exports[info.directory] = loaded
    loaded[name] = value
end
-- A mode change is temporary. Keep the source match and callback wrappers,
-- but roll back installed methods, SDK handles and independent actions.
local function suspend(entry, reason)
    uninstall(entry)
    if entry.authorityCleanup then
        entry.authorityCleanup()
        entry.authorityCleanup = nil
    end
    setState(entry, "disabled", reason)
end
local function activate(entry)
    if not entry.enabled or not entry.allowed then
        setState(entry, "disabled", not entry.enabled and "configuration" or "sync_mode")
        return true
    end
    local definition = entry.definition
    setState(
        entry,
        entry.target and "pending" or "not_detected",
        entry.target and "enabled" or "waiting_for_mod"
    )
    if definition.authority then
        local ok, cleanup = pcall(definition.authority, bridge.api)
        if not ok or type(cleanup) ~= "function" then
            setState(entry, "error", ok and "missing_authority_cleanup" or tostring(cleanup))
            return false, "authority_install_failed"
        end
        entry.authorityCleanup = cleanup
    end
    if entry.target then
        probe(entry)
    else
        for _, target in ipairs(targets) do
            if target.mod.Name == definition.modName then
                attach(entry, target)
            end
        end
    end
    return true
end
function registry.register(definition)
    assert(
        type(definition) == "table"
            and type(definition.id) == "string"
            and #definition.id <= 64
            and definition.id:match("^[%w_.%-]+$")
            and math.type(definition.adapterVersion) == "integer"
            and definition.adapterVersion >= 1
            and type(definition.modName) == "string"
            and type(definition.targets) == "table"
            and type(definition.probe) == "function"
            and type(definition.install) == "function",
        "invalid_compatibility_definition"
    )
    assert(not definitions[definition.id], "duplicate_compatibility_id")
    assert(
        (definition.authority == nil or type(definition.authority) == "function")
            and (definition.dispatch == nil or type(definition.dispatch) == "function"),
        "invalid_compatibility_handler"
    )
    local callbackIds
    if definition.callbackIds ~= nil then
        assert(
            type(definition.callbackIds) == "table" and definition.dispatch,
            "invalid_callback_ids"
        )
        callbackIds = {}
        local count = 0
        for index, id in pairs(definition.callbackIds) do
            assert(
                math.type(index) == "integer"
                    and index >= 1
                    and index <= #definition.callbackIds
                    and math.type(id) == "integer",
                "invalid_callback_ids"
            )
            callbackIds[id] = true
            count = count + 1
        end
        assert(count == #definition.callbackIds, "invalid_callback_ids")
    end
    for _, target in ipairs(definition.targets) do
        assert(
            type(target.workshopId) == "string"
                and #target.workshopId > 0
                and (target.metadataVersion == nil or (type(target.metadataVersion) == "string" and #target.metadataVersion > 0))
                and (
                    target.sourceHash == nil
                    or (
                        type(target.sourceHash) == "string"
                        and #target.sourceHash == 64
                        and target.sourceHash:match("^[%da-f]+$")
                    )
                ),
            "invalid_compatibility_target"
        )
    end
    local state, lockstep = syncModes(definition.syncModes, "invalid_adapter_sync_modes")
    definition = bridge.copy(definition)
    local modes = { state = state, lockstep = lockstep }
    local entry = {
        definition = definition,
        enabled = native.api_setting(definition.id) ~= false,
        callbackIds = callbackIds,
        modes = modes,
        allowed = modes[bridge.info().syncMode or "state"],
    }
    definitions[definition.id] = entry
    activate(entry)
    return function()
        entry.enabled = false
        suspend(entry, "unregistered")
    end
end
function registry.poll(info)
    info = info or bridge.info()
    -- Keep the installed set while a guest reconnects and awaits the host's mode.
    local mode = info.syncMode or (info.networked ~= 1 and "state")
    for _, entry in pairs(definitions) do
        if mode and entry.allowed ~= entry.modes[mode] then
            entry.allowed = entry.modes[mode]
            if entry.enabled then
                if entry.allowed then
                    activate(entry)
                else
                    suspend(entry, "sync_mode")
                end
            end
        else
            probe(entry)
        end
    end
end
function registry.nativeIntegration(mod)
    for _, entry in pairs(definitions) do
        if entry.target and entry.target.mod == mod then
            uninstall(entry)
            entry.enabled = false
            setState(entry, "disabled", "native_integration")
        end
    end
end
function registry.enable(id, enabled)
    assert(type(enabled) == "boolean", "invalid_enabled")
    local entry = definitions[id]
    if not entry then
        return false, "compatibility_not_registered"
    end
    if not native.api_setting(id, enabled) then
        return false, "configuration_write_failed"
    end
    if entry.enabled == enabled then
        return true
    end
    entry.enabled = enabled
    if enabled then
        return activate(entry)
    end
    suspend(entry, "configuration")
    return true
end
function registry.status()
    local result = {}
    for id, entry in pairs(definitions) do
        local target = entry.target
        result[#result + 1] = {
            id = id,
            adapterVersion = entry.definition.adapterVersion,
            syncModes = bridge.copy(entry.definition.syncModes or { "state" }),
            state = entry.state,
            reason = entry.reason,
            authority = entry.authorityCleanup ~= nil,
            target = target and {
                workshopId = target.workshopId,
                metadataVersion = target.metadataVersion,
                sourceHash = target.sourceHash,
                directory = target.directory,
            } or nil,
        }
    end
    table.sort(result, function(a, b)
        return a.id < b.id
    end)
    return result
end
return registry
