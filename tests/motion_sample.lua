local root = assert(arg[1])
local fields = dofile(root .. "/src/bridge/sync/fields.lua")
local E, R = fields.entity, fields.room
local inventory = dofile(root .. "/src/bridge/sync/inventory.lua")(fields)({})
local function vector(x, y)
    return { X = x, Y = y }
end
local function row(id, x, dx)
    return {
        [E.id] = id,
        [E.type] = 9,
        [E.seed] = 400 + id,
        [E.position] = { x, 100 },
        [E.velocity] = { dx, 0 },
    }
end
local function entity(id, x, dx)
    return {
        Position = vector(x, 100),
        Velocity = vector(dx, 0),
        InitSeed = 400 + (id or 0),
        GetData = function()
            return { __isaac_lan_entity = id }
        end,
        Exists = function()
            return true
        end,
    }
end
local room = { [R.frame] = 33, [R.entities] = {} }
local actor = {
    [fields.actor.entity] = row(1, 300, 0),
    [fields.actor.inventory] = {
        [fields.inventory.hearts] = {
            [fields.hearts.red] = 3,
            [fields.hearts.soul] = 2,
            [fields.hearts.bone] = 1,
        },
    },
}
local shots, scans = {}, 0
for key = 2, 12 do
    local x, dx = 309 + key, 1
    if key == 12 then
        x, dx = 335, -10
    end
    room[R.entities][key - 1] = row(key, x, dx)
    shots[key - 1] = entity(key, x, dx)
