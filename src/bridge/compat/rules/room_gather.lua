-- Observe committed player locations outside native room scopes. Doors,
-- cards and commands share the same entry detection and resolved teleport path.
return function(deps)
    local native, types = deps.native, deps.roomTypes
    local firstRoomFlag
    for _, rule in ipairs(native.net_room_options()) do
        if rule.key == "autoTeleport" then
            firstRoomFlag = assert(rule.firstRoomFlag)
        end
    end
    local arrivalTimeout, arrivalTicks = 3000, 90
    local function clock(info)
        return info.lockstep == 1 and info.tick or info.nowMs
    end
    local previous, pending = {}, nil
    local function sameRoom(a, b)
        return a and b and a.index == b.index and a.dimension == b.dimension
    end
    local function cancel(slot, batch, info)
        if
            (info.authority == 1 or info.lockstep == 1)
            and info.runId == batch.run
            and info.worldEpoch == batch.epoch
        then
            native.api_cancel_move(slot, batch.destination.index, batch.destination.dimension)
        end
    end
    local function cancelPending(info)
        if pending then
            for slot = 0, pending.players - 1 do
                if pending.waiting[slot] then
                    cancel(slot, pending, info)
                end
            end
        end
        pending = nil
    end
    local function reset()
        if pending then
            cancelPending(native.api_info())
        end
        previous = {}
    end
    local function selected(slot, options)
        local kind
        native.api_with_owner(slot, function()
            -- Ghost following already targets a survivor. Gathering towards a
            -- moving ghost would swap their rooms on every committed frame.
            if not deps.player(0):IsCoopGhost() then
                kind = deps.game():GetRoom():GetType()
            end
        end)
        -- Ordinary red rooms retain ROOM_DEFAULT. Room identity includes the
        -- dimension, but selection uses the entrant's actual original type.
        return kind
            and kind >= types.ROOM_DEFAULT
            and kind <= types.ROOM_ULTRASECRET
            and (options & (firstRoomFlag << (kind - types.ROOM_DEFAULT))) ~= 0
    end
    local function placeNear(slot, owner)
        local target
        native.api_with_owner(owner, function()
            local position = deps.player(0).Position
            target = { x = position.X, y = position.Y }
        end)
        if target then
            deps.placeNear(slot, target)
        end
    end
    local function step(info, options)
        local positions, current = native.rooms_positions(), {}
        for slot = 0, info.players - 1 do
            local position = positions[tostring(slot)]
            if position and (info.connected & (1 << slot)) ~= 0 then
                current[slot] = { index = position.index, dimension = position.dimension }
            end
        end
        local before = previous
        previous = current
        local consumed = {}
        if pending then
            local valid = sameRoom(current[pending.owner], pending.destination)
                and clock(info) - pending.started < (info.lockstep == 1 and arrivalTicks or arrivalTimeout)
                and selected(pending.owner, options)
            -- Follower placement and requeued transfers can affect later seats.
            for slot = 0, pending.players - 1 do
                local source = pending.waiting[slot]
                if source then
                    consumed[slot] = true
                    local position = current[slot]
                    if not valid or not position or sameRoom(position, pending.destination) then
                        if valid and sameRoom(position, pending.destination) then
                            placeNear(slot, pending.owner)
                        end
                        cancel(slot, pending, info)
                        pending.waiting[slot] = nil
                    elseif not sameRoom(position, source) then
                        -- The native queue may already contain a card/door move
                        -- when it accepts our request. Finish gathering after that
                        -- move commits, within the original bounded wait.
                        if
                            native.rooms_teleport(
                                slot,
                                pending.destination.index,
                                pending.destination.dimension
                            )
                        then
                            pending.waiting[slot] = position
                        else
                            cancel(slot, pending, info)
                            pending.waiting[slot] = nil
                        end
                    end
                end
            end
            if not next(pending.waiting) then
                pending = nil
            end
            -- Observe subsequent selected entries by the leader or an already
            -- arrived player, without turning forced arrivals into new entries.
        end
        for owner = 0, info.players - 1 do
            local destination = current[owner]
            if
                before[owner]
                and destination
                and not consumed[owner]
                and not sameRoom(before[owner], destination)
                and selected(owner, options)
            then
                cancelPending(info)
                local batch = {
                    owner = owner,
                    players = info.players,
                    destination = destination,
                    run = info.runId,
                    epoch = info.worldEpoch,
                    started = clock(info),
                    waiting = {},
                }
                for slot = 0, info.players - 1 do
                    local source = current[slot]
                    if
                        source
                        and not sameRoom(source, destination)
                        and native.rooms_teleport(slot, destination.index, destination.dimension)
                    then
                        batch.waiting[slot] = source
                    end
                end
                if next(batch.waiting) then
                    pending = batch
                end
                -- Simultaneous entries choose the first logical player, once.
                -- All observed positions above become the next baseline.
                return
            end
        end
    end
    return { reset = reset, step = step }
end
