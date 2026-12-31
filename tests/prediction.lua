-- Movement invariants, independent of the game and packet timing.
local root = arg[1] or "."
local vector = {}
vector.__index = vector
function Vector(x, y)
    return setmetatable({ X = x, Y = y }, vector)
end
function vector.__add(a, b)
    return Vector(a.X + b.X, a.Y + b.Y)
end
function vector.__sub(a, b)
    return Vector(a.X - b.X, a.Y - b.Y)
end
function vector.__mul(a, b)
    return Vector(a.X * b, a.Y * b)
end
function vector:LengthSquared()
    return self.X * self.X + self.Y * self.Y
end
local function close(a, b)
    assert(math.abs(a.X - b.X) < 0.00001 and math.abs(a.Y - b.Y) < 0.00001)
end
-- The native loader executes this chunk without retaining its return value.
_IsaacLanPrediction = nil
assert(loadfile(root .. "/src/bridge/presentation/prediction.lua"))()
local prediction =
    assert(_IsaacLanPrediction, "Native prediction bootstrap did not publish its API")
local right, left, stop = Vector(1, 0), Vector(-1, 0), Vector(0, 0)
local origin, speed, dt = Vector(100, 200), 1, 1 / 60
do
    local function replay(paired, first, last, elapsed)
        local p = prediction.new(origin)
        p:confirm(origin, 19, stop, 1)
        p:step(first, 21, speed, elapsed or dt)
        p:step(right, last, speed, dt)
        p:confirm(origin, 20, stop, 2, nil, paired)
        p:step(stop, last + 1, speed, 0)
        return p
    end
    -- The host uses sequence 22 for both half-steps, never the unconsumed
    -- reversal at 21. An irregular stream retains the physical history.
    local exact = replay(false, right, 22)
    local aligned = replay(true, left, 22)
    close(aligned.position, exact.position)
    close(aligned.velocity, exact.velocity)
    assert(aligned.pending[1].direction.X == -1, "Rebuild altered input history")
    assert(replay(false, left, 22).position.X < origin.X)
    assert(replay(true, left, 23).position.X < origin.X, "Missing sample paired across a gap")
    close(replay(true, left, 22, 0.05).position, replay(false, left, 22, 0.05).position)
    aligned:reset(origin, 0)
    assert(not aligned.paired)
end
-- A stream of fresh local samples does not prove the host is still accepting
-- them. A sustained blackout must stop speculative travel, not just evict history.
local stalled = prediction.new(origin)
stalled:confirm(origin, 0, stop, 0)
for sequence = 1, 60 do
    stalled:step(right, sequence, speed, dt)
end
local heldPosition = stalled.display
for sequence = 61, 240 do
    close(stalled:step(right, sequence, speed, dt), heldPosition)
end
assert(stalled.velocity:LengthSquared() == 0, "Blackout retained speculative inertia")
stalled:confirm(heldPosition, 239, stop, 120)
for sequence = 241, 250 do
    stalled:step(right, sequence, speed, dt)
end
assert(stalled.display.X > heldPosition.X, "Fresh authority did not resume local walking")
-- A higher render rate can evict history before the time budget is exhausted.
-- New host ticks with the same old input ACK must not refund that evicted time.
for _, hz in ipairs({ 30, 60, 144, 500 }) do
    local bounded = prediction.new(origin)
    bounded:confirm(origin, 0, stop, 0)
    for sequence = 1, hz do
        bounded:step(right, sequence, speed, 1 / hz)
    end
    bounded:confirm(origin, 0, stop, 1)
    bounded:step(right, hz + 1, speed, 1 / hz)
    assert(bounded.velocity:LengthSquared() == 0, "Repeated ACK renewed evicted prediction time")
    bounded:confirm(origin, hz + 1, stop, 2)
    bounded:step(right, hz + 2, speed, 1 / hz)
    assert(bounded.velocity.X > 0, "Fresh ACK failed to retire evicted prediction time")
