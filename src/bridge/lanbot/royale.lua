-- One seat's observation of the public challenge state. Neither the authoritative
-- portal's arming flags nor the positions of players in other rooms are needed.
return function(rules, view, hash)
    local royale, match = {}, {}
    match.__index = match
    local phase = rules.phase
    local portalClearance, portalWait = 30, rules.framesPerSecond + 1
    local rewardTicks = 4 * rules.framesPerSecond
    local sightingTicks, revisitTicks = 2 * rules.framesPerSecond, 2 * rules.framesPerSecond
    local maxSources = 8
    local function centerDistance(zone, index)
        local cx, cy = (zone.left + zone.right) / 2, (zone.top + zone.bottom) / 2
        return math.abs(index % rules.width - cx) + math.abs(index // rules.width - cy)
    end
    function royale.active(info)
        return info.challenge == rules.id
    end
    function royale.read(info, position)
        local state = view()
        if not state or (state.alive & (1 << info.slot)) == 0 then
            return
        end
        local survival = state.phase == phase.survival
        if
            not survival
            and (
                state.winner ~= info.slot
                or state.phase ~= phase.boss
                    and state.phase ~= phase.reward
                    and state.phase ~= phase.trophy
            )
        then
            return
        end
        local self = setmetatable({
            key = state.round .. ":" .. state.phase,
            survival = survival,
            trophy = state.phase == phase.trophy,
            alive = state.alive,
            rivals = {},
        }, match)
        if survival then
            self.zone = rules.zone(state)
            self.centerGap = centerDistance(self.zone, position.index)
            self.revisitTicks = revisitTicks
            self.final = self.zone.left == self.zone.right
            self.outside = self:distance(position.index) > 0
        elseif state.phase == phase.reward then
            local portal = state.portal
            if
                portal
                and portal.kind == "next"
                and portal.dimension == position.dimension
                and portal.room == position.index
            then
                self.portal = {
                    id = "round:" .. state.round,
                    kind = "next",
                    x = portal.x,
                    y = portal.y,
                    contactWait = true,
                    contactRadius = portalClearance,
                    contactDelay = portalWait,
                    rewardTicks = rewardTicks,
                }
            end
        end
        return self
    end
    function match:distance(index)
        local zone = self.zone
        local x, y = index % rules.width, index // rules.width
        return math.max(0, zone.left - x, x - zone.right)
            + math.max(0, zone.top - y, y - zone.bottom)
    end
    function match:inward(index)
        return math.max(-1, math.min(1, self.centerGap - centerDistance(self.zone, index)))
    end
    -- Called only for a connected, living actor in the current room and dimension.
    function match:opponent(entry, actorPose)
        local player = entry.player
        if
            not self.survival
            or (self.alive & (1 << (entry.owner - 1))) == 0
            or player.Visible == false
        then
            return
        end
        local pose = actorPose and actorPose(player)
        if actorPose and not pose then
            return
        end
        self.rivals[hash(player)] = true
        return {
            id = "rival:" .. entry.owner .. ":" .. player.InitSeed,
            x = pose and pose.x or player.Position.X,
            y = pose and pose.y or player.Position.Y,
            vx = pose and pose.vx or player.Velocity.X * 60,
            vy = pose and pose.vy or player.Velocity.Y * 60,
            radius = math.max(4, player.Size),
            health = player:GetHearts() + player:GetSoulHearts(),
            threat = 2,
            rival = true,
            seat = entry.owner,
            attackable = true,
            contact = false,
        }
    end
    -- Remember one observation, never a live entity. A possible departure is
    -- inferred while the player is still visible, not from their next room.
    function match:sighting(obs, previous, nav)
        if not self.survival or self.outside or self.final then
            return
        end
        if not next(self.rivals) then
            if
                previous
                and obs.simulationTick >= previous.tick
                and obs.simulationTick - previous.tick < sightingTicks
                and (self.alive & previous.bit) ~= 0
            then
                return previous
            end
            return
        end
        local nearest, distance
        for _, enemy in ipairs(obs.enemies) do
            if enemy.rival then
                local d = nav.distance(enemy, obs.actor)
                if not distance or d < distance then
                    nearest, distance = enemy, d
                end
            end
        end
        local point = {
            x = nearest.x,
            y = nearest.y,
            tick = obs.simulationTick,
            bit = 1 << (nearest.seat - 1),
        }
        local step = obs.map.step
        for _, door in ipairs(obs.doors) do
            local dx, dy = door.x - nearest.x, door.y - nearest.y
            local across = math.abs(dx * door.dy - dy * door.dx)
            if
                not door.skip
                and door.open
                and not door.locked
                and across < step
                and nav.distance(nearest, door) < 2 * step
                and nearest.vx * door.dx + nearest.vy * door.dy > 0
            then
                point.slot, point.to = door.slot, door.to
                break
            end
        end
        return point
    end
    -- Prefer the center, then an adjacent tile outside obstacles and protected zones.
    function match:guard(obs, nav, plan)
        local map, actor = obs.map, obs.actor
        local cx, cy =
            map.x + (map.width - 1) * map.step / 2, map.y + (map.height - 1) * map.step / 2
        local best, cost
        for dx = -1, 1 do
            for dy = -1, 1 do
                local x, y = cx + dx * map.step, cy + dy * map.step
                local id = "guard:" .. dx .. ":" .. dy
                local rank = dx * dx + dy * dy
                if
                    (not cost or rank < cost)
                    and plan:available(id, obs.frame)
                    and nav.passable(map, x, y, actor.radius)
                then
                    best, cost = { x = x, y = y, id = id, task = "guard_circle" }, rank
                end
            end
        end
        if best and nav.distance(actor, best) > map.step * 0.75 then
            return best
        end
        return nil, "guard_circle"
    end
    -- Stop at the first actual player, including a second body of our own
    -- seat. Bound the search even for parent cycles in modded projectiles.
    local function hostile(self, e, seen)
        if not e then
            return
        end
        local id = hash(e)
        if e.Type == EntityType.ENTITY_PLAYER then
            return self.rivals[id] == true
        end
        if seen[id] or seen.count >= maxSources then
            return
        end
        seen[id], seen.count = true, seen.count + 1
        local familiar = e.Type == EntityType.ENTITY_FAMILIAR and e:ToFamiliar()
        local result = hostile(self, familiar and familiar.Player, seen)
        if result == nil then
            result = hostile(self, e.SpawnerEntity, seen)
        end
        if result == nil then
            result = hostile(self, e.Parent, seen)
        end
        return result
    end
    function match:threat(tear)
        return self.survival and tear.Visible ~= false and hostile(self, tear, { count = 0 })
    end
    return royale
end
