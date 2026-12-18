local api, wrapping = assert(IsaacLAN), _IsaacLanModules["compat/mods/wrapping"]
local definition = {
    id = "isaac-lan.compat.eid",
    syncModes = { "state", "lockstep" },
    adapterVersion = 4,
    modName = "External Item Descriptions",
    targets = { { workshopId = "836319872" } },
}
function definition.probe(target)
    local eid = rawget(_G, "EID")
    if eid ~= target.mod then
        return "pending", "exports_not_ready"
    end
    for _, name in ipairs({
        "setPlayer",
        "OnRender",
        "getEntityData",
        "EntitySanityCheck",
        "IsGridEntity",
    }) do
        if type(eid[name]) ~= "function" then
            return "pending", "entry_points_not_ready"
        end
    end
    return "ready"
end
local function replicaMarker(entity)
    local data = entity:GetData()
    return type(data) == "table" and rawget(data, "__isaac_lan_replica")
end
local function renderRoom(replicas, fn, ...)
    -- The replica room's native radius index can lag behind its committed
    -- entity list; on the authority it can include other occupied rooms.
    -- Restrict EID's description query to the local view before supplementing
    -- committed replicas that have not entered the native radius index.
    local original = Isaac.FindInRadius
    local partitions = EntityPartition.FAMILIAR
        | EntityPartition.ENEMY
        | EntityPartition.PICKUP
        | EntityPartition.PLAYER
    local function find(position, radius, mask, ...)
        local result = original(position, radius, mask, ...)
        if mask ~= partitions or radius < 0 then
            return result
        end
        local roomEntities, members = Isaac.GetRoomEntities(), {}
        for _, entity in ipairs(roomEntities) do
            if entity:Exists() then
                members[GetPtrHash(entity)] = true
            end
        end
        local seen, filtered = {}, {}
        for _, entity in ipairs(result) do
            if entity:Exists() then
                local key = GetPtrHash(entity)
                if members[key] and not seen[key] then
                    filtered[#filtered + 1] = entity
                    seen[key] = true
                end
            end
        end
        for _, entity in ipairs(roomEntities) do
            if
                replicas
                and entity:Exists()
                and replicaMarker(entity)
                and not seen[GetPtrHash(entity)]
                and (entity.Type == 1 or entity.Type == 3 or entity.Type == 5 or entity:IsEnemy())
                and entity.Position:DistanceSquared(position) <= radius * radius
            then
                filtered[#filtered + 1] = entity
                seen[GetPtrHash(entity)] = true
            end
        end
        return filtered
    end
    Isaac.FindInRadius = find
    local result = table.pack(pcall(fn, ...))
    Isaac.FindInRadius = original
    if not result[1] then
        error(result[2], 0)
    end
    return table.unpack(result, 2, result.n)
end
function definition.install(target, api)
    local cleanups, eid = {}, target.mod
    target.pendingLifecycle = {}
    target.addCleanup(function()
        wrapping.cleanup(cleanups)
    end)
    local lan = api:Attach(eid, definition.id)
    target.integration = lan
    wrapping.patch(cleanups, eid, "getEntityData", function(original)
        return function(self, entity, key, ...)
            local value = original(self, entity, key, ...)
            -- Replica entities do not run native gameplay updates, so their
            -- FrameCount can remain zero. Use EID's existing first-frame opt-in
            -- only for committed replicas; do not alter upstream entity data.
            if
                value == nil
                and key == "EID_DescribeOnFirstFrame"
                and lan:IsActive()
                and lan:IsReady()
                and not lan:IsAuthority()
                and not lan:IsLockstep()
                and self:EntitySanityCheck(entity)
                and not self:IsGridEntity(entity)
                and replicaMarker(entity)
            then
                return true
            end
            return value
        end
    end)
    wrapping.patch(cleanups, eid, "setPlayer", function(original)
        return function(self, ...)
            if not lan:IsActive() then
                return original(self, ...)
            end
            if not lan:IsReady() then
                self.player, self.players, self.coopMainPlayers, self.coopAllPlayers, self.controllerIndexes =
                    nil, {}, {}, {}, {}
                return
            end
            local args = table.pack(...)
            return lan:WithLocalView(function()
                return original(self, table.unpack(args, 1, args.n))
            end)
        end
    end)
    local function clear()
        eid.lastDescriptionEntity = nil
        if type(eid.ResetDescCache) == "function" then
            eid:ResetDescCache()
        end
        eid.CachedIndicators = {}
        eid.player, eid.players, eid.coopMainPlayers, eid.coopAllPlayers, eid.controllerIndexes =
            nil, {}, {}, {}, {}
    end
    cleanups[#cleanups + 1] = lan:On("StateReset", clear)
    cleanups[#cleanups + 1] = lan:On("LocalRoomChanged", clear)
    cleanups[#cleanups + 1] = lan:On("ViewUpdated", function()
        eid:setPlayer()
        -- Native floor/rewind entry runs before the rebuilt viewport commits.
        -- EID needs those entry callbacks to initialize its hourglass cache.
        local pending = target.pendingLifecycle
        target.pendingLifecycle = {}
        for _, callback in ipairs(pending) do
            callback.record.original(table.unpack(callback.args, 1, callback.args.n))
        end
    end)
    return function()
        target.pendingLifecycle = {}
        wrapping.cleanup(cleanups)
        target.integration = nil
        lan:Close()
        clear()
    end
end
function definition.dispatch(target, record, ...)
    local lan = target.integration
    if not lan or not lan:IsActive() then
        return record.original(...)
    end
    local callbacks = ModCallbacks
    local lifecycle = record.id == callbacks.MC_POST_NEW_ROOM
        or record.id == callbacks.MC_POST_NEW_LEVEL
        or record.id == callbacks.MC_POST_GAME_STARTED
    -- EID moves its description drawing to REPENTOGON's HUD callback when available.
    local render = record.id == callbacks.MC_POST_RENDER or record.id == callbacks.MC_HUD_RENDER
    if render or record.id == callbacks.MC_POST_UPDATE or lifecycle then
        if not lan:IsReady() then
            if lifecycle then
                local pending, args = target.pendingLifecycle, table.pack(...)
                for _, callback in ipairs(pending) do
                    if callback.record == record then
                        callback.args = args
                        return
                    end
                end
                pending[#pending + 1] = { record = record, args = args }
            end
            return
        end
        local args = table.pack(...)
        return lan:WithLocalView(function()
            target.mod:setPlayer()
            if render then
                return renderRoom(
                    not lan:IsAuthority() and not lan:IsLockstep(),
                    record.original,
                    table.unpack(args, 1, args.n)
                )
            end
            return record.original(table.unpack(args, 1, args.n))
        end)
    end
    return record.original(...)
end
api:RegisterAdapter(definition)
return definition