end
-- A late authority offset must not turn into a one-frame jump, including when
-- subsequent confirmations keep arriving during recovery. Input remains live.
for _, error in ipairs({ 12, 24, 48, 80 }) do
    local recovering = prediction.new(Vector(0, 0))
    recovering:confirm(Vector(error, 0), 0, Vector(0, 0), 1)
    local previous = recovering.display.X
    for frame = 1, 120 do
        if frame % 2 == 0 then
            recovering:confirm(Vector(error, 0), frame - 1, Vector(0, 0), frame)
        end
        local current = recovering:step(stop, frame, speed, dt, true).X
        assert(
            current >= previous and current - previous <= 2.00001,
            "Late authority correction exceeded its display speed budget"
        )
        previous = current
    end
    assert(math.abs(previous - error) < 0.01, "Bounded correction never converged")
end
-- The bound is a vector distance per second, independent of render rate.
for _, rate in ipairs({ 30, 60, 120 }) do
    local recovering = prediction.new(Vector(0, 0))
    recovering:confirm(Vector(48, 36), 0, stop, 1)
    for frame = 1, rate * 2 do
        local previous = recovering.display
        local current = recovering:step(stop, frame, speed, 1 / rate, true)
        assert((current - previous):LengthSquared() <= (120 / rate + 0.00001) ^ 2)
    end
    assert((recovering.display - Vector(48, 36)):LengthSquared() < 0.0001)
end
-- A late stop can place the replayed body behind the displayed one while it
-- still has inertia. The visible body should coast to rest, not back up first.
for _, direction in ipairs({ right, left, Vector(0, 1) }) do
    local coasting = prediction.new(origin)
    local behind = origin - direction * 12
    coasting:confirm(behind, 0, direction * 96, 1)
    local previous, last = origin, math.huge
    for frame = 1, 90 do
        local current = coasting:step(stop, frame, speed, dt)
        local delta = current - previous
        local forward = delta.X * direction.X + delta.Y * direction.Y
        assert(forward >= -0.00001 and forward <= last + 0.00001, "Late stop caused a rebound")
        previous, last = current, forward
        if frame % 2 == 0 then
            coasting:confirm(coasting.position, frame, coasting.velocity, frame)
        end
    end
    assert((coasting.display - coasting.position):LengthSquared() < 0.0001)
    coasting:step(direction, 91, speed, dt)
    assert(coasting.velocity:LengthSquared() > 1, "Coasting delayed fresh input")
end
-- Under jitter the next snapshot can advance two half ticks but only
-- acknowledge one more input. Catching up should not accelerate a release.
do
    local coast = prediction.new(origin)
    coast:confirm(origin, 0, right * 165, 1)
    local first = coast:step(stop, 1, speed, dt).X
    coast:confirm(Vector(first + 6, origin.Y), 1, right * 120, 2)
    local nextStep = coast:step(stop, 2, speed, dt).X - first
    assert(nextStep > 0 and nextStep <= first - origin.X, "Late position accelerated a release")
end
-- The host advanced further along the old heading than the local preview.
-- A fresh release or reversal must not inherit that correction as thrust.
for _, hz in ipairs({ 30, 60, 120 }) do
    local step, run = 1 / hz, hz / 5
    for _, held in ipairs({ stop, left }) do
        local model = prediction.new(origin)
        for frame = 1, run do
            model:step(right, frame, speed, step)
        end
        local prior = model.display
        local sample = model.pending[math.floor(run * 0.6)]
        local late = sample.position + Vector(24, 0)
        model:confirm(late, sample.sequence, sample.velocity, 1)
        local reversedAt
        for elapsed = 1, 2 * hz do
            local sequence = run + elapsed
            local visible = model:step(held, sequence, speed, step)
            assert(model.correctionStep <= 120 * step + 0.00001)
            if elapsed == 1 then
                assert(model.correctionStep < 0.00001, "Old heading accelerated the input edge")
            end
            if held == left then
                if reversedAt then
                    assert(visible.X <= prior.X + 0.001, "Turn lead pulled the body back")
                elseif visible.X < prior.X - 0.1 then
                    reversedAt = (elapsed - 1) * step
                end
            end
            if elapsed % 2 == 0 then
                model:confirm(model.position, sequence, model.velocity, elapsed)
                model:confirm(late, sample.sequence, sample.velocity, 1)
            end
            prior = visible
        end
        assert(held == stop or reversedAt and reversedAt <= 1 / 15, "Correction delayed reversal")
        assert(
            (model.display - model.position):LengthSquared() < 0.0001,
            "Correction failed to converge after braking"
        )
    end
