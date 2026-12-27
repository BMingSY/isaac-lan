return function(fields)
    local Grid = fields.grid
    -- Remove mismatched cells immediately. A factory can fail while a
    -- neighbouring allocation still occupies its footprint, or an init
    -- callback may replace the result. Re-read before using a borrowed grid.
    local function install(value, env)
        local index, kind = value[Grid.index], value[Grid.type]
        local grid = env.get(index)
        if grid and grid:GetType() ~= kind then
            env.remove(index)
            grid = nil
        end
        if not grid then
            env.spawn(value)
            grid = env.get(index)
            if not grid or grid:GetType() ~= kind then
                return false
            end
        end
        env.apply(grid, value)
        return true
    end
    return function(values, env)
        local present, retry = {}, nil
        local size = env.size()
        for _, value in ipairs(values) do
            local index = value[Grid.index]
            assert(index >= 0 and index < size and not present[index], "Invalid replica grid index")
            present[index] = true
            if not install(value, env) then
                retry = retry or {}
                retry[#retry + 1] = value
            end
        end
        for index = 0, size - 1 do
            if not present[index] and env.get(index) then
                env.remove(index)
            end
        end
        if retry then
            -- Finish the remaining cells (especially door slots) before
            -- requesting a fresh view. Never apply fields to the wrong type.
            local missing
            for _, value in ipairs(retry) do
                if not install(value, env) then
                    missing = missing or value
                end
            end
            if missing then
                local message = ("Authoritative grid could not be created index=%s type=%s:%s door=%s"):format(
                    missing[Grid.index],
                    missing[Grid.type],
                    missing[Grid.variant],
                    not not missing[Grid.door]
                )
                return (env.unavailable or error)(message)
            end
        end
    end
end
