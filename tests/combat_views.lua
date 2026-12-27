local root = assert(arg[1])
local fields = dofile(root .. "/src/bridge/sync/fields.lua")
local types = dofile(root .. "/tests/fixtures/game_enums.lua").EntityType
local frame = dofile(root .. "/src/bridge/sync/combat_frame.lua")(fields, types)
local codec = dofile(root .. "/src/bridge/sync/codec.lua")
local schema = dofile(root .. "/src/bridge/sync/world_schema.lua")
local fixture = dofile(root .. "/tests/fixtures/codec_view.lua")(root)
local view = fixture.view()
local E, R, A, S = fields.entity, fields.room, fields.actor, fields.sprite
local sample = codec.encode(fixture.entity(1))
do
    local rows = {}
    for i = 1, 96 do
        rows[i] = fixture.entity(i)
        rows[i][E.type] = types.ENTITY_PROJECTILE
    end
    local current, memo = fixture.view(1, rows), { [rows] = false }
    local bodies = 0
    local function count(value, cache)
        if #value == #rows then
            bodies = bodies + 1
        end
        return codec.encode(value, cache)
    end
    local function noTears()
        error("Unexpected tear")
    end
    local first = frame.encode(current, schema, count, memo, noTears)
    assert(frame.encode(current, schema, count, memo) == first and bodies == 1)
    current.tick = current.tick + 1
    assert(frame.encode(current, schema, count, memo) ~= first and bodies == 2)
    frame.encode(current, schema, count, memo, noTears)
    assert(bodies == 2, "Peer budget duplicated hostile projectile work")
    rows[1][E.type] = types.ENTITY_TEAR
    local function reduce(tear)
        tear[E.shadow] = "limited"
    end
    for _, limitedFirst in ipairs({ false, true }) do
        local shared = { [rows] = false }
        local firstShot
        local function inspect(value, cache)
            if #value == #rows then
                if firstShot then
                    assert(
                        value[2] == firstShot,
                        "Mixed room projected the same hostile shot twice"
                    )
                end
                firstShot = value[2]
            end
            return codec.encode(value, cache)
        end
        for _, limited in ipairs({ limitedFirst, not limitedFirst, limitedFirst }) do
            local budget = limited and reduce
            local expected = frame.encode(current, schema, codec.encode, nil, budget)
            assert(frame.encode(current, schema, inspect, shared, budget) == expected)
        end
        assert(firstShot and rows[1][E.shadow] ~= "limited")
    end
end
for _, count in ipairs({ 0, 7, 8, 63, 64, 100 }) do
    local rows = {}
    for i = 1, count do
        rows[i] = codec.decode(sample)
        rows[i][E.id] = i
    end
    view.room[R.entities] = rows
    local packed = codec.encode(schema.pack(view))
    local bytes = frame.encode(view, schema, codec.encode, {})
    assert((bytes == packed) == (count < 8))
    assert(codec.encode(frame.decode(bytes, schema, codec.decode)) == packed)
    assert(view.room[R.entities] == rows)
    assert(not pcall(frame.decode, bytes:sub(1, -2), schema, codec.decode))
end

