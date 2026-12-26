-- One independent observer and planner per absent seat. Input is attached
-- to the host's confirmed frame, never to the host's physical controller.
return function(deps)
    local seats = {}
    local enabled = deps.enabled
    local function seat(slot)
        local state = { buttons = 0 }
        state.bot = deps.create(slot, function(active, buttons)
            state.buttons = active and buttons or 0
        end)
        state.bot.command("mode hold")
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
    local function step(tick, connected, players)
        if not enabled then
            return ""
        end
        local info = deps.info()
        if info.authority ~= 1 or info.active ~= 1 or (info.challenge or 0) ~= 0 then
            reset()
            return ""
        end
        local bytes = {}
        for slot = 1, players - 1 do
            local state = seats[slot]
            if state and ((connected & (1 << slot)) ~= 0 or state.bot.runId ~= info.runId) then
                state.bot.reset()
                seats[slot], state = nil, nil
            end
            if (connected & (1 << slot)) == 0 then
                state = state or seat(slot)
                state.bot.step(tick * 2)
            end
            bytes[slot] = state and state.buttons or 0
        end
        return string.char(table.unpack(bytes))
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
