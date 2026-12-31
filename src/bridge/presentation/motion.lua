return function(fields)
    local Actor = fields.actor
    local Entity = fields.entity
    local MAX_EXTRAPOLATION = 0.1
    local WORLD_RATE = 30
    local STRAIGHT_LIMIT, STRAIGHT_DISTANCE = 5 / WORLD_RATE, 12
    local PROJECTILE_LIMIT, PROJECTILE_DISTANCE = 7 / WORLD_RATE, 28
    local STRAIGHT_SAMPLES, POSITION_TOLERANCE = 2, 0.25
    local MAX_SHOT_ACCELERATION = 0.5 * WORLD_RATE ^ 2
    local ACCELERATION_TOLERANCE = 0.05 * WORLD_RATE ^ 2
    local SHOT_RECOVERY_SCALE = 3
    local TELEPORT_DISTANCE = 96
    local CORRECTION_TIME, BRAKING_CORRECTION_TIME = 1 / 30, 1 / 60
    local BRAKING_SPEED_RATIO = 0.85
    local BRAKING_ALIGNMENT = math.cos(math.rad(1))
    local MIN_BRAKING_SPEED = 1
    local MIN_RECOVERY_SPEED, RECOVERY_SPEED_SCALE, RECOVERY_SETTLED_DISTANCE = 120, 1.5, 1
    local walkingExtras = { Pickup = true, UseItem = true, LiftItem = true, HideItem = true }
    local function actionAllowsMovement(player, actor)
        if player:IsCoopGhost() then
            return false
        end
        local body = player:GetSprite():GetAnimation()
        local extra = actor[Actor.visuals][fields.actorSprites.extra]
        local animation = extra and extra[fields.sprite.animation]
        -- These split head/item poses leave native walking enabled, including
        -- the first frames before Walk changes to PickupWalk. Pill reactions
        -- and ordinary damage reactions also animate the body without
        -- consuming movement input. Hit is not a control lock: authority
        -- continues walking and knockback while the hurt sprite is playing.
        return walkingExtras[animation] and (body:match("^Walk") or body:match("^PickupWalk"))
            or (animation == "" and (body == "Happy" or body == "Sad" or body == "Hit"))
    end
    -- Render-only movement and interpolation; authority remains on the host.
    return function(native, actorsPresentation, view)
        local Vector = view.vector
        local lastRender, captured, obstacles
        local corrections, correctionTotal, correctionMax = 0, 0, 0
        local buckets = { 0, 0, 0, 0, 0 }
        local limits = { 1, 4, 16, 64, math.huge }
        local function travelTime(age, damping, horizon)
            local travel = math.min(math.max(0, age), horizon)
            return damping > 0 and (1 - math.exp(-damping * travel)) / damping or travel
        end
        -- Only extrapolate a gentle turn or acceleration if two consecutive
        -- intervals agree with both measured displacement and velocity.
        -- A projectile moves once per tick with the newly sampled velocity.
        local function acceleration(prior, x, y, vx, vy, interval)
            if interval > STRAIGHT_LIMIT or vx * prior.vx + vy * prior.vy <= 0 then
                return
            end
            local ax, ay = (vx - prior.vx) / interval, (vy - prior.vy) / interval
            local magnitude = ax * ax + ay * ay
            if magnitude > MAX_SHOT_ACCELERATION ^ 2 then
                return
            end
            local factor = interval * (interval + 1 / WORLD_RATE) / 2
            local dx = x - prior.x - prior.vx * interval - ax * factor
            local dy = y - prior.y - prior.vy * interval - ay * factor
            if dx * dx + dy * dy > POSITION_TOLERANCE ^ 2 then
                return
            end
            local consistent = prior.ax
                and (ax - prior.ax) ^ 2 + (ay - prior.ay) ^ 2 <= ACCELERATION_TOLERANCE ^ 2 + magnitude / 4
            return ax, ay, consistent
        end
        local function projected(x, y, vx, vy, travel, ax, ay, impact)
            x, y = x + vx * travel, y + vy * travel
            if impact and travel > impact.at then
                local back = 2 * (travel - impact.at)
                local along = math.min(back, 1 / WORLD_RATE)
                if impact.horizontal then
                    return x - vx * back, y + vy * along
                end
                return x + vx * along, y - vy * back
            elseif ax then
                local factor = travel * (travel + 1 / WORLD_RATE) / 2
                return x + ax * factor, y + ay * factor
            end
            return x, y
        end
        local function coordinates(track, now)
            local age = math.max(0, now - track.at)
            local travel = travelTime(age, track.damping, track.horizon)
            local elapsed = math.max(0, now - (track.received or track.at))
            local decay = math.exp(-elapsed / track.correctionTime)
            if track.correctionSpeed and track.correctionDistance > 0 then
                -- A late authority must not release the whole stalled distance
                -- in one render. Bound correction speed, retaining the short
                -- exponential tail once the display catches up.
                decay =
                    math.max(decay, 1 - elapsed * track.correctionSpeed / track.correctionDistance)
            end
            local x, y = projected(
                track.x,
                track.y,
                track.vx,
                track.vy,
                travel,
                track.curved and track.ax,
                track.ay,
                track.impact
            )
            return x + track.cx * decay, y + track.cy * decay
        end
        local function sample(track, now)
            local value = track.stationary and track.target or Vector(coordinates(track, now))
            track.presented, track.presentedAt = value, now
            return value
        end
        local function track(
            prior,
            position,
            velocity,
            now,
            tick,
            rate,
            npc,
            projectile,
            sampleTime,
            radius
        )
            if prior and tick <= prior.tick then
                return prior
            end
            local x, y = position.X, position.Y
            local vx, vy = velocity.X * (rate or 1), velocity.Y * (rate or 1)
            local at = sampleTime or captured or now
            local damping, braking = 0, false
            if npc and prior and prior.npc then
                local interval = (tick - prior.tick) / (rate or 1)
                local previousSpeed = math.sqrt(prior.vx * prior.vx + prior.vy * prior.vy)
                local speed = math.sqrt(vx * vx + vy * vy)
                local dx, dy = x - prior.x, y - prior.y
                if interval <= MAX_EXTRAPOLATION and dx * dx + dy * dy < TELEPORT_DISTANCE ^ 2 then
                    braking = speed == 0 and previousSpeed > MIN_BRAKING_SPEED
                    -- Infer only clear, straight-line braking from authority.
                    -- Turns and acceleration retain the latest velocity; guessing
                    -- their future would invent a pursuit target or a curved path.
                    if
                        speed > MIN_BRAKING_SPEED
                        and speed < previousSpeed
                        and (speed / previousSpeed) ^ (1 / (tick - prior.tick)) < BRAKING_SPEED_RATIO
                        and vx * prior.vx + vy * prior.vy
                            >= BRAKING_ALIGNMENT * speed * previousSpeed
                    then
                        damping = -math.log(speed / previousSpeed) / interval
                        braking = true
                    end
                end
            end
            -- Only extend a remote trajectory after two measured displacements
            -- agree with its velocity. Neither duplicates nor silence renew it.
            local straight, horizon = 0, MAX_EXTRAPOLATION
            local reflected = false
            if prior and not braking and (vx ~= 0 or vy ~= 0) then
                local interval = (tick - prior.tick) / WORLD_RATE
                local dx, dy = x - prior.x - vx * interval, y - prior.y - vy * interval
                local hit = projectile and radius and prior.impact
                if hit and interval > hit.at and interval <= STRAIGHT_LIMIT then
                    -- Native reflections and quantized motion samples may
                    -- differ in the last digits even for an axis-aligned
                    -- bounce. Validate the impact and the entire next horizon.
                    local px, py =
                        projected(prior.x, prior.y, prior.vx, prior.vy, interval, nil, nil, hit)
                    local ux = vx - (hit.horizontal and -prior.vx or prior.vx)
                    local uy = vy - (hit.horizontal and prior.vy or -prior.vy)
                    reflected = (px - x) ^ 2 + (py - y) ^ 2 <= POSITION_TOLERANCE ^ 2
                        and (ux * ux + uy * uy) * PROJECTILE_LIMIT ^ 2 <= POSITION_TOLERANCE ^ 2
                end
                if
                    reflected
                    or (
                        vx == prior.vx
                        and vy == prior.vy
                        and interval <= STRAIGHT_LIMIT
                        and dx * dx + dy * dy <= POSITION_TOLERANCE ^ 2
                    )
                then
                    straight = math.min(STRAIGHT_SAMPLES, (prior.straight or 0) + 1)
                    if straight == STRAIGHT_SAMPLES and now - at + interval > MAX_EXTRAPOLATION then
                        -- On a delayed link a fast incoming shot can already
                        -- be older than its prediction window when it arrives.
                        -- Cover at most one measured interval after receipt.
                        local distance = projectile and PROJECTILE_DISTANCE or STRAIGHT_DISTANCE
                        horizon = math.min(
                            projectile and PROJECTILE_LIMIT or STRAIGHT_LIMIT,
                            now - at + interval,
                            MAX_EXTRAPOLATION + distance / math.sqrt(vx * vx + vy * vy)
                        )
                    end
                end
            end
            local ax, ay, curved
            if
                projectile
                and prior
                and prior.projectile
                and not reflected
                and (vx ~= prior.vx or vy ~= prior.vy)
            then
                local interval = (tick - prior.tick) / WORLD_RATE
                ax, ay, curved = acceleration(prior, x, y, vx, vy, interval)
                if curved and now - at + interval > MAX_EXTRAPOLATION then
                    local speed = math.sqrt(vx * vx + vy * vy)
                    local change = math.sqrt(ax * ax + ay * ay)
                    -- Do not predict a reversal or extend the existing distance
                    -- limit. Drop the curve on a long silence or inconsistent turn.
                    curved = speed > change * PROJECTILE_LIMIT
                    if curved then
                        local extra = PROJECTILE_DISTANCE
                            - change
                                * PROJECTILE_LIMIT
                                * (PROJECTILE_LIMIT + 1 / WORLD_RATE)
                                / 2
                        horizon = math.min(
                            PROJECTILE_LIMIT,
                            now - at + interval,
                            MAX_EXTRAPOLATION + extra / speed
                        )
                    end
                else
                    curved = false
                end
            end
            local impact = projectile
                and radius
                and straight == STRAIGHT_SAMPLES
                and view.ricochet
                and view.ricochet(view.room(), x, y, vx, vy, radius, WORLD_RATE, PROJECTILE_LIMIT)
            local travel = travelTime(now - at, damping, horizon)
            local cx, cy = 0, 0
            local recovering = false
            if prior then
                recovering = now - prior.received > MAX_EXTRAPOLATION
                    or now - at > MAX_EXTRAPOLATION
                    or prior.correctionSpeed ~= nil
                local px, py = coordinates(prior, now)
                local reversed = projectile
                    and not reflected
                    and (prior.straight == STRAIGHT_SAMPLES or prior.curved)
                    and vx * prior.vx + vy * prior.vy <= 0
                if
                    (braking or reversed)
                    and prior.presented
                    and now - prior.presentedAt <= MAX_EXTRAPOLATION
                then
                    -- A braking/knockback update has invalidated the old
                    -- velocity. Anchor to the last displayed point, without
                    -- inventing another forward step before reconciling it.
                    px, py = prior.presented.X, prior.presented.Y
                    braking = true
                end
                local tx, ty = projected(x, y, vx, vy, travel, curved and ax, ay, impact)
                cx, cy = px - tx, py - ty
                if cx * cx + cy * cy >= TELEPORT_DISTANCE ^ 2 then
                    cx, cy = 0, 0
                    damping, braking = 0, false
                    straight, horizon = 0, MAX_EXTRAPOLATION
                    ax, ay, curved = nil, nil, false
                    impact = nil
                    recovering = false
                end
            end
            local result = prior or {}
            result.target, result.at, result.tick, result.received = position, at, tick, now
            result.x, result.y, result.cx, result.cy = x, y, cx, cy
            result.vx, result.vy = vx, vy
            result.npc, result.damping = npc, damping
            result.projectile, result.ax, result.ay, result.curved = projectile, ax, ay, curved
            result.radius, result.impact = radius, impact
            result.straight, result.horizon = straight, horizon
            result.correctionTime = braking and BRAKING_CORRECTION_TIME or CORRECTION_TIME
            result.correctionDistance = math.sqrt(cx * cx + cy * cy)
            result.correctionSpeed = recovering
                    and result.correctionDistance > RECOVERY_SETTLED_DISTANCE
                    and math.max(
                        MIN_RECOVERY_SPEED,
                        math.sqrt(vx * vx + vy * vy)
                            * (projectile and SHOT_RECOVERY_SCALE or RECOVERY_SPEED_SCALE)
                    )
                or nil
            result.stationary = result.vx == 0 and result.vy == 0 and cx == 0 and cy == 0
            return result
        end
        local outwardDirections = { Vector(-1, 0), Vector(0, -1), Vector(1, 0), Vector(0, 1) }
        local function doorCorridor(room, position, preview)
            for slot = 0, 7 do
                local door = room:GetDoor(slot)
                if door and (door:IsOpen() or slot == preview) then
                    local outward = outwardDirections[slot % 4 + 1]
                    local delta = door.Position - position
                    local along = delta:Dot(outward)
                    local across = math.abs(delta.X * outward.Y - delta.Y * outward.X)
                    if along < 64 and along > -24 and across < 16 then
                        return slot, outward, along
                    end
                end
            end
        end
        local function present(
            input,
            sequence,
            actorVisuals,
            motion,
            ref,
            receivedTick,
            walkingSequence
        )
            if receivedTick < 0 then
                return
            end
            -- Native room and Mod presentation updates run after receiving a packet.
            -- Reassert authoritative actor poses at the render boundary so local
            -- callbacks cannot replace a body or start an unrelated dance.
            local extraAnimationMovement, actorByID = {}, {}
            for _, actor in ipairs(actorVisuals) do
                local p = view.player(actor[Actor.index])
                if p and native.player_owner(p) == actor[Actor.controller] then
                    actorsPresentation.apply(p, actor)
                    actorByID[actor[Actor.entity][Entity.id]] = actor
                    extraAnimationMovement[actor[Actor.entity][Entity.id]] =
                        actionAllowsMovement(p, actor)
                end
            end
            local now = view.clock() / 1000
            local dt = lastRender and math.max(0, math.min(now - lastRender, 0.05)) or 0
            lastRender = now
            local status = view.status()
            if status.pause ~= 0 then
                if view.doors then
                    view.doors.reset()
                end
                if view.attacks then
                    view.attacks.reset()
                end
                if view.hits then
                    view.hits.suspend(ref)
                end
                -- Paused snapshots retain native velocities. Do not accumulate
                -- an invisible extrapolation error and release it on resume.
                for _, m in pairs(motion) do
                    m.track.target, m.track.at = m.target, now
                    m.track.x, m.track.y = m.target.X, m.target.Y
                    m.track.vx, m.track.vy, m.track.cx, m.track.cy = 0, 0, 0, 0
                    m.track.stationary = true
                    m.track.ax, m.track.ay, m.track.curved = nil, nil, false
                    m.track.impact, m.track.radius = nil, nil
                    m.track.straight, m.track.horizon = 0, MAX_EXTRAPOLATION
                end
                return
            end
            for identifier, m in pairs(motion) do
                local e = ref(identifier)
                if e then
                    local position
                    local owned = m.actor and m.controller == status.slot + 1
                    local p = owned and e:ToPlayer()
                    -- A native control lock can carry the body without walking input.
                    -- Follow its authoritative motion just as the other players see it.
                    local inputEnabled = p and p.ControlsEnabled and p:AreControlsEnabled()
                    local walking = owned and (inputEnabled or m.track.stationary)
                    if walking and view.predictMovement then
                        assert(native.rooms_with_player(status.slot, function()
                            walking = view.predictMovement(p, view.room())
                        end))
                    end
                    if walking then
                        local controls = inputEnabled
                            and (p:IsExtraAnimationFinished() or extraAnimationMovement[identifier])
                            and not (view.doors and view.doors.movementBlocked())
                        local direction = Vector(0, 0)
                        if controls then
                            assert(native.rooms_with_player(status.slot, function()
                                -- The render scope supplies the same preview input
                                -- to the native query, including drop and mirror rules.
                                direction = p:GetMovementInput()
                            end))
                            if direction:Length() > 1 then
                                direction = direction:Normalized()
                            end
                        end
                        if not controls then
                            if m.doorway and view.doors then
                                view.doors.cancel()
                            end
                            m.doorway = nil
                        end
                        assert(native.rooms_with_player(status.slot, function()
                            local room = view.room()
                            local radius = math.max(5, e.Size)
                            local preview = controls
                                    and view.doors
                                    and view.doors.preview
                                    and view.doors.preview(room, p, m.display, direction, m)
                                or nil
                            local resolve = m.prediction
                                and view.walkCollision(
                                    room,
                                    radius,
                                    p.CanFly or p:IsCoopGhost(),
                                    doorCorridor,
                                    controls,
                                    preview,
                                    obstacles
                                )
                            if m.doorway then
                                local door = room:GetDoor(m.doorway.slot)
                                if
                                    not door
                                    or not door:IsOpen()
                                    or direction:Dot(m.doorway.outward) <= 0
                                    or now - m.doorway.at > 0.5
                                then
                                    m.doorway = nil
                                    if view.doors then
                                        view.doors.cancel()
                                    end
                                end
                            end
                            position = m.prediction
                                    and m.prediction:step(
                                        controls and direction or Vector(0, 0),
                                        walkingSequence or sequence,
                                        p.MoveSpeed,
                                        dt,
                                            -- A held source-room doorway cannot accumulate a
                                            -- second walk behind the stationary display.
                                        not controls or m.doorway ~= nil,
                                        resolve,
                                        p.Friction
                                    )
                                or m.target
                            local slot, outward, along = doorCorridor(room, position)
                            local aperture = controls and slot ~= nil
                            if
                                aperture
                                and not m.doorway
                                and direction:Dot(outward) > 0
                                and along <= 18
                            then
                                m.doorway = {
                                    slot = slot,
                                    outward = outward,
                                    at = now,
                                    position = position,
                                }
                                if view.doors then
                                    view.doors.begin()
                                end
                            end
                            if not m.prediction then
                                -- The confirmed approach still drives the door fade.
                                return
                            end
                            if m.doorway then
                                -- Await the host's room commit at the doorway. Do not
                                -- extrapolate a source-room walk into the destination.
                                position = m.doorway.position
                                m.prediction.velocity = Vector(0, 0)
                            end
                            position = resolve(
                                m.prediction.teleported and m.prediction.base or m.display,
                                position,
                                m.target
                            )
                            m.prediction.teleported = false
                            m.prediction:clip(position)
                        end))
                        if m.prediction and view.metrics and view.metrics.enabled then
                            view.metrics.counter(
                                "prediction.correction_step_millipixels",
                                math.floor((m.prediction.correctionStep or 0) * 1000)
                            )
                        end
                        if m.prediction and actorsPresentation.walk and actorByID[identifier] then
                            actorsPresentation.walk(
                                p,
                                actorByID[identifier],
                                m,
                                direction,
                                dt,
                                controls
                            )
                        end
                        if
                            m.prediction
                            and view.metrics
                            and view.metrics.enabled
                            and m.prediction.errorSquared
                        then
                            local error = math.sqrt(m.prediction.errorSquared)
                            corrections = corrections + 1
                            correctionTotal = correctionTotal + error
                            correctionMax = math.max(correctionMax, error)
                            for index, limit in ipairs(limits) do
                                if error <= limit then
                                    buckets[index] = buckets[index] + 1
                                    view.metrics.counter(
                                        "prediction.bucket" .. index,
                                        buckets[index]
                                    )
                                    break
                                end
                            end
                            view.metrics.counter("prediction.corrections", corrections)
                            view.metrics.counter(
                                "prediction.sum_millipixels",
                                math.floor(correctionTotal * 1000)
                            )
                            view.metrics.counter(
                                "prediction.max_millipixels",
                                math.floor(correctionMax * 1000)
                            )
                        end
                    else
                        -- Continue along the authoritative trajectory across packet gaps.
                        position = owned and not m.prediction and m.target or sample(m.track, now)
                        if m.prediction then
                            -- Resume local input from the last visible point. Retain the
                            -- acknowledgement so inputs from before the lock cannot replay.
                            m.prediction:reset(
                                owned and position or m.target,
                                m.prediction.acknowledged,
                                m.velocity * 60
                            )
                        end
                        if m.doorway and view.doors then
                            view.doors.cancel()
                        end
                        m.doorway, m.walk = nil, nil
                    end
                    m.display = position
                    e.Position = position
                    if view.visuals and not m.actor then
                        view.visuals.present(m.visual, e, now)
                    end
                end
            end
            if view.attachments then
                view.attachments.present(motion, ref)
            end
            if view.attacks then
                view.attacks.present(motion, ref, now, dt, sequence, status)
            end
            if view.hits then
                view.hits.present(motion, ref, now, dt, sequence, status)
            end
        end
        return {
            track = track,
            trackVisual = function(prior, entity, value, now)
                -- The replica disables native collision. An immobile stone
                -- head still blocks walking before the first contact ack.
                if
                    view.stoneHeadType
                    and value[Entity.type] == view.stoneHeadType
                    and entity.Visible
                    and entity.Velocity:LengthSquared() == 0
                then
                    obstacles = obstacles or {}
                    obstacles[#obstacles + 1] = {
                        x = entity.Position.X,
                        y = entity.Position.Y,
                        round = entity.Size,
                    }
                end
                if view.visuals then
                    return view.visuals.observe(prior, entity, value, now, captured)
                end
            end,
            sample = sample,
            present = present,
            observe = function(sourceMs, now, waitUs)
                obstacles = nil
                if view.timeline then
                    local status = view.status()
                    captured = view.timeline.observe(
                        sourceMs,
                        now,
                        status.slot and status["ping" .. status.slot],
                        waitUs
                    )
                    if view.metrics and view.metrics.enabled then
                        view.metrics.sample("view.age", math.max(0, now - captured) * 1000)
                    end
                end
            end,
            reset = function(clearMetrics)
                if view.hits then
                    view.hits.reset(clearMetrics)
                end
                lastRender, captured, obstacles = nil, nil, nil
                if view.doors then
                    if clearMetrics then
                        view.doors.reset()
                    else
                        view.doors.arrive()
                    end
                end
                if view.attacks then
                    view.attacks.reset()
                end
                if clearMetrics then
                    corrections, correctionTotal, correctionMax = 0, 0, 0
                    buckets = { 0, 0, 0, 0, 0 }
                end
                if view.timeline then
                    view.timeline.reset()
                end
            end,
        }
    end
end
