-- One seat's observation of the public challenge state. Neither the authoritative
-- portal's arming flags nor the positions of players in other rooms are needed.
return function(rules, view, hash)
    local royale, match = {}, {}
    match.__index = match
    local phase = rules.phase
    local portalClearance, portalWait = 30, rules.framesPerSecond + 1
    local rewardTicks = 4 * rules.framesPerSecond
    local maxSources = 8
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
            attackable = true,
            contact = false,
        }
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
