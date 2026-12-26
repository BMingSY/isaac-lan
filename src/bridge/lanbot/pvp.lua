-- Local combat against visible opponents during the survival phase.
-- A covered position is a preference among safe moves. Incoming projectiles
-- are still handled by the ordinary collision and movement predictors.
return function(nav, items, directions)
    local pvp = {}
    local finishTiles = 3
    local closeTiles, coverTiles, closeFraction = 3, 5, 0.6
    local retreatFrames, reengageFrames = 28, 64
    local retreatStride = 2

    function pvp.crossfire(obs)
        if not obs.royale or not obs.royale.survival or obs.actor.melee then
            return false
        end
        local first
        for _, enemy in ipairs(obs.enemies) do
            if enemy.rival and enemy.attackable then
                if first and first ~= enemy.seat then
                    return true
                end
                first = enemy.seat
            end
        end
        return false
    end

    -- Health is measured in half hearts. Some characters have no conventional
    -- health display, so a zero here does not imply a free elimination.
    local function wounded(rival)
        return rival.health and rival.health > 0 and rival.health <= items.criticalHealth
    end

    function pvp.targetCost(obs, rival, aimed)
        if aimed and wounded(rival) then
            return -finishTiles * obs.map.step
        end
        if not aimed and not obs.shotLine(obs.actor, rival) then
            return obs.actor.range
        end
        return 0
    end

    function pvp.defensive(actor, rival)
        return rival.rival
            and not actor.melee
            and actor.health <= items.criticalHealth
            and not wounded(rival)
    end

    function pvp.exposure(obs, point, except)
        local cost, step, lanes, near = 0, obs.map.step, 0, false
        for _, rival in ipairs(obs.enemies) do
            if rival.rival and rival.attackable and rival.seat ~= except then
                local gap = nav.distance(point, rival)
                if gap < step * coverTiles and obs.shotLine(point, rival) then
                    local across =
                        math.min(math.abs(point.x - rival.x), math.abs(point.y - rival.y))
                    cost = cost + step + (step * coverTiles - gap) + math.max(0, step - across)
                    near = near
                        or gap < math.min(step * closeTiles, obs.actor.range * closeFraction)
                    lanes = lanes + 1
                end
            end
        end
        return cost, near or lanes > 1
    end

    -- Allow backing away from an existing overlap, but never run through a
    -- player to grab a heart or to reach the other side of their firing lane.
    function pvp.crossesRival(obs, goal)
        local p = obs.actor
        local dx, dy = goal.x - p.x, goal.y - p.y
        for _, enemy in ipairs(obs.enemies) do
            if
                enemy.rival
                and (enemy.x - p.x) * dx + (enemy.y - p.y) * dy > 0
                and nav.segmentDistance(enemy.x, enemy.y, p.x, p.y, goal.x, goal.y)
                    < enemy.radius + p.radius
            then
                return true
            end
        end
        return false
    end

    -- Commit to one short step, then leave time to shoot and reposition.
    -- Discard the point if the situation changes, including a new opponent.
    function pvp.retreat(obs, focus, target, safe, aimed)
        local p = obs.actor
        if not focus or not target or not target.rival or p.melee then
            return
        end
        local multiple = pvp.crossfire(obs)
        if wounded(target) and not multiple then
            focus.retreat = nil
            return
        end
        local stride = obs.map.step * retreatStride
        -- Knockback or a same-room relocation can put the old point much
        -- farther away than a sidestep. Choose again from the current pose.
        if focus.retreat and nav.distance(p, focus.retreat) > stride + p.radius then
            focus.retreat, focus.retreatAt = nil, nil
        end
        local elapsed = obs.frame - (focus.retreatAt or -math.huge)
        if elapsed < reengageFrames then
            local point = focus.retreat
            if
                point
                and elapsed < retreatFrames
                and nav.distance(p, point) > p.radius
                and safe(point)
                and pvp.exposure(obs, point) <= pvp.exposure(obs, p)
            then
                return point
            end
            focus.retreat = nil
            return
        end

        -- A lone opponent rounding a rock must first enter a firing lane.
        -- Otherwise alternating approach and retreat can prevent every shot.
        if not multiple and not aimed(obs, target) then
            return
        end
        local cost, pressured = pvp.exposure(obs, p)
        if not pressured then
            return
        end
        local best
        for i = 2, #directions do
            local dir = directions[i]
            local point = {
                x = p.x + dir[1] * stride,
                y = p.y + dir[2] * stride,
                task = "retreat",
                id = "retreat:" .. dir[3],
            }
            if safe(point) then
                local score = pvp.exposure(obs, point)
                if score < cost then
                    best, cost = point, score
                end
            end
        end
        if best then
            focus.retreat, focus.retreatAt = best, obs.frame
        end
        return best
    end
    return pvp
end
