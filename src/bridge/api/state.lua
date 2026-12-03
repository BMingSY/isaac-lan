-- A declaration contributes a complete, bounded mirror to the world's reliable dependency.
local limits = { bytes = 16 * 1024, entries = 1024, depth = 8, stringBytes = 8192 }
local maxDeclarations = 32
local run = { id = "" }

return function(native, codec, log, bodyId)
    local byName, ordered = {}, {}
    local states = {}

    -- Callbacks may close a handle or install another adapter during dispatch.
    local function rebuild()
        ordered = {}
        for _, entry in pairs(byName) do
            ordered[#ordered + 1] = entry
        end
        table.sort(ordered, function(a, b)
            return a.name < b.name
        end)
    end

    local function context(info, body, player)
        return {
            runId = info.runId,
            worldEpoch = info.worldEpoch,
            tick = info.tick,
            ownerId = body.owner,
            playerId = body.owner and body.id,
            player = player,
        }
    end

    local function bodies(info)
        local list = {}
        for _, actor in ipairs(native.api_actors()) do
            if info.connected & (1 << (actor.owner - 1)) ~= 0 then
                -- The native index is valid only in the complete roster. Resolve before
                -- entering the owner's room, especially when another seat has two bodies.
                local player = Isaac.GetPlayer(actor.index)
                list[#list + 1] = {
                    id = bodyId(actor),
                    owner = actor.owner,
                    player = player,
                    hash = GetPtrHash(player),
                    playerType = player:GetPlayerType(),
                }
            end
        end
        return list
    end

    local function clear(entry, id)
        local previous = entry.applied[id]
        entry.applied[id] = nil
        local ok, reason = pcall(entry.apply, nil, previous.context)
        if not ok then
            log(entry.name .. " state_clear_error=" .. tostring(reason))
        end
    end

    local function reset(entry)
        for id in pairs(entry.applied) do
            clear(entry, id)
        end
    end

    local function disable(entry, reason)
        entry.enabled = false
        log(entry.name .. " state_disabled=" .. tostring(reason))
        reset(entry)
    end

    function states.register(namespace, def)
        assert(
            type(def) == "table"
                and type(def.id) == "string"
                and #def.id <= 64
                and def.id:match("^[%w_.%-]+$"),
            "invalid_state_id"
        )
        local name = namespace .. ":" .. def.id
        local version = def.version == nil and 1 or def.version
        assert(
            math.type(version) == "integer" and version >= 1 and version <= 65535,
            "invalid_state_version"
        )
        assert(
            (def.scope == "run" or def.scope == "player")
                and type(def.capture) == "function"
                and type(def.apply) == "function",
            "invalid_state_definition"
        )
        assert(not byName[name], "duplicate_state")
        assert(#ordered < maxDeclarations, "state_registration_limit")
        local entry = {
            name = name,
            version = version,
            scope = def.scope,
            capture = def.capture,
            apply = def.apply,
            applied = {},
            enabled = true,
        }
        byName[name] = entry
        rebuild()
        return function()
            if byName[name] == entry then
                byName[name], entry.enabled = nil, false
                rebuild()
                reset(entry)
            end
        end
    end

    local function capture(entry, info, players)
        local values, size = {}, 0
        local function sample(body)
            local value = entry.capture(context(info, body, body.player))
            if value ~= nil then
                -- Freeze nested tables now. A Mod may mutate the same table in place.
                local bytes = codec.encode(value, limits)
                size = size + #bytes
                assert(size <= limits.bytes, "state_group_size")
                values[#values + 1] = { body.id, bytes }
            end
        end
        if entry.scope == "run" then
            sample(run)
        else
            for _, body in ipairs(players) do
                if entry.enabled then
                    native.api_with_owner(body.owner - 1, function()
                        sample(body)
                    end)
                end
            end
        end
        return { entry.name, entry.version, entry.scope, values }
    end

    function states.capture()
        if #ordered == 0 then
            return false
        end
        local info = native.api_info()
        if info.authority ~= 1 or info.active ~= 1 or info.ready ~= 1 then
            return false
        end
        local records, players = {}, nil
        for _, entry in ipairs(ordered) do
            if entry.enabled then
                if entry.scope == "player" then
                    players = players or bodies(info)
                end
                local ok, record = pcall(capture, entry, info, players)
                if not ok then
                    disable(entry, record)
                elseif entry.enabled then
                    records[#records + 1] = record
                end
            end
        end
        return #records > 0 and records or false
    end

    local function apply(entry, values, info, subjects)
        local present, total = {}, 0
        for _, pair in ipairs(values) do
            local id, bytes = table.unpack(pair, 1, 2)
            assert(
                type(id) == "string" and type(bytes) == "string" and not present[id],
                "invalid_state_value"
            )
            total = total + #bytes
            assert(total <= limits.bytes, "state_group_size")
            present[id] = true
            local body = subjects[id]
            if body and entry.enabled then
                local old = entry.applied[id]
                if
                    not old
                    or old.bytes ~= bytes
                    or old.hash ~= body.hash
                    or old.playerType ~= body.playerType
                then
                    local value = codec.decode(bytes, limits)
                    -- Keep only a pointer-free context across frames, including on teardown.
                    entry.applied[id] = {
                        bytes = bytes,
                        hash = body.hash,
                        playerType = body.playerType,
                        context = context(info, body),
                    }
                    entry.apply(value, context(info, body, body.player))
                end
            end
        end
        for id in pairs(entry.applied) do
            if not present[id] or not subjects[id] then
                clear(entry, id)
            end
        end
    end

    function states.apply(records, info)
        if #ordered == 0 then
            return
        end
        local snapshots, players = {}, nil
        if type(records) == "table" then
            for _, record in ipairs(records) do
                if type(record) == "table" then
                    local name, version, scope, values = table.unpack(record, 1, 4)
                    local entry = byName[name]
                    if
                        entry
                        and entry.version == version
                        and entry.scope == scope
                        and type(values) == "table"
                    then
                        snapshots[entry] = values
                    end
                end
            end
        end
        for _, entry in ipairs(ordered) do
            local values = snapshots[entry]
            if entry.enabled and values then
                local subjects = { [run.id] = run }
                if entry.scope == "player" then
                    if not players then
                        players = {}
                        for _, body in ipairs(bodies(info)) do
                            players[body.id] = body
                        end
                    end
                    subjects = players
                end
                local ok, reason = pcall(apply, entry, values, info, subjects)
                if not ok then
                    disable(entry, reason)
                end
            elseif next(entry.applied) then
                reset(entry)
            end
        end
    end

    function states.reset()
        for _, entry in ipairs(ordered) do
            reset(entry)
        end
    end
    return states
end
