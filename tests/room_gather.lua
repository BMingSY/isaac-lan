local root = assert(arg[1])
local types = dofile(root .. "/tests/fixtures/game_enums.lua").RoomType
local firstRoomFlag = 1 << 5
local roomOptions = dofile(root .. "/tests/fixtures/room_options.lua")(types)
local allGatherFlag = roomOptions[4].flag
local gatherFlag = allGatherFlag & ~firstRoomFlag
local function roomFlag(kind)
    return firstRoomFlag << (kind - types.ROOM_DEFAULT)
end
local info = {
    active = 1,
    authority = 1,
    ready = 1,
    runId = "run",
    worldEpoch = 1,
    roomOptions = gatherFlag,
    players = 4,
    connected = 15,
    nowMs = 0,
}
local positions, kinds, queued, moves, cancelled, refused = {}, {}, {}, {}, {}, {}
local scope, unavailable
local actors, placements = {}, {}
local function vector(x, y)
    return { X = x, Y = y }
end
local function enter(slot, index, kind, dimension)
    positions[tostring(slot)] = { index = index, dimension = dimension or 0 }
    kinds[slot] = kind or types.ROOM_DEFAULT
end
local roster = {}
local native = {
    api_actors = function()
        roster = {}
        local result = {}
        for slot = 0, info.players - 1 do
            for _, body in ipairs(actors[slot]) do
                result[#result + 1] = { owner = slot + 1, index = #roster }
                roster[#roster + 1] = body
            end
        end
        return result
    end,
    api_info = function()
        return info
    end,
    net_room_options = function()
        return {
            { key = "lootRoll", flag = 4 },
            { key = "sharedClearCharge", flag = 2 },
            { key = "autoTeleport", flag = allGatherFlag, firstRoomFlag = firstRoomFlag },
        }
    end,
    rooms_positions = function()
        return positions
    end,
    api_with_owner = function(slot, fn)
        assert(not scope, "Nested room scope")
        if slot == unavailable then
            return false
        end
        scope = slot
        fn()
        scope = nil
        return true
    end,
    rooms_teleport = function(slot, index, dimension)
        assert(not scope, "Gather must queue after leaving the room scope")
        assert((info.connected & (1 << slot)) ~= 0, "Disconnected player moved")
        if refused[slot] then
            return false
        end
        local move = { slot = slot, index = index, dimension = dimension }
        moves[#moves + 1] = move
        queued[slot] = queued[slot] or move
        return true
    end,
    api_cancel_move = function(slot, index, dimension)
        cancelled[#cancelled + 1] = slot
        local move = queued[slot]
        if move and move.index == index and move.dimension == dimension then
            queued[slot] = nil
        end
    end,
}
local function game()
    assert(scope ~= nil)
    return {
        GetNumPlayers = function()
            return #actors[scope]
        end,
        GetRoom = function()
            return {
                GetType = function()
                    return kinds[scope]
                end,
                GetGridSize = function()
                    return 50
                end,
                GetGridPosition = function(_, index)
                    return vector(40 + index % 10 * 40, 40 + (index // 10) * 40)
                end,
                IsPositionInRoom = function(_, point, radius)
                    return point.X - radius >= 20 and point.X + radius <= 420
                end,
                GetGridEntityFromPos = function() end,
                GetGridCollisionAtPos = function()
                    return 0
                end,
            }
        end,
    }
end
local function player(index)
    return scope and actors[scope][index + 1] or roster[index + 1]
end
local placeNear = dofile(root .. "/src/bridge/runtime/room_placement.lua")({
    native = native,
    game = game,
    player = player,
    vector = vector,
    canPlace = dofile(root .. "/src/bridge/compat/routes/crawlspace.lua")(
        nil,
        nil,
        types.ROOM_DUNGEON
    ).gridPlacement,
    entities = function()
        return {}
    end,
    collision = { COLLISION_NONE = 0 },
}).near
local gather = dofile(root .. "/src/bridge/compat/rules/room_gather.lua")({
    native = native,
    roomTypes = types,
    game = game,
    player = player,
    placeNear = function(slot, target)
        placements[#placements + 1] = slot
        return placeNear(slot, target)
    end,
})
local unused = {
    reset = function() end,
    step = function()
        error("Unselected rule ran")
    end,
}
local allowed = true
local rules = dofile(root .. "/src/bridge/runtime/room_rules.lua")({
    native = native,
    allow = function(key)
        assert(key == "autoTeleport")
        return allowed
    end,
    allocation = unused,
    charge = unused,
    gather = gather,
})
local function setup(options, count)
    allowed = true
    rules.reset()
    positions, kinds, queued, moves, cancelled, refused = {}, {}, {}, {}, {}, {}
    actors, placements = {}, {}
    unavailable = nil
    info.players = count or 4
    info.active, info.authority, info.ready, info.connected = 1, 1, 1, (1 << info.players) - 1
    info.roomOptions = options == nil and gatherFlag or options
    for slot = 0, info.players - 1 do
        enter(slot, 84)
        actors[slot] = {
            {
                Position = vector(40 + slot * 80, 120),
                Size = 10,
                IsCoopGhost = function(self)
                    return self.ghost == true
                end,
            },
        }
    end
    rules.step()
end
local function arrive(slot, kind)
    local move = assert(queued[slot], "Missing native request")
    enter(slot, move.index, kind, move.dimension)
    queued[slot] = nil
end
local function complete(kind)
    for slot = 0, info.players - 1 do
        if queued[slot] then
            arrive(slot, kind)
        end
    end
    rules.step()
end
local function starts(owner, index, kind, dimension)
    enter(owner, index, kind, dimension)
    rules.step()
end

local function checkSpacing(owner)
    local leader, seen = actors[owner][1].Position, {}
    for slot = 0, info.players - 1 do
        for _, body in ipairs(actors[slot]) do
            local point = body.Position
            assert((point.X - leader.X) ^ 2 + (point.Y - leader.Y) ^ 2 <= 80 ^ 2, "Distant landing")
            for _, prior in ipairs(seen) do
                local other = prior.Position
                assert(
                    (point.X - other.X) ^ 2 + (point.Y - other.Y) ^ 2
                        >= (body.Size + prior.Size) ^ 2,
                    "Player overlap"
                )
            end
            seen[#seen + 1] = body
        end
    end
end
for count = 2, 8 do
    for owner = 0, count - 1 do
        for _, staggered in ipairs({ false, true }) do
            setup(allGatherFlag, count)
            for slot = 0, count - 1 do
                actors[slot][1].Position = vector(200, 120)
            end
            starts(owner, 85, types.ROOM_BOSS)
            if staggered then
                for slot = count - 1, 0, -1 do
                    if slot ~= owner then
                        arrive(slot, types.ROOM_BOSS)
                        rules.step()
                    end
                end
            else
                complete(types.ROOM_BOSS)
            end
            assert(#placements == count - 1 and not next(queued))
            checkSpacing(owner)
        end
    end
end

-- Every original special type, including off-map deals/errors and ultra secret.
for kind = types.ROOM_SHOP, types.ROOM_ULTRASECRET do
    if (roomFlag(kind) & allGatherFlag) ~= 0 then
        setup()
        local index = kind == types.ROOM_ERROR and -2
            or (kind == types.ROOM_ANGEL or kind == types.ROOM_DEVIL) and -1
            or 85
        starts(2, index, kind)
        assert(#moves == 3 and not queued[2])
        for _, move in ipairs(moves) do
            assert(move.index == index and move.dimension == 0)
        end
        rules.step() -- action-step and post-frame observe the same commit
        assert(#moves == 3, "Duplicate observation repeated the gather")
        complete(kind)
        rules.step()
        enter(0, 84) -- Free to leave while teammates remain in the special room.
        rules.step()
        assert(#moves == 3 and not next(queued), "Gather arrivals tethered a leaving player")
        starts(0, index, kind)
        assert(#moves == 3, "Players already together were teleported again")
        enter(0, 84)
        enter(1, 84)
        rules.step()
        starts(1, index, kind)
        assert(#moves == 4 and queued[0], "Re-entering did not gather again")
    end
end

setup()
starts(1, 85, types.ROOM_DEFAULT) -- Includes ordinary red rooms.
starts(1, 86, 0)
starts(1, 87, types.ROOM_ULTRASECRET + 1)
assert(#moves == 0, "Ordinary, null or non-vanilla rooms gathered")
-- Same index in another dimension is a real entry; use the entrant's type.
starts(1, 87, types.ROOM_SHOP, 1)
assert(#moves == 3 and moves[1].index == 87 and moves[1].dimension == 1)
complete(types.ROOM_SHOP)
-- A new saved/restored baseline and a rejoining player are not new entries.
rules.reset()
enter(0, 88, types.ROOM_BOSS)
rules.step()
assert(#moves == 3)
info.connected = 14
rules.step()
enter(0, 89, types.ROOM_TREASURE)
info.connected = 15
rules.step()
assert(#moves == 3)

setup()
info.connected = 7
enter(0, 85, types.ROOM_SHOP)
starts(1, 86, types.ROOM_BOSS)
assert(#moves == 2 and queued[1].index == 85 and queued[2].index == 85)
assert(not queued[0] and not queued[3], "Simultaneous entries or dormant slot duplicated moves")
arrive(1, types.ROOM_SHOP)
rules.step()
assert(#moves == 2 and queued[2], "Partial arrival started a second gathering")
enter(1, 84)
arrive(2, types.ROOM_SHOP)
rules.step()
rules.step()
assert(#moves == 2, "A later arrival pulled an exiting teammate back")

setup()
unavailable = 0
starts(0, 85, types.ROOM_SHOP)
assert(#moves == 0, "Unavailable scope invented a destination")
unavailable = nil
refused[2] = true
starts(1, 86, types.ROOM_BOSS)
assert(#moves == 2 and not queued[2], "Rejected move entered the waiting set")
queued[0] = nil
enter(0, 87, types.ROOM_SHOP) -- Another native action won the first destination.
rules.step()
assert(queued[0].index == 86 and queued[3], "Existing native move prevented gathering")
arrive(0, types.ROOM_BOSS)
info.connected = 7
rules.step()
assert(not next(queued), "Disconnected follower retained a move")

setup()
queued[1] = { slot = 1, index = -1, dimension = 0 } -- Native Joker is still animating.
starts(0, 85, types.ROOM_SHOP)
arrive(1, types.ROOM_DEVIL)
arrive(2, types.ROOM_SHOP)
arrive(3, types.ROOM_SHOP)
rules.step()
assert(#moves == 4 and queued[1].index == 85, "An earlier card stranded the follower")
arrive(1, types.ROOM_SHOP)
rules.step()
rules.step()
assert(#moves == 4 and not next(queued), "Card completion repeated the gathering")

for _, change in ipairs({
    function()
        enter(0, 84) -- Inviting player leaves before the queued migration.
    end,
    function()
        info.connected = 14
    end,
    function()
        info.nowMs = info.nowMs + 3000
    end,
    function()
        info.roomOptions = 0
    end,
    function()
        info.ready = 0
    end,
    function()
        info.active = 0
    end,
}) do
    setup()
    starts(0, 85, types.ROOM_SHOP)
    change()
    rules.step()
    assert(not next(queued), "Invalid gather left native requests queued")
end
for _, change in ipairs({
    function()
        info.worldEpoch = info.worldEpoch + 1
    end,
    function()
        info.runId = info.runId .. "+"
    end,
    function()
        info.authority = 0
    end,
}) do
    setup()
    starts(0, 85, types.ROOM_SHOP)
    change()
    -- The backend discards old moves at this boundary. Never cancel new ones.
    queued = {}
    local count = #cancelled
    rules.step()
    assert(#cancelled == count and #moves == 3, "Old gather crossed authority/run/epoch")
end
for _, property in ipairs({ "active", "authority", "ready", "roomOptions" }) do
    setup()
    info[property] = 0
    starts(0, 85, types.ROOM_SHOP)
    assert(#moves == 0, "Disabled or replica rule moved players")
end
setup(0)
starts(0, 85, types.ROOM_SHOP)
info.roomOptions = gatherFlag
rules.step()
assert(#moves == 0, "Enabling the rule retroactively treated a baseline as an entry")
setup()
allowed = false
starts(0, 85, types.ROOM_SHOP)
assert(#moves == 0, "A challenge veto must take precedence over the lobby toggle")
setup()
starts(0, 85, types.ROOM_SHOP)
allowed = false
rules.step()
assert(not next(queued), "Challenge veto must cancel a pending gather")

-- Selecting all types also gathers on departures into ordinary rooms.
for _, ghost in ipairs({ 0, 1 }) do
    setup(allGatherFlag)
    info.connected = 3
    local living = 1 - ghost
    actors[ghost][1].ghost = true
    -- A Mod can move a ghost before native following returns it to its survivor.
    starts(ghost, 87)
    assert(not next(queued), "A ghost pulled its survivor into a room it was leaving")
    starts(ghost, 84)
    assert(#moves == 0, "Ghost following started a new gather")
    starts(living, 87)
    assert(queued[ghost].index == 87)
    complete()
    rules.step()
    assert(#moves == 1, "Following a living player caused a return trip")
    actors[ghost][1].ghost = false
    starts(ghost, 84)
    assert(queued[living].index == 84, "Revived leader could not gather the party")
    actors[ghost][1].ghost = true
    rules.step()
    assert(not next(queued), "Death left a gather towards the ghost pending")
end

for _, options in ipairs({ allGatherFlag }) do
    for owner = 0, 3 do
        for _, kind in ipairs({ types.ROOM_DEFAULT, types.ROOM_SHOP, types.ROOM_ERROR }) do
            setup(options)
            starts(owner, kind == types.ROOM_ERROR and -2 or 85, kind)
            assert(#moves == 3 and not queued[owner], "Any participant must gather the others")
            assert(#placements == 0, "Placement preceded the native arrival")
            rules.step()
            assert(#moves == 3, "Repeated state duplicated the gathering")
            complete(kind)
            assert(#placements == 3)
            checkSpacing(owner)
            rules.step()
            assert(#moves == 3 and #placements == 3, "Forced arrivals started another gathering")
            starts((owner + 1) % 4, 84) -- Returning to an ordinary room also gathers.
            assert(#moves == 6)
            complete()
            assert(not next(queued) and #moves == 6)
        end
    end
end

setup(allGatherFlag)
starts(2, 84, types.ROOM_DEFAULT, 1)
assert(#moves == 3 and moves[1].dimension == 1, "Dimension-only entry was ignored")
actors[2][1].Position = vector(360, 120) -- Read the leader at arrival, not at departure.
actors[1][2] = { Position = vector(40, 120), Size = 20, CanFly = true }
complete()
checkSpacing(2)
assert(actors[1][2].Velocity.X == 0)
assert(actors[2][1].Position.X == 360, "Gather moved the leader")

-- A new departure during a partially completed batch replaces the old target.
for _, owner in ipairs({ 0, 1 }) do
    setup(allGatherFlag)
    starts(0, 85)
    arrive(1)
    rules.step()
    starts(owner, 86)
    assert(#moves == 6 and not queued[owner], "An exit during gathering was swallowed")
    for slot = 0, 3 do
        assert(slot == owner or queued[slot].index == 86, "Old destination survived retargeting")
    end
    complete()
    assert(#moves == 6 and not next(queued))
end
setup(allGatherFlag)
starts(0, 85)
arrive(1)
starts(0, 86) -- Leader exits in the same observation as an automatic arrival.
assert(#moves == 6 and queued[1].index == 86 and queued[2].index == 86)
complete()

setup(allGatherFlag)
info.connected = 7
enter(0, 85)
starts(1, 86)
assert(#moves == 2 and queued[1].index == 85 and queued[2].index == 85 and not queued[3])
complete()
assert(not next(queued), "Simultaneous exits bounced players between rooms")

setup(allGatherFlag)
queued[1] = { slot = 1, index = -1, dimension = 0 }
starts(0, 85)
arrive(1, types.ROOM_DEVIL)
arrive(2)
arrive(3)
rules.step()
assert(#moves == 4 and queued[1].index == 85, "An in-flight card broke all-room gathering")
complete()
assert(#moves == 4 and not next(queued))

for _, change in ipairs({
    function()
        info.connected = 14
    end,
    function()
        info.nowMs = info.nowMs + 3000
    end,
    function()
        info.roomOptions = 0
    end,
    function()
        info.ready = 0
    end,
    function()
        info.active = 0
    end,
    function()
        allowed = false
    end,
}) do
    setup(allGatherFlag)
    starts(0, 85)
    change()
    rules.step()
    assert(not next(queued), "Invalid all-room gather retained a request")
end
for _, change in ipairs({
    function()
        info.worldEpoch = info.worldEpoch + 1
    end,
    function()
        info.runId = info.runId .. "+"
    end,
    function()
        info.authority = 0
    end,
}) do
    setup(allGatherFlag)
    starts(0, 85)
    change()
    queued = {}
    local count = #cancelled
    rules.step()
    assert(#cancelled == count and #moves == 3, "Old gathering crossed a lifecycle boundary")
end
setup(allGatherFlag)
info.connected = 14
rules.step()
enter(0, 85)
info.connected = 15
rules.step()
assert(#moves == 0, "Reconnection was treated as a departure")
info.worldEpoch = info.worldEpoch + 1
enter(1, 85)
rules.step()
assert(#moves == 0, "Restored floor positions caused gathering")
starts(1, 86)
assert(#moves == 3, "All-room gathering did not resume on the new floor")
setup(0)
starts(0, 85)
info.roomOptions = allGatherFlag
rules.step()
assert(#moves == 0, "Enabling all-room gathering replayed old departures")
setup(allGatherFlag)
info.authority = 0
starts(1, 85)
assert(#moves == 0, "Replica ran all-room gathering")
-- The guest simulates the same bounded gathering as the host, even when
-- wall time passes while waiting for the next confirmed input.
setup(allGatherFlag)
info.authority, info.lockstep, info.tick = 0, 1, 120
starts(1, 85)
assert(#moves == 3 and queued[0].index == 85)
info.nowMs, info.tick = info.nowMs + 10000, 209
rules.step()
assert(queued[0], "Wall time cancelled a lockstep gather")
info.tick = 210
rules.step()
assert(not next(queued) and #cancelled == 3, "Guest retained expired transfers")
info.lockstep, info.tick = 0, nil

-- A selection is a filter, including special rooms that remain unchecked.
setup(roomFlag(types.ROOM_BOSS))
starts(1, 85, types.ROOM_SHOP)
starts(1, 86, types.ROOM_TREASURE)
starts(1, 87, types.ROOM_DEFAULT)
assert(#moves == 0, "An unselected room type triggered auto teleport")
starts(1, 88, types.ROOM_BOSS)
assert(#moves == 3)
complete(types.ROOM_BOSS)
assert(#placements == 3, "Selected rooms did not use safe follower placement")
starts(0, 87, types.ROOM_SHOP)
assert(#moves == 3, "Leaving a selected room pulled the team into an unselected room")
starts(0, 88, types.ROOM_BOSS)
assert(#moves == 3, "Already present players moved again")

-- Multiple selections, including a flag above 32 bits, keep independent meaning.
setup(roomFlag(types.ROOM_BOSS) | roomFlag(types.ROOM_ULTRASECRET))
starts(1, 85, types.ROOM_BOSS)
arrive(0, types.ROOM_BOSS)
rules.step()
starts(0, 86, types.ROOM_ULTRASECRET)
assert(#moves == 6 and queued[1].index == 86 and queued[2].index == 86)
complete(types.ROOM_ULTRASECRET)
starts(1, 87, types.ROOM_ERROR)
assert(#moves == 6)
info.worldEpoch = info.worldEpoch + 1
enter(0, 84)
rules.step()
starts(0, 85, types.ROOM_BOSS)
assert(#moves == 9, "Selected types were lost after a floor change")
print("PASS selected room types, safe landing, repeated exits and lifecycle")

-- Each player-facing checkbox covers all of its members and no other type.
for _, group in ipairs(roomOptions[4].groups) do
    for kind = types.ROOM_DEFAULT, types.ROOM_ULTRASECRET do
        setup(group.flag)
        starts(1, 85, kind)
        local expected = (group.flag & roomFlag(kind)) ~= 0
        assert(#moves == (expected and 3 or 0), group.name .. " misclassified room type " .. kind)
        if expected then
            complete(kind)
            assert(#placements == 3 and not next(queued))
        end
    end
end
print(
    "PASS seven groups: all members, ordinary entrances/bedrooms, unused types and arrival cleanup"
)
