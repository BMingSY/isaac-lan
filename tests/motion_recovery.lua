local root = assert(arg[1])
local function Vector(x, y)
    return { X = x, Y = y }
end
local motion = dofile(root .. "/src/bridge/presentation/motion.lua")(
    dofile(root .. "/src/bridge/sync/fields.lua")
)({}, {}, {
    vector = Vector,
    timeline = dofile(root .. "/src/bridge/presentation/timeline.lua")(),
    status = function()
        return { slot = 1, ping1 = 90 }
    end,
})
local function close(a, b)
    assert(math.abs(a - b) < 0.0001, a .. " vs " .. b)
end
local function accept(track, source, received, tick, x, velocity)
    motion.observe(source * 1000, received)
    return motion.track(track, Vector(x, 0), Vector(velocity, 0), received, tick)
end

-- Clean delivery adds no buffering to a constant-velocity trajectory.
local track = accept(nil, 1, 1.045, 30, 0, 120)
for frame = 3, 60 do
    local now = 1 + frame / 60
    if frame % 2 == 0 then
        local source = now - 0.045
        track = accept(track, source, now, 30 + frame / 2, (source - 1) * 120, 120)
    end
    close(motion.sample(track, now).X, (now - 1) * 120)
end

-- A 250 ms delivery gap used to release 11.2 units on the first 60 Hz
-- render, despite normal motion advancing only 2. Keep every recovery step
-- bounded, including when new snapshots arrive during the correction.
motion.reset()
track = accept(nil, 1, 1.045, 30, 0, 120)
close(motion.sample(track, 1.25).X, 12)
local shown = motion.sample(track, 1.295).X
track = accept(track, 1.25, 1.295, 38, 30, 120)
close(motion.sample(track, 1.295).X, shown)
local maximum = 0
for frame = 1, 30 do
    local now = 1.295 + frame / 60
    if frame % 2 == 0 then
        track = accept(track, now - 0.045, now, 38 + frame / 2, (now - 1.045) * 120, 120)
    end
    local x = motion.sample(track, now).X
    maximum = math.max(maximum, x - shown)
    assert(x >= shown - 0.0001 and x - shown <= 5.001, "Recovery jumped or reversed")
    shown = x
end
assert(math.abs(shown - (1.795 - 1) * 120) < 0.1, "Recovery retained a permanent display delay")
-- Repeated/old state cannot replenish recovery or start a new extrapolation.
assert(accept(track, 1.75, 1.85, 53, 90, 120) == track)
local stopped = motion.sample(track, 3).X
close(motion.sample(track, 4).X, stopped)
track = accept(track, 4, 4.045, 120, stopped - 10, 0)
close(motion.sample(track, 5).X, stopped - 10)
track = accept(track, 6, 6.045, 180, 600, 0)
close(motion.sample(track, 6.045).X, 600)
motion.reset()
track = accept(nil, 7, 7.045, 0, 10, 0)
close(motion.sample(track, 7.045).X, 10)
-- At ten updates per second the next pose arrives 145 ms after capture.
-- Once motion is verified, it must keep moving between these samples.
motion.reset()
track = nil
for step = 0, 8 do
    local source = 10 + step / 10
    track = accept(track, source, source + 0.045, step * 3, 12 * step, 120)
end
local previous = motion.sample(track, 10.9).X
for frame = 1, 2 do
    local current = motion.sample(track, 10.9 + frame / 60).X
    assert(current - previous > 1.99, "Verified straight motion froze before next delivery")
    previous = current
end
local stalledTrack = {}
for key, value in pairs(track) do
    stalledTrack[key] = value
end
close(motion.sample(stalledTrack, 12).X, 96 + 0.145 * 120)
track = accept(track, 10.9, 10.945, 27, 108, -120)
close(motion.sample(track, 11.6).X, 96)
track = accept(track, 11.6, 11.645, 48, 96, 0)
close(motion.sample(track, 12).X, 96)
-- Fast shots must not travel arbitrarily far on unconfirmed frames.
motion.reset()
track = nil
for step = 0, 3 do
    local source = 20 + step / 10
    track = accept(track, source, source + 0.045, step * 3, 60 * step, 600)
end
close(motion.sample(track, 21).X, 180 + 60 + 12)
print(string.format("PASS bounded gap recovery: maximum step %.3f; normal step 2", maximum))