end
shots[#shots + 1] = entity(nil, 301, 0)
local native = {
    rooms_heads = function()
        return { ["1"] = 0 }
    end,
    rooms_with_player = function(slot, fn)
        assert(slot == 1)
        scans = scans + 1
        fn()
        return true
    end,
    player_owner = function()
        return 2
    end,
}
local track =
    dofile(root .. "/src/bridge/presentation/motion.lua")(fields)({}, {}, { vector = vector }).track
local sample = dofile(root .. "/src/bridge/sync/motion_sample.lua")(fields)({
    native = native,
    motionHealth = inventory.motionHealth,
    projectile = 9,
    player = function()
        local player = entity(1, 300, 0)
        function player:GetHearts()
            return 3
        end
        function player:GetSoulHearts()
            return 2
        end
        function player:GetBoneHearts()
            return 1
        end
        return player
    end,
    shots = function()
        return shots
    end,
    vector = vector,
    frame = function()
        return 33
    end,
    track = track,
})
local location = { dimension = 0, index = 84 }
local bytes = sample.capture(1, location, 3, 3000, actor, room)
assert(#bytes == 174 and scans == 0)
assert(sample.capture(1, location, 3, 3000) == bytes and scans == 1)
-- A transitional room is not a usable anchor for optional presentation.
local startingRoom = { [R.frame] = -1, [R.entities] = {} }
assert(not sample.capture(1, location, 3, 3000, actor, startingRoom))
assert(not sample.capture(1, { dimension = -1, index = 84 }, 3, 3000, actor, room))
assert(sample.capture(1, location, 3, 3000, actor, room) == bytes)
local confirmed = 0
local model = {
    confirm = function(_, p, ack, v, tick, health, paired, heldTicks)
        assert(ack == 107 and tick == 90 and p.X == 300 and v.X == 0 and health == 7)
        assert(not paired and heldTicks == 6)
        confirmed = confirmed + 1
    end,
}
local motion = { [1] = { actor = true, controller = 2, prediction = model, seed = 401 } }
for key = 2, 12 do
    motion[key] = {
        seed = 400 + key,
        track = track(nil, vector(310, 100), vector(1, 0), 2.98, 89, 30, false, true),
    }
end
local context = {
    room = "0:84",
    slot = 1,
    epoch = 3,
    tick = 89,
    latest = 89,
    captured = 2967,
    at = 2.967,
    frame = 32,
}
local function apply(value, tick, now)
    return sample.apply(value, tick or 90, 107, context, motion, function(key)
        return key ~= 5
    end, now or 3.07, false, 6)
end
for _, v in ipairs({ bytes:sub(1, 20), bytes .. "!", bytes .. bytes }) do
    assert(not apply(v))
end
for field, invalid in pairs({ slot = 2, epoch = 4, room = "1:84", frame = 34, captured = 2000 }) do
    local old = context[field]
    context[field] = invalid
    assert(not apply(bytes))
    context[field] = old
end
assert(not apply(bytes, 89) and not apply(bytes, 103) and not apply(bytes, 90, 3.55))
motion[1].seed = 10
assert(not apply(bytes) and confirmed == 0)
motion[1].seed = 401
motion[2], motion[3].seed, motion[4].track.projectile = nil, 43, false
local applied, count, age = apply(bytes)
assert(applied == 90 and count == 4 and math.abs(age - 70) < 0.01)
assert(confirmed == 1 and not apply(bytes) and confirmed == 1)
assert(
    context.tick == 89
        and motion[2] == nil
        and motion[3].track.tick == 89
        and motion[4].track.tick == 89
        and motion[5].track.tick == 89
)
assert(motion[12].track.tick == 90 and motion[12].track.x == 335 and motion[12].track.vx == -300)
assert(motion[11].track.tick == 89, "Receding shot displaced an approaching projectile")
local retained = track(motion[12].track, vector(10, 0), vector(1, 0), 3.1, 89, 30, false, true)
assert(retained.tick == 90 and retained.x == 335)
-- A complete one-shot and a HUD trigger share the same budget. They
-- cannot leak through the room or age checks, or evict nearby threats.
local played, books = 0, 0
local tone, book = string.rep("s", 29), string.rep("i", 25)
local events = dofile(root .. "/src/bridge/sync/motion_sample.lua")(fields)({
    native = native,
    motionHealth = inventory.motionHealth,
    projectile = 9,
    vector = vector,
    track = track,
    audio = {
        preview = function(slot, tick)
            assert(slot == 1 and tick == 91)
            return tone
        end,
        playPreview = function(data, tick)
            assert(data == tone and tick == 91)
            played = played + 1
        end,
    },
    items = {
        preview = function(slot, tick, epoch)
            assert(slot == 1 and tick == 91 and epoch == 3)
            return book
        end,
        playPreview = function(data, target, tick)
            assert(data == book and target == context and tick == 91)
            books = books + 1
        end,
    },
})
local packet = events.capture(1, location, 3, 3033, actor, room, 91)
assert(#packet <= #bytes)
local function hear(packet)
    return events.apply(packet, 91, 108, context, motion, function()
        return true
    end, 3.1)
end
motion[1].prediction = nil
context.room = "0:80"
assert(not hear(packet))
context.room = "0:84"
assert(
    not hear(packet:sub(1, 50))
        and not hear(packet:sub(1, 44) .. string.char(128, 255) .. packet:sub(47))
)
assert(played == 0 and books == 0)
assert(hear(packet) == 91 and not hear(packet))
assert(played == 1 and books == 1 and motion[12].track.tick == 91)
room[R.entities] = {}
local inactive = sample.capture(1, location, 3, 3066, actor, room, 92)
assert(not apply(inactive, 92, 3.14), "Idle sample counted without prediction or known shots")

-- The first complete group after a blackout can itself be lost. A
-- continuous stream may cover a short gap for the same walker only.
do
    local poses = {}
    local walker = { actor = true, controller = 2, seed = 401 }
    walker.prediction = {
        confirm = function(_, p, sequence, v, tick)
            poses[#poses + 1] = tick
        end,
    }
    local function anchor()
        return {
            room = "0:84",
            slot = 1,
            epoch = 3,
            tick = 538,
            latest = 538,
            captured = 0xffffff00,
            at = 10,
            frame = 549,
        }
    end
    local actors = {
        [1] = walker,
        [12] = { seed = 412, track = motion[12].track },
    }
    local function step(c, tick, ms, age, frame)
        local scene = { [R.frame] = frame or tick + 11, [R.entities] = {} }
        local payload = sample.capture(1, location, 3, c.captured + ms, actor, scene)
        if tick > 548 then
            -- Existing sound, item and projectile bytes must all stay dormant.
            scene[R.entities] = { row(12, 335, -10) }
            payload = events.capture(1, location, 3, c.captured + ms, actor, scene, 91)
        end
        return events.apply(payload, tick, 108, c, actors, function()
            return true
        end, c.at + (ms + (age or 68)) / 1000)
    end
    local c = anchor()
    assert(not step(c, 552, 467))
    assert(step(c, 548, 333) == 548)
    assert(not step(c, 553, 500) and not step(c, 552, 490))
    assert(not step(c, 552, 467, 160) and not step(c, 552, 467, 65, 562))
    walker.doorway = true
    assert(not step(c, 552, 467))
    walker.doorway = nil
    local prediction = walker.prediction
    walker.prediction = { confirm = prediction.confirm }
    assert(not step(c, 552, 467))
    walker.prediction = prediction
    local tick, shots = step(c, 552, 467)
    assert(tick == 552 and shots == 0, "Continuous walker stranded behind a missing large group")
    assert(not step(c, 551, 434) and not step(c, 553, 467))
    assert(step(c, 556, 600) == 556)
    assert(not step(c, 557, 601) and not step(c, 557, 633))
    assert(c.tick == 538 and table.concat(poses, ",") == "548,552,556")
    assert(actors[12].track.tick == 91 and played == 1 and books == 1)
    assert(not step(anchor(), 552, 467))
end

-- A constant-speed projectile alternates between the two encodings. Verify two
-- matching displacements across a sample and a world at high latency.
do
    local dx = 7 + 1 / 1024
    local function flight(t, point)
        local tick, now = 90 + t, 3 + t / 30
        local x = 309 + dx * t
        return track(point, vector(x, 100), vector(dx, 0), now + 0.15, tick, 30, false, true, now)
    end
    local m = { [1] = { actor = true, controller = 2, seed = 401 } }
    m[2] = { seed = 402, track = flight(-1) }
    m[3] = { seed = 403, track = flight(-1) }
    local room = { [R.frame] = 33, [R.entities] = { row(2, 309, dx), row(3, 309, dx + 1 / 256) } }
    local c = {
        room = "0:84",
        slot = 1,
        epoch = 3,
        tick = 89,
        latest = 89,
        captured = 2967,
        at = 2.967,
        frame = 32,
    }
    local hint = sample.capture(1, location, 3, 3000, actor, room)
    local applied, count = sample.apply(hint, 90, 107, c, m, function()
        return true
    end, 3.15)
    assert(applied == 90 and count == 2)
    assert(m[3].track.vx > dx * 30, "A real velocity change was rounded away")
    local nextShot = flight(1, m[2].track)
    assert(
        nextShot.horizon > 0.15 and not nextShot.curved,
        "A motion sample invented acceleration or broke prediction"
    )
end
print("PASS bounded independent motion, room, clock, identity and stale delivery")
