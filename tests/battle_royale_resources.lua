local root = assert(arg[1])
local rules = dofile(root .. "/src/bridge/compat/challenges/battle_royale_rules.lua")
local locations = dofile(root .. "/src/bridge/compat/challenges/battle_royale_locations.lua")
local factory = dofile(root .. "/src/bridge/compat/challenges/battle_royale_resources.lua")
local enums = {
    room = {
        ROOM_DEFAULT = 1,
        ROOM_SHOP = 2,
        ROOM_TREASURE = 4,
        ROOM_BOSS = 5,
        ROOM_ARCADE = 9,
        ROOM_LIBRARY = 12,
    },
    shape = { ROOMSHAPE_1x1 = 1 },
}
local targets = { [4] = 16, [2] = 8, [12] = 4, [9] = 4 }
for seed = 1, 16 do
    local rng = seed
    local function random(low, high)
        if not high then
            low, high = 1, low
        end
        rng = (rng * 48271) % 2147483647
        return low + rng % (high - low + 1)
    end
    local rooms, candidates, original, changes = {}, {}, {}, 0
    for index = 0, 168 do
        rooms[index] = {
            GridIndex = index,
            SafeGridIndex = index,
            VisitedCount = index == 84 and 1 or 0,
            Data = { Type = 1, Shape = 1 },
        }
    end
    rooms[100].Data.Type, rooms[101].Data.Type = 5, 5
    local layout = {
        boss = 100,
        finalBoss = 101,
        spawns = { 0, 12, 156, 168 },
        players = 2 + (seed - 1) % 7,
    }
    for _, index in ipairs({ 6, 162, 78, 90 }) do
        if #layout.spawns < layout.players then
            layout.spawns[#layout.spawns + 1] = index
        end
    end
    local protected = { [84] = true, [100] = true, [101] = true }
    for _, index in ipairs(layout.spawns) do
        protected[index] = true
    end
    for index, kind in pairs({ [20] = 4, [30] = 4, [40] = 2, [50] = 12, [60] = 9 }) do
        if not protected[index] then
            rooms[index].Data.Type, original[index] = kind, kind
        end
    end
    for index = 0, 168 do
        if rooms[index].Data.Type == enums.room.ROOM_DEFAULT then
            candidates[#candidates + 1] = index
        end
    end
    local function neighbors(index)
        local result = {}
        for _, delta in ipairs({ { -1, 0 }, { 0, -1 }, { 1, 0 }, { 0, 1 } }) do
            local x, y = index % 13 + delta[1], index // 13 + delta[2]
            if x >= 0 and x < 13 and y >= 0 and y < 13 then
                result[#result + 1] = y * 13 + x
            end
        end
        return result
    end
    local populate = factory({
        locations = locations,
        rules = rules,
        enums = enums,
        random = random,
        native = {
            room_connections = neighbors,
            room_special_template = function(index, kind, variant, value)
                assert(
                    not protected[index] and not original[index] and rooms[index].VisitedCount == 0
                )
                assert(
                    rooms[index].Data.Type == 1 and targets[kind] and variant == -1 and value > 0
                )
                -- Failed template selection leaves the original room intact.
                if index == 13 then
                    return false
                end
                rooms[index].Data.Type = kind
                changes = changes + 1
                return true
            end,
        },
    })
    local level = {
        GetRoomByIdx = function(_, index)
            return rooms[index]
        end,
    }
    populate(level, layout, candidates)
    local finalRoom = layout.zones[#rules.zoneSizes]
    if layout.players == 2 then
        assert(layout.spawns[1] + layout.spawns[2] == 168, "Adjacent corners drawn in a duel")
    end
    for _, start in ipairs(layout.spawns) do
        assert(start ~= finalRoom, "Picked a spawn despite available alternatives")
    end
    local totals, inside = {}, {}
    local bounds = rules.bounds(layout.zones, 2)
    for index, room in pairs(rooms) do
        local kind = room.Data.Type
        totals[kind] = (totals[kind] or 0) + 1
        if
            index % 13 >= bounds.left
            and index % 13 <= bounds.right
            and index // 13 >= bounds.top
            and index // 13 <= bounds.bottom
        then
            inside[kind] = (inside[kind] or 0) + 1
        end
    end
    for kind, target in pairs(targets) do
        assert(
            totals[kind] == target and inside[kind] >= target // 2,
            "Resource quota or first-circle supply missing"
        )
    end
    for index, kind in pairs(original) do
        assert(rooms[index].Data.Type == kind)
    end
    assert(rooms[layout.zones[4]].Data.Type == 1 and rooms[84].Data.Type == 1)
    for seat, start in ipairs(layout.spawns) do
        local frontier, seen, found = { start }, { [start] = true }, false
        local distance = 0
        while #frontier > 0 do
            distance = distance + 1
            local nextLayer = {}
            for _, index in ipairs(frontier) do
                for _, target in ipairs(neighbors(index)) do
                    local kind = rooms[target].Data.Type
                    if not seen[target] then
                        if kind == 1 or kind == 2 or kind == 4 then
                            seen[target] = true
                            found = found or (kind == 4 and distance <= 3)
                            nextLayer[#nextLayer + 1] = target
                        end
                    end
                end
            end
            frontier = nextLayer
        end
        if seat <= layout.players then
            assert(seen[finalRoom], "An occupied spawn lost its free route to the final room")
        end
        assert(found, "A spawn lacks a free route to a nearby treasure room")
    end
    local before, order = changes, table.concat(layout.spawns, ",")
    populate(level, layout)
    assert(changes == before, "Repeated planning must not add more resources")
    assert(
        layout.zones[#rules.zoneSizes] == finalRoom and table.concat(layout.spawns, ",") == order
    )
end
-- A corridor joins the two occupied starts. The two unused starts are
-- behind the locked boss. Room 14 has two door slots from the same room.
local function corridor(candidates, players)
    local edges = {
        [0] = { 1 },
        [1] = { 0, 2, 14, 14 },
        [2] = { 1, 3 },
        [3] = { 2, 4 },
        [4] = { 3, 5 },
        [5] = { 4, 6 },
        [6] = { 5, 7 },
        [7] = { 6, 8 },
        [8] = { 7, 9 },
        [9] = { 8, 10 },
        [10] = { 9 },
        [14] = { 1 },
    }
    local rooms = {}
    for index in pairs(edges) do
        rooms[index] = {
            SafeGridIndex = index,
            VisitedCount = 0,
            Data = {
                Type = index == 7 and enums.room.ROOM_BOSS or enums.room.ROOM_DEFAULT,
                Shape = 1,
            },
        }
    end
    local level = {
        GetRoomByIdx = function(_, index)
            return rooms[index]
        end,
    }
    local function random(low, high)
        return high and low or 1
    end
    local layout = {
        players = players,
        spawns = { 0, 6, 8, 10 },
        boss = 7,
        finalBoss = 101,
    }
    local populate = factory({
        locations = locations,
        rules = rules,
        enums = enums,
        random = random,
        native = {
            room_connections = function(index)
                return edges[index]
            end,
            room_special_template = function(index, kind)
                -- Only toll rooms fit here. Neither can replace the only free
                -- approach from an occupied spawn to the final room.
                if kind ~= enums.room.ROOM_LIBRARY and kind ~= enums.room.ROOM_ARCADE then
                    return false
                end
                rooms[index].Data.Type = kind
                return true
            end,
        },
    })
    populate(level, layout, candidates)
    return layout.zones[#rules.zoneSizes], rooms
end
local final, corridorRooms = corridor({ 9, 0, 14, 3 }, 2)
assert(final == 3, "Chose a disconnected, occupied or single-entrance final room")
for index = 0, 6 do
    assert(corridorRooms[index].Data.Type == enums.room.ROOM_DEFAULT, "Toll cut the path")
end
assert(corridorRooms[14].Data.Type == enums.room.ROOM_LIBRARY)
assert(corridor({ 9, 0, 14 }, 2) == 14, "Should prefer a reachable non-spawn room")
assert(corridor({ 9, 0 }, 3) == 0, "Count actual players on disconnected maps")
assert(corridor({ 9 }, 2) == 9, "Sparse floor must still draw a final room")
assert(corridor({ 1, 3 }, 2) == 3, "Ignored a four-door starting advantage")
assert(corridor({ 2, 3 }, 2) == 2, "Balanced rooms should remain eligible for a random draw")

-- A side branch points away from the center and has no way back. Do not
-- replace the isolated spawn with this closer but one-way dead end.
do
    local edges = {
        [0] = {},
        [1] = {},
        [2] = { 15 },
        [15] = { 1, 2, 84 },
        [84] = { 15, 85, 97 },
        [85] = { 84, 86 },
        [86] = { 85 },
        [97] = { 84 },
    }
    local rooms = {}
    for index in pairs(edges) do
        rooms[index] = { Data = { Type = enums.room.ROOM_DEFAULT } }
    end
    local layout = { spawns = { 0, 15, 86, 97 }, players = 2 }
    local routes = locations(layout, { 1, 2, 15, 84, 85, 86, 97 }, edges, rooms, {
        rules = rules,
        enums = enums,
        random = function(low)
            return low
        end,
    })
    assert(layout.spawns[1] == 2 and layout.spawns[2] == 86, "Failed to separate actual seats")
    assert(routes[2].distances[86] == 4 and not routes[0], "Kept obsolete supply paths")
    local final = layout.zones[#rules.zoneSizes]
    assert(routes[2].distances[final] and routes[86].distances[final])
end
-- The only doors out of the starting room lead to the two reserved bosses.
-- A small side branch and a one-way exit do not fit all eight contestants.
do
    local edges = { [84] = { 83, 85 }, [83] = { 84 }, [85] = { 84 }, [0] = { 1 }, [1] = { 0 } }
    local candidates = { 0, 1, 2, 84 }
    edges[2] = {}
    for index = 13, 23 do
        candidates[#candidates + 1] = index
        edges[index] = {}
        if index > 13 then
            table.insert(edges[index], index - 1)
            table.insert(edges[index - 1], index)
        end
    end
    table.insert(edges[15], 2)
    local rooms = {}
    for index in pairs(edges) do
        local boss = index == 83 or index == 85
        rooms[index] =
            { Data = { Type = boss and enums.room.ROOM_BOSS or enums.room.ROOM_DEFAULT } }
    end
    local layout = { spawns = { 0, 1, 2, 13, 14, 16, 22, 23 }, players = 8 }
    local routes = locations(layout, candidates, edges, rooms, {
        rules = rules,
        enums = enums,
        random = function(low)
            return low
        end,
    })
    local target = layout.zones[#rules.zoneSizes]
    local seen = {}
    for _, start in ipairs(layout.spawns) do
        assert(not seen[start] and start >= 13 and start <= 23, "Stranded or overlapping spawn")
        assert(routes[start].distances[target], "Final room not reachable from surviving area")
        seen[start] = true
    end
    assert(not seen[target] and not routes[0] and not routes[1] and not routes[2])
end
print("PASS resource quotas, native rooms, safe routes, random circles and repeated planning")
