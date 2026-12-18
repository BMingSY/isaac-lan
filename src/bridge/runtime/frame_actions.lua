-- Only requests already attributed to a seat by the host enter confirmed input.
-- Every machine, including the host, consumes the very same serialized request.
local command, action = "C", "A"
return function(info, packet, actions, chat, schedule)
    if info.lockstep ~= 1 then
        actions.step()
        chat.step()
        return
    end
    local kind, sender, bytes
    if packet then
        kind, sender, bytes = packet:sub(1, 1), packet:byte(2), packet:sub(3)
        if not sender or sender >= info.players then
            return
        end
    end
    actions.step(kind == action and sender or nil, bytes)
    chat.step(kind == command and sender or nil, bytes)
    if info.authority ~= 1 or info.ready ~= 1 or actions.busy() or chat.busy() then
        return
    end
    -- One operation at a time, including multi-room moves. Alternate priority
    -- when both queues are saturated.
    local function publish(tag, owner, payload)
        return schedule(tag .. string.char(owner) .. payload)
    end
    if info.tick % 2 == 0 then
        if not actions.schedule(publish, action) then
            chat.schedule(publish, command)
        end
    elseif not chat.schedule(publish, command) then
        actions.schedule(publish, action)
    end
end
