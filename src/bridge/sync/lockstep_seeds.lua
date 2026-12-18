-- A death burst or laser can draw its seed after a different number of
-- cosmetic random calls on each machine. Keep a private sequence per kind
-- and step. A Mod returning an earlier spawn override retains ownership.
return function(owner, callbacks, event, priority, types, newRng)
    local startSeed, frame
    local streams = {
        [types.ENTITY_LASER] = {},
        [types.ENTITY_PROJECTILE] = {},
    }
    local frameMultiplier, kindMultiplier = 0x9e3779b9, 0x85ebca6b
    local shiftIndex = 35
    local function spawn(_, kind, variant, subtype)
        local stream = streams[kind]
        if not stream or not startSeed then
            return
        end
        if stream.frame ~= frame then
            local seed = (startSeed ~ (frame * frameMultiplier) ~ (kind * kindMultiplier))
                & 0xffffffff
            stream.rng:SetSeed(math.max(1, seed), shiftIndex)
            stream.frame = frame
        end
        return { kind, variant, subtype, stream.rng:Next() }
    end
    local function clear()
        if startSeed then
            callbacks.RemoveCallback(owner, event, spawn)
            startSeed, frame = nil, nil
            for _, stream in pairs(streams) do
                stream.rng, stream.frame = nil, nil
            end
        end
    end
    return {
        start = function(seed)
            clear()
            for _, stream in pairs(streams) do
                stream.rng = newRng()
            end
            startSeed, frame = seed, 0
            callbacks.AddPriorityCallback(owner, event, priority, spawn)
        end,
        step = function(tick)
            frame = tick
        end,
        clear = clear,
    }
end
