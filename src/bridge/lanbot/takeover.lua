-- One independent observer and planner per absent seat. Input is attached
-- to the host's confirmed frame, never to the host's physical controller.
return function(deps)
    local seats = {}
    local enabled = deps.enabled
    local function seat(slot, permanent, solo)
        local state = { buttons = 0, permanent = permanent }
        state.bot = deps.create(slot, function(active, buttons)
            state.buttons = active and buttons or 0
        end)
        state.bot.command(solo and "mode run" or permanent and "mode follow" or "mode hold")
        state.bot.command("on")
        seats[slot] = state
        return state
    end
    local function reset()
        for _, s in pairs(seats) do
            s.bot.reset()
        end
        seats = {}
    end
    local function step(tick, connected, players, bots)
        bots = bots or 0
        if not enabled and bots == 0 then
            if next(seats) then
                reset()
            end
            return "", 0
        end
        local info = deps.info()
        if info.authority ~= 1 or info.active ~= 1 then
            reset()
            return "", 0
        end
        local standby = enabled and (info.challenge or 0) == 0
        -- Coordination is local to one confirmed tick. It never outlives a
        -- departed seat, a different room or a takeover returning to its owner.
        local solo = deps.solo and deps.solo(info)
        local assignments = bots ~= 0 and not solo and {} or nil
        local bytes, mask = {}, 0
        for slot = 1, players - 1 do
            local state = seats[slot]
            local bit = 1 << slot
            local permanent = (bots & bit) ~= 0
            local control = (permanent or standby) and (connected & bit) == 0
            if
                state
                and (not control or state.permanent ~= permanent or state.bot.runId ~= info.runId)
            then
                state.bot.reset()
                seats[slot], state = nil, nil
            end
            if control then
                mask = mask | bit
                state = state or seat(slot, permanent, solo)
                state.bot.step(tick * 2, permanent and assignments or nil)
            end
            bytes[slot] = state and state.buttons or 0
        end
        return mask ~= 0 and string.char(table.unpack(bytes)) or "", mask
    end
    return {
        step = step,
        reset = reset,
        configure = function(value)
            enabled = value
            reset()
        end,
    }
end
