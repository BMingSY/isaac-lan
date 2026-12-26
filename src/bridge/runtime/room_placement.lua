-- Safe landing in the already-selected destination room.
return function(deps)
    local offsets = {
        { 0, 0 },
        { -1, -1 },
        { -1, 1 },
        { 1, -1 },
        { 1, 1 },
        { -1, 0 },
        { 1, 0 },
        { 0, -1 },
        { 0, 1 },
    }
    local NEAR_RADIUS = 80 -- Two grid cells from the player being joined.
    local function triggers(room, point)
        local grid = room:GetGridEntityFromPos(point)
        if not grid then
            return false
        end
        local kind, types = grid:GetType(), deps.gridTypes
        return kind == types.GRID_SPIKES
            or kind == types.GRID_SPIKES_ONOFF
            or kind == types.GRID_PRESSURE_PLATE
            or kind == types.GRID_TRAPDOOR
            or kind == types.GRID_STAIRS
            or kind == types.GRID_TELEPORTER
            or kind == types.GRID_ROCK_SPIKED
    end
    local function clear(room, player, point, flying, avoidTriggers)
        if not room:IsPositionInRoom(point, player.Size) then
            return false
        end
        local collision = deps.collision
        for _, offset in ipairs(offsets) do
            local sample =
                deps.vector(point.X + offset[1] * player.Size, point.Y + offset[2] * player.Size)
            if avoidTriggers and triggers(room, sample) then
                return false
            end
            local value = room:GetGridCollisionAtPos(sample)
            if
                value ~= collision.COLLISION_NONE
                and value ~= collision.COLLISION_WALL_EXCEPT_PLAYER
                and not (
                    flying
                    and (
                        value == collision.COLLISION_PIT
                        or value == collision.COLLISION_OBJECT
                        or value == collision.COLLISION_SOLID
                    )
                )
            then
                return false
            end
        end
        return true
    end
    local function reserve(list, position, size)
        list[#list + 1] = { x = position.X, y = position.Y, size = size }
    end
    local function overlaps(list, point, size)
        for _, other in ipairs(list) do
            local dx, dy = point.X - other.x, point.Y - other.y
            local clearance = size + other.size
            if dx * dx + dy * dy < clearance * clearance then
                return true
            end
        end
        return false
    end
    local function nearest(room, player, target, flying, landing)
        local best, distance = nil, math.huge
        local fallback, fallbackDistance = nil, math.huge
        for i = 0, room:GetGridSize() - 1 do
            local point = room:GetGridPosition(i)
            local dx, dy = point.X - target.X, point.Y - target.Y
            local score = dx * dx + dy * dy
            if
                score < distance
                and (not landing or score <= NEAR_RADIUS * NEAR_RADIUS)
                and clear(room, player, point, flying, landing ~= nil)
                and (not landing or not overlaps(landing.blocked, point, player.Size))
            then
                if not landing or not overlaps(landing.bodies, point, player.Size) then
                    best, distance = point, score
                elseif score < fallbackDistance then
                    -- Sharing safe ground is preferable to a hazard or a distant tile.
                    fallback, fallbackDistance = point, score
                end
            end
        end
        return best or fallback
    end
    local function commit(placements)
        for _, placement in ipairs(placements) do
            placement.player.Position = placement.position
            placement.player.Velocity = deps.vector(0, 0)
        end
    end
    -- Read the canonical roster before narrowing the view to one owner.
    -- Use actual positions so staggered arrivals and residents count equally.
    local function residents(slot)
        local positions = deps.native.rooms_positions()
        local here = positions[tostring(slot)]
        local bodies = {}
        local connected = deps.native.api_info().connected
        for _, actor in ipairs(deps.native.api_actors()) do
            local owner = actor.owner - 1
            local room = positions[tostring(owner)]
            if
                owner ~= slot
                and (connected & (1 << owner)) ~= 0
                and room
                and here
                and room.index == here.index
                and room.dimension == here.dimension
            then
                local player = deps.player(actor.index)
                reserve(bodies, player.Position, player.Size)
            end
        end
        return bodies
    end
    local function near(slot, target)
        local landing = { bodies = residents(slot), blocked = {} }
        local result
        if
            deps.native.api_with_owner(slot, function()
                local game = deps.game()
                local room, placements = game:GetRoom(), {}
                if not deps.canPlace(room) then
                    result = false
                    return
                end
                local types = deps.entityTypes
                for _, entity in ipairs(deps.entities()) do
                    if
                        (
                            entity.Type == types.ENTITY_PICKUP
                            or entity.Type == types.ENTITY_BOMBDROP
                            or entity.Type == types.ENTITY_FIREPLACE
                            or entity:IsActiveEnemy(false)
                        ) and not entity:IsDead()
                    then
                        reserve(landing.blocked, entity.Position, entity.Size)
                    end
                end
                local origin = deps.vector(target.x, target.y)
                for body = 0, game:GetNumPlayers() - 1 do
                    local player = deps.player(body)
                    local flying = player.CanFly or player:IsCoopGhost()
                    local best = nearest(room, player, origin, flying, landing)
                    if not best then
                        result = false
                        return
                    end
                    reserve(landing.bodies, best, player.Size)
                    placements[#placements + 1] = { player = player, position = best }
                end
                commit(placements)
                result = true
            end)
        then
            return result
        end
    end
    local function arrive(door)
        if door == nil or door >= 0 then
            return true
        end
        local game, placements = deps.game(), {}
        local room = game:GetRoom()
        if deps.canPlace and not deps.canPlace(room) then
            return true
        end
        -- This scope contains only the arriving owner's bodies. A resident may
        -- fly above a rock, so copying their position is not sufficient.
        for body = 0, game:GetNumPlayers() - 1 do
            local player = deps.player(body)
            local flying = player.CanFly or player:IsCoopGhost()
            if not clear(room, player, player.Position, flying) then
                local point = nearest(room, player, player.Position, flying)
                if not point then
                    return false
                end
                placements[#placements + 1] = { player = player, position = point }
            end
        end
        commit(placements)
        return true
    end
    return { near = near, arrive = arrive }
end
