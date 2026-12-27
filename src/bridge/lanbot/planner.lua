return function(nav, greed, items)
    local planner = {}
    local followStart, followStop = 150, 80
    local formationStop = 20
    local formationRadius = followStop - formationStop
    local doorClearance, arrivalDistance = 70, 84
    local breakTimeout, breakRetry, breakProgress = 60 * 4, 60 * 8, 8
    local routeProgressTimeout, routeRetry = 60 * 3, 60 * 5
    local quickReturnFrames = 60 * 2
    local hiddenWait, shiftDuration, shiftTiles = 60 * 5, 60, 2
    local trapTimeout, trappedDoorRetry = 60 * 20, 60 * 15
    local shieldPriority = 150
    local methods = {}
    methods.__index = methods
    function planner.new()
        return setmetatable(
            { nodes = {}, blocked = {}, mode = "run", bossClaims = {}, flow = greed.new() },
            methods
        )
    end
    function methods:cancel()
        self.goal, self.path, self.pathAt, self.stuckAt, self.lastPosition = nil, nil, nil, nil, nil
        self.advance, self.pendingPickup, self.entry, self.buttonWait = false, nil, nil, nil
        self.waitingTrap = nil
        self.exitContact = nil
        self.breaking, self.breakAttempt = nil, nil
        self.progress = nil
        self.flow:reset()
        self.ambush = nil
        self.settle, self.blast, self.reward, self.yielding = nil, nil, nil, nil
        self.needsArrival = true
        self.sighting, self.gatherSince, self.trail = nil, nil, nil
    end
    -- Breadcrumbs are destinations, never new edges. Only take a real,
    -- open, free door that the follower can see in its own room.
    local trailLength, trailLifetime = 8, 60 * 15
    local gatherGrace = 60 * 6
    local function rememberLeader(self, obs)
        local leader = obs.leader
        if not leader then
            self.trail = nil
            return
        end
        local trail = self.trail
        if not trail or trail.owner ~= leader.owner then
            trail = { owner = leader.owner }
            self.trail = trail
        end
        if #trail == 0 or trail[#trail].room ~= leader.room then
            for i = #trail, 1, -1 do
                if trail[i].room == leader.room then
                    for j = #trail, i, -1 do
                        trail[j] = nil
                    end
                    break
                end
            end
            trail[#trail + 1] = { room = leader.room }
            if #trail > trailLength then
                table.remove(trail, 1)
            end
        end
        trail[#trail].at = obs.frame
    end
    function methods:observe(obs)
        if self.world ~= obs.world then
            self.nodes, self.blocked, self.bossClaims = {}, {}, {}
            self:cancel()
            self.world, self.room, self.trail = obs.world, nil, nil
        end
        rememberLeader(self, obs)
        local changed = self.room ~= obs.room
        if changed then
            self.settle, self.blast, self.reward, self.yielding = nil, nil, nil, nil
        end
        if obs.clear or not obs.hiddenAmbush then
            self.ambush = nil
        elseif changed or not self.ambush then
            self.ambush = { at = obs.frame + hiddenWait }
        end
        -- Wait normally for humans. A separated follower cannot indefinitely
        -- hold a cleared exit or a Greed start plate after everyone else arrived.
        if changed or not obs.waitingForBots or not obs.clear or not (obs.exit or obs.greed) then
            self.gatherSince = nil
        elseif not self.gatherSince then
            self.gatherSince = obs.frame
        elseif obs.frame - self.gatherSince >= gatherGrace then
            obs.partyReady = true
        end
        local previousRoom = self.room
        local node = self.nodes[obs.room] or { visits = 0, edges = {} }
        self.nodes[obs.room] = node
        if self.room ~= obs.room then
            local previous = self.nodes[self.room]
            if previous then
                -- Two players can both be pushed back through the entrance
                -- before a fight starts. A quick return is not a clear.
                if
                    not previous.clear
                    and previous.visits == 1
                    and previous.enteredFrom == obs.room
                    and obs.frame - previous.enteredAt <= quickReturnFrames
                then
                    node.unfinished = previousRoom
                end
                for _, edge in pairs(previous.edges) do
                    if edge.to == obs.room then
                        edge.open, edge.locked = true, false
                    end
                end
            end
            self.goal, self.path, self.lastPosition, self.stuckAt = nil, nil, nil, nil
            self.waitingTrap = nil
            self.exitContact = nil
            self.breaking, self.breakAttempt = nil, nil
            self.pendingPickup = nil
            self.progress = nil
            node.visits = node.visits + 1
            node.enteredAt, node.enteredFrom = obs.frame, previousRoom
            self.room = obs.room
        end
        if changed or self.needsArrival then
            self.entry, self.needsArrival, self.buttonWait = nil, false, nil
            for _, door in ipairs(obs.doors) do
                local inward = -(
                    (obs.actor.x - door.x) * door.dx + (obs.actor.y - door.y) * door.dy
                )
                local across =
                    math.abs((obs.actor.x - door.x) * door.dy - (obs.actor.y - door.y) * door.dx)
                if
                    inward < doorClearance
                    and across < 28
                    and (not self.entry or door.to == previousRoom)
                then
                    self.entry = door
                end
            end
        end
        if obs.royale and obs.royale.survival then
            node.revisitAt = obs.simulationTick + obs.royale.revisitTicks
            self.sighting = obs.royale:sighting(obs, not changed and self.sighting, nav)
        else
            self.sighting = nil
        end
        node.clear, node.exit, node.shop = obs.clear, obs.exit, obs.shop
        node.resources = {}
        if obs.shop then
            for _, pickup in ipairs(obs.shopOffers or {}) do
                node.resources[#node.resources + 1] = pickup
            end
        end
        node.edges = {}
        for _, door in ipairs(obs.doors) do
            node.edges[door.slot] = door
        end
        if self.pendingPickup and self.pendingPickup.room == obs.room then
            local found
            for _, item in ipairs(obs.pickups) do
                if item.id == self.pendingPickup.id then
                    found = item
                    break
                end
            end
            -- Swapping an active item does not increase the inventory count.
            -- Count a disappeared reward after reaching it conservatively.
            if
                obs.actor.items > self.pendingPickup.items
                or self.pendingPickup.near and not found and not obs.waitForLoot
            then
                self.bossClaims[obs.room] = (self.bossClaims[obs.room] or 0) + 1
                self.pendingPickup = nil
            elseif
                found
                and nav.distance(obs.actor, found)
                    <= obs.actor.radius + (found.radius or 10) + 8
            then
                self.pendingPickup.near = true
            end
        end
    end
    function methods:available(id, frame)
        local untilFrame = self.blocked[(self.room or "") .. "/" .. id]
        return not untilFrame or untilFrame <= frame
    end
    function methods:block(id, frame)
        self.blocked[self.room .. "/" .. id] = frame
    end
    function methods:arrival(obs)
        local door = self.entry
        if not door then
            return nil
        end
        local inward = -((obs.actor.x - door.x) * door.dx + (obs.actor.y - door.y) * door.dy)
        local across = math.abs((obs.actor.x - door.x) * door.dy - (obs.actor.y - door.y) * door.dx)
        -- Combat may move the actor sideways out of the doorway. A stale
        -- arrival goal must not pull it back over a newly spawned floor exit.
        if inward >= doorClearance or across >= doorClearance then
            self.entry = nil
            return nil
        end
        local function destination(depth, side)
            return {
                x = door.x - door.dx * depth - door.dy * side,
                y = door.y - door.dy * depth + door.dx * side,
                id = "arrival:" .. door.slot .. ":" .. side,
                door = door,
                entering = true,
                task = "leave_door",
            }
        end
        local forward = destination(arrivalDistance, 0)
        local p, map = obs.actor, obs.map
        if
            self:available(forward.id, obs.frame)
            and nav.passable(map, forward.x, forward.y, p.radius, door)
        then
            return forward
        end
        -- Some rooms have a rock wall parallel to the entrance. Follow
        -- the first open row sideways instead of aiming into that wall.
        local best, distance
        for side = -1, 1, 2 do
            local goal = destination(map.step, side * arrivalDistance)
            local travel = nav.distance(p, goal)
            if
                (not distance or travel < distance)
                and self:available(goal.id, obs.frame)
                and nav.line(map, p, goal, p.radius, door)
            then
                best, distance = goal, travel
            end
        end
        return best or forward
    end
    function methods:nextExit()
        for _, node in pairs(self.nodes) do
            if node.exit then
                self.advance = true
                self.goal, self.path = nil, nil
                return true
            end
        end
        return false
    end
    local function goalForDoor(door)
        return {
            x = door.x + door.dx * 32,
            y = door.y + door.dy * 32,
            id = "door:" .. door.slot .. ":" .. door.to,
            door = door,
            task = "move_to_door",
        }
    end
    local wantsShop = greed.needsShop
    local branch = { boss = 1, locked = 2, lockedTreasure = 3, regular = 4 }
    local roomCost = 20
    local function branchPriority(mode, style, edge, keys)
        -- Boss rooms often contain the floor exit. Clear other reachable
        -- branches first so the bot can take that exit without a return trip.
        if mode == "run" and edge.boss then
            return branch.boss
        end
        if edge.locked then
            if style == "cautious" then
                return edge.treasure and branch.lockedTreasure or branch.locked
            end
            if keys == 1 and not edge.treasure then
                return branch.locked
            end
        end
        return branch.regular
    end
    local function rankFrontier(obs, mode, style, edge, entry, exitOnly)
        local score = 100 - entry.distance * roomCost
        if obs.royale and obs.royale.outside then
            -- Estimate only from already observed doors to the current circle.
            local gap = obs.royale:distance(edge.index)
            return branch.regular,
                score - gap * roomCost,
                nav.distance(obs.actor, entry.first or edge)
        end
        if obs.royale and obs.royale.survival then
            -- Break ties toward the current center without passing over loot.
            score = score + obs.royale:inward(edge.index) * roomCost / 8
        end
        if not obs.greed and not edge.greedExit then
            local priority = branchPriority(mode, style, edge, obs.actor.keys)
            -- Prefer treasure at the same depth without abandoning a nearby
            -- branch to retrace several rooms for it.
            if mode == "run" and edge.treasure then
                score = score + roomCost / 2
            end
            return priority, score, nav.distance(obs.actor, entry.first or edge)
        end
        score = exitOnly and 2000 - entry.distance * roomCost or score - edge.slot * 0.01
        if mode == "run" then
            score = score
                + (edge.boss and 350 or edge.treasure and 250 or 0)
                + (edge.greedExit and 500 or 0)
                + (edge.shop and wantsShop(obs) and 700 or 0)
        end
        if style == "cautious" and edge.cost then
            score = score - 300
        end
        return branch.regular, score, math.huge
    end
    function methods:routes(obs, style, exitOnly, treasureOnly, destinationRoom, trail)
        local circle = obs.royale and obs.royale.survival and obs.royale
        local queue, seen = { { room = obs.room, distance = 0 } }, { [obs.room] = true }
        local best, bestScore, resourceBlocked, pending
        local patrol, oldest
        local bestPriority, bestTravel = branch.regular, math.huge
        -- One breadth-first pass covers both the leader and every recent
        -- stop. The first path to a stop is shortest. Newer stops win ties
        -- between destinations, even when that stop is farther away.
        local stops, fallback, newest = nil, nil, 0
        if trail and #trail > 1 then
            stops = {}
            for i = #trail - 1, 1, -1 do
                local stop = trail[i]
                if stop.room == obs.room or obs.frame - stop.at > trailLifetime then
                    break
                end
                stops[stop.room] = i
            end
        end
        local cursor = 1
        while cursor <= #queue and cursor <= 512 do
            local entry = queue[cursor]
            cursor = cursor + 1
            local node = self.nodes[entry.room]
            if
                circle
                and not circle.outside
                and not exitOnly
                and not destinationRoom
                and not treasureOnly
                and entry.first
                and node.revisitAt <= obs.simulationTick
                and (not oldest or node.revisitAt < oldest)
            then
                patrol, oldest = entry.first, node.revisitAt
            end
            if node and node.exit and entry.first and exitOnly then
                local score = 2000 - entry.distance * roomCost
                if not bestScore or score > bestScore then
                    best, bestScore = goalForDoor(entry.first), score
                end
            end
            if
                node
                and node.shop
                and entry.first
                and not exitOnly
                and not destinationRoom
                and not treasureOnly
                and wantsShop(obs)
            then
                for _, pickup in ipairs(node.resources or {}) do
                    if
                        pickup.price <= obs.actor.coins
                        and (
                            pickup.key and obs.actor.keys < 1
                            or pickup.recovery and obs.actor.needsHeal
                            or pickup.itemScore
                                and items.affordable(pickup.itemScore, pickup.price, obs.actor)
                        )
                    then
                        local score = 800 - entry.distance * roomCost
                        if not bestScore or score > bestScore then
                            best, bestScore = goalForDoor(entry.first), score
                        end
                    end
                end
            end
            if node then
                for slot = 0, 7 do
                    local edge = node.edges[slot]
                    if
                        edge
                        and not edge.skip
                        and (not circle or circle.outside or circle:distance(edge.index) == 0)
                        and (edge.open or edge.locked)
                        and not (destinationRoom and (edge.locked or edge.cost))
                    then
                        local first = entry.first or edge
                        local id = "door:" .. first.slot .. ":" .. first.to
                        if edge.locked and obs.actor.keys < 1 then
                            resourceBlocked = true
                        elseif
                            self:available(id, obs.frame)
                            and (
                                not self.blocked[entry.room .. "/door:" .. edge.slot .. ":" .. edge.to]
                                or self.blocked[entry.room .. "/door:" .. edge.slot .. ":" .. edge.to]
                                    <= obs.frame
                            )
                        then
                            local nextNode = self.nodes[edge.to]
                            if circle and circle.outside and circle:distance(edge.index) == 0 then
                                return goalForDoor(first)
                            end
                            if destinationRoom and edge.to == destinationRoom then
                                return goalForDoor(first)
                            end
                            if stops and (stops[edge.to] or 0) > newest then
                                fallback, newest = first, stops[edge.to]
                            end
                            if not nextNode then
                                if
                                    not destinationRoom
                                    and (not exitOnly or obs.greed and edge.greedExit)
                                    and (not treasureOnly or edge.treasure)
                                then
                                    local priority, score, travel =
                                        rankFrontier(obs, self.mode, style, edge, entry, exitOnly)
                                    if
                                        self.goal
                                        and self.goal.id == id
                                        and self.goal.task ~= "pursue"
                                    then
                                        score = score + roomCost
                                    end
                                    if
                                        not bestScore
                                        or priority > bestPriority
                                        or priority == bestPriority
                                            and (score > bestScore or score == bestScore and travel < bestTravel)
                                    then
                                        best, bestScore = goalForDoor(first), score
                                        bestPriority, bestTravel = priority, travel
                                    end
                                end
                            elseif not seen[edge.to] then
                                seen[edge.to] = true
                                queue[#queue + 1] =
                                    { room = edge.to, first = first, distance = entry.distance + 1 }
                            end
                        else
                            pending = true
                        end
                    end
                end
            end
        end
        if fallback then
            return goalForDoor(fallback)
        end
        return best or patrol and goalForDoor(patrol), resourceBlocked, pending
    end
    local function startBreaking(self, obs, value)
        self.breaking = value.id
        self.breakAttempt = {
            frame = obs.frame,
            distance = nav.distance(obs.actor, value),
            health = value.health,
        }
        return value
    end
    local function routeDestination(goal)
        local door = goal.door
        if door and not goal.entering then
            return { x = door.x - door.dx * 32, y = door.y - door.dy * 32, task = goal.task }
        end
        return goal
    end
    function methods:obstacle(obs, goal, direct)
        -- Changing firing lanes must not renew a failed attempt at the same
        -- obstacle. On expiry, route around it as a solid hazard until retry.
        for _, value in ipairs(obs.breakables or {}) do
            if value.id == self.breaking then
                local attempt = self.breakAttempt
                local distance = nav.distance(obs.actor, value)
                if
                    distance < attempt.distance - breakProgress
                    or value.health and attempt.health and value.health < attempt.health
                then
                    attempt.frame, attempt.health = obs.frame, value.health
                    attempt.distance = math.min(attempt.distance, distance)
                elseif obs.frame - attempt.frame >= breakTimeout + (obs.actor.charge or 0) then
                    self:block(value.id, obs.frame + breakRetry)
                    break
                end
                return value
            end
        end
        self.breaking, self.breakAttempt = nil, nil
        if not goal or #(obs.breakables or {}) == 0 then
            return nil
        end
        local door = goal.door
        local destination = routeDestination(goal)
        if direct then
            local best, distance
            for _, value in ipairs(obs.breakables) do
                local travel = nav.distance(obs.actor, value)
                if
                    self:available(value.id, obs.frame)
                    and (not value.cell or not obs.map.walk[value.cell])
                    and travel <= obs.actor.range + value.radius
                    and nav.segmentDistance(
                        value.x,
                        value.y,
                        obs.actor.x,
                        obs.actor.y,
                        destination.x,
                        destination.y
                    ) < value.radius + obs.actor.radius
                    and travel < nav.distance(obs.actor, destination) + value.radius
                    and obs.shotLine(obs.actor, value)
                    and (not distance or travel < distance)
                then
                    best, distance = value, travel
                end
            end
            return best and startBreaking(self, obs, best)
        end
        -- The speculative map identifies a blocker; movement keeps using the
        -- real map until normal tears actually destroy that grid entity.
        local map = {}
        for key, value in pairs(obs.map) do
            map[key] = value
        end
        map.walk = {}
        for key, value in pairs(obs.map.walk) do
            map.walk[key] = value
        end
        local clearable = {}
        for _, value in ipairs(obs.breakables) do
            if self:available(value.id, obs.frame) then
                if value.cell then
                    map.walk[value.cell] = true
                end
                clearable[value.id] = true
            end
        end
        map.zones = {}
        for _, zone in ipairs(obs.map.zones or {}) do
            if not (zone.clearable and clearable[zone.id]) then
                map.zones[#map.zones + 1] = zone
            end
        end
        local path = nav.path(map, obs.actor, destination, obs.actor.radius, 640, door)
        if not path then
            return nil
        end
        local previous = obs.actor
        for _, point in ipairs(path) do
            local best, distance
            for _, value in ipairs(obs.breakables) do
                if
                    clearable[value.id]
                    and nav.segmentDistance(
                            value.x,
                            value.y,
                            previous.x,
                            previous.y,
                            point.x,
                            point.y
                        )
                        < value.radius + obs.actor.radius
                then
                    local travel = nav.distance(previous, value)
                    if not distance or travel < distance then
                        best, distance = value, travel
                    end
                end
            end
            if best then
                return startBreaking(self, obs, best)
            end
            previous = point
        end
        return nil
    end
    local function retreatFromClosedExit(obs, contact)
        local best, distance, waiting
        for _, zone in ipairs(obs.map.zones or {}) do
            -- Retreat beyond the observed contact boundary: braking near a
            -- waypoint must not leave an actor inside the wait-clear region.
            local radius = contact == zone.id and zone.contactRadius + obs.actor.radius + 24
                or zone.radius + obs.actor.radius + 12
            if
                zone.exit
                and (zone.closed or contact == zone.id)
                and nav.distance(obs.actor, zone) < radius - 2
            then
                waiting = true
                for direction = 0, 7 do
                    local angle = direction * math.pi / 4
                    local goal = {
                        x = zone.x + math.cos(angle) * radius,
                        y = zone.y + math.sin(angle) * radius,
                        id = "exit-wait:" .. zone.id,
                        task = "wait_for_exit",
                    }
                    local travel = nav.distance(obs.actor, goal)
                    if
                        nav.line(obs.map, obs.actor, goal, obs.actor.radius)
                        and (not distance or travel < distance)
                    then
                        best, distance = goal, travel
                    end
                end
            end
        end
        return best, waiting
    end
    local function formation(obs, leader, approaching)
        local squad = obs.squad
        if not squad or squad.count < 2 then
            return nil
        end
        local p = obs.actor
        if not approaching and nav.distance(p, leader) <= followStart then
            local crowded = false
            for _, ally in ipairs(squad.allies) do
                if nav.distance(p, ally) < obs.map.step then
                    crowded = true
                    break
                end
            end
            if not crowded then
                return nil
            end
        end
        -- Stable seat order prevents swapping places when paths cross.
        local angle = math.pi / 2 + 2 * math.pi * squad.rank / squad.count
        local goal = {
            x = leader.x + formationRadius * math.cos(angle),
            y = leader.y + formationRadius * math.sin(angle),
        }
        if nav.distance(p, goal) > formationStop and nav.line(obs.map, leader, goal, p.radius) then
            return goal
        end
    end
    function methods:follow(obs)
        if not obs.clear then
            return nil, "room_not_clear"
        end
        local retreat, waiting = retreatFromClosedExit(obs)
        if waiting then
            return retreat, not retreat and "exit_closed" or nil
        end
        local leader = obs.leader
        if not leader then
            return nil, "wait_for_party"
        end
        if leader.room ~= obs.room then
            local route = self:routes(obs, nil, false, false, leader.room, self.trail)
            return route, not route and "wait_for_route" or nil
        end
        local id = "follow:" .. leader.owner
        local approaching = self.goal and self.goal.id == id
        local spot = formation(obs, leader, approaching)
        if
            not spot
            and nav.distance(obs.actor, leader) <= (approaching and followStop or followStart)
        then
            return nil, "with_party"
        end
        local goal = spot or leader
        -- Keep distance hysteresis tied to the leader, but never let an
        -- unreachable position block that seat after it moves elsewhere.
        local routeId = id .. ":" .. tostring(nav.cell(obs.map, goal.x, goal.y))
        if not self:available(routeId, obs.frame) then
            return nil, "route_blocked"
        end
        return {
            id = id,
            routeId = routeId,
            task = "follow",
            x = goal.x,
            y = goal.y,
            approachRadius = not spot and followStop or nil,
        }
    end
    -- An invisible enemy can wait for a new emergence position. Change
    -- our position briefly without walking toward its hidden coordinates.
    local function reposition(obs, wait)
        if obs.frame < wait.at then
            return wait.goal and obs.frame < wait.untilFrame and wait.goal or nil
        end
        local p, map = obs.actor, obs.map
        wait.goal, wait.at = nil, obs.frame + hiddenWait
        local center = {
            x = map.x + (map.width - 1) * map.step / 2,
            y = map.y + (map.height - 1) * map.step / 2,
        }
        local best
        for direction = 0, 7 do
            local angle = direction * math.pi / 4
            local goal = {
                x = p.x + map.step * shiftTiles * math.cos(angle),
                y = p.y + map.step * shiftTiles * math.sin(angle),
                id = "reposition:" .. direction,
                task = "reposition",
            }
            local score = nav.distance(center, goal)
            if
                (not best or score < best)
                and nav.passable(map, goal.x, goal.y, p.radius)
                and nav.line(map, p, goal, p.radius)
            then
                best, wait.goal = score, goal
            end
        end
        if wait.goal then
            wait.untilFrame = obs.frame + shiftDuration
        end
        return wait.goal
    end
    function methods:choose(obs, mode, style)
        self.mode = mode
        if mode == "follow" then
            return self:follow(obs)
        end
        self.flow:update(obs, mode)
        if mode ~= "hold" then
            local button, distance
            for _, candidate in ipairs(obs.buttons or {}) do
                if self:available(candidate.id, obs.frame) then
                    local value = nav.distance(obs.actor, candidate)
                        - (self.goal and self.goal.id == candidate.id and 25 or 0)
                    if not distance or value < distance then
                        button, distance = candidate, value
                    end
                end
            end
            if button then
                if button.greed and not obs.partyReady then
                    return nil, "wait_for_party"
                end
                if nav.distance(obs.actor, button) <= 8 then
                    if not self.buttonWait or self.buttonWait.id ~= button.id then
                        self.buttonWait = { id = button.id, at = obs.frame }
                    elseif obs.frame - self.buttonWait.at > 90 then
                        self:block(button.id, obs.frame + 300)
                        self.buttonWait = nil
                        return nil, "button_not_activated"
                    end
                else
                    self.buttonWait = nil
                end
                return { x = button.x, y = button.y, id = button.id, task = "press_button" }
            elseif #(obs.buttons or {}) > 0 then
                -- A failed plate may remain visible after a safe route opens.
                -- Keep the initial attempt and respect closed/locked doors.
                if obs.royale and obs.royale.survival then
                    local route = self:routes(obs, style)
                    if route and route.door.open and not route.door.locked then
                        return route
                    end
                end
                return nil, "button_not_activated"
            end
            self.buttonWait = nil
        end
        if not obs.clear then
            if
                self.ambush
                and (mode == "run" or mode == "explore")
                and not (obs.royale or obs.greed or obs.boss)
            then
                local goal = reposition(obs, self.ambush)
                if goal then
                    return goal
                end
            end
            return nil, "room_not_clear"
        end
        local retreat, waiting = retreatFromClosedExit(obs)
        if waiting then
            return retreat, not retreat and "exit_closed" or nil
        end
        local pickup, score
        for _, item in ipairs(obs.pickups) do
            if
                self:available(item.id, obs.frame)
                and (mode ~= "hold" or item.heal and not item.paid)
                and not (
                    item.paid
                    and (
                        self.flow.phase == "loot"
                        or self.flow.phase == "gather"
                        or self.flow.phase == "leave"
                    )
                )
            then
                local allowed = not (
                    obs.boss
                    and item.collectible
                    and (self.bossClaims[obs.room] or 0) >= 1
                )
                local value = nav.distance(obs.actor, item)
                    - (obs.actor.protectRed and item.shield and shieldPriority or 0)
                    - (item.heal and 400 or item.collectible and 200 or 0)
                    - (item.itemScore or 0)
                if allowed and (not score or value < score) then
                    pickup, score = item, value
                end
            end
        end
        local sighting = self.sighting
        if
            sighting
            and mode ~= "hold"
            and not (pickup and pickup.heal and obs.actor.health <= items.criticalHealth)
        then
            if sighting.slot then
                local door = self.nodes[obs.room].edges[sighting.slot]
                if
                    door
                    and door.to == sighting.to
                    and door.open
                    and not door.locked
                    and not door.skip
                    and obs.royale:distance(door.index) == 0
                then
                    local goal = goalForDoor(door)
                    if self:available(goal.id, obs.frame) then
                        goal.task = "pursue"
                        return goal
                    end
                end
            elseif
                nav.distance(obs.actor, sighting) > obs.map.step / 2
                and self:available("sighting", obs.frame)
                and nav.line(obs.map, obs.actor, sighting, obs.actor.radius)
            then
                return { id = "sighting", x = sighting.x, y = sighting.y, task = "pursue" }
            end
            self.sighting = nil
        end
        if pickup and not self.advance then
            if obs.boss and pickup.collectible then
                if
                    not self.pendingPickup
                    or self.pendingPickup.id ~= pickup.id
                    or self.pendingPickup.room ~= obs.room
                then
                    self.pendingPickup =
                        { room = obs.room, items = obs.actor.items, id = pickup.id }
                end
                if
                    nav.distance(obs.actor, pickup)
                    <= obs.actor.radius + (pickup.radius or 10) + 8
                then
                    self.pendingPickup.near = true
                end
            end
            return {
                x = pickup.x,
                y = pickup.y,
                id = pickup.id,
                task = "pickup",
                paid = pickup.paid,
            }
        end
        if mode == "hold" then
            return nil, "room_clear"
        end
        if obs.royale and obs.royale.final and not obs.royale.outside then
            return obs.royale:guard(obs, nav, self)
        end
        -- Do not leave (or take the floor exit) before a nearby teammate
        -- gets a chance at a reserved item or the next native Boss reward.
        if obs.waitForLoot and not self.advance then
            return nil, "wait_for_party"
        end
        local function exitGoal()
            if not self.advance and not obs.partyReady then
                return nil, "wait_for_party"
            end
            if not self:available("exit", obs.frame) then
                return nil, "route_blocked"
            end
            local exit = obs.exit
            if exit.contactWait then
                local frame = assert(obs.simulationTick, "Missing authoritative simulation clock")
                local contact = self.exitContact
                if not contact or contact.id ~= exit.id then
                    contact = { id = exit.id }
                    self.exitContact = contact
                end
                if contact.armed and exit.contactBlocked and frame - contact.armed > 90 then
                    contact.armed, contact.clearAt = nil, nil
                end
                if not contact.armed then
                    if exit.contactBlocked then
                        contact.clearAt = nil
                    else
                        contact.clearAt = contact.clearAt or frame
                        if frame - contact.clearAt >= (exit.contactDelay or 15) then
                            contact.armed = frame
                        end
                    end
                    if not contact.armed then
                        local retreat = retreatFromClosedExit(obs, exit.id)
                        return retreat, not retreat and "wait_for_exit_contact" or nil
                    end
                end
            else
                self.exitContact = nil
            end
            local x, y = exit.x, exit.y
            if exit.kind == "bigchest" then
                -- Big chests have a wide horizontal collision shape. Touch
                -- from the side while preserving a co-located Void portal's
                -- protected center, rather than steering into that portal.
                local offset = exit.radius + obs.actor.radius + 6
                local distance
                for _, side in ipairs({ -1, 1 }) do
                    local candidate = { x = exit.x + side * offset, y = exit.y }
                    local travel = nav.distance(obs.actor, candidate)
                    if
                        nav.passable(obs.map, candidate.x, candidate.y, obs.actor.radius)
                        and (not distance or travel < distance)
                    then
                        x, y, distance = candidate.x, candidate.y, travel
                    end
                end
                if not distance then
                    return nil, "exit_unreachable"
                end
            end
            return {
                x = x,
                y = y,
                id = "exit",
                exit = obs.exit,
                task = "move_to_exit",
            }
        end
        if self.advance and obs.exit then
            return exitGoal()
        end
        if self.flow.phase == "loot" then
            local route = self:routes(obs, style, false, true)
            if route then
                return route
            end
            self.flow:transition("gather", "loot_complete")
        end
        if self.flow.phase == "gather" or self.flow.phase == "leave" then
            if obs.exit then
                return exitGoal()
            end
            local route = self:routes(obs, style, true)
            return route, not route and "exit_unreachable" or nil
        end
        local route, resourceBlocked, pending = self:routes(obs, style, self.advance)
        if route then
            return route
        end
        if pending then
            return nil, "route_blocked"
        end
        if mode == "run" or self.advance then
            if obs.exit then
                return exitGoal()
            end
            route = self:routes(obs, style, true)
            if route then
                return route
            end
        end
        -- A teammate can still be fighting in a room we briefly entered.
        -- A visit is not a clear. Rejoin only after running out of other
        -- destinations, never on an explicit exit order or in Greed or PvP.
        if mode == "run" and not self.advance and not obs.royale and not obs.greed then
            local leader = obs.leader
            local unfinished = leader and self.nodes[leader.room]
            if unfinished and not unfinished.clear and leader.room ~= obs.room then
                local assist = self:routes(obs, style, false, false, leader.room)
                if assist then
                    return assist
                end
            end
            local current = self.nodes[obs.room]
            local room = current and current.unfinished
            local fight = self.nodes[room]
            if fight and not fight.clear and fight.visits == 1 then
                -- Only retry the same free connection, once. A second
                -- bounce or a closed door must not start a travel loop.
                local retry = self:routes(obs, style, false, false, room)
                if retry then
                    return retry
                end
            end
        end
        return nil,
            resourceBlocked and "resource_missing"
                or self.advance and "exit_unreachable"
                or "exploration_complete"
    end
    function methods:waypoint(obs, goal)
        if not goal then
            self.goal, self.path = nil, nil
            return nil
        end
        local p, door = obs.actor, goal.door
        if not self.goal or self.goal.id ~= goal.id or self.goal.routeId ~= goal.routeId then
            self.goal, self.path, self.lastPosition, self.stuckAt = goal, nil, nil, nil
            self.waitingTrap = nil
        end
        -- Movement alone is not progress: oscillating across the same two
        -- tiles must eventually release an unreachable pickup or door.
        -- A crossing may be mandatory, but a pickup never is. Keep the
        -- best distance across spike cycles so a missed window cannot
        -- restart the pickup timer forever.
        local optionalPickup = goal.task == "pickup"
        if self.waitingTrap then
            if not optionalPickup then
                self.progress = nil
            end
            self.stuckAt = obs.frame
        end
        if self.lastPosition and nav.distance(p, self.lastPosition) >= 5 then
            self.lastPosition, self.stuckAt = { x = p.x, y = p.y }, obs.frame
        elseif not self.lastPosition then
            self.lastPosition, self.stuckAt = { x = p.x, y = p.y }, obs.frame
        elseif obs.frame - self.stuckAt > 120 and nav.distance(p, goal) > 16 then
            self:block(goal.routeId or goal.id, obs.frame + routeRetry)
            self.goal, self.path, self.lastPosition = nil, nil, nil
            return nil, "route_blocked"
        end
        if
            obs.clear
            and (not self.waitingTrap or optionalPickup)
            and goal.task
            and goal.task ~= "follow"
        then
            local distance = nav.distance(p, goal)
            local progress = self.progress
            -- A pickup can stay visible at point-blank range. Contact alone
            -- doesn't confirm collection or justify waiting forever.
            local incomplete = distance > 16 or optionalPickup
            if not progress or progress.goal ~= self.goal or distance < progress.best - 6 then
                self.progress = { goal = self.goal, best = distance, frame = obs.frame }
            elseif incomplete and obs.frame - progress.frame > routeProgressTimeout then
                self:block(goal.id, obs.frame + routeRetry)
                self.goal, self.path, self.progress = nil, nil, nil
                return nil, "route_blocked"
            end
        end
        if door and not goal.entering and nav.distance(p, door) < 45 then
            return goal
        end
        local destination = routeDestination(goal)
        if nav.line(obs.map, p, destination, p.radius, door) then
            self.waitingTrap = nil
            return destination
        end
        local refuge
        if
            not self.goal
            or self.goal.id ~= goal.id
            or not self.path
            or obs.frame - (self.pathAt or 0) >= 30
            or not nav.line(obs.map, p, self.path[1], p.radius, door)
        then
            self.pathAt = obs.frame
            self.path, refuge = nav.path(obs.map, p, destination, p.radius, 640, door)
        end
        if not self.path then
            local spatial = obs.map.timed
                and nav.path(obs.map, p, destination, p.radius, 640, door, true)
            if spatial and refuge then
                self.path = refuge
            elseif spatial then
                self.waitingTrap = self.waitingTrap or obs.frame
                self.stuckAt = obs.frame
                if obs.frame - self.waitingTrap > trapTimeout then
                    if door and not goal.entering then
                        self:block(goal.routeId or goal.id, obs.frame + trappedDoorRetry)
                        self.goal, self.path, self.waitingTrap = nil, nil, nil
                        return nil, "route_blocked"
                    end
                    return nil, "needs_manual"
                end
                return nav.approachTimed(obs.map, p, spatial, p.radius, door), "wait_for_trap"
            else
                self:block(goal.routeId or goal.id, obs.frame + 180)
                return nil, "route_blocked"
            end
        end
        self.waitingTrap = nil
        while
            #self.path > 1
            and (
                nav.distance(p, self.path[1]) < 14
                or nav.line(obs.map, p, self.path[2], p.radius, door)
            )
        do
            table.remove(self.path, 1)
        end
        return self.path[1]
    end
    return planner
end