do
    local rows = {}
    for i = 1, 10 do
        rows[i] = fixture.entity(i)
    end
    local tear, hostile, extreme, laser = rows[1], rows[2], rows[3], rows[4]
    tear[E.position], tear[E.velocity] = { -1.0078125, 12.995 }, { 0.0016, -0.25 }
    tear[E.frame] = 57
    hostile[E.type], hostile[E.frame] = types.ENTITY_PROJECTILE, false
    hostile[E.position], hostile[E.velocity] = { 320.1234, -40.1122 }, { -0.0042, 1.0042 }
    extreme[E.position] = { 2.0 ^ 25, 0.012345 }
    laser[E.type], laser[E.position] = types.ENTITY_LASER, { 1.234, 2.345 }
    local source = codec.encode(rows)
    local current = fixture.view(1, rows)
    local memo = { [rows] = false }
    local bytes = frame.encode(current, schema, codec.encode, memo)
    assert(
        bytes:sub(1, 4) == "IRF\2" and bytes == frame.encode(current, schema, codec.encode, memo)
    )
    assert(codec.encode(rows) == source, "A peer projection mutated the host or another peer")
    local tick, size, start = string.unpack(">I4I4", bytes, 5)
    local wire = codec.decode(bytes:sub(start + size))
    assert(tick == current.tick and wire[1][E.frame] == tick - 57 and wire[1][E.velocity] == false)
    assert(wire[1][E.position] == string.pack(">i4i4i4i4", -64, 832, 2, -256))
    assert(wire[2][E.frame] == false and type(wire[2][E.position]) == "string")
    assert(
        codec.encode(wire[3]) == codec.encode(extreme)
            and codec.encode(wire[4]) == codec.encode(laser)
    )
    local decoded = schema.unpack(frame.decode(bytes, schema, codec.decode), tick).room[R.entities]
    for i, row in ipairs(rows) do
        local actual = decoded[i]
        for _, key in ipairs({ E.position, E.velocity }) do
            if i ~= 3 and i ~= 4 then
                for axis = 1, 2 do
                    local error = math.abs(actual[key][axis] - row[key][axis])
                    assert(error <= (key == E.position and 1 / 128 or 1 / 2048))
                end
                actual[key] = row[key]
            end
        end
        assert(codec.encode(actual) == codec.encode(row), "Non-motion field or fallback changed")
    end
    current.tick = tick + 7
    local later = frame.encode(current, schema, codec.encode, memo)
    assert(
        schema.unpack(frame.decode(later, schema, codec.decode), current.tick).room[R.entities][1][E.frame]
            == 57
    )
    assert(
        not pcall(
            frame.decode,
            bytes:sub(1, 4) .. string.pack(">I4", current.tick) .. bytes:sub(9),
            schema,
            codec.decode
        )
    )
    local function malformed()
        return not pcall(
            frame.decode,
            bytes:sub(1, start + size - 1) .. codec.encode(wire),
            schema,
            codec.decode
        )
    end
    wire[1][E.velocity] = { 0, 0 }
    assert(malformed())
    wire[1][E.velocity], wire[1][E.position] = false, "short"
    assert(malformed())
    wire[1][E.position], wire[1][E.type] = wire[2][E.position], types.ENTITY_LASER
    assert(malformed())
end

local variants = { BLOOD_PARTICLE = 5, BLOOD_EXPLOSION = 2 }
local classes = dofile(root .. "/src/bridge/sync/effect_classes.lua")
local blood = dofile(root .. "/src/bridge/sync/combat_visuals.lua")(fields)(
    { ENTITY_EFFECT = 1000 },
    variants,
    0,
    classes
)
do
    local list = {}
    local function pose(frame, play, events, overlay)
        return string.pack(">BBfBI4I4I2I2i4I2B", 2, 1, frame, play, events, 0, 1, 0, 6, 0, overlay)
            .. "untouched layer attributes"
    end
    local current = fixture.view(1, list)
    for i = 1, 12 do
        local r = fixture.entity(i)
        list[i] = r
        r[E.spawner] = current.actors[1][A.entity][E.id]
        r[E.shadow] = string.pack(">ffff", 0.125, 1.0, -1.0, -2.822568)
        local sprite = r[E.sprite]
        sprite[S.path], sprite[S.animation] = "gfx/002.050_fetus tear.anm2", "Rotate3"
        sprite[S.frame], sprite[S.native] = 7, pose(7.16, 0, 0, 0)
    end
    list[2][E.type] = types.ENTITY_PROJECTILE
    list[3][E.spawner] = 0
    list[4][E.sprite][S.path] = "mods/custom.anm2"
    list[5][E.compatibility] = { 1 }
    list[6][E.sprite][S.native] = pose(7.16, 1, 0, 0)
    list[7][E.sprite][S.native] = pose(7.16, 0, 1, 0)
    list[8][E.sprite][S.native] = pose(7.16, 0, 0, 1)
    list[9][E.sprite][S.native] = pose(8.16, 0, 0, 0)
    list[10][E.sprite][S.native] = "unknown"
    list[11][E.sprite][S.path] = "gfx/002.000_Tear.anm2"
    list[11][E.combat] = fields.combat.projectile
    list[12][E.tether] = {}
    local original, shared = codec.encode(list), { [list] = false }
    local function samplePeer(fn)
        local bytes = frame.encode(current, schema, codec.encode, shared, fn)
        return schema.unpack(frame.decode(bytes, schema, codec.decode), current.tick).room[R.entities]
    end
    for _, reduced in ipairs({ true, false, true }) do
        local received = samplePeer(reduced and blood.reduceTear)
        for i, row in ipairs(received) do
            local expected = list[i]
            local native = reduced and (i == 1 or i == 11) and pose(7.0, 0, 0, 0)
                or expected[E.sprite][S.native]
            assert(row[E.sprite][S.native] == native)
            if reduced and (i == 1 or i >= 6 and i <= 11) then
                assert(row[E.shadow] == string.pack(">ffff", 0.125, 1.0, -1.0, -2.828125))
            else
                assert(row[E.shadow] == expected[E.shadow])
            end
        end
    end
    assert(codec.encode(samplePeer()) == original and codec.encode(list) == original)
