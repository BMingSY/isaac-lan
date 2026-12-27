-- Pure numeric, continuous collision prediction shared by aim and movement.
return function(nav)
    local hazards = {}
    local exposedHitPenalty, immediateWindow, delayedControl = 4, 0.1, 0.25
    local meleeBuffer, fixedMargin = 16, 4
    local function segments(ax, ay, bx, by, cx, cy, dx, dy)
        local ux, uy, vx, vy = bx - ax, by - ay, dx - cx, dy - cy
        local cross = ux * vy - uy * vx
        if math.abs(cross) > 0.001 then
            local t = ((cx - ax) * vy - (cy - ay) * vx) / cross
            local s = ((cx - ax) * uy - (cy - ay) * ux) / cross
            if t >= 0 and t <= 1 and s >= 0 and s <= 1 then
                return 0
            end
        end
        return math.min(
            nav.segmentDistance(ax, ay, cx, cy, dx, dy),
            nav.segmentDistance(bx, by, cx, cy, dx, dy),
            nav.segmentDistance(cx, cy, ax, ay, bx, by),
            nav.segmentDistance(dx, dy, ax, ay, bx, by)
        )
    end
    function hazards.risk(obs, from, to, t0, t1, settings, pressing)
        local value, age = 0, obs.age or 0
        for _, danger in ipairs(obs.dangers) do
            local start = math.max(t0, (danger.at or 0) - age)
            if start <= t1 then
                local fraction = (start - t0) / math.max(0.001, t1 - t0)
                local x, y =
                    from.x + (to.x - from.x) * fraction, from.y + (to.y - from.y) * fraction
                local distance
                if danger.bx then
                    distance = segments(x, y, to.x, to.y, danger.x, danger.y, danger.bx, danger.by)
                else
                    local vx, vy = danger.vx or 0, danger.vy or 0
                    distance = nav.segmentDistance(
                        0,
                        0,
                        x - danger.x - vx * (start + age),
                        y - danger.y - vy * (start + age),
                        to.x - danger.x - vx * (t1 + age),
                        to.y - danger.y - vy * (t1 + age)
                    )
                end
                -- Navigation already forbids these stationary contacts.
                -- Projectile margins can pin a bot against a wall beside a
                -- fireplace or close a one-tile path to a button.
                local fixed = danger.spike and (pressing or obs.clear)
                    or obs.clear and danger.clearable
                local margin = fixed and fixedMargin or settings.margin + age * 30
                local radius = obs.actor.radius + danger.radius + margin
                if danger.contact then
                    -- A resting contact enemy can start or redirect a charge.
                    -- Remember observed mobility instead of treating zero
                    -- instantaneous velocity as a promise to remain still.
                    local speed = danger.chaseSpeed or obs.actor.speed * 0.6
                    local reaction = (obs.controlDelay or 1 / 30) + age
                    local padding = speed * (0.3 + reaction) + 40
                    if obs.actor.melee and danger.attackable then
                        -- Keep the reaction margin and the full collision penalty.
                        -- Long-range pursuit pressure alone would prevent a swing.
                        padding = math.min(padding, meleeBuffer + speed * reaction)
                    end
                    local pressure = math.max(0, 1 - (distance - radius) / padding)
                    value = value + settings.risk * 0.05 * pressure * pressure
                end
                -- Prioritize actual body contact and imminent projectiles.
                -- With high input lag there may be no chance to correct a
                -- later hit either. Keep narrow near misses passable.
                if
                    obs.actor.protectRed
                    and distance < radius - margin
                    and (
                        danger.contact
                        or t0 < immediateWindow
                        or (obs.controlDelay or 0) > delayedControl
                    )
                then
                    value = value + settings.risk * exposedHitPenalty
                end
                if distance < radius then
                    value = value + settings.risk * (1 + (radius - distance) / radius)
                elseif not fixed and distance < radius + 25 then
                    value = value + settings.risk * 0.04 * (1 - (distance - radius) / 25)
                end
            end
        end
        return value
    end
    return hazards
end
