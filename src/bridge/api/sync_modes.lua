-- Legacy declarations require a state replica. Accept only a dense list of
-- distinct mode names so a typo cannot silently change the installed logic.
return function(modes, reason)
    if modes == nil then
        return true, false
    end
    assert(type(modes) == "table", reason)
    local state, lockstep = false, false
    for index, mode in next, modes do
        assert(index == 1 or index == 2, reason)
        if mode == "state" and not state then
            state = true
        elseif mode == "lockstep" and not lockstep then
            lockstep = true
        else
            error(reason)
        end
    end
    assert(rawget(modes, 1) ~= nil, reason)
    return state, lockstep
end