end
-- Braking cannot defer a perpendicular adjustment. A reset retires the
-- previous heading even when movement immediately resumes into its offset.
do
    local model = prediction.new(origin)
    for sequence = 1, 10 do
        model:step(right, sequence, speed, dt)
    end
    local last = model.display
    model:confirm(last + Vector(12, 8), 10, model.velocity, 10)
    local nextPoint = model:step(stop, 11, speed, dt)
    assert(nextPoint.Y > last.Y and nextPoint.X > last.X, "Braking held back side correction")
    model:reset(origin, 11, stop)
    model:confirm(origin + right * 12, 11, stop, 11)
    assert(model:step(stop, 12, speed, dt).X > origin.X, "New room inherited braking")
end
print("PASS delayed braking, turn lead, perpendicular recovery and room reset")
do
    local model = prediction.new(origin)
    -- A delayed walking correction of two units per frame used to exactly
    -- mask a two-unit recoil until the actor had already slowed down.
    local ahead = origin + Vector(30, 0)
    model:confirm(origin, 0, stop, 0, 6)
    model:confirm(ahead, 0, Vector(-120, 0), 2, 5, true)
    assert(not model.paired and model.impactAxis, "Motion sample missed the first recoil")
    model:confirm(origin, 0, stop, 1, 6)
    assert(model.health == 5, "Late full view rolled back the health comparison")
    local first = model:step(stop, 1, speed, dt)
    assert(first.X < origin.X - 1.99, "Late walking correction hid a confirmed hit")
    assert(model:step(stop, 2, speed, dt).X < first.X)
    local second = model.display
    assert(model:step(stop, 3, speed, dt).X < second.X, "Correction reversed an active recoil")
    assert(model.correctionStep > 0, "Impact deferred later correction")
    model:reset(origin, 0)
    model:confirm(ahead, 0, Vector(-120, 0), 1, 4)
    close(model:step(stop, 1, speed, dt), origin)
