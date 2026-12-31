local prediction = {}
_IsaacLanPrediction = prediction
local methods = {}
methods.__index = methods
local teleportDistance = 96
local maxHistory = 120
local nativeRate = 60
local simulationRate = nativeRate / 2
local pairedStepTolerance = 0.5 -- in native half-steps
local coastingRetention = math.sqrt(0.775)
local turningRetention = math.sqrt(0.8)
local inputBase, inputSpeedScale = 0.75, 0.25
local walkingAcceleration, reverseAcceleration = 0.6, 0.04
local correctionTime, correctionSpeed = 0.06, 120
local brakingStart, maxPendingTime = 0.35, 0.5
local turnLookahead, maxTurnOffset = 1 / 30, 8
local delayedTurnLookahead, maxTurnCorrectionShare = 2.5 / nativeRate, 0.5
local earlyBrakingShare = 0.25
local releaseLookahead, maxReleaseOffset = 1 / nativeRate, 2
local reversalGrace, correctionRamp = 1 / 12, 2 * correctionTime
local releaseGrace, delayedInput = 1 / 30, 0.1
local impulseSpeed = 2 * nativeRate
local impactTime, impactBlend = 2 / nativeRate, 3 / nativeRate
local stoppedDistance, contactLead = 0.05, 1
local contactAlignment = math.cos(math.rad(15))
local function zero()
    return Vector(0, 0)
end
local function dot(a, b)
    return a.X * b.X + a.Y * b.Y
end
function prediction.new(position)
    local self = setmetatable({}, methods)
    self:reset(position, -1)
    return self
end
function methods:reset(position, sequence, velocity)
    self.base, self.display, self.position = position, position, position
    self.pending, self.correction = {}, zero()
    self.pendingTime = 0
    self.previousDirection = zero()
    self.confirmedDirection, self.contactNormal = nil, nil
    self.turnDirection, self.brakingAxis = nil, nil
    self.turnEntrySpeed = nil
    self.impactAxis = nil
    self.evictedTime, self.evictedSequence = 0, sequence
    self.velocity = velocity or zero()
    self.acknowledged = sequence
    self.authority, self.authorityVelocity = position, self.velocity
    self.rebuild, self.confirmedTick = false, nil
    self.health = nil
    self.paired = false
    self.heldTime = 0
    self.teleported = true
    self.correctionStep = 0
end
-- A physical entity or a scripted obstacle can stop or deflect native walking
-- without occupying a grid. Infer the blocked direction only from acknowledged
-- input disagreeing with successive native poses under the same held direction.
local function contactNormal(self, direction, traveled, lead)
    local previous = self.confirmedDirection
    if not direction or not previous then
        return nil
    end
    local length = math.sqrt(direction:LengthSquared())
    local previousLength = math.sqrt(previous:LengthSquared())
    if
        length == 0
        or previousLength == 0
        or dot(direction, previous) < contactAlignment * length * previousLength
    then
        return nil
    end
    local normal, prior = nil, self.contactNormal
    local distance = math.sqrt(traveled:LengthSquared())
    if distance <= stoppedDistance then
        normal = prior or direction * (1 / length)
    else
        -- Preserve the tangent the host just walked, including oblique slides.
        normal = Vector(-traveled.Y / distance, traveled.X / distance)
        if dot(normal, direction) < 0 then
            normal = normal * -1
        end
    end
    if dot(normal, direction) <= 0.001 * length then
        return nil
    end
    if
        prior and dot(prior, normal) >= contactAlignment
        or lead and dot(lead, normal) > contactLead
    then
        return normal
    end