end
local function particle(id)
    return {
        [E.id] = id,
        [E.type] = 1000,
        [E.variant] = 5,
        [E.subtype] = 99,
        [E.sprite] = { [S.path] = "gfx/1000.005_Blood Particle.anm2", [S.animation] = "Particle" },
    }
end
local object = { EntityCollisionClass = 0, CollisionDamage = 0 }
local example = particle(42)
assert(blood.eligible(object, example))
assert(not blood.eligible({ EntityCollisionClass = 1, CollisionDamage = 0 }, example))
assert(not blood.eligible({ EntityCollisionClass = 0, CollisionDamage = 1 }, example))
for field, value in pairs({ [E.variant] = 51, [E.subtype] = 1, [E.type] = 9 }) do
    local row = particle(42)
    row[field] = value
    assert(not blood.eligible(object, row))
end
example[E.sprite][S.animation] = "Other"
assert(not blood.eligible(object, example))
example[E.sprite] = { [S.path] = "gfx/1000.002_Blood Explosion.anm2", [S.animation] = "Poof" }
example[E.variant], example[E.subtype] = 2, 2
assert(blood.eligible(object, example))
example[E.sprite][S.path] = "mods/custom.anm2"
assert(not blood.eligible(object, example))
local rows, candidates = {}, {}
for i = 1, 84 do
    local row = particle(i)
    rows[#rows + 1], candidates[i] = row, row
end
local function ids(list)
    local result = {}
    for _, row in ipairs(list) do
        result[row[E.id]] = true
    end
    return result
end
local location = { index = 84, dimension = 0 }
local actor = { [A.entity] = { [E.id] = -1, [E.held] = 80 } }
local function project(list, tick, budget, peer, epoch)
    return blood.project(
        list,
        { actor },
        candidates,
        peer or 1,
        epoch or 1,
        location,
        tick,
        budget,
        0
    )
end
local tear, beam, shot, creep =
    { [E.id] = 101, [E.target] = 79 },
    { [E.id] = 102, [E.parent] = 101 },
    { [E.id] = 103, [E.spawner] = 104 },
    { [E.id] = 104 }
for _, row in ipairs({ tear, beam, shot, creep }) do
    rows[#rows + 1] = row
end
rows[79][E.parent], rows[81][E.child] = 81, 79
rows[83][E.spawner] = 104
local first = project(rows, 1, 0)
local admitted = ids(first)
assert(admitted[83], "Blood attached to a gameplay spawner was omitted")
assert(#first < #rows and admitted[79] and admitted[80] and admitted[81])
for _, id in ipairs({ 101, 102, 103, 104 }) do
    assert(admitted[id])
end
local reversed = {}
for i = #rows, 1, -1 do
    reversed[#reversed + 1] = rows[i]
end
local later = ids(project(reversed, 2, 5000))
for i = 1, 84 do
    assert(admitted[i] == later[i], "Particle flickered when priority changed")
end
local hidden = 0
for i = 1, 84 do
    if not admitted[i] then
        hidden = i
        break
    end
end
assert(hidden > 0)
assert(not ids(project({ rows[hidden], tear }, 3, 5000))[hidden])
assert(ids(project({ rows[hidden], tear }, 4, 5000, 2))[hidden])
assert(ids(project({ rows[hidden], tear }, 1, 5000, 1, 2))[hidden])
tear[E.target] = hidden
tear[E.compatibility] = 73
assert(#project(rows, 5, 0) < #rows, "A numeric charge display disabled the blood budget")
assert(ids(project(rows, 5, 0))[hidden], "New incoming link did not override an omission")
tear[E.compatibility] = { opaque = true }
assert(project(rows, 6, 0) == rows)
tear[E.compatibility] = nil
actor[A.entity][E.tether] = {}
assert(project(rows, 7, 0) == rows)
actor[A.entity][E.tether] = nil
assert(blood.project(rows, { actor }, nil, 1, 1, location, 8, 0, 0) == rows)
blood.reset()
assert(ids(project({ rows[hidden] }, 9, 0))[hidden])
blood.reset()
local smallCandidates = { [hidden] = rows[hidden] }
blood.project({ rows[hidden] }, { actor }, smallCandidates, 1, 1, location, 1, 0, 0)
assert(ids(project(rows, 2, 0))[hidden], "An already visible particle vanished on entering density")
-- Several independently required effects must not consume the budget for the
-- remaining class. Keep graph dependencies even when they were omitted earlier.
blood.reset()
local styles, byId = {}, {}
for id = 1, 100 do
    local r = particle(id)
    if id <= 40 then
        r[E.subtype] = 0
    end
    styles[id], byId[id] = r, r
end
-- A burst below the dense-room threshold must not displace actors,
-- a hostile projectile or its referenced effect on a weak link.
local burst, byBurst = {}, {}
for id = 1, 26 do
    burst[id] = particle(id)
    byBurst[id] = burst[id]
end
burst[27] = { [E.type] = types.ENTITY_PROJECTILE, [E.id] = 27, [E.target] = 4 }
local function burstView(slot, tick, budget)
    return blood.project(burst, {}, byBurst, slot, 1, location, tick, budget, 0)
end
local sparse = burstView(1, 1, 0)
assert(#sparse == 2 and sparse[1] == burst[4] and sparse[2] == burst[27])
assert(burstView(2, 1, 3000) == burst and burstView(2, 2, 0) == burst)
assert(#burstView(1, 2, 3000) == 2)
blood.reset()
local required = classes.mask(variants, variants.BLOOD_PARTICLE, 0)
local function draw(slot, tick, mask, budget)
    return ids(blood.project(styles, {}, byId, slot, 1, location, tick, budget or 512, mask))
end
assert(not next(draw(4, 1, 0, 0)))
assert(not next(draw(4, 2, 0, 5000)), "Skipped blood appeared when the link recovered")
local full = draw(5, 1, 0, 5000)
assert(full[12] and not full[13] and draw(5, 2, 0, 0)[12])
local default = draw(1, 1, 0)
assert(default[1] and not default[40] and not default[100])
styles[40][E.child] = 100
local exact = draw(1, 2, required)
for id = 1, 40 do
    assert(exact[id], "A declared subtype was missing")
end
assert(exact[100], "A newly required effect lost its child")
local fresh = draw(2, 1, required)
assert(fresh[41] and fresh[42] and fresh[43] and fresh[100] and not fresh[44])
local ordinary = draw(3, 1, 0)
assert(ordinary[4] and not ordinary[5] and not ordinary[40] and not ordinary[100])
assert(ids(blood.project(styles, {}, byId, 3, 1, location, 2, 0, classes.all))[100])
print(
    "Dense and small room round trips, optional blood eligibility, graph closure and peer lifecycle passed"
)