end
-- A release on a delayed link can preview deceleration, without changing
-- pending input history or generating a reverse step against a wall.
for _, hz in ipairs({ 30, 60, 120 }) do
    local step = 1 / hz
    local model = prediction.new(origin)
    for sequence = 1, hz / 5 do
        model:step(right, sequence, speed, step)
    end
    local before = model.display
    local visible = model:step(stop, hz, speed, step)
    assert(visible.X >= before.X and visible.X < model.position.X)
    assert(model.position.X - visible.X <= 2)
    close(model.pending[#model.pending].position, model.position)
    model:reset(origin, 0)
    for sequence = 1, hz / 5 do
        model:step(right, sequence, speed, step)
    end
    before = model.display
    close(
        model:step(stop, hz, speed, step, false, function(from)
            return from, true
        end),
        before
    )
end
-- Neutral and reverse input can both collide on the first half-tick. The
-- collision consumes velocity but cannot grant movement away from the wall.
for _, hz in ipairs({ 30, 60, 90, 120, 144 }) do
    local step = 1 / hz
    local function running(moveSpeed, duration)
        local model = prediction.new(origin)
        for sequence = 1, math.ceil(hz * duration) do
            model:step(right, sequence, moveSpeed, step)
        end
        return model
    end
    for _, limited in ipairs({ true, false }) do
        local model = running(1, 0.2)
        local before = model.display
        close(
            model:step(left, hz, 1, step, false, function(from)
                return from, limited
            end),
            before
        )
        close(model.position, before)
        assert(model:step(left, hz + 1, 1, step).X <= before.X)
    end
    -- Vary how much unacknowledged motion has accumulated before reversing.
    for _, moveSpeed in ipairs({ 0.6, 1, 1.3, 1.6, 2 }) do
        for _, duration in ipairs({ 0.15, 0.2, 0.25, 0.3 }) do
            local model = running(moveSpeed, duration)
            local reversed = false
            for frame = 1, math.ceil(hz * 0.15) do
                local prior = model.display
                local position = model:step(left, hz + frame, moveSpeed, step)
                assert(not reversed or position.X <= prior.X + 0.001, "Late turn rebounded")
                reversed = reversed or position.X < prior.X - 0.01
                close(model.pending[#model.pending].position, model.position)
                assert(model.correctionStep <= 120 * step + 0.00001)
            end
            assert(reversed, "Pending turn never moved back")
        end
    end
    local model = prediction.new(origin)
    model:confirm(origin, 0, stop, 0, 4)
    model:confirm(origin + right * 30, 0, left * 120, 1, 3)
    for frame = 1, math.floor(5 * hz / 60) do
        local prior = model.display
        local position = model:step(stop, frame, 1, step)
        assert(position.X <= prior.X + 0.001, "Correction reversed a fading recoil")
    end
    for frame = hz, 2 * hz do
        model:step(stop, frame, 1, step)
        model:confirm(model.position, frame, model.velocity, frame)
    end
    assert((model.display - model.position):LengthSquared() < 0.001, "Recoil never settled")
end
print("PASS blocked turns, sustained reversals and recoil across render rates")
-- The first two steps of a delayed reversal carry most of the old momentum.
-- The extra braking preview must not leak into either prediction history or
-- a forward pull when the input replay horizon is exhausted.
do
    local model = prediction.new(origin)
    -- Twelve samples reach the measured pre-turn speed of about 207 units/s.
    local turnAt = 12
    for frame = 1, turnAt do
        model:step(right, frame, speed, dt)
    end
    local start = model.display
    for frame = turnAt + 1, turnAt + 4 do
        local point = model:step(left, frame, speed, dt)
        assert(point.X - start.X < 1, "Delayed turn carried the old heading too far")
        close(model.pending[#model.pending].position, model.position)
    end
    for _, hz in ipairs({ 30, 50, 60, 90, 120, 144 }) do
        local held = prediction.new(origin)
        local lateTurn = math.ceil(hz / 3)
        for frame = 1, lateTurn do
            held:step(right, frame, 0.6, 1 / hz)
        end
        local reversed = false
        for frame = lateTurn + 1, hz do
            local previous = held.display.X
            local nextX = held:step(left, frame, 0.6, 1 / hz).X
            assert(not reversed or nextX <= previous + 0.001, "Silence pulled a reversal back")
            reversed = reversed or nextX < previous - 0.01
        end
        assert(reversed)
        local target = held.display + right * 12
        held:confirm(target, hz, stop, hz)
        for _ = 1, hz do
            held:step(stop, hz, speed, 1 / hz)
        end
        assert(math.abs(held.display.X - target.X) < 0.001, "Resumed motion kept a stale turn")
    end
end
-- Measured J510 web half tick: friction precedes both movement and walking.
local web = prediction.new(Vector(310.66775512695, 280))
web:reset(web.position, 0, Vector(2.4830493927002 * 60, 0))
local slowed = web:step(right, 1, 1, dt, false, nil, 0.86602538824081)
assert(math.abs(slowed.X - 312.81814575195) < 0.0001)
assert(math.abs(web.velocity.X / 60 - 2.421275138855) < 0.0001)
local p = prediction.new(origin)
p:confirm(origin, 0)
local started = p:step(right, 1, speed, dt)
close(started, origin)
assert(p.velocity.X > 0, "Local acceleration waited for a packet")
local initialVelocity = p.velocity.X
p:step(left, 1, speed, dt)
assert(p.velocity.X < initialVelocity, "Local turn waited for the next sample")
-- The render lead on a reversal cannot change the replayed position or velocity.
local turn = prediction.new(origin)
for sequence = 1, 7 do
    turn:step(right, sequence, speed, dt)
end
local beforeTurn = turn.position
turn:step(left, 8, speed, dt)
assert(turn.position.X > beforeTurn.X and turn.velocity.X > 0)
assert(turn.display.X < turn.position.X and turn.position.X - turn.display.X <= 8)
close(turn.pending[#turn.pending].position, turn.position)
turn:confirm(turn.position, 8, turn.velocity, 8)
local displayed = turn.display
close(turn:step(left, 8, speed, 0), displayed)
turn:reset(origin, 0)
close(turn:step(stop, 1, speed, dt), origin)
do
    local model = prediction.new(origin)
    for sequence = 1, 16 do
        model:step(right, sequence, speed, dt)
    end
    local sample = model.pending[5]
    model:confirm(sample.position + Vector(20, 0), 5, sample.velocity, 1, 4)
    model:step(stop, 17, speed, dt)
    model:step(stop, 18, speed, dt)
    assert(model.correctionStep < 0.00001, "Delayed confirmation accelerated a stop")
    local before = model.display.X
    model:step(left, 19, speed, dt)
    assert(
        model.display.X - before < model.position.X - model.pending[#model.pending - 1].position.X,
        "Brief key release lost reversal preview"
    )
    model:confirm(model.position, 19, Vector(-360, 0), 2, 3)
    local last = model.display.X
    assert(
        model:step(stop, 20, speed, dt).X < last and model.correctionStep <= 120 * dt + 0.00001,
        "Braking fought a confirmed impact"
    )
    assert(not model.turnDirection and not model.brakingAxis and not model.contactNormal)
end
-- Release applies friction locally, preserving native inertia rather than
-- stopping instantly and being dragged onward by late authority positions.
for sequence = 2, 30 do
    p:step(right, sequence, speed, dt)
    if sequence == 20 then
        p:confirm(p.position, sequence, p.velocity, sequence)
    end
end
local beforeRelease = p.display.X
local movingVelocity = p.velocity.X
p:step(stop, 31, speed, dt)
assert(p.display.X > beforeRelease and p.velocity.X < movingVelocity)
for sequence = 32, 100 do
    p:step(stop, sequence, speed, dt)
end
assert(p.velocity.X < 0.1, "Released movement did not settle")
-- Acknowledgement compares historical movement, retaining the unsent preview.
p = prediction.new(origin)
p:step(right, 1, speed, dt)
local acknowledgedPosition = p.display
p:step(right, 2, speed, dt)
local preview = p.display
p:confirm(acknowledgedPosition, 1)
close(p.display, preview)
p:step(stop, 3, speed, 0)
close(p.display, preview)
-- Repeated confirmations cannot consume or move the same preview twice.
p:confirm(acknowledgedPosition, 1)
p:step(stop, 3, speed, 0)
close(p.display, preview)
-- Authoritative corrections converge without an immediate positional jump,
-- while fresh input retains exactly the same contribution during correction.
local moving, neutral = prediction.new(origin), prediction.new(origin)
for _, model in ipairs({ moving, neutral }) do
    model:confirm(Vector(101, 200), 0)
end
moving:step(right, 1, speed, dt)
neutral:step(right, 1, speed, dt)
local expected = moving.display
moving:confirm(Vector(102, 200), 1)
close(moving.display, expected)
assert(moving:step(stop, 2, speed, dt).X > expected.X)
local a, b = prediction.new(origin), prediction.new(origin)
a:confirm(Vector(120, 200), 0)
b:confirm(Vector(120, 200), 0)
a:step(right, 1, speed, dt)
b:step(stop, 1, speed, dt)
assert(a.velocity.X > b.velocity.X, "Correction filtered fresh input")
a:step(right, 2, speed, dt)
b:step(stop, 2, speed, dt)
assert(a.display.X > b.display.X, "Correction filtered fresh movement")
for sequence = 2, 60 do
    b:step(stop, sequence, speed, dt)
end
assert(math.abs(b.display.X - 120) < 0.01)
-- Clipped presentation must not build up hidden velocity at a wall;
-- repeated authority confirmations retain the blocked position.
p = prediction.new(origin)
for sequence = 1, 20 do
    p:step(right, sequence, speed, dt)
    p:clip(origin)
    p:confirm(origin, sequence)
    close(p.display, origin)
    assert(p.velocity:LengthSquared() < 40 ^ 2, "Wall clipping accumulated hidden velocity")
end
close(
    p:step(stop, 21, speed, dt, false, function()
        return origin
    end),
    origin
)
-- Teleports and room resets discard history, inertia and corrections.
p:step(right, 22, speed, dt)
p:confirm(Vector(600, 200), 22)
close(p:step(stop, 23, speed, dt), Vector(600, 200))
p:reset(origin, 23)
close(p:step(stop, 24, speed, dt), origin)
-- Clock anomalies and an unacknowledged stall stay bounded.
p = prediction.new(origin)
close(p:step(right, 1, speed, -1), origin)
p:step(right, 1, speed, 5)
p:step(right, 1, speed, 5)
local capped = p.display
close(p:step(right, 1, speed, 5), capped)
assert(capped.X - origin.X < 30)
print("PASS local acceleration, inertia, historical correction, walls and resets")

-- A host tick can move under held input without consuming another sample.
-- Repeated ack 10 must not freeze its authority position or retain old inertia.
p = prediction.new(Vector(0, 0))
p:confirm(Vector(0, 0), 10, stop, 100)
p:confirm(Vector(20, 0), 10, stop, 101)
for _ = 1, 60 do
    p:step(stop, 10, speed, dt)
end
assert(math.abs(p.display.X - 20) < 0.001, "Same-ack authority motion was ignored")
p:confirm(Vector(2, 0), 10, stop, 100)
close(p:step(stop, 10, speed, 0), Vector(20, 0))
p = prediction.new(origin)
for sequence = 1, 10 do
    p:step(right, sequence, speed, dt)
end
assert(p.velocity.X > 100)
p:confirm(p.display, 10, stop, 200)
local stopped = p.display
close(p:step(stop, 11, speed, dt), stopped)
close(p.velocity, stop)

-- Replaying pending direction/duration from a stopped authority must match a
-- fresh prediction from that same state, including a turn within one sample.
p = prediction.new(origin)
p:step(right, 1, speed, dt)
p:step(left, 2, speed, dt)
p:step(right, 2, speed, dt)
p:confirm(origin, 1, stop, 1)
p:step(stop, 3, speed, 0)
local fresh = prediction.new(origin)
fresh:step(left, 2, speed, dt)
fresh:step(right, 2, speed, dt)
close(p.velocity, fresh.velocity)
close(p.position, fresh.position)
for sequence = 3, 300 do
    p:step(stop, sequence, speed, dt)
end
assert(#p.pending <= 120, "Missing acknowledgements grew unbounded history")
print("PASS same-ack host ticks, stale ticks, authoritative velocity and bounded input replay")

-- A blackout left input 1852 active for six more host ticks. Their motion
-- is already in the pose at 935, even if the intervening views were lost.
-- Only the six later preview steps should remain ahead of that pose.
for _, interval in ipairs({ 1, 2 }) do
    local held = prediction.new(origin)
    local first = 1852
    held:confirm(origin, first, Vector(240, 0), 929)
    for frame = 1, 18 do
        held:step(right, first + math.ceil(frame / interval), speed, dt)
    end
    local before, budget = held.position, held.pendingTime
    local consumed = held.pending[12]
    held:confirm(consumed.position, first, consumed.velocity, 935, nil, false, 6)
    held:confirm(origin, first, stop, 934)
    held:step(right, first + math.ceil(19 / interval), speed, 0)
    assert(
        (held.position - before):LengthSquared() < 0.001,
        "Replayed motion already simulated by the host"
    )
    assert(held.pendingTime == budget and #held.pending == 18 and held.acknowledged == first)
    assert(held.errorSquared < 0.001, "Held input manufactured a visible correction")
    local last = held.pending[#held.pending]
    held:confirm(before, last.sequence, last.velocity, 937)
    assert(held.pendingTime == 0 and #held.pending == 0)
    held:step(left, last.sequence + 1, speed, dt)
    assert(held.velocity.X < last.velocity.X, "A new turn inherited held time")
end

-- A simulation step can end part-way through an uneven preview. The
-- uncovered tail of a reversal must still affect the new trajectory.
do
    local held = prediction.new(origin)
    held:confirm(origin, 30, stop, 10)
    held:step(right, 31, speed, 1.5 * dt)
    held:step(left, 32, speed, 1.5 * dt)
    held:confirm(origin, 30, stop, 11, nil, false, 1)
    held:step(left, 33, speed, 0)
    local fresh = prediction.new(origin)
    fresh:step(left, 32, speed, dt)
    close(held.position, fresh.position)
    close(held.velocity, fresh.velocity)
    assert(math.abs(held.pendingTime - 3 * dt) < 0.00001)
end

-- An unusually fast render clock can evict previews before the 500 ms
-- budget is exhausted. Do not subtract the evicted time a second time.
do
    local held = prediction.new(origin)
    held:confirm(origin, 1, stop, 0)
    for sequence = 2, 161 do
        held:step(right, sequence, speed, 1 / 600)
    end
    assert(#held.pending == 120)
    local expected = held.position
    local consumed = held.pending[20] -- 40 evicted and 20 retained steps = 100 ms
    held:confirm(consumed.position, 1, consumed.velocity, 3, nil, false, 3)
    held:step(right, 162, speed, 0)
    close(held.position, expected)
    assert(math.abs(held.pendingTime - 160 / 600) < 0.00001)
end

-- A delayed packet may cover more than the teleport threshold while the guest
-- has already predicted that ordinary walk. Keep the still-unacknowledged path
-- and reconcile from the displayed point instead of snapping back to the packet.
p = prediction.new(origin)
p:confirm(origin, 0, stop, 0)
local delayedPosition, delayedVelocity
for sequence = 1, 28 do
    p:step(right, sequence, 2, dt)
    if sequence == 22 then
        delayedPosition, delayedVelocity = p.position, p.velocity
    end
end
local beforeDelayed = p.display
assert((delayedPosition - origin):LengthSquared() > 96 ^ 2)
p:confirm(delayedPosition, 22, delayedVelocity, 11)
close(p.display, beforeDelayed)
assert(#p.pending == 6, "Delayed walking confirmation discarded unacknowledged input")
close(p:step(stop, 28, speed, 0), beforeDelayed)
-- A genuine displacement away from both the previous authority and the
-- predicted walk must still discard that path immediately.
p:confirm(Vector(600, 400), 120, stop, 60)
close(p:step(stop, 121, speed, dt), Vector(600, 400))
assert(#p.pending == 1)
print("PASS sparse walking confirmations preserve movement and true teleports reset it")

-- Captured from J510 player updates at 30 Hz: starts, releases, reversals and
-- perpendicular turns at MoveSpeed 0.6, 1, 1.3 and 2. Velocities in the fixture
-- are native units per half tick; the predictor stores units per second.
local samples = assert(io.open(root .. "/tests/fixtures/prediction_motion.csv", "r"))
samples:read("*l")
local previousTick, previousSpeed, checked = nil, nil, 0
for line in samples:lines() do
    local values = {}
    for value in line:gmatch("[^,]+") do
        values[#values + 1] = assert(tonumber(value))
    end
    local tick, x, y, vx, vy, dx, dy, moveSpeed = table.unpack(values)
    if previousTick and tick == previousTick + 1 and moveSpeed == previousSpeed then
        p:confirm(p.position, previousTick, p.velocity, previousTick)
        p:step(Vector(dx, dy), tick, moveSpeed, 1 / 30)
        assert(
            (p.position - Vector(x, y)):LengthSquared() < 0.002 ^ 2,
            "Native walking position diverged at speed " .. moveSpeed .. ", tick " .. tick
        )
        assert(
            (p.velocity * (1 / 60) - Vector(vx, vy)):LengthSquared() < 0.00001 ^ 2,
            "Native walking velocity diverged at speed " .. moveSpeed .. ", tick " .. tick
        )
        checked = checked + 1
    else
        p = prediction.new(Vector(x, y))
        p:reset(Vector(x, y), tick, Vector(vx, vy) * 60)
    end
    previousTick, previousSpeed = tick, moveSpeed
end
samples:close()
assert(checked == 160, "Missing native walking samples")
print("PASS native walking traces across speeds, releases, reversals and turns")

-- A non-grid entity (or a script) can pin a body against a contact without
-- populating room tiles. Repeat delayed input ACKs while holding into it.
do
    local contact = prediction.new(origin)
    contact:confirm(origin, 0, stop, 0)
    local function drive(model, held, frame, accepted, velocity)
        if frame % 2 == 0 and frame > 8 then
            model:confirm(accepted, frame - 8, velocity, frame)
        end
        return model:step(held, frame, 1, dt)
    end
    for frame = 1, 100 do
        drive(contact, right, frame, origin, stop)
    end
    assert(
        (contact.display - origin):LengthSquared() < 0.01,
        "Kept walking into a confirmed entity contact"
    )
    for frame = 101, 107 do
        contact:step(left, frame, 1, dt)
    end
    assert(
        contact.display.X < origin.X - 1,
        "Contact prevented reversing away before the next packet"
    )
    contact:reset(origin, 0, stop)
    local diagonal = Vector(0.6, 0.8)
    local tangent = Vector(-0.8, 0.6)
    local function slidePoint(frame)
        return origin + tangent * (frame * 0.5)
    end
    for frame = 1, 100 do
        drive(contact, diagonal, frame, slidePoint(math.max(0, frame - 8)), tangent * 30)
    end
    local dx = contact.display - origin
    assert(
        math.abs(dx.X * diagonal.X + dx.Y * diagonal.Y) < 0.2 and dx.Y > 20,
        "Oblique entity contact lost its tangent"
    )
    for frame = 101, 125 do
        drive(
            contact,
            diagonal,
            frame,
            slidePoint(92) + diagonal * (frame - 100) * 2,
            diagonal * 120
        )
    end
    dx = contact.display - origin
    assert(
        dx.X * diagonal.X + dx.Y * diagonal.Y > 45,
        "Removing an obstacle retained a stale contact"
    )
    contact:reset(origin, 125, stop)
    for frame = 126, 135 do
        contact:step(diagonal, frame, 1, dt)
    end
    assert(
        contact.display.X > origin.X and contact.display.Y > origin.Y,
        "A new room retained contact constraints"
    )
end
print("PASS stationary and oblique entity contacts, immediate escape, removal and room reset")