-- At 150 ms one-way latency a constant projectile used to stop before
-- reaching the player on screen, even after repeated matching samples.
do
    local ping = 300
    local delayed = dofile(root .. "/src/bridge/presentation/motion.lua")(
        dofile(root .. "/src/bridge/sync/fields.lua")
    )({}, {}, {
        vector = Vector,
        timeline = dofile(root .. "/src/bridge/presentation/timeline.lua")(),
        status = function()
            return { slot = 1, ping1 = ping }
        end,
    })
    local function projectile(old, tick, x, speed)
        local at = tick / 30
        delayed.observe(at * 1000, at + ping / 2000)
        return delayed.track(
            old,
            Vector(x, 0),
            Vector(speed / 30, 0),
            at + ping / 2000,
            tick,
            30,
            false,
            true
        )
    end
    local function whenStalled(track)
        local isolated = {}
        for key, value in pairs(track) do
            isolated[key] = value
        end
        return delayed.sample(isolated, 4).X
    end
    local shot
    for tick = 30, 60, 2 do
        shot = projectile(shot, tick, (tick - 30) * 8, 240)
        if tick < 34 then
            close(shot.horizon, 0.1)
        end
    end
    local before = delayed.sample(shot, 2.18).X
    assert(math.abs(before - 283.2) < 0.25, "Verified projectile lagged behind contact")
    close(delayed.sample(shot, 2.19).X - before, 2.4)
    assert(projectile(shot, 60, 0, 0) == shot)
    close(whenStalled(shot), 292)
    shot = projectile(shot, 62, 256, -240)
    close(shot.horizon, 0.1)
    close(delayed.sample(shot, 62 / 30 + ping / 2000).X, before + 2.4)
    close(whenStalled(shot), 232)
    delayed.reset()
    local fast
    for tick = 30, 60, 2 do
        fast = projectile(fast, tick, (tick - 30) * 20, 600)
    end
    close(whenStalled(fast), 688)
    local lastShown = delayed.sample(fast, 2.19).X
    local turned = projectile(fast, 62, 640, 0)
    close(turned.horizon, 0.1)
    close(delayed.sample(turned, 62 / 30 + ping / 2000).X, lastShown)
    close(delayed.sample(turned, 4).X, 640)
end

-- Tick-to-tick acceleration, steering, and an unannounced bounce. Compare
-- the position actually displayed one half frame after each 150 ms receipt
-- against the future ground truth, then interrupt the feed.
do
    local delayed = dofile(root .. "/src/bridge/presentation/motion.lua")(
        dofile(root .. "/src/bridge/sync/fields.lua")
    )({}, {}, {
        vector = Vector,
        timeline = dofile(root .. "/src/bridge/presentation/timeline.lua")(),
        status = function()
            return { slot = 1, ping1 = 300 }
        end,
    })
    local function flight(velocity)
        delayed.reset()
        local positions, velocities = {}, {}
        local x, y = 140, 330
        for i = 1, 50 do
            local vx, vy = velocity(i)
            x, y = x + vx, y + vy
            positions[i], velocities[i] = Vector(x, y), Vector(vx, vy)
        end
        local prior, errors = nil, {}
        for i = 1, 45 do
            local now = 1 + i / 30 + 0.15
            delayed.observe((1 + i / 30) * 1000, now)
            prior = delayed.track(prior, positions[i], velocities[i], now, 30 + i, 30, false, true)
            if i <= 2 then
                close(prior.horizon, 0.1)
            end
            delayed.sample(prior, now)
            local p = delayed.sample(prior, now + 1 / 60)
            local actual = positions[i + 5]
            errors[i] = math.sqrt((p.X - actual.X) ^ 2 + (p.Y - actual.Y) ^ 2)
        end
        local frozen, later = delayed.sample(prior, 4), delayed.sample(prior, 5)
        close(frozen.X, later.X)
        close(frozen.Y, later.Y)
        return errors, prior
    end
    local fast = flight(function(i)
        return 3 + (i - 1) * 0.2, 0
    end)
    local turn = flight(function(i)
        return 7 * math.cos(i * 0.05), 7 * math.sin(i * 0.05)
    end)
    for i = 12, 32 do
        assert(fast[i] < 2 and turn[i] < 2, "A verified trajectory stalled before contact")
    end
    local bounced = flight(function(i)
        return i < 23 and 8 or -8, 0
    end)
    assert(bounced[26] < 20 and bounced[30] < 1, "The old direction survived a bounce")
    local _, zigzag = flight(function(i)
        return 5, i % 2 == 0 and 0.2 or 0
    end)
    close(zigzag.horizon, 0.1)
    assert(not zigzag.curved, "Inconsistent samples invented a turn")
