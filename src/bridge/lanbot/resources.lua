-- Rank only visible, affordable exchanges. Movement, contact, spending and
-- explosion effects are still resolved by the game.
return function(nav, items)
    local resources = {}
    local nickel, supplyPrice = 5, 5
    local spareBombValue, lastBombValue = 2, 4
    local chestValue, shieldValue, healValue = 8, 10, 6
    local minItemScore, pointsPerCoin = 40, 2.5
    local dropRange, retreatDistance, blastClearance = 46, 170, 140
    local maxDelay, minSpeed, maxDrift = 0.24, 200, 45
    local settleFrames, blastFrames, retryFrames = 8, 3 * 60, 5 * 60
    local yieldFrames = 60
    local function benefit(p, offer)
        local kind = offer.kind
        if kind == "shop" then
            local price = offer.price
            if price <= 0 or price > p.coins then
                return
            end
            if offer.heal then
                if offer.shield and p.shield < items.fullHit and price <= shieldValue then
                    return shieldValue + (p.protectRed and shieldValue or 0) - price
                elseif not offer.shield and p.needsHeal and price <= healValue then
                    return healValue + (p.health <= items.criticalHealth and healValue or 0) - price
                end
            elseif offer.key or offer.bomb then
                local count = offer.key and p.keys or p.bombs
                if count == 0 and price <= supplyPrice then
                    return supplyPrice + 1 - price
                end
            elseif offer.itemScore and offer.itemScore >= minItemScore then
                return offer.itemScore / pointsPerCoin - price
            end
        elseif kind == "chest" then
            return chestValue
        elseif kind == "locked" and (p.freeKey or p.keys > 0) then
            return chestValue - (p.freeKey and 0 or supplyPrice)
        elseif p.canBomb then
            local cost = p.freeBomb and 0 or p.bombs > 1 and spareBombValue or lastBombValue
            if kind == "stone" then
                return chestValue - cost
            elseif kind == "nickel" then
                return math.min(nickel, items.coinLimit - p.coins) - cost
            end
        end
    end
    local function space(obs, center, escaping)
        for _, ally in ipairs(obs.bystanders) do
            local x, y = ally.x + ally.vx, ally.y + ally.vy
            if
                nav.segmentDistance(center.x, center.y, ally.x, ally.y, x, y)
                < blastClearance + ally.radius
            then
                return false
            end
        end
        for _, door in ipairs(obs.doors) do
            if nav.distance(center, door) < (escaping and obs.map.step * 1.5 or blastClearance) then
                return false
            end
        end
        return true
    end
    local function escapeRoute(obs, p)
        for i = 0, 7 do
            local angle = i * math.pi / 4
            local goal = {
                id = "blast_escape",
                task = "blast_escape",
                x = p.x + math.cos(angle) * retreatDistance,
                y = p.y + math.sin(angle) * retreatDistance,
            }
            if
                nav.line(obs.map, p, goal, p.radius, nil, 0, retreatDistance / p.speed)
                and space(obs, goal, true)
            then
                return goal
            end
        end
    end
    function resources.escape(plan, obs)
        local blast = plan.blast
        if not blast then
            return
        end
        if
            blast.room ~= obs.room
            or blast.world ~= obs.world
            or obs.frame >= blast.untilFrame
            or blast.seen and not obs.liveBomb
        then
            plan.blast = nil
            return
        end
        blast.seen = obs.liveBomb
        if nav.distance(obs.actor, blast) < blastClearance or obs.liveBomb then
            return blast.goal
        end
        -- Do not turn around before a delayed bomb reaches the replica.
        return { id = "blast_wait", task = "blast_wait", x = obs.actor.x, y = obs.actor.y }
    end
    function resources.choose(plan, obs, mode, ordinary)
        local follow = mode == "follow" and obs.squad
        if
            not obs.clear
            or obs.royale
            or obs.liveBomb
            or plan.advance
            or not (mode == "run" or mode == "explore" or follow)
            or follow and (not obs.leader or obs.leader.room ~= obs.room)
            or ordinary and (ordinary.task == "pickup" or ordinary.task == "press_button")
            or plan.flow.phase == "gather"
            or plan.flow.phase == "leave"
            or plan.flow.phase == "loot"
        then
            plan.settle = nil
            return
        end
        -- A blast can fling the nickel out of range, and it may remain
        -- uncollectible for a few frames after the bomb disappears.
        if follow and plan.reward then
            if obs.frame < plan.reward.untilFrame then
                for _, item in ipairs(obs.pickups) do
                    if
                        item.nickel
                        and not item.paid
                        and plan:available(item.id, obs.frame)
                        and (
                            item.id == plan.reward.id
                            or nav.distance(item, plan.reward) <= blastClearance
                        )
                    then
                        return { id = item.id, task = "pickup", x = item.x, y = item.y }
                    end
                end
            else
                plan.reward = nil
            end
        end
        if not obs.trades or obs.assignments and obs.assignments.trade then
            plan.settle = nil
            return
        end
        local p, best, score, waiting = obs.actor
        for _, offer in ipairs(obs.trades) do
            local value = benefit(p, offer)
            local explosive = offer.kind == "nickel" or offer.kind == "stone"
            -- Give a leader already standing at the target time to plant
            -- a bomb. Following directly into the blast cancels both plans.
            if
                explosive
                and follow
                and value
                and value > 0
                and nav.distance(obs.leader, offer) <= dropRange
                and nav.distance(p, offer) >= blastClearance + p.radius
            then
                waiting = offer
            end
            if
                value
                and value > 0
                and plan:available(offer.id, obs.frame)
                and (
                    not explosive
                    or plan:available("blast:" .. offer.id, obs.frame)
                        and p.canBomb
                        and obs.bystanders
                        and #obs.dangers == 0
                        and p.speed >= minSpeed
                        and obs.controlDelay + (obs.age or 0) <= maxDelay
                        and space(obs, offer)
                )
            then
                local rank = value - nav.distance(p, offer) / obs.map.step * 0.1
                if not best or rank > score or rank == score and offer.id < best.id then
                    best, score = offer, rank
                end
            end
        end
        if not best then
            plan.settle = nil
            if waiting then
                if not plan.yielding or plan.yielding.id ~= waiting.id then
                    plan.yielding = { id = waiting.id, untilFrame = obs.frame + yieldFrames }
                end
                if obs.frame < plan.yielding.untilFrame then
                    return { task = "blast_wait", id = "blast_wait", x = p.x, y = p.y }
                end
            end
            return
        end
        if obs.assignments then
            obs.assignments.trade = best.id
        end
        local goal = { id = best.id, task = "pickup", x = best.x, y = best.y }
        if best.kind == "shop" or best.kind == "locked" then
            goal.paid = true
        elseif best.kind == "stone" or best.kind == "nickel" then
            if nav.distance(p, best) > dropRange then
                plan.settle = nil
            else
                goal.x, goal.y = p.x, p.y
                if not plan.settle or plan.settle.id ~= best.id then
                    plan.settle = { id = best.id, at = obs.frame }
                end
                if
                    obs.frame - plan.settle.at >= settleFrames
                    and p.vx * p.vx + p.vy * p.vy < maxDrift * maxDrift
                then
                    local escape = space(obs, p) and escapeRoute(obs, p)
                    plan.settle = nil
                    if not escape then
                        plan:block(best.id, obs.frame + retryFrames)
                        return
                    end
                    plan.blast = {
                        room = obs.room,
                        world = obs.world,
                        x = p.x,
                        y = p.y,
                        goal = escape,
                        untilFrame = obs.frame + blastFrames,
                    }
                    if follow and best.kind == "nickel" then
                        plan.reward = {
                            id = best.id,
                            x = best.x,
                            y = best.y,
                            untilFrame = obs.frame + retryFrames,
                        }
                    end
                    -- Never issue a second press for a failed exchange.
                    plan:block("blast:" .. best.id, math.huge)
                    goal.task, goal.bomb = "plant_bomb", true
                end
            end
        end
        return goal
    end
    return resources
end
