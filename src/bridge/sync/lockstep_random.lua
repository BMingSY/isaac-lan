-- A private integer stream per consumer. During replay even a cold guest
-- starts each frame from the same seed, independent of UI and Lua math.random.
return function(create, startSeed)
    local rng, tick, run, epoch
    local frameMultiplier, shiftIndex = 0x9e3779b9, 35
    local function draw(first, last)
        if last == nil then
            first, last = 1, first
        end
        return first + rng:RandomInt(last - first + 1)
    end
    return function(info)
        if not rng or run ~= info.runId or tick ~= info.tick or epoch ~= info.worldEpoch then
            rng = rng or create()
            tick, run, epoch = info.tick, info.runId, info.worldEpoch
            local seed = (startSeed() ~ (tick * frameMultiplier)) & 0xffffffff
            rng:SetSeed(math.max(1, seed), shiftIndex)
        end
        return draw
    end
end
