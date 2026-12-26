-- Observe emissions, including misses, so accuracy never changes the damage
-- multiplier. Related projectiles share a volley and its per-victim burst cap.
return function(deps)
    local policy = deps.policy
    local sources, groups, streams = {}, {}, {}
    local FAMILIAR_INITIAL_INTERVAL = 30
    local STREAM_IDLE_INTERVALS = 2
    local function reset()
        sources, groups, streams = {}, {}, {}
    end
    local function source(entity, actor, room, tick, mode, pending, id)
        id = id or deps.identity(entity)
        if pending then
            pending[id] = nil
        end
        if mode == "explosion" and (id == actor.id or entity:ToFamiliar()) then
            -- Native callbacks may identify only the emitter. Share this tick's
            -- cap without making later projectiles children of that explosion.
            local key = "direct:" .. id
            local hit = sources[key]
            if not hit or hit.at ~= tick or hit.room ~= room or hit.owner ~= actor.id then
                hit =
                    { at = tick, room = room, owner = actor.id, group = { key = key, spent = {} } }
                sources[key] = hit
            end
            return hit
        end
        local value = sources[id]
        if value and value.room == room and value.owner == actor.id then
            value.at = tick
            return value
        end
        local function parentGroup(parent)
            if not parent then
                return
            end
            local key = deps.identity(parent)
            local entry = pending and pending[key]
            if entry and entry.actor.id == actor.id then
                return source(entry.entity, actor, room, tick, entry.mode, pending, key).group
            end
            local known = sources[key]
            if known and known.room == room and known.owner == actor.id then
                return known.group
            end
        end
        local inherited = parentGroup(entity.Parent) or parentGroup(entity.SpawnerEntity)
        local continuous = mode == "continuous"
        if inherited and (mode == "explosion" or inherited.continuous == continuous) then
            value = { room = room, owner = actor.id, group = inherited }
        else
            -- A beam spawned by a tear needs a renewable contact budget.
            -- Keep the same emitter across modes, but price each separately.
            local familiar, emitterId
            if inherited then
                familiar, emitterId = inherited.familiar, inherited.emitterId
            else
                local emitter = entity.SpawnerEntity or entity.Parent or actor.player
                familiar = emitter:ToFamiliar() ~= nil
                emitterId = familiar and deps.identity(emitter) or actor.id
            end
            local interval = continuous and policy.continuousInterval
                or familiar and FAMILIAR_INITIAL_INTERVAL
                or math.max(1, actor.player.MaxFireDelay + 1)
            local birth = tick - entity.FrameCount
            local streamId = actor.id .. ":" .. emitterId .. ":" .. mode
            local key = streamId .. ":" .. room .. ":" .. (continuous and "contact" or birth)
            local group = groups[key]
            if not group then
                local stream = streams[streamId]
                local gap
                if familiar and stream and birth > stream.birth then
                    -- A double shot followed by a pause is not sustained rapid
                    -- fire. Average the last two observed volley intervals.
                    gap = birth - stream.birth
                    interval = math.min(interval, stream.gap and (stream.gap + gap) / 2 or gap)
                end
                group = {
                    key = key,
                    streamId = streamId,
                    owner = actor.id,
                    room = room,
                    birth = birth,
                    interval = interval,
                    gap = gap,
                    familiar = familiar,
                    emitterId = emitterId,
                    continuous = continuous,
                    power = 0,
                    spent = {},
                }
                groups[key] = group
            end
            value = { room = room, owner = actor.id, group = group }
        end
        sources[id] = value
        value.at = tick
        return value
    end
    return {
        reset = reset,
        retain = function(actors)
            local active = {}
            for _, actor in ipairs(actors) do
                active[actor.id] = actor.room
            end
            for id, value in pairs(sources) do
                if active[value.owner] ~= value.room then
                    sources[id] = nil
                end
            end
            for id, value in pairs(streams) do
                if active[value.owner] ~= value.room then
                    streams[id] = nil
                end
            end
        end,
        source = source,
        observe = function(entries, room, tick)
            -- Resolve children even if they precede their parent in the room
            -- scan. Removing each pending entry on first visit breaks cycles.
            local pending = {}
            for _, entry in ipairs(entries) do
                entry.id = deps.identity(entry.entity)
                pending[entry.id] = entry
            end
            local power, flightReduction = {}, {}
            for _, entry in ipairs(entries) do
                local value =
                    source(entry.entity, entry.actor, room, tick, entry.mode, pending, entry.id)
                local group = value.group
                entry.group, entry.emission = group, value
                if group.continuous then
                    power[group] = (power[group] or 0) + entry.damage
                    if entry.interval > policy.continuousInterval then
                        -- Only the passing-hit bonus uses the slower throw
                        -- interval. All sustained contact uses the beam rate.
                        flightReduction[group] = (flightReduction[group] or 0)
                            + entry.damage
                                * policy.updatesPerSecond
                                * (1 / policy.continuousInterval - 1 / entry.interval)
                    end
                elseif not value.scale then
                    -- Charged/critical hits retain their multiplier. The normal
                    -- firing stream is priced using the owner's damage stat.
                    local damage = entry.damage
                    if not group.familiar then
                        damage = math.min(damage, entry.actor.player.Damage)
                    end
                    power[group] = (power[group] or 0) + damage
                end
            end
            local totals = {}
            for group, damage in pairs(power) do
                if group.continuous then
                    -- Every active beam and blade is present in this room scan.
                    -- Only discrete shots need an estimate between emissions.
                    group.power = damage
                    totals[group.owner] = (totals[group.owner] or 0)
                        + damage * policy.updatesPerSecond / group.interval
                    if not group.at or tick - group.at >= policy.burstProtection then
                        group.spent, group.at = {}, tick
                    end
                else
                    group.power = group.power + damage
                    local stream = streams[group.streamId]
                    if not stream or group.birth >= stream.birth then
                        streams[group.streamId] = {
                            owner = group.owner,
                            room = room,
                            birth = group.birth,
                            interval = group.interval,
                            gap = group.gap,
                            dps = group.power * policy.updatesPerSecond / group.interval,
                        }
                    end
                end
            end
            for key, stream in pairs(streams) do
                if
                    tick < stream.birth
                    or tick - stream.birth
                        > math.max(policy.accumulationGap, stream.interval * STREAM_IDLE_INTERVALS)
                then
                    streams[key] = nil
                elseif stream.room == room then
                    totals[stream.owner] = (totals[stream.owner] or 0) + stream.dps
                end
            end
            for group, added in pairs(power) do
                local own = group.power * policy.updatesPerSecond / group.interval
                local total = totals[group.owner] or own
                if group.continuous then
                    group.scale = policy.scale(total)
                    if flightReduction[group] then
                        if group.flightAt ~= tick - 1 then
                            group.flight = {}
                        end
                        group.flightAt = tick
                        group.flightScale = policy.scale(total - flightReduction[group])
                    end
                elseif added > 0 then
                    -- A delayed split adds only the increase in volley output.
                    -- Preserve the original parallel streams, even if a newer
                    -- shot has since replaced this stream's rate.
                    group.parallel = group.parallel or math.max(0, total - own)
                    local budget = group.power * policy.scale(group.parallel + own)
                    group.scale = math.max(0, budget - (group.budget or 0)) / added
                    group.budget = budget
                else
                    group.scale = 0
                end
            end
            for _, entry in ipairs(entries) do
                local group = entry.group
                if group.continuous then
                    entry.scale = group.scale
                else
                    local value = entry.emission
                    value.scale = value.scale or group.scale
                    entry.scale = value.scale
                end
            end
            for id, value in pairs(sources) do
                if value.room == room and tick - value.at > policy.accumulationGap then
                    sources[id] = nil
                end
            end
            local retained = {}
            for _, value in pairs(sources) do
                retained[value.group.key] = value.group
            end
            groups = retained
        end,
    }
end