end
function methods:confirm(position, sequence, velocity, tick, health, paired, heldTicks)
    if
        sequence < self.acknowledged or (tick and self.confirmedTick and tick <= self.confirmedTick)
    then
        return
    end
    local expected, confirmed = self.position, nil
    for i = #self.pending, 1, -1 do
        local input = self.pending[i]
        if input.sequence == sequence then
            expected = input.position
            confirmed = input
            break
        end
    end
    -- Sparse confirmations can span a long ordinary walk which is already
    -- represented by pending inputs. Only snap when the new authority also
    -- lies outside that predicted path; otherwise retain input and correction.
    if
        (position - self.authority):LengthSquared() >= teleportDistance * teleportDistance
        and (position - expected):LengthSquared() >= teleportDistance * teleportDistance
    then
        self:reset(position, sequence, velocity)
        self.confirmedTick = tick
        self.health = health
        return
    end
    velocity = velocity or self.velocity
    if
        not tick
        and sequence == self.acknowledged
        and (position - self.authority):LengthSquared() == 0
        and (velocity - self.authorityVelocity):LengthSquared() == 0
    then
        return
    end
    local direction = sequence == self.acknowledged and self.confirmedDirection or nil
    if confirmed then
        direction = not confirmed.locked and confirmed.direction or nil
    end
    -- On the first half tick a held input changes velocity before position.
    -- Compare both at the acknowledged sample, never an unacknowledged turn.
    local lead = confirmed
        and expected - position + (confirmed.velocity - velocity) * (2 / nativeRate)
    -- A hit can throw an actor away from a previously confirmed obstacle.
    -- Keep pending inputs, but do not fight the new velocity with a stale
    -- contact plane or the previous local turn. Health spending alone is inert.
    -- A motion update can precede the complete view of the hit. Compare
    -- health only after rejecting stale ticks so it cannot mask or replay it.
    local lostHealth = health and self.health and health < self.health
    self.health = health
    local impulse = lostHealth
        and velocity:LengthSquared() >= impulseSpeed * impulseSpeed
        and (velocity - (confirmed and confirmed.velocity or self.authorityVelocity)):LengthSquared()
            >= impulseSpeed * impulseSpeed
    if impulse then
        direction = nil
        self.previousDirection = zero()
        self.brakingAxis, self.turnDirection = nil, nil
        self.impactAxis = velocity * (1 / math.sqrt(velocity:LengthSquared()))
        self.impactRemaining = impactTime + impactBlend
    end
    self.contactNormal = tick
            and self.confirmedTick
            and contactNormal(self, direction, position - self.authority, lead)
        or nil
    -- A held reversal may have exhausted its prediction budget in silence.
    -- A new pose lets it resume normal convergence once braking has ended.
    if self.brakingAxis and self.brakingTime >= correctionRamp then
        self.brakingAxis = nil
    end
    self.confirmedDirection = direction
    self.authority, self.authorityVelocity = position, velocity
    self.confirmedTick, self.acknowledged = tick, sequence
    self.paired = paired and not impulse
    self.heldTime = (heldTicks or 0) / simulationRate
    local remaining = {}
    if sequence >= self.evictedSequence then
        self.evictedTime = 0
    end
    self.pendingTime = self.evictedTime
    for _, input in ipairs(self.pending) do
        if input.sequence > sequence then
            remaining[#remaining + 1] = input
            self.pendingTime = self.pendingTime + input.dt
        end
    end
    self.pending = remaining
    self.base, self.velocity, self.rebuild = position, velocity, true
end
local function walkingVelocity(velocity, input, dt)
    local frames = dt * nativeRate
    local magnitude = math.sqrt(input.direction:LengthSquared())
    if magnitude == 0 then
        return velocity * coastingRetention ^ frames
    end
    local direction = input.direction * (1 / magnitude)
    local along = dot(velocity, direction)
    local across = velocity - direction * along
    local strength = magnitude * (inputBase + inputSpeedScale * input.speed)
    -- Native walking projects onto the speed-scaled input before damping the
    -- remaining velocity. Consequently retention depends on MoveSpeed while
    -- holding a direction, and turning damps the perpendicular axis faster.
    local retain = coastingRetention
        * (turningRetention + (1 - turningRetention) * strength * strength)
    if along < 0 and input.speed > 0 then
        retain = retain * (1 - reverseAcceleration * strength * strength / input.speed)
    end
    local decay = retain ^ frames
    local acceleration = walkingAcceleration * nativeRate * strength * coastingRetention
    local duration = math.abs(retain - 1) < 0.000001 and frames or (1 - decay) / (1 - retain)
    return direction * (along * decay + acceleration * duration)
        + across * (coastingRetention * turningRetention) ^ frames
end
local function clipVelocity(self, wanted, accepted)
    local x, y = wanted.X - accepted.X, wanted.Y - accepted.Y
    local length = x * x + y * y
    if length > 0.000001 then
        local inward = (self.velocity.X * x + self.velocity.Y * y) / length
        if inward > 0 then
            self.velocity = Vector(self.velocity.X - inward * x, self.velocity.Y - inward * y)
        end
        return true
    end
end
local function advance(self, input, resolve, duration)
    if input.locked then
        self.velocity = zero()
        return
    end
    local elapsed, constrained = duration or input.dt, false
    while elapsed > 0 do
        local dt = math.min(elapsed, 1 / nativeRate)
        -- Grid/creep friction is applied before position integration and walking
        -- acceleration. MoveSpeed alone does not describe a slowed actor.
        self.velocity = self.velocity * input.friction ^ (dt * nativeRate)
        -- Native position integration precedes walking acceleration on each
        -- half tick. Integrating the new velocity advances starts and reversals
        -- too early and underestimates the distance travelled after release.
        local wanted = self.position + self.velocity * dt
        self.velocity = walkingVelocity(self.velocity, input, dt)
        local normal = self.contactNormal
        if normal then
            local inward = dot(wanted - self.authority, normal)
            if inward > 0 then
                constrained = true
                wanted = wanted - normal * inward
                self.velocity = self.velocity - normal * math.max(0, dot(self.velocity, normal))
            end
        end
        local position, limited = wanted, false
        if resolve then
            position, limited = resolve(self.position, wanted)
            if limited then
                constrained = true
                self.velocity = (position - self.position) * (1 / dt)
            else
                constrained = clipVelocity(self, wanted, position) or constrained
            end
        end
        self.position = position
        elapsed = elapsed - dt
    end
    return constrained
end
local function beginSteering(self, direction, locked)
    if locked then
        self.velocity = zero()
        self.brakingAxis, self.turnDirection = nil, nil
        self.impactAxis = nil
        return
    end
    local previous = self.previousDirection
    -- Keyboards often report one neutral frame between opposite keys.
    -- During braking retain the original axis for the pending reversal.
    local reversing = dot(previous, direction) < 0
        or (
            previous:LengthSquared() == 0
            and self.brakingAxis
            and dot(self.brakingAxis, direction) < 0
        )
    local releasing = direction:LengthSquared() == 0 and previous:LengthSquared() > 0
    if reversing or releasing then
        -- Do not let a late position push the display onward as the player
        -- brakes. A full reversal must also shed the prior walking velocity.
        local axis = reversing and direction * -1 or previous
        self.brakingAxis = axis * (1 / math.sqrt(axis:LengthSquared()))
        self.brakingTime = reversing and -reversalGrace
            or (self.pendingTime >= delayedInput and -releaseGrace or 0)
        if
            not self.impactAxis
            and (
                (reversing and self.pendingTime > turnLookahead)
                or (releasing and self.pendingTime >= delayedInput)
            )
        then
            self.turnDirection = self.brakingAxis * -1
            self.turnDistance = 0
            self.turnEntrySpeed = nil
            self.turnLookahead = releasing and releaseLookahead or turnLookahead
            if reversing and self.pendingTime >= delayedInput then
                -- Spread the bounded preview over braking instead of spending
                -- it halfway through a fast turn and lurching forward again.
                local speed = math.max(1, dot(self.velocity, self.brakingAxis))
                self.turnLookahead = math.min(delayedTurnLookahead, maxTurnOffset / speed)
                if self.turnLookahead > turnLookahead then
                    self.turnEntrySpeed = speed
                end
            end
        else
            self.turnDirection = nil
        end
    elseif self.brakingAxis and dot(direction, self.brakingAxis) > 0 then
        self.brakingAxis = nil
    end
end
local function reconcile(self, direction, dt, start)
    local distance = math.sqrt(self.correction:LengthSquared())
    -- Match the decay of a released body's inertia. Faster correction can
    -- pull it backwards or accelerate it when delayed samples catch up.
    local coasting = direction:LengthSquared() == 0 and self.velocity:LengthSquared() > 0
    local decay = coasting and coastingRetention ^ (dt * nativeRate)
        or math.exp(-dt / correctionTime)
    if distance > 0 then
        -- Bound only the authority correction. Fresh movement retains its own
        -- integration, including while a late acknowledgement is catching up.
        decay = math.max(decay, 1 - correctionSpeed * dt / distance)
    end
    -- Ease only the component that fights braking. A side correction or
    -- an offset in the new direction retains the full convergence rate.
    local axis = self.brakingAxis
    local correction = self.correction * decay
    self.correctionStep = distance * (1 - decay)
    if axis then
        local limit = correctionSpeed * dt * math.max(0, self.brakingTime / correctionRamp)
        -- Retiring the preview cannot push a held reversal forward, even
        -- if the replay horizon has just clamped its velocity to zero.
        local reversing = dot(direction, axis) < 0
        if reversing and (self.turnDirection or dot(self.velocity, axis) <= 0) then
            local traveled = math.max(0, dot(start - self.position, axis))
            limit = math.min(limit, traveled * maxTurnCorrectionShare)
        end
        local excess = -dot(self.correction, axis) * (1 - decay) - limit
        if excess > 0 then
            correction = correction - axis * excess
            self.correctionStep = math.sqrt((self.correction - correction):LengthSquared())
        end
        self.brakingTime = math.min(correctionRamp, self.brakingTime + dt)
        if not reversing and self.brakingTime >= correctionRamp then
            self.brakingAxis = nil
        end
    end
    -- Protect the first native tick of recoil, then ease the opposing
    -- component back in without changing the authoritative velocity.
    local impact = self.impactAxis
    if impact then
        local opposing = dot(self.correction - correction, impact)
        if opposing > 0 and dot(self.velocity, impact) > 0 then
            local weight = math.max(0, math.min(1, (self.impactRemaining - dt) / impactBlend))
            -- The hit can slow down before the correction ramp completes.
            -- Do not pull farther back than this step of actual recoil.
            local travel = math.max(0, dot(self.position - start, impact))
            local allowed = math.min(travel, opposing) * (1 - weight)
            correction = correction + impact * (opposing - allowed)
            self.correctionStep = math.sqrt((self.correction - correction):LengthSquared())
        end
        self.impactRemaining = self.impactRemaining - dt
        if self.impactRemaining <= 0 or dot(self.velocity, impact) <= 0 then
            self.impactAxis = nil
        end
    end
    return correction
end
function methods:step(direction, sequence, speed, dt, locked, resolve, friction)
    dt = math.max(0, math.min(dt, 0.05))
    self.errorSquared = nil
    if self.rebuild then
        self.position, self.velocity = self.base, self.authorityVelocity
        -- A stable 60 Hz input stream is sampled once per 30 Hz simulation
        -- step. Its later held value drives both native half updates. Replay
        -- only complete contiguous pairs. The current preview is immediate.
        local paired = self.paired
        -- The host may keep walking without consuming another input. Skip
        -- that time at the head of the preview, but only a real ACK retires
        -- input or frees the blackout budget. Evicted steps are already gone.
        local covered = self.heldTime - self.evictedTime
        for index, input in ipairs(self.pending) do
            local source, duration = input, nil
            if covered > 0 then
                local elapsed = math.min(covered, input.dt)
                duration, covered = input.dt - elapsed, covered - elapsed
            elseif paired then
                if input.sequence ~= self.acknowledged + index or input.locked then
                    paired = false
                elseif index % 2 == 1 then
                    local following = self.pending[index + 1]
                    if
                        following
                        and following.sequence == input.sequence + 1
                        and not following.locked
                        and math.abs((input.dt + following.dt) * nativeRate - 2)
                            <= pairedStepTolerance
                    then
                        source, duration = following, 1 / nativeRate
                    else
                        paired = false
                    end
                else
                    duration = 1 / nativeRate
                end
            end
            if duration ~= 0 then
                advance(self, source, resolve, duration)
            end
            input.position, input.velocity = self.position, self.velocity
        end
        self.correction = self.display - self.position
        self.errorSquared = self.correction:LengthSquared()
        self.rebuild = false
    end
    self.sequence = sequence
    beginSteering(self, direction, locked)
    local turn = self.turnDirection
    local enteringSpeed = turn and dot(self.velocity, turn)
    local releasing = turn and direction:LengthSquared() == 0
    local start, constrained = self.position, false
    self.previousDirection = locked and zero() or direction
    if sequence > self.acknowledged then
        local elapsed = 0
        for index = #self.pending, 1, -1 do
            local input = self.pending[index]
            if input.sequence ~= sequence then
                break
            end
            elapsed = elapsed + input.dt
        end
        elapsed =
            math.min(dt, math.max(0, 0.1 - elapsed), math.max(0, maxPendingTime - self.pendingTime))
        if elapsed > 0 then
            -- The sequence acknowledges a sampled held state, not a host tick.
            -- Preserve each preview's direction and duration for approximate
            -- replay from the next authority position AND velocity.
            local input = {
                sequence = sequence,
                direction = direction
                    * math.min(
                        1,
                        math.max(
                            0,
                            (maxPendingTime - self.pendingTime) / (maxPendingTime - brakingStart)
                        )
                    ),
                speed = speed,
                dt = elapsed,
                locked = locked,
                friction = math.max(0, math.min(friction or 1, 1)),
            }
            self.pending[#self.pending + 1] = input
            self.pendingTime = self.pendingTime + elapsed
            constrained = advance(self, input, resolve)
            input.position, input.velocity = self.position, self.velocity
            if #self.pending > maxHistory then
                local evicted = table.remove(self.pending, 1)
                self.evictedTime = self.evictedTime + evicted.dt
                self.evictedSequence = evicted.sequence
            end
        end
    end
    if self.pendingTime >= maxPendingTime then
        -- Keep the bounded replay until a real acknowledgement retires it.
        -- New local sequence numbers alone cannot renew the prediction budget.
        self.velocity = zero()
    end
    local correction = reconcile(self, direction, dt, start)
    -- Show only the acceleration produced by this input. A replay can replace
    -- the entry velocity with an old sample and must not advance the preview.
    -- Settle its lead within the same correction budget to avoid a second pull.
    if
        turn
        and self.pendingTime < maxPendingTime
        and (releasing or dot(turn, direction) > 0)
        and enteringSpeed < 0
    then
        local along = dot(self.velocity, turn)
        local gained = math.max(0, math.min(0, along) - enteringSpeed)
        local limit = releasing and maxReleaseOffset or maxTurnOffset
        -- A quarter of the delayed preview follows the loss of squared
        -- speed instead of speed. This spends more while the old heading
        -- still carries momentum, with the same total offset at rest.
        local weight = 1
        if self.turnEntrySpeed then
            local ratio = math.min(2, (-enteringSpeed - math.min(0, along)) / self.turnEntrySpeed)
            weight = weight + (ratio - 1) * earlyBrakingShare
        end
        local lead = math.min(limit - self.turnDistance, gained * self.turnLookahead * weight)
        if releasing or constrained then
            -- A wall may have absorbed the entire velocity change. Only
            -- shorten visible coasting, never show motion away from contact.
            lead = math.min(lead, math.max(0, dot(start - self.position, turn)))
        end
        self.turnDistance = self.turnDistance + lead
        correction = correction + turn * lead
        if along >= 0 or self.turnDistance >= limit then
            self.turnDirection = nil
        end
    else
        self.turnDirection = nil
    end
    self.correction = correction
    self.display = self.position + self.correction
    return self.display
end
function methods:clip(position)
    local delta = position - self.display
    -- Presentation correction is also clipped, but never becomes new input
    -- history. Replay rechecks grids at the authoritative starting position.
    self.correction = self.correction + delta
    clipVelocity(self, self.display, position)
    self.display = position
end
return prediction