end

-- Boundary traces at the actual authority capture phase. The shot gains
-- one tangential step. Unknown or obstructed shots stay on
-- ordinary reconciliation and may never be reflected just by proximity.
do
    local fields = dofile(root .. "/src/bridge/sync/fields.lua")
    local wall, clear = 4, 0
    local obstruction = false
    local room = {
        GetTopLeftPos = function()
            return Vector(60, 140)
        end,
        GetBottomRightPos = function()
            return Vector(580, 420)
        end,
        GetGridCollisionAtPos = function(_, p)
            if p.X >= 580 or p.X < 60 or p.Y >= 420 or p.Y < 140 then
                return wall
            end
            return obstruction and 3 or clear
        end,
    }
    local probe = dofile(root .. "/src/bridge/presentation/ricochet.lua")(
        Vector,
        { COLLISION_NONE = clear, COLLISION_WALL = wall }
    )
    local trajectory = dofile(root .. "/src/bridge/presentation/motion.lua")(fields)({}, {}, {
        vector = Vector,
        room = function()
            return room
        end,
        ricochet = probe,
    })
    for _, trace in ipairs({
        { 576, 332, 8, 0, 568, 332, -8, 0 },
        { 65, 337.5, -10, 1, 75, 339.5, 10, 1 },
        { 341.5, 413.5, 1, 9, 343.5, 404.5, 1, -9 },
        { 177.5, 147.5, 1, -11, 179.5, 158.5, 1, 11 },
    }) do
        local x, y, vx, vy, bx, by, rx, ry = table.unpack(trace)
        local function series(size)
            local shot
            for t = -6, 0 do
                local at = (t + 30) / 30
                shot = trajectory.track(
                    shot,
                    Vector(x + t * vx, y + t * vy),
                    Vector(vx, vy),
                    at,
                    t + 30,
                    30,
                    false,
                    true,
                    at,
                    size
                )
            end
            return shot
        end
        local shot = series(5)
        assert(shot.impact and not series(false).impact)
        local position = trajectory.sample(shot, 1 + 1 / 30)
        close(position.X, bx)
        close(position.Y, by)
        shot = trajectory.track(
            shot,
            Vector(bx, by),
            Vector(rx, ry),
            1 + 1 / 30,
            31,
            30,
            false,
            true,
            1 + 1 / 30,
            5
        )
        assert(not shot.impact and not shot.curved)
        position = trajectory.sample(shot, 1 + 2 / 30)
        close(position.X, bx + rx)
        close(position.Y, by + ry)
        -- Even a tiny nonzero tangential velocity at the turnaround must
        -- not pull a delayed replica back toward the wall for two ticks.
        local anchor = series(5)
        local delayed = trajectory.track(
            anchor,
            Vector(bx, by),
            Vector(rx, ry - 0.000001),
            1 + 1 / 30 + 0.15,
            31,
            30,
            false,
            true,
            1 + 1 / 30,
            5
        )
        assert(delayed.horizon > 0.15 and not delayed.curved)
        local changed = trajectory.track(
            series(5),
            Vector(bx, by),
            Vector(rx, ry + 1),
            1 + 1 / 30 + 0.15,
            31,
            30,
            false,
            true,
            1 + 1 / 30,
            5
        )
        close(changed.horizon, 0.1)
    end
    obstruction = true
    assert(not probe(room, 556, 330, 240, 0, 5, 30, 7 / 30))
    obstruction = false
    assert(not probe(room, 556, 396, 240, 240, 5, 30, 7 / 30))
    local combat = dofile(root .. "/src/bridge/sync/combat_state.lua")(
        fields,
        {},
        {},
        {},
        { kind = 9, bounce = 64, normal = 0, grid = 4, free = 0 }
    )
    local shot = { Variant = 0, SubType = 0, GridCollisionClass = 4, ProjectileFlags = 64 }
    assert(combat(shot, 9, shot) == fields.combat.wallBounce)
    shot.ProjectileFlags = 65
    assert(combat(shot, 9, shot) == fields.combat.none)
    shot.ProjectileFlags, shot.GridCollisionClass = 64, 0
    assert(combat(shot, 9, shot) == fields.combat.wallBounce)
    shot.GridCollisionClass = 5
    assert(combat(shot, 9, shot) == fields.combat.none)
end
