-- Draw seats and the final room on the free door graph after both Boss
-- encounters have been reserved. Routes are reused to protect supply paths.
local travelSlack = 3

local function balanced(pool, spawns, players, routes)
    -- Retain a random draw, but avoid placing the final room next to one
    -- player when an equally accessible room has much closer travel times.
    local spreads, best = {}, math.huge
    for _, index in ipairs(pool) do
        local near, far = math.huge, 0
        for seat = 1, players do
            local distance = routes[spawns[seat]].distances[index]
            if distance then
                near, far = math.min(near, distance), math.max(far, distance)
            end
        end
        spreads[index] = math.max(0, far - near)
        best = math.min(best, spreads[index])
    end
    local choices = {}
    for _, index in ipairs(pool) do
        if spreads[index] <= best + travelSlack then
            choices[#choices + 1] = index
        end
    end
    return choices
end

local function finalRooms(candidates, routes, reach, connections)
    local first, multiple = {}, {}
    for source in pairs(reach) do
        for _, target in ipairs(connections[source] or {}) do
            if target >= 0 and source ~= target then
                if first[target] and first[target] ~= source then
                    multiple[target] = true
                end
                first[target] = source
            end
        end
    end
    -- Prefer rooms reachable by all players, then non-spawn rooms and
    -- distinct approaches. Travel balance only breaks ties within this tier.
    local choices, away, open, best = {}, {}, {}, 0
    for _, index in ipairs(candidates) do
        local count = reach[index] or 0
        if count > best then
            choices, away, open, best = {}, {}, {}, count
        end
        if count == best then
            choices[#choices + 1] = index
            if not routes[index] then
                away[#away + 1] = index
                if multiple[index] then
                    open[#open + 1] = index
                end
            end
        end
    end
    return #open > 0 and open or #away > 0 and away or choices
end

-- The corner list is already shuffled. Break equal distances in that order,
-- so neither the host nor one diagonal always gets the same seat.
local function separatePair(spawns, routes)
    local left, right, best = 1, 2, -1
    for i, a in ipairs(spawns) do
        for j = i + 1, #spawns do
            local b = spawns[j]
            local there, back = routes[a].distances[b], routes[b].distances[a]
            if there and back and math.min(there, back) > best then
                left, right, best = i, j, math.min(there, back)
            end
        end
    end
    spawns[1], spawns[left] = spawns[left], spawns[1]
    spawns[2], spawns[right] = spawns[right], spawns[2]
end

-- A locked encounter may leave the starting room on a tiny island. Prefer
-- that area only when it fits the seats. Count mutually reachable ordinary
-- rooms, so a one-way exit cannot provide another usable spawn.
local function spawnArea(center, spawns, candidates, connections, routes, paths)
    local reached = paths(center).distances
    local complete = true
    for _, start in ipairs(spawns) do
        if not reached[start] or not routes[start].distances[center] then
            complete = false
            break
        end
    end
    if complete then
        return reached
    end
    local incoming, checked = {}, {}
    for source, doors in pairs(connections) do
        for _, target in ipairs(doors) do
            if target >= 0 then
                incoming[target] = incoming[target] or {}
                table.insert(incoming[target], source)
            end
        end
    end
    local function component(start, forward)
        local back = paths(start, incoming).distances
        local area, count = {}, 0
        for _, index in ipairs(candidates) do
            if forward[index] and back[index] and index ~= center then
                checked[index], area[index] = true, true
                count = count + 1
            end
        end
        return area, count
    end
    local best, size = component(center, reached)
    if size < #spawns then
        for _, index in ipairs(candidates) do
            if index ~= center and not checked[index] then
                local area, count = component(index, paths(index).distances)
                if count > size then
                    best, size = area, count
                end
            end
        end
    end
    return best
end

return function(layout, candidates, connections, rooms, deps)
    local rules, enums = deps.rules, deps.enums
    local function paths(start, edges)
        edges = edges or connections
        local distances, parents, queue = { [start] = 0 }, {}, { start }
        local head = 1
        while head <= #queue do
            local index = queue[head]
            head = head + 1
            for _, target in ipairs(edges[index] or {}) do
                local room = rooms[target]
                local kind = room and room.Data.Type
                if
                    distances[target] == nil
                    and (
                        kind == enums.room.ROOM_DEFAULT
                        or kind == enums.room.ROOM_TREASURE
                        or kind == enums.room.ROOM_SHOP
                    )
                then
                    distances[target], parents[target] = distances[index] + 1, index
                    queue[#queue + 1] = target
                end
            end
        end
        return { distances = distances, parents = parents }
    end
    local spawns, routes, reach = layout.spawns, {}, {}
    local players = layout.players or #spawns
    for _, start in ipairs(spawns) do
        routes[start] = paths(start)
    end
    if not layout.zones then
        -- A corner can be isolated by a secret room or a locked encounter.
        -- Substitute the closest unused ordinary room in the selected area.
        if rooms[rules.center] then
            local connected =
                spawnArea(rules.center, spawns, candidates, connections, routes, paths)
            local width = rules.width
            for seat, start in ipairs(spawns) do
                if not connected[start] then
                    local best, gap
                    for _, index in ipairs(candidates) do
                        if connected[index] and not routes[index] then
                            local d = math.abs(index % width - start % width)
                                + math.abs(index // width - start // width)
                            if not gap or d < gap then
                                best, gap = index, d
                            end
                        end
                    end
                    if best then
                        spawns[seat], routes[best], routes[start] = best, paths(best), nil
                    end
                end
            end
        end
        if players == 2 then
            separatePair(spawns, routes)
        end
        for seat = 1, players do
            for index in pairs(routes[spawns[seat]].distances) do
                reach[index] = (reach[index] or 0) + 1
            end
        end
        local pool = finalRooms(candidates, routes, reach, connections)
        layout.zones = rules.plan(balanced(pool, spawns, players, routes), deps.random)
    end
    return routes
end
