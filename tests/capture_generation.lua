local root = assert(arg[1])
local factory =
    dofile(root .. "/src/bridge/sync/capture.lua")(dofile(root .. "/src/bridge/sync/fields.lua"))
local codec = dofile(root .. "/src/bridge/sync/codec.lua")
local schema = dofile(root .. "/src/bridge/sync/world_schema.lua")
local epoch, revision, calls = 1, 1, {}
local catalogs = {}
local currentRoom = { index = 84, dimension = 0 }
local connected, playerCount = 7, 3
local function count(name)
    calls[name] = (calls[name] or 0) + 1
end
local positions = {
    ["0"] = { index = 84, dimension = 0 },
    ["1"] = { index = 84, dimension = 0 },
    ["2"] = { index = 85, dimension = 1 },
}
local players = {}
for index = 0, 3 do
    players[index] = {
        ControllerIndex = index + 1,
        Position = { X = index * 10, Y = 20 },
        GetSprite = function()
            return index
        end,
        GetBabySkin = function()
            return -1
        end,
    }
end
local descriptor = {
    SafeGridIndex = 84,
    ListIndex = 0,
    Data = true,
    DisplayFlags = 1,
    VisitedCount = 1,
    Clear = false,
    ClearCount = 0,
    Flags = 0,
}
local level = {
    GetStage = function()
        return revision
    end,
    GetStageType = function()
        return 0
    end,
    GetRooms = function()
        count("map")
        return {
            Size = 1,
            Get = function()
                return descriptor
            end,
        }
    end,
    GetRoomByIdx = function()
        return descriptor
    end,
}
local function shared(name)
    return {
        capture = function()
            count(name)
            return revision
        end,
    }
