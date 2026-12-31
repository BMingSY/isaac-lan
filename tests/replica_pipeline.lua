local root = assert(arg[1])
local codec = dofile(root .. "/src/bridge/sync/codec.lua")
local schema = dofile(root .. "/src/bridge/sync/world_schema.lua")
local trace, shared, scope, fail, waiting, epoch, roomIndex = {}, {}, nil, nil, false, 1, 84
local current, restoredCurrent = { 0, 1 }, nil
local reclaimWave, outage = false, nil
local function record(name)
    trace[#trace + 1] = name
    assert(fail ~= name, "failure at " .. name)
    return true
end
local noop = function() end
local descriptor = { Data = true }
local level = {
    GetRoomByIdx = function()
        return descriptor
    end,
}
local room = {
    Update = function()
        shared.greed = shared.greed + 1
    end,
    SetClear = function()
        record("clear")
    end,
}
local player = {
    Type = 1,
    ControllerIndex = 2,
    IsCoopGhost = function()
        return false
    end,
}
player.GetPlayerType = function()
    return 0
end
player.ToPlayer = function()
    return player
end
local vector
vector = function(value)
    return setmetatable({ value[1], value[2], X = value[1], Y = value[2] }, {
        __mul = function(a, b)
            return vector({ a[1] * b, a[2] * b })
        end,
    })
end
local createReplica =
    dofile(root .. "/src/bridge/sync/replica.lua")(dofile(root .. "/src/bridge/sync/fields.lua"))
local decodes, refreshItems = 0, nil
local pointers = {}
local inventory = dofile(root .. "/src/bridge/sync/inventory.lua")(
    dofile(root .. "/src/bridge/sync/fields.lua")
)({})
local replica = createReplica({
    encode = codec.encode,
    decode = function(bytes)
        decodes = decodes + 1
        return codec.decode(bytes)
    end,
    sameInventory = inventory.sameItems,
    motionHealth = inventory.motionHealth,
    schema = schema,
    game = function()
        return {
            GetLevel = function()
                return level
            end,
            GetRoom = function()
                return room
            end,
        }
    end,
    now = function()
        return 1
    end,
    floor = {
        waiting = function()
            return waiting
        end,
        ready = function(_, incoming)
            return incoming == epoch
        end,
    },
    performance = {
        resources = noop,
        counter = noop,
        wrap = function(_, fn)
            return fn
        end,
    },
    entityCodec = {
        link = function(p, v, ref)
            assert(scope == "room" and p == player and ref(v[1]) == p)
            record("actor-links")
        end,
        apply = function()
            record("actor-state")
        end,
    },
    vec = vector,
    pose = dofile(root .. "/src/bridge/sync/actor_pose.lua"),
    playerType = 1,
    pointer = function(p)
        local pointer = { Ref = p }
        pointers[#pointers + 1] = pointer
        return pointer
    end,
    hash = function(p)
        return p
    end,
    prediction = {
        new = function()
            return {
                confirm = function()
                    record("confirm")
                end,
            }
        end,
    },
    restoreActorRoster = function()
        record("actor-roster")
    end,
    forms = {
        resolve = function()
            record("resolve")
            return player
        end,
        prune = function()
            record("prune")
        end,
    },
    applyInventory = function(_, _, refresh)
        refreshItems = refresh
        assert(scope == "actor", "Inventory escaped the actor's room")
        record("inventory")
        shared = { curses = -1, pills = -1, deals = -1, greed = -1 }
    end,
    actors = {
        apply = function()
            record("actor-view")
        end,
        reset = noop,
    },
    motion = {
        track = function()
            return {}
        end,
        reset = function()
            record("motion-reset")
        end,
        present = function(_, _, actors, motion, _, tick)
            return tick, actors, motion
        end,
    },
    poop = { apply = noop },
    craftingBag = { apply = noop },
    temporaryEffects = {
        apply = function(_, counts)
            assert(counts[1] == 1 and counts[2] == 1 and counts[3] == 0 and scope == "actor")
            record("temporary-effects")
        end,
    },
    crawlspace = {
        apply = function()
            record("crawlspace")
        end,
    },
    glitched = {
        apply = function(value)
            assert(value == "definitions")
            record("definitions")
        end,
    },
    pills = {
        apply = function(value)
            record("pills")
            shared.pills = value
        end,
    },
    curses = {
        apply = function(_, value)
            record("curses")
            shared.curses = value
            return true
        end,
    },
    greed = {
        apply = function(value)
            record("greed")
            shared.greed = value
        end,
    },
    deals = {
        apply = function(value)
            record("deals")
            shared.deals = value
        end,
    },
    entitiesApply = function(_, context)
        assert(scope == "room")
        assert(restoredCurrent[1] == current[1] and restoredCurrent[2] == current[2])
        record("entities")
        if reclaimWave then
            context.reclaim()
        end
    end,
    megaSatan = {
        apply = function(backdrop, pose)
            assert(scope == "room" and backdrop == 1 and pose == false)
        end,
    },
    bossRush = {
        apply = function(_, value)
            assert(value == false)
        end,
    },
    gridsApply = function(_, context)
        record("grids")
        if outage then
            context.unavailable(outage)
        end
    end,
    audio = {
        apply = function()
            assert(scope == "room")
            record("audio")
        end,
    },
    items = {
        apply = function()
            record("items")
        end,
    },
    native = {
        player_owner = function(p)
            return p.ControllerIndex
        end,
        room_backdrop = function(value)
            return value == 1
        end,
        room_rails = function(value)
            assert(scope == "room" and value == "rails")
            return record("rails")
        end,
        room_water_current = function(x, y)
            assert(scope == "room", "Current escaped the local room")
            restoredCurrent = { x, y }
            return record("current")
        end,
        room_layout = function()
            return record("layout")
        end,
        rooms_sync = function()
            return record("locations")
        end,
        rooms_positions = function()
            return { ["1"] = { dimension = 0, index = roomIndex } }
        end,
        state_clock = function()
            record("clock")
        end,
        net_progress = function()
            return record("progress")
        end,
        rooms_with_player = function(slot, fn, actorOnly)
            assert(slot == 1 and not scope)
            scope = actorOnly and "actor" or "room"
            local ok, reason = pcall(fn)
            scope = nil
            assert(ok, reason)
            return true
        end,
        map_pickups = function()
            record("map")
            assert(
                shared.curses == 7
                    and shared.pills == "pills"
                    and shared.greed == 2
                    and shared.deals[1] == 0.5,
                "Map/HUD observed inventory side effects instead of host state"
            )
            return true, true
        end,
        door_slot = function()
            return true
        end,
        music_state = function()
            return record("music")
        end,
        map_refresh = function()
            return record("map-refresh")
        end,
        presentation_events = function()
            return record("events")
        end,
    },
})
local function packet(tick, nextEpoch)
    return codec.encode(schema.pack({
        tick = tick,
        frame = tick * 2,
        stage = 1,
        stageType = 0,
        connected = 3,
        locations = { { 1, 0, roomIndex, 10, 20 } },
        map = { { roomIndex, 1, 1, true, 1, 0, 0, "pickups", "layout" } },
        actors = {
            {
                0,
                2,
                { 123, 1, 0, 0, 1, { 10, 20 }, { 0, 0 }, {}, {}, {} },
                { 0, {}, 0, {}, 0, {}, 0, {}, false },
                {},
                "pose-" .. tick,
                false,
                false,
                { 1, 1, 0 },
            },
        },
        slot = 1,
        room = {
            true,
            tick,
            {},
            { { 1, 3, 0, 0 }, { 9, 5, 0, tick }, { 12, 3, 0, 1 } },
            "music",
            "layout",
            false,
            current,
            "rails",
            1,
            false,
            false,
        },
        sound = {},
        progress = "progress",
        epoch = nextEpoch or epoch,
        presentation = "events",
        items = {},
        curses = 7,
        greed = 2,
        deals = { 0.5, 0.25 },
        pills = "pills",
        glitched = "definitions",
        modStates = { { "fixture:count", 1, "run", { { "", tostring(tick) } } } },
    }))
end
local expected =
    "definitions,layout,layout,locations,motion-reset,clock,progress,actor-roster,resolve,inventory,temporary-effects,actor-state,actor-view,prune,pills,curses,greed,deals,map,current,crawlspace,rails,entities,actor-links,grids,clear,music,map-refresh,greed,confirm,audio,events,items"
assert(
    not replica.apply(packet(1), 1, 0, true) and #trace == 0,
    "Initial view escaped the full update boundary"
)
local committed, modStates = replica.apply(packet(1), 1, 0)
assert(committed and modStates[1][4][1][2] == "1")
assert(decodes == 1, "Deferred view was decoded twice")
assert(refreshItems, "First inventory was not reconciled")
assert(table.concat(trace, ",") == expected)
local tick, actors, motion = replica.present("", 0)
assert(tick == 1 and #actors == 1 and motion[123], "Room entry lost the arriving actor")
local position, pose = replica.actorPose(player)
assert(position.x == 10 and pose == "pose-1")
local state, gridFrame = replica.gridState(9, 5)
assert(state == 1 and gridFrame == 1)
assert(replica.gridState(1, 3) == 0 and replica.gridState(12, 3) == 1)
assert(not replica.gridState(9, 3) and not replica.gridState(8, 5))
trace = {}
committed, modStates = replica.apply(packet(1), 1, 0)
assert(committed and modStates[1][4][1][2] == "1")
assert(not refreshItems, "Unchanged inventory was reconciled again")
assert(table.concat(trace, ",") == expected:gsub("motion%-reset,", ""))
trace = {}
assert(replica.apply(packet(2), 2, 1, true), "Stable view waited for a full update")
assert(table.concat(trace, ",") == expected:gsub("motion%-reset,", ""))
trace = {}
roomIndex = 85
assert(
    not replica.apply(packet(3), 3, 1, true) and #trace == 0,
    "Half-frame room transition mutated native state"
)
roomIndex = 84
local replaced = codec.decode(packet(3))
replaced[9][1][3][1] = 456
assert(
    not replica.apply(codec.encode(replaced), 3, 1, true) and #trace == 0,
    "Half-frame actor replacement mutated native state"
)
assert(not replica.apply(packet(2, 2), 2, 0) and #trace == 0)
waiting = true
assert(not replica.apply("not even decoded while waiting", 2, 0) and #trace == 0)
waiting = false
assert(
    not pcall(replica.apply, packet(2), 3, 0) and #trace == 0,
    "Schema failure mutated native state"
)
-- A failure after native mutation must not commit a new tick or drain later
-- presentation queues. Native rollback is deliberately outside this contract.
fail = "music"
assert(not pcall(replica.apply, packet(3), 3, 0))
assert(trace[#trace] == "music" and not scope)
assert(replica.present("", 0) == 2)
assert(select(2, replica.actorPose(player)) == "pose-2", "Exposed an uncommitted weapon pose")
assert(replica.gridState(9, 5) == 2, "Exposed an uncommitted grid state")
fail, trace, roomIndex = nil, {}, 85
current = { -1, 0 }
assert(replica.apply(packet(3), 3, 0))
assert(table.concat(trace, ",") == expected)
replica.resetView()
position, pose = replica.actorPose(player)
assert(not position and not pose, "Previous room's weapon pose survived a reset")
assert(not replica.gridState(9, 5), "Previous room's grid state survived a reset")
epoch, roomIndex = 2, 84
current = { 0, 0 }
assert(not replica.apply(packet(4, 1), 4, 0))
assert(replica.apply(packet(4), 4, 0))
-- Reclaiming removed NPCs calls the native room update, which can advance
-- Greed waves even during a between-update snapshot application.
reclaimWave = true
for _, half in ipairs({ false, true, true }) do
    assert(replica.apply(packet(5), 5, 0, half))
    assert(shared.greed == 2, "Native room cleanup advanced the authoritative Greed wave")
end
local fields = dofile(root .. "/src/bridge/sync/fields.lua")
local changed = codec.decode(packet(6))
local inventory = changed[9][1][fields.actor.inventory]
inventory[fields.inventory.items] = { { 1, 1 }, { 2, 1 } }
assert(replica.apply(codec.encode(changed), 6, 0) and refreshItems)
assert(replica.apply(codec.encode(changed), 6, 0) and not refreshItems)
-- Equal total counts must not hide a reroll or a change in item multiplicity.
inventory[fields.inventory.items] = { { 1, 2 } }
assert(replica.apply(codec.encode(changed), 6, 0) and refreshItems)
inventory[fields.inventory.items] = { { 3, 2 } }
assert(replica.apply(codec.encode(changed), 6, 0) and refreshItems)
inventory[fields.inventory.trinkets] = { 17, 0 }
assert(replica.apply(codec.encode(changed), 6, 0) and refreshItems)
changed[2] = 30
assert(
    replica.apply(codec.encode(changed), 30, 0) and refreshItems,
    "Periodic native inventory correction was lost"
)
local postponed = packet(31)
replica.resetView()
assert(not replica.apply(postponed, 31, 0, true))
local beforeReset = decodes
replica.resetView()
assert(
    replica.apply(postponed, 31, 0) and decodes == beforeReset + 1,
    "Reset retained a decoded view from the previous lifecycle"
)
local pointerCount = #pointers
assert(
    replica.apply(packet(32), 32, 0) and #pointers == pointerCount,
    "Repeated entity allocated another native reference"
)
local oldPlayer = player
player = setmetatable({}, { __index = oldPlayer })
assert(
    replica.apply(packet(33), 33, 0) and #pointers == pointerCount + 1,
    "Actor replacement reused the previous allocation's reference"
)
pointers[#pointers].Ref = nil
assert(
    replica.apply(packet(34), 34, 0) and #pointers == pointerCount + 2,
    "Expired reference was retained"
)
-- A partial room cannot publish an ACK, actor position, sound or item.
outage = "test missing cell"
trace = {}
local applied, states, invalidated = replica.apply(packet(35), 35, 1, true)
assert(not applied and not states and invalidated and not scope and not replica.actorPose(player))
assert(not replica.gridState(9, 5), "A rejected view retained grid state")
assert(trace[#trace] == "grids" and replica.present("", 0) == -1)
trace = {}
assert(not replica.apply(packet(36), 36, 1, true) and #trace == 0)
outage = nil
assert(replica.apply(packet(36), 36, 1) and not refreshItems)
assert(replica.present("", 0) == 36 and trace[#trace] == "items")
outage = "persistent missing cell"
for tick = 37, 38 do
    assert(select(3, replica.apply(packet(tick), tick, 1)))
end
local success, detail = pcall(replica.apply, packet(39), 39, 1)
assert(not success and detail:find("recovery exhausted") and detail:find("persistent missing cell"))
assert(not scope)
replica.resetView()
assert(select(3, replica.apply(packet(40), 40, 1)))
outage = nil
assert(replica.apply(packet(41), 41, 1))
replica.reset()
local resetTick, resetActors, resetMotion = replica.present("", 0)
assert(resetTick == -1 and #resetActors == 0 and next(resetMotion) == nil)
print("PASS ordered replica restore, barriers, repeat/room/floor/reset and failure before commit")
