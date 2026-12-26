-- Instrument existing operations without changing their values or errors.
return function(native, clock)
    local active = native.diagnostics_enabled and native.diagnostics_enabled()
    local profile = { enabled = active }
    local sampledAt = -math.huge
    function profile.configure(enabled)
        active, profile.enabled = enabled, enabled
    end
    function profile.wrap(name, fn)
        if not active and not native.menu_settings then
            return fn
        end
        local function finish(start, ...)
            native.diagnostics_sample(name, clock() - start)
            return ...
        end
        return function(...)
            if not active then
                return fn(...)
            end
            local start = clock()
            return finish(start, fn(...))
        end
    end
    function profile.counter(name, value)
        if active then
            native.diagnostics_counter(name, value)
        end
    end
    function profile.sample(name, value)
        if active then
            native.diagnostics_sample(name, value)
        end
    end
    function profile.resources()
        if active then
            local now = clock()
            if now - sampledAt >= 1000 then
                sampledAt = now
                native.diagnostics_counter(
                    "lua_heap_bytes",
                    math.floor(collectgarbage("count") * 1024)
                )
            end
        end
    end
    return profile
end
