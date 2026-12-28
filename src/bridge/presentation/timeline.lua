-- Map the authority's monotonic capture clock onto the local render clock.
-- RTT/2 supplies an estimate, not a claim of symmetric one-way latency.
return function()
    local window, cursor, lastSource, offset, captured = {}, 0, nil, nil, nil
    local samples, maxHalfRtt = 64, 0.25
    local function reset()
        window, cursor, lastSource, offset, captured = {}, 0, nil, nil, nil
    end
    local maxLocalWait, microsPerSecond = 1 / 60, 1000000
    local function observe(sourceMs, applied, rttMs, waitUs)
        if not sourceMs or sourceMs <= 0 then
            captured = applied
            return applied
        end
        -- Remove the measured decode-to-apply wait before estimating clock
        -- offset. Otherwise a fixed render phase is indistinguishable from a
        -- difference in clocks. Never extrapolate a long load or pause.
        local wait = math.max(0, math.min(maxLocalWait, (waitUs or 0) / microsPerSecond))
        local received = applied - wait
        local source = sourceMs / 1000
        if lastSource and source < lastSource then
            reset()
        end
        lastSource = source
        local halfRtt = rttMs and rttMs >= 0 and math.min(maxHalfRtt, rttMs / 2000)
        cursor = cursor % samples + 1
        window[cursor] = { delay = received - source, halfRtt = halfRtt }
        local minimumDelay, minimumHalfRtt = math.huge, math.huge
        for _, candidate in ipairs(window) do
            minimumDelay = math.min(minimumDelay, candidate.delay)
            if candidate.halfRtt then
                minimumHalfRtt = math.min(minimumHalfRtt, candidate.halfRtt)
            end
        end
        offset = minimumDelay - (minimumHalfRtt < math.huge and minimumHalfRtt or 0)
        -- Jitter can make a sample older, never put it in the local future.
        captured = math.min(received, source + offset)
        return captured
    end
    return {
        observe = observe,
        reset = reset,
        captured = function()
            return captured
        end,
    }
end