end
local deps = {
    encode = _IsaacLanCodec and _IsaacLanCodec.state_encode or codec.encode,
    schema = schema,
    game = function()
        return {
            GetLevel = function()
                return level
            end,
            GetNumPlayers = function()
                return playerCount
            end,
            GetFrameCount = function()
                return revision * 2
            end,
        }
    end,
    player = function(index)
        return assert(players[index])
    end,
    entity = function(player, full)
        if full ~= false then
            local ownerRoom = positions[tostring(player.ControllerIndex - 1)]
            assert(
                currentRoom.index == ownerRoom.index
                    and currentRoom.dimension == ownerRoom.dimension,
                "Actor links were resolved against another room's entity indices"
            )
        end
        count("entity")
        return { player.ControllerIndex, full == nil, revision }
    end,
    inventory = function(player, catalog)
        count("inventory")
        assert(type(catalog) == "table")
        catalogs[#catalogs + 1] = catalog
        return { player.ControllerIndex, revision }
    end,
    sprite = function(value)
        return { value }
    end,
    poop = shared("poop"),
    craftingBag = shared("bag"),
    temporaryEffects = {
        capture = function()
            count("effects")
            return { revision, revision + 1, 0 }
        end,
    },
    curses = shared("curses"),
    greed = shared("greed"),
    deals = shared("deals"),
    pills = shared("pills"),
    glitched = shared("glitched"),
    reconcileShared = function()
        count("reconcile")
    end,
    audio = {
        capture = function(slot)
            count("audio:" .. slot)
            return "sound:" .. slot
        end,
    },
    items = {
        capture = function(slot)
            count("items:" .. slot)
            return { slot }
        end,
    },
    roomFactory = function()
        count("room-cache")
        return function(_, _, _, at)
            return { at.dimension, at.index, revision }
        end
    end,
    native = {
        max_players = dofile(root .. "/src/bridge/core/party.lua").capacity,
        player_owner = function(p)
            return p.ControllerIndex
        end,
        rooms_with_player = function(slot, callback)
            local previous = currentRoom
            currentRoom = assert(positions[tostring(slot)])
            callback()
            currentRoom = previous
            return true
        end,
        net_floor_epoch = function()
            return epoch
        end,
        rooms_positions = function()
            count("positions")
            return positions
        end,
        rooms_heads = function()
            count("heads")
            return { ["0"] = 0, ["1"] = 1, ["2"] = 2, ["3"] = 3 }
        end,
        actor_sprites = function(index)
            return { index }
        end,
        actor_pose = function()
            return "pose"
        end,
        rooms_connected = function()
            count("connected")
            return connected
        end,
        map_pickups = function()
            count("pickups")
            return "pickups:" .. revision
        end,
        room_layout = function()
            count("layout")
            return "layout:" .. revision
        end,
        net_progress = function()
            count("progress")
            return "progress:" .. revision
        end,
        presentation_events = function(slot)
            count("events:" .. slot)
            return "events:" .. slot
        end,
    },
}
local capture = factory(deps)
local function view(slot, tick)
    local bytes = capture.capture(slot, tick)
    local result = schema.unpack(codec.decode(bytes), tick)
    assert(codec.encode(schema.pack(result)) == bytes, "Cached fragments changed wire encoding")
    return result, bytes
end
local first = view(0, 10)
assert(calls.entity == 3, "Visible actors were captured twice for one view")
local second = view(1, 10)
local third = view(2, 10)
assert(catalogs[1] == catalogs[2] and catalogs[2] == catalogs[3])
for _, name in ipairs({
    "map",
    "positions",
    "heads",
    "connected",
    "pickups",
    "layout",
    "progress",
    "curses",
    "greed",
    "deals",
    "pills",
    "glitched",
    "reconcile",
}) do
    assert(calls[name] == 1, name .. " was recaptured for another peer")
end
assert(calls.inventory == 3 and calls.poop == 3 and calls.bag == 3 and calls.effects == 3)
assert(table.concat(first.actors[1][9], ",") == "1,2,0")
assert(codec.encode(first.actors[1][9]) == codec.encode(third.actors[1][9]))
assert(calls.entity == 6, "Base/visual actor tuples were not reused across views")
for slot = 0, 2 do
    assert(
        calls["audio:" .. slot] == 1
            and calls["events:" .. slot] == 1
            and calls["items:" .. slot] == 1
    )
end
assert(codec.encode(first.map) == codec.encode(second.map))
assert(first.actors[1][3][2] and not third.actors[1][3][2])
assert(not first.actors[3][3][2] and third.actors[3][3][2])
assert(first.room[2] == 84 and third.room[2] == 85)
assert(first.sound ~= second.sound and second.presentation ~= third.presentation)
-- The bytes must equal a fresh capture while the world is stable.
for slot = 0, 2 do
    local _, bytes = view(slot, 10)
    assert(factory(deps).capture(slot, 10) == bytes)
end
-- Same generation remains frozen; the next tick, floor epoch and explicit
-- new-run reset each invalidate common and actor caches independently.
revision = 2
assert(view(0, 10).stage == 1)
assert(view(0, 11).stage == 2)
local nextCatalog = catalogs[#catalogs]
assert(nextCatalog ~= catalogs[1], "Next tick reused a stale collectible catalog")
epoch, revision = 2, 3
local floorView = view(0, 11)
assert(catalogs[#catalogs] ~= nextCatalog, "New floor reused a collectible catalog")
assert(floorView.epoch == 2 and floorView.stage == 3 and floorView.actors[1][4][2] == 3)
revision = 4
local priorCatalog = catalogs[#catalogs]
capture.reset()
local resetView = view(0, 11)
assert(catalogs[#catalogs] ~= priorCatalog, "New session reused a collectible catalog")
assert(resetView.stage == 4 and resetView.map[1][8] == "pickups:4")
assert(first.stage == 1 and first.map[1][8] == "pickups:1", "New generation mutated an old view")
local Map = dofile(root .. "/src/bridge/sync/fields.lua").map
-- Occupied off-map rooms have no Level:GetRooms entry, but every peer needs
-- their descriptor before reconciling the remote player's inventory.
positions["0"], positions["1"] = { index = -4, dimension = 0 }, { index = -4, dimension = 0 }
local specialView = view(2, 12)
assert(#specialView.map == 2 and specialView.map[2][Map.index] == -4)
assert(specialView.map[2][Map.layout] and specialView.map[2][Map.dimension] == 0)
positions["0"], positions["1"] = { index = 84, dimension = 0 }, { index = 84, dimension = 0 }
assert(#view(2, 13).map == 1, "Unoccupied special-room metadata leaked into a new capture")
deps.modStates = function()
    count("modStates")
    return { { "fixture:resource", 1, "run", { { "", tostring(revision) } } } }
end
deps.challenge = function()
    count("challenge")
    return { 1003, 1, { revision } }
end
deps.projectMap = function(map, slot)
    local projected = {}
    for _, entry in ipairs(map) do
        local own = { table.unpack(entry) }
        own[Map.display], own[Map.visited] = slot == 0 and 7 or 0, slot == 0 and 1 or 0
        projected[#projected + 1] = own
    end
    return projected
end
capture = factory(deps)
local own, peer = view(0, 12), view(1, 12)
assert(
    calls.modStates == 1
        and own.modStates[1][4][1][2] == tostring(revision)
        and peer.modStates[1][4][1][2] == tostring(revision)
)
assert(calls.challenge == 1 and own.challenge[1] == 1003 and peer.challenge[3][1] == revision)
assert(own.map[1][Map.display] == 7 and peer.map[1][Map.display] == 0)
assert(own.map[1][Map.visited] == 1 and peer.map[1][Map.visited] == 0)
assert(descriptor.DisplayFlags == 1 and descriptor.VisitedCount == 1)
assert(
    own.map[1][Map.layout] == peer.map[1][Map.layout],
    "Personal discovery changed shared layout"
)
print("PASS common capture reuse, per-peer projections, wire equivalence and invalidation")

-- Exercise the production transfer path, including the split between realtime
-- and stable fields. Compare every cached view with a fresh complete capture.
local fields = dofile(root .. "/src/bridge/sync/fields.lua")
local layers = dofile(root .. "/src/bridge/sync/layers.lua")(fields)
deps.layers = layers
deps.combatFrame = dofile(root .. "/src/bridge/sync/combat_frame.lua")(
    fields,
    dofile(root .. "/tests/fixtures/game_enums.lua").EntityType
)
deps.inventory = function(player)
    local value = {
        player.ControllerIndex,
        { { 1, revision } },
        { { 0, 0 } },
        {},
        {},
        { revision, 0 },
    }
    for i = fields.inventory.cards, fields.inventory.smeltedTrinkets do
        value[i] = false
    end
    return value
end
deps.roomFactory = function()
    local rooms, atTick, atEpoch = {}
    return function(_, tick, floorEpoch, at)
        if atTick ~= tick or atEpoch ~= floorEpoch then
            rooms, atTick, atEpoch = {}, tick, floorEpoch
        end
        local key = at.dimension .. ":" .. at.index
        rooms[key] = rooms[key]
            or { true, revision, { { revision } }, {}, "music", key, false, { 0, 0 }, "rails" }
        return rooms[key]
    end
end
playerCount, connected = 4, 15
positions["2"] = { index = 84, dimension = 0 }
positions["3"] = { index = 84, dimension = 0 }
local transfer = factory(deps)
local transferEntityReads = 0
local function transferView(slot, tick)
    local beforeAudio, beforeEvents = calls["audio:" .. slot] or 0, calls["events:" .. slot] or 0
    local beforeEntities = calls.entity
    local realtime, stable = transfer.capture(slot, tick, true)
    transferEntityReads = transferEntityReads + calls.entity - beforeEntities
    assert(
        calls["audio:" .. slot] == beforeAudio + 1 and calls["events:" .. slot] == beforeEvents + 1
    )
    local value = layers.join(schema.unpack(codec.decode(realtime), tick), codec.decode(stable))
    local complete = codec.encode(schema.pack(value))
    assert(
        complete == factory(deps).capture(slot, tick),
        "Layered cache changed authoritative bytes"
    )
    return value, complete
end
revision = 5
local saved, savedBytes
for slot = 1, 3 do
    local value, bytes = transferView(slot, 20)
    assert(value.sound == "sound:" .. slot and value.presentation == "events:" .. slot)
    saved, savedBytes = value, bytes
end
assert(transferEntityReads == 4, "Same-room captures performed redundant entity reads")
assert(transferView(3, 20).actors[1][fields.actor.inventory][fields.inventory.items][1][2] == 5)
-- A room index in another dimension is a different view. Keep same-room and
-- split-room recipients together to detect accidental cross-view fragments.
revision = 6
positions["2"] = { index = 84, dimension = 1 }
for slot = 1, 3 do
    local value = transferView(slot, 21)
    assert(value.room[fields.room.layout] == (slot == 2 and "1:84" or "0:84"))
    assert(value.actors[1][fields.actor.entity][2] == (slot ~= 2))
end
assert(codec.encode(schema.pack(saved)) == savedBytes, "Later captures mutated a prior view")
-- Disconnects leave no second recipient, even if its old room is still listed.
connected, revision = 3, 7
assert(transferView(1, 22).connected == 3)
epoch, revision = epoch + 1, 8
assert(transferView(1, 22).epoch == epoch)
revision = 9
transfer.reset()
assert(transferView(1, 22).actors[1][fields.actor.inventory][fields.inventory.items][1][2] == 9)
print("PASS layered transfer bytes, peer events, same/split rooms, disconnect, epoch and reset")

-- Stable map records retain their encoded fragments across ticks while every
-- descriptor and native layout remains live. New epochs and resets drop them.
local records = {}
deps.projectMap = function(map)
    records[#records + 1] = map[1]
    return map
end
local mapCapture = factory(deps)
mapCapture.capture(1, 40)
mapCapture.capture(1, 41)
assert(records[1] == records[2], "Unchanged map record lost value reuse")
local originalMap = codec.encode(records[1])
descriptor.DisplayFlags = descriptor.DisplayFlags + 1
mapCapture.capture(1, 42)
assert(records[3] ~= records[2], "Live map mutation reused an obsolete record")
assert(codec.encode(records[1]) == originalMap, "Map reuse mutated a prior snapshot")
epoch = epoch + 1
mapCapture.capture(1, 42)
assert(records[4] ~= records[3], "New floor retained prior map identities")
mapCapture.reset()
mapCapture.capture(1, 42)
assert(records[5] ~= records[4], "New session retained prior map identities")
print("PASS live map reads and immutable record/fragment reuse")

local gridValues = { { 1, 2, 0, 0, 1, 0, { "rock", 0 }, 1, false } }
deps.roomFactory = function()
    return function()
        return { true, revision, {}, gridValues, "music", "layout", false, { 0, 0 }, "rails" }
    end
end
local originalEncode, fragments = deps.encode, {}
deps.encode = function(value, memo)
    fragments[#fragments + 1] = memo[gridValues]
    return originalEncode(value, memo)
end
local gridCapture = factory(deps)
local function gridView(tick)
    local bytes = gridCapture.capture(1, tick)
    assert(codec.encode(codec.decode(bytes)) == bytes, "Grid fragments changed wire bytes")
end
gridView(60)
gridView(61)
assert(fragments[1] == false and type(fragments[2]) == "table", "Grid fragment was not reused")
gridValues = { { 1, 2, 0, 1, 0, 0, { "broken", 0 }, 1, false } }
gridView(62)
assert(fragments[3] == false, "Changed grid retained obsolete encoded bytes")
epoch = epoch + 1
gridView(63)
assert(fragments[4] == false, "Floor change retained a grid fragment")
gridCapture.reset()
gridView(64)
assert(fragments[5] == false, "Session reset retained a grid fragment")
print("PASS unchanged grid fragments, live mutations and generation cleanup")
