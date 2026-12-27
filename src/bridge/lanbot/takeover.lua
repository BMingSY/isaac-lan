-- One independent observer and planner per absent seat. Input is attached
-- to the host's confirmed frame, never to the host's physical controller.
return function(deps)
    local seats = {}
    local enabled = deps.enabled
    local lead, leadRun
    local function eligible(info, slot)
        if
            info.ready ~= 1
            or (info.challenge or 0) ~= 0
            or info.authority ~= 1
            or info.active ~= 1
        then
            return false
        end
        local bots = info.bots or 0
        if not slot or slot < 1 or slot >= info.players or (bots & (1 << slot)) == 0 then
            return false
        end
        local living = deps.living()
        return (living & ~bots) == 0 and (living & (1 << slot)) ~= 0
    end
    local function command(target)
        local info = deps.info()
        if info.authority ~= 1 then
            return "仅房主可指派 LANBot"
        end
        if target == "off" then
            lead, leadRun = nil, nil
            return "已取消 LANBot 带队"
        end
        local number = tonumber(target:match("^(%d)[pP]$"))
        local slot = number and number - 1
        if not eligible(info, slot) then
            return "普通局真人全部阵亡后，请指定存活的 LANBot"
        end
        lead, leadRun = slot, info.runId
        return number .. "P LANBot 带队"
    end
    local function seat(slot, permanent, solo)
        local state = { buttons = 0, permanent = permanent }
        state.bot = deps.create(slot, function(active, buttons, bomb)
            state.buttons = active and buttons or 0
            state.bomb = active and permanent and bomb
        end)
        state.bot.command(solo and "mode run" or permanent and "mode follow" or "mode hold")
        state.bot.command("on")
        seats[slot] = state
        return state
    end
    local function reset()
        lead, leadRun = nil, nil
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
        -- Numeric room observations are shared for this batch only.
        local controlled = standby and ((1 << players) - 1) & ~connected or bots
        local batch = (lead or controlled & (controlled - 1) ~= 0) and { rooms = {} } or nil
        if lead then
            if not batch or leadRun ~= info.runId or not eligible(info, lead) then
                lead, leadRun = nil, nil
            else
                batch.lead = lead
            end
        end
        local bytes, mask, bombs = {}, 0, 0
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
                if permanent and not solo then
                    local leading = lead == slot
                    if leading ~= (state.leading or false) then
                        state.bot.command(leading and "mode run" or "mode follow")
                        state.leading = leading
                    end
                end
                state.bot.step(tick * 2, permanent and assignments or nil, batch)
            end
            bytes[slot] = state and state.buttons or 0
            if state and state.bomb then
                bombs = bombs | bit
            end
        end
        return mask ~= 0 and string.char(table.unpack(bytes)) or "", mask, bombs
    end
    return {
        step = step,
        command = command,
        reset = reset,
        configure = function(value)
            enabled = value
            if not enabled then
                for slot, state in pairs(seats) do
                    if not state.permanent then
                        state.bot.reset()
                        seats[slot] = nil
                    end
                end
            end
        end,
    }
end
