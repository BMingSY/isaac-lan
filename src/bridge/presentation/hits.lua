-- Presentation for confirmed NPC impacts and locally predicted ordinary tears.
-- Collision tests never call TakeDamage, Kill, Update, or random-number APIs.
return function(fields)
    local A, E, R, L = fields.actor, fields.entity, fields.room, fields.location
    local STALE_AFTER = 0.25
    local CONTACT_TICKS = 2
    local CONTACT_GRACE = (CONTACT_TICKS + 1) / 30
    local function passedContact(shot, target, tick)
        local contact, position, velocity = shot.contact, shot.position, shot.velocity
        if not target or not velocity then
            return false
        end
        -- Both positions come from the same authority view. Only retract a
        -- speculative flash once the tear has flown beyond its contact point
        -- and the target has moved clear of the tear's line of travel.
        local vx, vy = velocity[1], velocity[2]
        local x, y = position[1], position[2]
        local dx, dy = target[1] - x, target[2] - y
        local reach = contact.radius * contact.radius
        if dx * dx + dy * dy <= reach then
            contact.overlapAt = tick
            return false
        end
        local across = dx * vy - dy * vx
        return (x - contact.x) * vx + (y - contact.y) * vy > 0
            and across * across > reach * (vx * vx + vy * vy)
    end
    return function(deps)
        local ledger = deps.ledger()
        local shots, targets, scope, epoch, received = {}, {}, nil, nil, nil
        local function restore(ref)
            for id, shot in pairs(shots) do
                if shot.hidden then
                    local e = ref(id)
                    if e then
                        e.Visible = shot.visible
                    end
                    shot.hidden = nil
                end
            end
        end
        local function clear(resetSequence)
            shots, targets, scope, received = {}, {}, nil, nil
            ledger.clear(resetSequence)
            assert(deps.native.combat_present())
        end
        local function interrupt(ref)
            restore(ref)
            shots, targets, received = {}, {}, nil
            ledger.interrupt()
        end
        local function confirm(value, tick, now, ref)
            local location
            for _, item in ipairs(value.locations) do
                if item[L.slot] == value.slot then
                    location = item
                    break
                end
            end
            assert(location, "Missing combat view location")
            local nextScope = value.epoch
                .. ":"
                .. location[L.dimension]
                .. ":"
                .. location[L.index]
            if scope ~= nextScope then
                restore(ref)
                clear(epoch ~= value.epoch)
                scope, epoch = nextScope, value.epoch
            elseif received and now - received > STALE_AFTER then
                -- There may have been no render between the two snapshots.
                -- Do not sweep a projectile across an unobserved interval.
                interrupt(ref)
            end
            received = now
            local owners = {}
            for _, actor in ipairs(value.actors) do
                if actor[A.controller] == value.slot + 1 then
                    owners[actor[A.entity][E.id]] = true
                end
            end
            local nextShots, nextTargets, checking = {}, {}, false
            for _, v in ipairs(value.room[R.entities]) do
                local id, e = v[E.id], ref(v[E.id])
                if e then
                    if v[E.combat] == fields.combat.target then
                        nextTargets[id] = targets[id] or {}
                        nextTargets[id].position = v[E.position]
                    elseif v[E.combat] == fields.combat.projectile and owners[v[E.spawner]] then
                        local shot = shots[id]
                            or { last = deps.vector(table.unpack(v[E.position])) }
                        shot.visible, shot.hidden = e.Visible, nil
                        if shot.contact then
                            shot.position, shot.velocity = v[E.position], v[E.velocity]
                            checking = true
                        end
                        nextShots[id] = shot
                    end
                end
            end
            shots, targets = nextShots, nextTargets
            for _, event in ipairs(deps.decode(value.combat)) do
                if
                    event.epoch == value.epoch
                    and event.dimension == location[L.dimension]
                    and event.room == location[L.index]
                    and event.tick <= tick
                then
                    -- An exact authority source/target pair confirms the local
                    -- contact; transport repetition never replays its effect.
                    ledger.confirm(event, now, (tick - event.tick) / 30)
                    local shot = shots[event.source]
                    if shot then
                        shot.used, shot.contact = true, nil
                    end
                else
                    ledger.observe(event.serial)
                end
            end
            if checking then
                for id, shot in pairs(shots) do
                    local contact = shot.contact
                    local target = contact and targets[contact.target]
                    if target and passedContact(shot, target.position, tick) then
                        -- Knockback can move the enemy before the damage
                        -- event is collected. Require the tear to survive
                        -- another authority view, with no matching event.
                        if contact.clearAt and tick > contact.clearAt then
                            ledger.miss(id, contact.target)
                            shot.contact = nil
                        else
                            contact.clearAt = tick
                        end
                    elseif contact then
                        contact.clearAt = nil
                    end
                end
            end
            for name, count in pairs(ledger.counts) do
                deps.metrics.counter("hit." .. name, count)
            end
        end
        -- A preceding hit can push the target out of the predicted contact.
        -- Wait only for a fresh contact or one reachable in two ticks.
        -- On the impact tick the engine can already deflect an overlapping
        -- tear before the next view carries the damage event.
        local function contactPending(source, target, now)
            local shot, enemy = shots[source], targets[target]
            if
                not (shot and shot.contact and shot.velocity and enemy and enemy.position)
                or now - received > CONTACT_TICKS / 30
            then
                return false
            end
            -- A deflection can clear the target one tick after contact,
            -- just as the presentation timeout elapses. Give that impact
            -- the same second view required to establish a miss above.
            local contact = shot.contact
            if contact.clearAt and contact.overlapAt == contact.clearAt - 1 then
                return true
            end
            local x = shot.position[1] - enemy.position[1]
            local y = shot.position[2] - enemy.position[2]
            local vx, vy = shot.velocity[1], shot.velocity[2]
            return deps.contact(
                x,
                y,
                x + vx * CONTACT_TICKS,
                y + vy * CONTACT_TICKS,
                contact.radius
            )
        end
        local function present(motion, ref, now, _, _, status)
            assert(deps.native.combat_present())
            restore(ref)
            if not received then
                return
            elseif now - received > STALE_AFTER or status.pause ~= 0 then
                interrupt(ref)
                return
            end
            local room = deps.room()
            local predicting = 0
            for _, shot in pairs(shots) do
                if not shot.used then
                    predicting = predicting + 1
                end
            end
            local candidates = {}
            for id, history in pairs(targets) do
                local enemy = ref(id)
                if enemy then
                    local position = enemy.Position
                    local old = history.last or position
                    if predicting > 0 and enemy.Visible and not enemy:IsDead() then
                        candidates[#candidates + 1] = {
                            id = id,
                            order = #candidates + 1,
                            x = position.X,
                            y = position.Y,
                            oldX = old.X,
                            oldY = old.Y,
                            radius = enemy.Size,
                        }
                    end
                    history.last = deps.vector(position.X, position.Y)
                end
            end
            local query = #candidates > 0 and deps.candidates(candidates, predicting)
            for id, shot in pairs(shots) do
                local display = not query and motion and motion[id] and motion[id].display
                local e = not shot.used and not display and ref(id)
                if display then
                    shot.last = display
                elseif e then
                    local position = e.Position
                    local tear = query and e:ToTear()
                    if tear and tear.Height < -5 and e.Visible then
                        local hit, first, order, reach = nil, math.huge, math.huge, nil
                        local radius = e.Size
                        query(
                            position.X,
                            position.Y,
                            shot.last.X,
                            shot.last.Y,
                            radius,
                            function(target)
                                local t = deps.contact(
                                    shot.last.X - target.oldX,
                                    shot.last.Y - target.oldY,
                                    position.X - target.x,
                                    position.Y - target.y,
                                    radius + target.radius
                                )
                                if t and (t < first or (t == first and target.order < order)) then
                                    hit, first, order = target.id, t, target.order
                                    reach = radius + target.radius
                                end
                            end
                        )
                        if hit and room:CheckLine(shot.last, position, 0, 0, false, false) then
                            local frames = math.max(
                                1,
                                math.min(
                                    6,
                                    math.floor((math.floor(e.CollisionDamage + 0.5) + 2) / 3)
                                )
                            )
                            if ledger.predict(id, hit, now, frames / 30) then
                                shot.contact = {
                                    target = hit,
                                    x = shot.last.X + first * (position.X - shot.last.X),
                                    y = shot.last.Y + first * (position.Y - shot.last.Y),
                                    radius = reach,
                                }
                            end
                            shot.used = true
                        end
                    end
                    shot.last = deps.vector(position.X, position.Y)
                end
            end
            local active, hidden = ledger.sample(now, contactPending, CONTACT_GRACE)
            for id in pairs(active) do
                local e = ref(id)
                if e and e:Exists() and not e:IsDead() then
                    assert(deps.native.combat_present(e:GetSprite()))
                end
            end
            for id in pairs(hidden) do
                local e, shot = ref(id), shots[id]
                if e and shot then
                    shot.hidden = true
                    e.Visible = false
                end
            end
        end
        return {
            confirm = confirm,
            present = present,
            reset = clear,
            validate = deps.decode,
            suspend = function(ref)
                interrupt(ref)
                assert(deps.native.combat_present())
            end,
        }
    end
end
