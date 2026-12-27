return function(nav, hazards, items, createPvp)
    local combat = {}
    combat.styles = {
        aggressive = { risk = 1900, margin = 5, distance = 0.55 },
        balanced = { risk = 2800, margin = 10, distance = 0.7 },
        cautious = { risk = 4200, margin = 18, distance = 0.8 },
    }
    local directions = {
        { 0, 0, 0 },
        { -1, 0, 1 },
        { 1, 0, 2 },
        { 0, -1, 4 },
        { 0, 1, 8 },
        { -0.7071, -0.7071, 5 },
        { 0.7071, -0.7071, 6 },
        { -0.7071, 0.7071, 9 },
        { 0.7071, 0.7071, 10 },
    }
    local crowdSize = 3
    local aimTimeout, retryDelay = 240, 150
    local escapeHold = 8
    local velocityRetention = 0.775
    local coastLimit = 1 / (30 * (1 - velocityRetention))
    local sharedTargetCost, maxTargetCost = 85, 170
    local focusHealthShots, focusBonus = 2, 45
    local lanePenalty, movementPenalty = 140, 45
    local distanceWeight, maxRangePenalty = 2, 320
    local crossingRangeWeight, maxLaneDelay = 0.5, 0.25
    local normalHorizon, driftWeight = nav.controlDelay(math.huge), 2
    local duelFlightTime = 0.2
    local bossRangeFraction, landingClearance = 0.9, 1.75
    local landingDelay, landingSpeedFraction = 0.25, 0.5
    local sidestepTiles, sidestepTimeout = 3, 60
    -- Prefer separate shooting positions, but don't turn an ally into a
    -- solid obstacle in a doorway or a reason to run through a projectile.
    local function crowding(obs, point)
        if not obs.squad then
            return 0
        end
        local clearance = obs.map.step + obs.actor.radius
        local nearest = clearance
        for _, ally in ipairs(obs.squad.allies) do
            nearest = math.min(nearest, nav.distance(ally, point))
            -- A moving ally can already be crossing the firing lane.
            if ally.vx and ally.vy then
                nearest = math.min(
                    nearest,
                    nav.segmentDistance(
                        point.x,
                        point.y,
                        ally.x,
                        ally.y,
                        ally.x + ally.vx * coastLimit,
                        ally.y + ally.vy * coastLimit
                    )
                )
            end
        end
        if obs.assignments then
            for _, lane in ipairs(obs.assignments.lanes) do
                nearest = math.min(nearest, nav.distance(lane, point))
            end
        end
        return 1 - nearest / clearance
    end
    local pvp = createPvp(nav, items, directions)
    function combat.target(obs, style, previous, ignored)
        local target, best
        local competing = pvp.crossfire(obs)
        for _, enemy in ipairs(obs.enemies) do
            if enemy.attackable then
                local distance = nav.distance(obs.actor, enemy)
                local score = distance - (enemy.threat or 0) * 25
                if style == "aggressive" then
                    score = score - (enemy.threat or 0) * 40
                end
                if ignored == enemy.id then
                    score = score + 1000
                end
                local aimed = combat.aimed(obs, enemy)
                if competing and enemy.rival then
                    score = score + pvp.targetCost(obs, enemy, aimed)
                else
                    if enemy.health and enemy.health <= (obs.actor.damage or 0) then
                        score = score - 55
                    end
                    local dx, dy = enemy.x - obs.actor.x, enemy.y - obs.actor.y
                    local closing = dx * (enemy.vx or 0) + dy * (enemy.vy or 0) < 0
                    if closing and distance < obs.actor.radius + enemy.radius + 60 then
                        score = score - 125
                    elseif obs.assignments then
                        local covering = obs.assignments.targets[enemy.id] or 0
                        -- Let a second shooter finish an exposed boss. Further
                        -- shooters still cover adds rather than wasting a volley.
                        if
                            covering == 1
                            and enemy.boss
                            and aimed
                            and enemy.health
                            and enemy.health > (obs.actor.damage or 0)
                            and enemy.health <= focusHealthShots * (obs.actor.damage or 0)
                        then
                            score = score - focusBonus
                        else
                            score = score + math.min(maxTargetCost, covering * sharedTargetCost)
                        end
                    end
                end
                if enemy.id == previous then
                    score = score - 40
                end
                if aimed then
                    score = score - 100
                end
                if not best or score < best then
                    target, best = enemy, score
                end
            end
        end
        return target
    end
    -- A rock or a moving shield can absorb every tear fired down the same
    -- lane. If no other target exists, leave that lane briefly. Do this once
    -- per failed attack, never on the ordinary per-frame aiming path.
    local function sidestep(obs, target, style)
        local p, map, settings = obs.actor, obs.map, combat.styles[style]
        local dx, dy = target.x - p.x, target.y - p.y
        local best, bestScore
        for i = 2, #directions do
            local dir = directions[i]
            local x, y = dir[1], dir[2]
            local lateral = math.abs(x * dy - y * dx)
            if lateral > math.abs(x * dx + y * dy) then
                for tiles = sidestepTiles, 1, -1 do
                    local distance = map.step * tiles
                    local goal = {
                        x = p.x + x * distance,
                        y = p.y + y * distance,
                        id = "sidestep:" .. target.id .. ":" .. i,
                    }
                    if nav.line(map, p, goal, p.radius) then
                        local risk = hazards.risk(obs, p, goal, 0, distance / p.speed, settings)
                        local score = risk - distance + lanePenalty * crowding(obs, goal)
                        if risk < settings.risk and (not bestScore or score < bestScore) then
                            best, bestScore = goal, score
                        end
                        break
                    end
                end
            end
        end
        return best
    end
    -- Keep useful targets, but give another enemy a turn if a lane is
    -- unreachable or repeated shots never reduce the target's health.
    function combat.focus(obs, memory)
        local focus = memory.focus
        if focus and obs.frame >= (focus.retry or math.huge) then
            focus.ignored, focus.retry = nil, nil
        end
        local function choose()
            return combat.target(obs, memory.style, memory.targetId, focus and focus.ignored)
        end
        local target = choose()
        if not target then
            memory.focus = nil
            return
        end
        focus = focus or {}
        if
            target.id == focus.id
            and (not target.health or target.health >= (focus.health or math.huge))
        then
            local timeout = aimTimeout + (obs.actor.charge or 0)
            if obs.frame - focus.since >= timeout then
                focus.ignored, focus.retry = target.id, obs.frame + retryDelay
                target = choose()
                local p = obs.actor
                if
                    target.id == focus.id
                    and focus.origin
                    and not (target.boss or target.rival or p.melee or obs.royale or obs.boss or obs.clear)
                    and target.health
                    and nav.distance(p, focus.origin) <= obs.map.step
                then
                    focus.sidestep = sidestep(obs, target, memory.style)
                    focus.stepUntil = obs.frame + sidestepTimeout
                end
                focus.origin = nil
                focus.since, memory.aimId, memory.kite = obs.frame, nil, nil
                memory.engagement = { phase = "seek", lastShot = obs.frame - aimTimeout }
            end
        else
            focus.since, focus.origin, focus.sidestep = obs.frame, nil, nil
        end
        if not focus.origin then
            focus.origin = { x = obs.actor.x, y = obs.actor.y }
        end
        if
            focus.sidestep
            and (
                obs.frame >= focus.stepUntil
                or focus.id ~= target.id
                or nav.distance(obs.actor, focus.sidestep) <= obs.actor.radius
                or not nav.line(obs.map, obs.actor, focus.sidestep, obs.actor.radius)
            )
        then
            focus.sidestep = nil
        end
        if focus.id ~= target.id then
            focus.directAt = nil
        end
        focus.id, focus.health = target.id, target.health
        memory.focus = focus
        return target
    end
    -- Interrupt long routes briefly. Keeping the movement scorer in charge
    -- of the escape preserves delayed inputs, pits, traps and shop guards.
    function combat.interrupt(obs, memory, available, target)
        local p, settings = obs.actor, combat.styles[memory.style]
        local horizon = math.min(0.35, (obs.controlDelay or 1 / 30) + 0.14)
        local pressing = memory.task == "press_button"
        -- With released input, velocity decays each tick. Extending the current
        -- speed through the full network delay can falsely predict a spike hit
        -- and cancel a safe turn. Still check threats for the whole horizon.
        local coastTime = pressing and math.min(horizon, coastLimit) or horizon
        local coast = { x = p.x + p.vx * coastTime, y = p.y + p.vy * coastTime }
        if hazards.risk(obs, p, coast, 0, horizon, settings, pressing) >= settings.risk then
            memory.escapeUntil = obs.frame + escapeHold
        end
        if obs.frame < (memory.escapeUntil or 0) then
            return { task = "evade" }
        end
        if (p.health <= items.criticalHealth or p.protectRed) and (not obs.clear or obs.squad) then
            local battle = obs.royale and obs.royale.survival and not obs.royale.outside
            local function safe(point)
                local time = horizon + nav.distance(p, point) / p.speed
                return available(point.id)
                    and nav.line(obs.map, p, point, p.radius)
                    and (not battle or not pvp.crossesRival(obs, point))
                    and hazards.risk(obs, p, point, 0, time, settings) < settings.risk * 0.05
            end
            local best, distance = nil, items.recoveryRange
            for _, item in ipairs(obs.pickups) do
                if
                    item.heal
                    and not item.paid
                    and not item.reserved
                    and (p.health <= items.criticalHealth or item.shield)
                then
                    local d = nav.distance(p, item)
                    if d < distance and safe(item) then
                        best, distance = item, d
                    end
                end
            end
            if best then
                return { task = "recover", x = best.x, y = best.y, id = best.id }
            end
            if battle then
                return pvp.retreat(obs, memory.focus, target, safe, combat.aimed)
            end
        end
    end
    local tapRangeFraction, tapHorizon = 0.75, 0.35
    local contactSteps, tapSteps = 16, 1
    local function loneBoss(obs, enemy)
        return enemy and enemy.boss and enemy.contact and not obs.actor.melee and #obs.dangers == 1
    end
    local function needsLeadRoom(obs, boss)
        local p, control = obs.actor, obs.controlDelay or 1 / 30
        local travel = (control - 1 / 30) * p.speed
        -- Extra space helps once commands in flight consume the range reserve.
        -- Beyond contact distance even a short tap can overshoot the lane.
        return p.tearSpeed
            and control <= maxLaneDelay
            and travel > p.range * (1 - bossRangeFraction)
            and travel <= p.radius + boss.radius
    end
    function combat.goal(obs, target, style, available, previous)
        local p, settings = obs.actor, combat.styles[style]
        local distance = math.max(p.radius + target.radius + 18, p.range * settings.distance)
        -- Against a lone contact boss allow time to sidestep its first rush.
        -- Keep normal lanes during volleys, with adds, and for melee swings.
        if loneBoss(obs, target) then
            distance = math.max(distance, p.range * bossRangeFraction)
            if needsLeadRoom(obs, target) then
                -- Aim at the near edge, with one render step to spare.
                distance = math.max(distance, p.range + target.radius - p.speed / 60)
            end
        end
        -- Shorten tear flight against a crossing target before it can turn.
        -- Don't close on an incoming charge or chase a faster enemy.
        if p.tearSpeed and not target.boss then
            local horizontal = math.abs(target.x - p.x) >= math.abs(target.y - p.y)
            local lateral = math.abs(horizontal and (target.vy or 0) or (target.vx or 0))
            local along = math.abs(horizontal and (target.vx or 0) or (target.vy or 0))
            if lateral > along and lateral < p.speed then
                local lead = p.range * lateral / p.tearSpeed
                distance =
                    math.max(p.radius + target.radius + 18, distance - lead * crossingRangeWeight)
            end
        end
        -- Two players can sidestep ordinary tears indefinitely at the
        -- usual PvE distance. Close only in a duel, keeping dodge priority.
        local defensive = pvp.defensive(p, target)
        if
            not defensive
            and target.rival
            and #obs.enemies == 1
            and p.tearSpeed
            and not p.homing
        then
            local close = math.max(p.radius + target.radius + 18, p.tearSpeed * duelFlightTime)
            distance = math.min(distance, close)
        end
        local exposed = target.rival and pvp.crossfire(obs)
        -- When the target can cross a whole lane before our input arrives,
        -- prefer firing along its motion. Cap the penalty at one grid cell
        -- of drift and don't pursue a faster target or an incoming charge.
        local driftX, driftY = 0, 0
        if
            p.tearSpeed
            and not target.boss
            and not target.rival
            and (obs.controlDelay or 0) > normalHorizon
        then
            local vx, vy = target.vx or 0, target.vy or 0
            local speed = math.sqrt(vx * vx + vy * vy)
            if speed > 0 and speed < p.speed then
                local time = math.min(obs.controlDelay, obs.map.step / speed)
                driftX, driftY = vx * time, vy * time
            end
        end
        local best, score
        -- Try all four firing lanes and shorter lanes near walls. A preferred
        -- range outside the room must not prevent approaching a corner enemy.
        for i, direction in ipairs({ { -1, 0 }, { 1, 0 }, { 0, -1 }, { 0, 1 } }) do
            local drift = math.abs(direction[1] * driftY - direction[2] * driftX)
            for j, scale in ipairs({ 1, 0.65, 0.4 }) do
                local range = math.max(p.radius + target.radius + 18, distance * scale)
                local goal = {
                    x = target.x + direction[1] * range,
                    y = target.y + direction[2] * range,
                    id = "aim:" .. target.id .. ":" .. i .. ":" .. j,
                }
                local value = nav.distance(p, goal)
                    + drift * driftWeight
                    + (distance - range) * 0.7
                    + lanePenalty * crowding(obs, goal)
                    + hazards.risk(obs, goal, goal, 0, 0.35, settings)
                if goal.id == previous then
                    value = value - 20
                end
                for _, delta in ipairs({ { -40, 0 }, { 40, 0 }, { 0, -40 }, { 0, 40 } }) do
                    if
                        not nav.passable(obs.map, goal.x + delta[1], goal.y + delta[2], p.radius)
                    then
                        value = value + 25
                    end
                end
                if
                    (not available or available(goal.id))
                    and nav.passable(obs.map, goal.x, goal.y, p.radius)
                    and (not score or value < score)
                    and obs.shotLine(goal, target)
                then
                    if exposed then
                        value = value + pvp.exposure(obs, goal, target.seat)
                    end
                    if defensive then
                        value = value + math.max(0, distance - range)
                    end
                    if not score or value < score then
                        best, score = goal, value
                    end
                end
            end
        end
        return best
    end
    function combat.kite(obs, style, memory, available)
        local count = 0
        for _, danger in ipairs(obs.dangers) do
            if danger.contact and nav.distance(obs.actor, danger) < obs.actor.range + 80 then
                count = count + 1
            end
        end
        if count < crowdSize then
            memory.kite = nil
            return nil
        end
        local map, p = obs.map, obs.actor
        local left, right, top, bottom = math.huge, -math.huge, math.huge, -math.huge
        for cell, walkable in ipairs(map.walk) do
            if walkable then
                local point = nav.position(map, cell)
                left, right = math.min(left, point.x), math.max(right, point.x)
                top, bottom = math.min(top, point.y), math.max(bottom, point.y)
            end
        end
        local cx, cy = (left + right) / 2, (top + bottom) / 2
        local rx, ry = (right - left) / 2 - p.radius - 14, (bottom - top) / 2 - p.radius - 14
        if rx < 60 or ry < 40 then
            memory.kite = nil
            return nil
        end
        local function point(index)
            local angle = index * math.pi / 8
            return {
                x = cx + math.cos(angle) * rx,
                y = cy + math.sin(angle) * ry,
                id = "kite:" .. index % 16,
                task = "kite",
            }
        end
        local kite = memory.kite
        if not kite then
            local nearest =
                math.floor(math.atan((p.y - cy) / ry, (p.x - cx) / rx) * 8 / math.pi + 0.5)
            local a, b = point(nearest + 1), point(nearest - 1)
            local settings = combat.styles[style]
            local function risk(goal)
                if not nav.line(map, p, goal, p.radius) or available and not available(goal.id) then
                    return math.huge
                end
                return hazards.risk(obs, p, goal, 0, 0.4, settings)
            end
            local riskA, riskB = risk(a), risk(b)
            if riskA == math.huge and riskB == math.huge then
                return nil
            end
            local sign = riskA <= riskB and 1 or -1
            kite = { index = nearest + sign, sign = sign }
            memory.kite = kite
        end
        local goal = point(kite.index)
        local arrival = 24 + p.speed * math.max(0, (obs.controlDelay or 1 / 30) - 1 / 30)
        for _ = 1, 3 do
            if nav.distance(p, goal) > arrival then
                break
            end
            kite.index = (kite.index + kite.sign) % 16
            goal = point(kite.index)
        end
        if not nav.line(map, p, goal, p.radius) or available and not available(goal.id) then
            memory.kite = nil
            return nil -- Irregular or obstructed rooms use ordinary routing.
        end
        return goal
    end
    function combat.engagement(obs, target, memory)
        local state = memory.engagement
        if not state then
            state = { at = obs.frame, lastShot = obs.frame, phase = "orbit" }
            memory.engagement = state
        end
        if not target then
            state.phase = "seek"
            return false
        end
        if combat.aimed(obs, target) then
            state.lastShot, state.phase = obs.frame, "orbit"
            return true
        end
        if obs.frame - state.lastShot >= 90 then
            state.phase = "seek"
        end
        return state.phase == "orbit"
    end
    -- In a crowd an apparently safe dash can end with both turns blocked.
    -- Score one more tile of turning space without shortening the collision
    -- horizon. A straight wall still leaves five of the eight directions open.
    local minimumTurns, cornerPenalty = 4, 0.16
    local function escapeCost(obs, state, settings)
        local radius, step = obs.actor.radius, obs.map.step
        local time = state.time + step / obs.actor.speed
        local open = 0
        for i = 2, #directions do
            local dir = directions[i]
            local x, y = state.x + dir[1] * step, state.y + dir[2] * step
            if nav.passable(obs.map, x, y, radius, nil, time, state) then
                open = open + 1
                if open >= minimumTurns then
                    return 0
                end
            end
        end
        return (minimumTurns - open) * settings.risk * cornerPenalty
    end
    local function rushCrosses(obs, boss, vx, vy, horizon, margin)
        local p = obs.actor
        if vx * (p.x - boss.x) + vy * (p.y - boss.y) <= 0 then
            return false
        end
        local x, y = boss.x + vx * horizon, boss.y + vy * horizon
        return nav.segmentDistance(p.x, p.y, boss.x, boss.y, x, y) < p.radius + boss.radius + margin
    end
    function combat.move(obs, goal, style, previous, door, entering, target, pressing, detour)
        local p, settings = obs.actor, combat.styles[style]
        local best, bestScore, evaluated = 0, math.huge, 0
        local gx, gy = goal and goal.x - p.x or 0, goal and goal.y - p.y or 0
        local contacts = 0
        for _, danger in ipairs(obs.dangers) do
            if danger.contact then
                contacts = contacts + 1
            end
        end
        local contact = contacts > 0
        local surrounded = contacts >= crowdSize and not obs.clear and not door and not detour
        -- A harmless, untargetable boss can resume contact at its current
        -- position. While idle, move off its footprint and line up a shot.
        local restingBoss, nearest
        if not obs.clear and not goal and not target and not door then
            for _, enemy in ipairs(obs.enemies) do
                if
                    enemy.boss
                    and not enemy.hidden
                    and not enemy.attackable
                    and not enemy.contact
                then
                    local distance = nav.distance(p, enemy)
                    if
                        distance <= p.range + enemy.radius and (not nearest or distance < nearest)
                    then
                        restingBoss, nearest = enemy, distance
                    end
                end
            end
        end
        local projectilePressure = #obs.dangers > contacts
        -- Late commands leave too little time to correct a lateral turn.
        -- Keep scoring range and shot drift even when we drop lane alignment.
        local align = p.tearSpeed
            and target
            and not target.boss
            and (obs.controlDelay or 0) <= maxLaneDelay
        local delay = math.max(0, (obs.controlDelay or 1 / 30) - 1 / 30)
        local startX, startY, startVx, startVy = p.x, p.y, p.vx, p.vy
        local holdX = ((previous & 2) ~= 0 and 1 or 0) - ((previous & 1) ~= 0 and 1 or 0)
        local holdY = ((previous & 8) ~= 0 and 1 or 0) - ((previous & 4) ~= 0 and 1 or 0)
        local scale = holdX ~= 0 and holdY ~= 0 and 0.7071 or 1
        local elapsed, cursor, hold = 0, 1, previous
        local history = obs.inputHistory
        while elapsed < delay do
            local instant = (obs.now or 0) - delay + elapsed
            while history and history[cursor] and history[cursor].at <= instant do
                hold = history[cursor].buttons
                cursor = cursor + 1
            end
            holdX = ((hold & 2) ~= 0 and 1 or 0) - ((hold & 1) ~= 0 and 1 or 0)
            holdY = ((hold & 8) ~= 0 and 1 or 0) - ((hold & 4) ~= 0 and 1 or 0)
            scale = holdX ~= 0 and holdY ~= 0 and 0.7071 or 1
            local dt = math.min(1 / 60, delay - elapsed)
            local retain = velocityRetention ^ (dt * 30)
            startVx = startVx * retain + holdX * scale * p.speed * (1 - retain)
            startVy = startVy * retain + holdY * scale * p.speed * (1 - retain)
            local nextX, nextY = startX + startVx * dt, startY + startVy * dt
            if
                nav.line(
                    obs.map,
                    { x = startX, y = startY },
                    { x = nextX, y = startY },
                    p.radius,
                    door,
                    elapsed,
                    elapsed + dt
                )
            then
                startX = nextX
            else
                startVx = 0
            end
            if
                nav.line(
                    obs.map,
                    { x = startX, y = startY },
                    { x = startX, y = nextY },
                    p.radius,
                    door,
                    elapsed,
                    elapsed + dt
                )
            then
                startY = nextY
            else
                startVy = 0
            end
            elapsed = elapsed + dt
        end
        local boss = obs.dangers[1]
        local prepare = not obs.clear
            and not door
            and loneBoss(obs, boss)
            and needsLeadRoom(obs, boss)
        local brake, chargeX, chargeY, preserveLane
        if prepare then
            local vx, vy = boss.vx or 0, boss.vy or 0
            local speed = math.sqrt(vx * vx + vy * vy)
            local horizon = delay + (obs.age or 0) + contactSteps / 30
            if speed > p.speed and rushCrosses(obs, boss, vx, vy, horizon, settings.margin) then
                chargeX, chargeY = vx / speed, vy / speed
            elseif goal and target and target.id == boss.id then
                brake = speed < p.speed
                    and nav.distance(p, boss) >= p.range * tapRangeFraction
                    and nav.distance(p, goal) < p.speed * tapHorizon
                preserveLane = combat.aimed(obs, target)
            end
        end
        -- The game can start a door transfer before the actor reaches
        -- the wall cell. A delayed dodge must also leave braking space.
        local avoid
        if not door and (not obs.clear or #obs.dangers > 0) then
            for _, exit in ipairs(obs.doors or {}) do
                local depth = (exit.x - startX) * exit.dx + (exit.y - startY) * exit.dy
                local side = math.abs((exit.x - startX) * exit.dy - (exit.y - startY) * exit.dx)
                if
                    depth >= 0
                    and depth < obs.map.step + p.radius + p.speed * coastLimit
                    and side < obs.map.step + p.radius
                then
                    avoid = exit
                    break
                end
            end
        end
        local function trajectory(state, direction, steps)
            -- An arrival can still cross the doorway before the room locks.
            -- Keep lateral dodges, but do not flee into the room just left.
            if entering and door and direction[1] * door.dx + direction[2] * door.dy > 0 then
                return nil
            end
            if avoid and direction[1] * avoid.dx + direction[2] * avoid.dy > 0 then
                return nil
            end
            local x, y, vx, vy = state.x, state.y, state.vx, state.vy
            local score, arrived = state.score, state.arrived
            local progressX, progressY = state.progressX, state.progressY
            local time = state.time
            for _ = 1, steps do
                local dt, retain = 1 / 30, velocityRetention
                vx = vx * retain + (arrived and 0 or direction[1]) * p.speed * (1 - retain)
                vy = vy * retain + (arrived and 0 or direction[2]) * p.speed * (1 - retain)
                local nextX, nextY = x + vx * dt, y + vy * dt
                local reached = false
                if
                    goal
                    and not arrived
                    and gx * gx + gy * gy > 0.001
                    and (nextX - goal.x) * gx + (nextY - goal.y) * gy >= 0
                then
                    local along = (nextX - x) * gx + (nextY - y) * gy
                    if along > 0 then
                        local fraction = math.max(
                            0,
                            math.min(1, ((goal.x - x) * gx + (goal.y - y) * gy) / along)
                        )
                        progressX, progressY =
                            x + (nextX - x) * fraction, y + (nextY - y) * fraction
                        reached = true
                    end
                end
                if
                    not nav.line(
                        obs.map,
                        { x = x, y = y },
                        { x = nextX, y = nextY },
                        p.radius,
                        door,
                        time,
                        time + dt
                    )
                then
                    -- The narrow exit must be crossed by the whole actor.
                    -- Treating its lip as an axis-sliding wall can score a
                    -- diagonal as forward progress while collision
                    -- repeatedly stops the actor at the same doorway point.
                    if
                        door
                        and not entering
                        and math.abs((x - door.x) * door.dx + (y - door.y) * door.dy) < 48
                    then
                        return nil
                    end
                    if
                        not nav.zonesAllow(
                            obs.map,
                            nextX,
                            nextY,
                            p.radius,
                            time + dt,
                            { x = x, y = y }
                        )
                    then
                        return nil
                    end
                    if obs.clear or #obs.dangers > 0 then
                        -- Solid walls stop the blocked axis. A protected exit
                        -- or active trap above still invalidates the movement.
                        -- Clear-room turns next to products must not reject a
                        -- safe first step because a longer prediction hits a wall.
                        if
                            not nav.line(
                                obs.map,
                                { x = x, y = y },
                                { x = nextX, y = y },
                                p.radius,
                                door,
                                time,
                                time + dt
                            )
                        then
                            nextX, vx = x, 0
                        end
                        if
                            not nav.line(
                                obs.map,
                                { x = nextX, y = y },
                                { x = nextX, y = nextY },
                                p.radius,
                                door,
                                time,
                                time + dt
                            )
                        then
                            nextY, vy = y, 0
                        end
                        -- Tiny residual motion along a wall is not progress
                        -- when every commanded axis is blocked.
                        if
                            direction[3] ~= 0
                            and (nextX == x or prepare and target and direction[1] == 0)
                            and (nextY == y or prepare and target and direction[2] == 0)
                        then
                            score = score + settings.risk * 0.1
                        end
                    elseif arrived then
                        nextX, nextY, vx, vy = x, y, 0, 0
                    else
                        return nil
                    end
                end
                score = score
                    + hazards.risk(
                        obs,
                        { x = x, y = y },
                        { x = nextX, y = nextY },
                        time,
                        time + dt,
                        settings,
                        pressing
                    )
                x, y, time = nextX, nextY, time + dt
                if not arrived and not reached then
                    progressX, progressY = x, y
                end
                if
                    door
                    and not entering
                    and (x - door.x) * door.dx + (y - door.y) * door.dy >= 0
                then
                    break -- This room ends once the selected door is crossed.
                end
                if reached then
                    arrived = true
                end
            end
            return {
                x = x,
                y = y,
                vx = vx,
                vy = vy,
                score = score,
                arrived = arrived,
                progressX = progressX,
                progressY = progressY,
                time = time,
            }
        end
        -- A harmless landing marker can turn into contact plus a ring
        -- before the next command arrives. Reserve up to one more tile,
        -- within weapon reach, without projecting a charge past its turn.
        local landingSpace
        if restingBoss then
            local buffer = delay >= landingDelay
                    and math.min(obs.map.step, delay * p.speed * landingSpeedFraction)
                or 0
            local base = p.radius
                + restingBoss.radius
                + settings.margin
                + obs.map.step * landingClearance
            landingSpace = base + math.min(buffer, math.max(0, p.range - base))
        end
        local function value(state)
            local score = state.score
            if obs.squad and not obs.clear and goal and not door then
                score = score + movementPenalty * crowding(obs, state)
            end
            if restingBoss then
                local space = landingSpace
                local dx = math.abs(state.x - restingBoss.x)
                local dy = math.abs(state.y - restingBoss.y)
                score = score
                    + (math.min(dx, dy) + math.abs(math.max(dx, dy) - space)) * distanceWeight
            end
            if preserveLane then
                local offset = math.min(math.abs(state.x - boss.x), math.abs(state.y - boss.y))
                score = score + offset * distanceWeight
            end
            if surrounded then
                score = score + escapeCost(obs, state, settings)
            end
            if goal then
                local progress = brake and state or { x = state.progressX, y = state.progressY }
                score = score + nav.distance(progress, goal) * distanceWeight
                -- Under fire, prefer dodges which leave the target in range.
                -- The capped cost is far below even one imminent collision.
                if projectilePressure and target and not detour then
                    local range = nav.distance(state, target)
                    -- With commands still in flight leave space to turn before
                    -- the next volley. Don't impose this on urgent escapes.
                    local preferred = p.range * settings.distance
                    local near = delay > 0 and preferred or 0
                    local excess = math.max(0, range - p.range, near - range)
                    local cost = excess * distanceWeight
                    if align then
                        -- A safe corner can still leave every firing lane out
                        -- of reach. Favor positions near either axis at the
                        -- preferred range, regardless of the current waypoint.
                        local across =
                            math.min(math.abs(state.x - target.x), math.abs(state.y - target.y))
                        cost = cost + across + math.abs(range - preferred)
                    end
                    score = score + math.min(maxRangePenalty, cost)
                end
            end
            return score
        end
        local initial = {
            x = startX,
            y = startY,
            vx = startVx,
            vy = startVy,
            progressX = startX,
            progressY = startY,
            score = 0,
            arrived = false,
            time = delay,
        }
        for _, direction in ipairs(directions) do
            local predicted
            if brake then
                -- Score a tap followed by the full coast to the edge of range.
                local prefix = trajectory(initial, direction, tapSteps)
                predicted = prefix and trajectory(prefix, directions[1], contactSteps - tapSteps)
            else
                predicted = trajectory(initial, direction, contact and contactSteps or 10)
            end
            if predicted then
                local continuity = direction[3] ~= previous and (contact and not brake and 12 or 3)
                    or 0
                local score = value(predicted) + continuity
                if chargeX then
                    -- Prefer a lateral escape when a charge can outpace us.
                    local along = chargeX * direction[1] + chargeY * direction[2]
                    score = score + settings.risk * math.abs(along)
                end
                if score < bestScore then
                    best, bestScore = direction[3], score
                end
            end
            evaluated = evaluated + 1
        end
        if
            (obs.clear or pressing or detour)
            and goal
            and best == 0
            and nav.distance(p, goal) > 8
        then
            -- A fast actor in a narrow aisle can have a safe short step but
            -- no safe sustained direction. Verify that step AND its full coast
            -- with released input, then reconsider on the next render frame.
            -- This does not shorten hazard checks or allow crossing a guard.
            for i = 2, #directions do
                local direction = directions[i]
                local prefix = trajectory(initial, direction, 2)
                local stopped = prefix and trajectory(prefix, directions[1], 12)
                if stopped then
                    local score = value(stopped) + (direction[3] ~= previous and 3 or 0)
                    if score < bestScore then
                        best, bestScore = direction[3], score
                    end
                end
                evaluated = evaluated + 1
            end
        end
        local launch = p.tearSpeed
            and {
                x = startX,
                y = startY,
                vx = startVx,
                vy = startVy,
                opening = restingBoss,
                underFire = projectilePressure,
            }
        return best, bestScore, evaluated, launch
    end
    function combat.aimed(obs, target)
        if not target or not target.attackable then
            return false
        end
        local p = obs.actor
        local dx, dy = target.x - p.x, target.y - p.y
        local horizontal = math.abs(dx) >= math.abs(dy)
        local across = math.abs(horizontal and dy or dx)
        local distance = nav.distance(p, target)
        local tolerance = target.radius + 16
        if p.homing and not target.breakable and not target.clearable then
            tolerance = math.max(tolerance, distance * 0.65)
        end
        local clear = across < tolerance
            and distance <= p.range + target.radius
            and obs.shotLine(p, target)
        local aimed = clear == true
        local button = horizontal and (dx < 0 and 16 or 32) or (dy < 0 and 64 or 128)
        return aimed, button, clear, distance, across
    end
    -- Ordinary tears inherit lateral motion and only forward axial motion.
    -- The player velocity here is in coordinates per second, not native ticks.
    local maxForecast, inheritedPerSpeed, aimPadding = 0.85, 0.6 / 300, 8
    local function intercept(obs, target, launch)
        local p = obs.actor
        local vx, vy = target.vx or 0, target.vy or 0
        local delay = (obs.controlDelay or 1 / 30) + (obs.age or 0)
        local dx, dy = target.x + vx * delay - launch.x, target.y + vy * delay - launch.y
        local horizontal = math.abs(dx) >= math.abs(dy)
        local along, across = horizontal and dx or dy, horizontal and dy or dx
        local sign = along < 0 and -1 or 1
        local inherited = p.tearSpeed * inheritedPerSpeed
        local forward = sign * (horizontal and launch.vx or launch.vy) * inherited
        local closing = p.tearSpeed + math.max(0, forward) - sign * (horizontal and vx or vy)
        if closing <= 0 then
            return
        end
        local lateral = (horizontal and vy or vx)
            - (horizontal and launch.vy or launch.vx) * inherited
        local flight = math.abs(along) / closing
        if
            flight > maxForecast
            or math.abs(across + lateral * flight) >= target.radius + aimPadding
        then
            return
        end
        local hit = {
            x = target.x + vx * (delay + flight),
            y = target.y + vy * (delay + flight),
            radius = target.radius,
            attackable = true,
        }
        if nav.distance(launch, hit) <= p.range + target.radius and obs.shotLine(launch, hit) then
            return horizontal and (sign < 0 and 16 or 32) or (sign < 0 and 64 or 128)
        end
    end
    local swingHold, releaseFrames, directFallback = 3, 3, 24
    local turnFrames, stalledChargeFrames = 2, 30
    local function readyToRelease(p, frame, button, memory)
        local hold = memory.charging
        local weapon = p.weapon or p.melee
        if not hold or hold.weapon ~= weapon then
            hold = { weapon = weapon, since = frame }
            memory.charging = hold
        end
        if p.melee then
            return frame - hold.since >= swingHold
        end
        -- Release fires along the last held direction. Give a changed lane
        -- one full input sample before sending neutral.
        if hold.button ~= button then
            hold.button, hold.turned = button, frame
        end
        local progress = p.chargeProgress
        if progress and progress < 1 and progress ~= hold.progress then
            hold.progress, hold.since = progress, frame
        end
        if frame - hold.turned < turnFrames then
            return false
        end
        if not progress then
            return frame - hold.since >= p.charge
        end
        -- A client can still see the previous shot's full meter. Only a
        -- fresh cycle can shorten the timer. Bound the wait if the meter stalls.
        return (progress >= 1 and hold.progress ~= nil)
            or frame - hold.since >= math.max(stalledChargeFrames, p.charge)
    end
    function combat.shoot(obs, target, memory, launch)
        local aimed, button = combat.aimed(obs, target)
        if not target or not target.attackable then
            memory.charging, memory.releasing = nil, nil
            -- Ordinary tears can already be in flight when the boss lands.
            -- Never consume a charge or override a vulnerable target for this.
            if not target and launch and launch.opening then
                return intercept(obs, launch.opening, launch) or 0
            end
            return 0
        end
        local p = obs.actor
        if not p.charge and not p.melee then
            memory.charging, memory.releasing = nil, nil
            local focus = memory.focus
            if p.tearSpeed and not target.breakable and not target.clearable then
                local shot = intercept(obs, target, launch or p)
                if shot then
                    if focus then
                        focus.directAt = nil
                    end
                    return shot
                end
                -- Dodging can carry tears past even a stationary target.
                -- Keep occasional direct shots if no intercept opens up.
                if
                    aimed
                    and focus
                    and (
                        (target.vx or 0) ~= 0
                        or (target.vy or 0) ~= 0
                        or launch and launch.underFire and not target.boss
                    )
                then
                    focus.directAt = focus.directAt or obs.frame + directFallback
                    if obs.frame < focus.directAt then
                        return 0
                    end
                    focus.directAt = nil
                end
            end
            return aimed and button or 0
        end
        if p.melee and not aimed then
            memory.charging = nil
            return 0
        end
        if memory.releasing and obs.frame < memory.releasing then
            return 0
        end
        memory.releasing = nil
        if readyToRelease(p, obs.frame, button, memory) and aimed then
            memory.charging = nil
            memory.releasing = obs.frame + releaseFrames
            return 0 -- Span a 30 Hz capture; a one-render release can be lost.
        end
        return button
    end
    return combat
end
