local root = assert(arg[1])
local fields = dofile(root .. "/src/bridge/sync/fields.lua")
local schema = dofile(root .. "/src/bridge/sync/world_schema.lua")
local codec = dofile(root .. "/src/bridge/sync/codec.lua")
local layers = dofile(root .. "/src/bridge/sync/layers.lua")(fields)
local workloads = dofile(root .. "/tests/fixtures/codec_workloads.lua")(root)
local types = dofile(root .. "/tests/fixtures/game_enums.lua").EntityType
local entities = dofile(root .. "/src/bridge/sync/entity_schema.lua")(types)
local function requireFields(name, record)
    for key, index in pairs(fields[name]) do
        assert(record[index] ~= nil, "Incomplete codec fixture: " .. name .. "." .. key)
    end
end
local function checkFixture(view)
    local E, A = fields.entity, fields.actor
    local player = view.actors[1]
    requireFields("actor", player)
    requireFields("inventory", player[A.inventory])
    requireFields("room", view.room)
    local function checkEntity(row)
        requireFields("entity", row)
        requireFields("sprite", row[E.sprite])
        local common, typed = row[E.common], row[E.typed]
        if row[E.nativeFields] then
            local packed = codec.decode(row[E.nativeFields])
            common, typed = packed[1], packed[2]
        end
        assert(#common == #entities.common)
        assert(#typed == #entities.byType[row[E.type]])
    end
    checkEntity(player[A.entity])
    local seen = {}
    for _, row in ipairs(view.room[fields.room.entities]) do
        local kind = row[E.type]
        if not seen[kind] then
            checkEntity(row)
            seen[kind] = true
        end
    end
    return seen
end
for _, workload in ipairs(workloads) do
    local view = schema.unpack(codec.decode(codec.encode(workload.value)), 42)
    local seen = checkFixture(view)
    if workload.name == "late-combat" then
        assert(
            seen[types.ENTITY_TEAR] and seen[types.ENTITY_PROJECTILE] and seen[types.ENTITY_LASER]
        )
    end
    for _, actor in ipairs(view.actors) do
        actor[fields.actor.poop] = false
        actor[fields.actor.craftingBag] = { "bag", false }
        actor[fields.actor.temporaryEffects] = { 0, 1, 2 }
    end
    local complete = codec.encode(schema.pack(view))
    local fast, stable = layers.split(view)
    local dynamicBytes, stableBytes = codec.encode(schema.pack(fast)), codec.encode(stable)
    assert(codec.encode(schema.pack(view)) == complete, "Projection mutated the shared capture")
    local restored =
        layers.join(schema.unpack(codec.decode(dynamicBytes), 42), codec.decode(stableBytes))
    assert(codec.encode(schema.pack(restored)) == complete, "Split changed authoritative fields")
    view.tick, view.frame = 43, 86
    view.actors[1][fields.actor.entity][fields.entity.position] = { 100, 200 }
    local actor = view.actors[1]
    actor[fields.actor.inventory][fields.inventory.active] = { { 33, 6 } }
    actor[fields.actor.inventory][fields.inventory.resources] = { 99, 10, 1, 0, 0, 0, 0 }
    actor[fields.actor.inventory][fields.inventory.hearts] = { 0, 6, 0, 6, 0, 0, 0, 8, 0 }
    actor[fields.actor.temporaryEffects] = { 1, 2, 3 }
    actor[fields.actor.poop] = { 1, 2 }
    actor[fields.actor.craftingBag] = { "changed", false }
    local _, same = layers.split(view)
    assert(
        codec.encode(same) == stableBytes,
        "Dynamic player state changed the reliable dependency"
    )
    view.actors[1][fields.actor.inventory][fields.inventory.items] = { { 25, 2 } }
    local _, changed = layers.split(view)
    assert(codec.encode(changed) ~= stableBytes, "Inventory change lost its revision")
    actor[fields.actor.inventory][fields.inventory.items] = schema.unpack(
        codec.decode(complete),
        42
    ).actors[1][fields.actor.inventory][fields.inventory.items]
    actor[fields.actor.inventory][fields.inventory.smeltedTrinkets] =
        string.pack(">I2I2I2I2", 1, 39, 2, 1)
    local _, swallowed = layers.split(view)
    assert(
        codec.encode(swallowed) ~= stableBytes,
        "Swallowed effects lost their dependency revision"
    )
    local invalid = schema.unpack(codec.decode(dynamicBytes), 42)
    invalid.actors[1][fields.actor.entity][fields.entity.id] = -100
    assert(not pcall(layers.join, invalid, codec.decode(stableBytes)))

    for _, layout in ipairs({ "single", "same", "split", "dimension", "disconnected" }) do
        local source = schema.unpack(codec.decode(complete), 42)
        source.connected = (layout == "single" or layout == "disconnected") and 3 or 15
        source.locations = {
            { 0, 0, 84, 0, 0 },
            { 1, 0, 84, 0, 0 },
            { 2, layout == "dimension" and 1 or 0, layout == "split" and 85 or 84, 0, 0 },
            { 3, 0, 86, 0, 0 },
        }
        local memo, projections = {}, {}
        local firstActor, firstGroup, firstStable
        if layout == "same" then
            memo[source.actors] = false
        end
        local peers = source.connected == 3 and 1 or 3
        for slot = 1, peers do
            source.slot = slot
            local dynamic, dependency = layers.split(source, memo, projections)
            if slot == 1 then
                firstActor = dynamic.actors[1]
                firstGroup, firstStable = dynamic.actors, dependency[2]
            elseif slot == 2 then
                assert(firstActor == dynamic.actors[1], "Shared actor projected again")
                assert((firstGroup == dynamic.actors) == (layout == "same"))
                assert((firstStable == dependency[2]) == (layout == "same"))
            else
                local separate = schema.unpack(codec.decode(complete), 42).actors[1]
                separate[fields.actor.inventory][fields.inventory.resources] =
                    { 10, 1, 5, 0, 0, 0, 0 }
                source.actors = { table.unpack(source.actors) }
                source.actors[1] = separate
                dynamic, dependency = layers.split(source, memo, projections)
                assert(
                    dynamic.actors[1] ~= firstActor,
                    "Distinct actor inherited the first inventory"
                )
            end
            assert(codec.encode(dynamic.room) == codec.encode(layers.split(source).room))
            local dynamicBytes = codec.encode(schema.pack(dynamic), memo)
            local dependencyBytes = codec.encode(dependency, memo)
            local joined = layers.join(
                schema.unpack(codec.decode(dynamicBytes), 42),
                codec.decode(dependencyBytes)
            )
            assert(codec.encode(schema.pack(joined)) == codec.encode(schema.pack(source)))
            if slot == 1 then
                local cached = memo[source.room[fields.room.entities]]
                if layout == "same" then
                    assert(
                        cached and cached.bytes == codec.encode(source.room[fields.room.entities])
                    )
                else
                    assert(cached == nil, "Room fragments cached without another viewer")
                end
            end
        end
        if peers == 1 then
            assert(next(memo) == nil, "Single recipient acquired extra encoding fragments")
        end
    end
end
print("state layers round trips, dependency identity and connected same-room fragment reuse passed")

-- Every peer gets one complete combat tick regardless of its optional byte budget.
local Entity, Room, Actor = fields.entity, fields.room, fields.actor
local projectCalls = 0
local function project(raw, player)
    projectCalls = projectCalls + 1
    return (player and "smooth" or "exact:") .. raw, player, -0.0, 42.5, 24.0, 10.0
end
local function expand(wire)
    if wire:sub(1, 6) == "smooth" then
        return "draw:" .. wire:sub(7), true, -0.0, 42.5, 24.0, 10.0
    end
    return wire:sub(7), false, -0.0, 42.5, 24.0, 10.0
end
local combat = dofile(root .. "/src/bridge/sync/layers.lua")(fields, project, expand)
local view = schema.unpack(codec.decode(codec.encode(workloads[1].value)), 42)
local source = view.actors[1][Actor.entity][Entity.id]
local function row(id, x, parent, spawner, path)
    return {
        [Entity.id] = id,
        [Entity.position] = { x, 10 },
        [Entity.parent] = parent,
        [Entity.spawner] = spawner,
        [Entity.laserPath] = path,
        [Entity.typed] = { 6 },
    }
end
local enemyId, shotId, laserId = 501, 502, 503
local rows = {
    row(enemyId, 21, 0, 0),
    row(shotId, 23, 0, enemyId),
    row(laserId, 24, 0, source, "one"),
    row(504, 25, source, enemyId, "enemy"),
    row(505, 26, 0, 0, "unknown"),
    row(506, 27, source, 0, "two"),
}
rows[3][Entity.position], rows[3][Entity.typed] = { 24.0, 10.0 }, { 90.0, 90.0, 89.0 }
rows[3][Entity.common], rows[3][Entity.sprite] =
    { [fields.entityCommon.spriteRotation] = 45.0 }, { [fields.sprite.rotation] = 45.0 }
rows[4][Entity.typed] = { 90.0, 90, -0.0 }
rows[3][Entity.laserEndPoint] = { -0.0, 42.5 }
rows[4][Entity.laserEndPoint] = { 11, 42.5 }
rows[5][Entity.laserEndPoint] = { 0.0, 42.5 }
view.room[Room.entities] = rows
local projections = {}
local core, stable, none = combat.split(view, nil, projections, 0)
assert(not none and projectCalls == 4 and rows[3][Entity.laserPath] == "one")
local budget = #string.pack(">i8s2", laserId, "one")
local _, _, detail = combat.split(view, nil, projections, budget)
local _, _, all = combat.split(view, nil, projections, 2 * budget)
local _, _, small = combat.split(view, nil, projections, budget - 1)
assert(not small and #detail == budget and #all == 2 * budget and projectCalls == 4)
local id, raw = string.unpack(">i8s2", detail)
assert((id == laserId and raw == "one") or (id == 506 and raw == "two"))
assert(core.room[Room.entities][3][Entity.laserEndPoint] == true)
assert(core.room[Room.entities][4][Entity.laserEndPoint][1] == 11)
assert(1 / core.room[Room.entities][5][Entity.laserEndPoint][1] == math.huge)
assert(core.room[Room.entities][3][Entity.position] == true)
assert(
    core.room[Room.entities][3][Entity.typed][2] == true
        and core.room[Room.entities][3][Entity.typed][3] == 89.0
)
assert(core.room[Room.entities][3][Entity.sprite][fields.sprite.rotation] == true)
assert(math.type(core.room[Room.entities][4][Entity.typed][2]) == "integer")
assert(rows[3][Entity.typed][2] == 90.0 and rows[3][Entity.sprite][fields.sprite.rotation] == 45.0)
local accepted = combat.join(core, stable)
assert(accepted.room[Room.entities][3][Entity.position][1] == 24.0)
assert(accepted.room[Room.entities][3][Entity.typed][2] == 90.0)
assert(accepted.room[Room.entities][3][Entity.sprite][fields.sprite.rotation] == 45.0)
assert(
    1 / accepted.room[Room.entities][3][Entity.laserEndPoint][1] == -math.huge
        and accepted.room[Room.entities][3][Entity.laserEndPoint][2] == 42.5
)
local entities = accepted.room[Room.entities]
assert(
    accepted.tick == 42
        and entities[1][Entity.position][1] == 21
        and entities[1][Entity.typed][1] == 6
)
assert(
    entities[2][Entity.spawner] == entities[1][Entity.id] and entities[2][Entity.position][1] == 23
)
assert(
    entities[3][Entity.laserPath] == "draw:one"
        and entities[4][Entity.laserPath] == "enemy"
        and entities[5][Entity.laserPath] == "unknown"
)
assert(
    accepted.laserRefinements[laserId]
        and accepted.laserRefinements[506]
        and not accepted.laserRefinements[504]
        and not accepted.laserRefinements[505]
)
print(
    "Combat core preserves shooter and hazards, player-only refinement and per-peer budgets passed"
)

-- The arc is attached to a tear whose position is not its drawing origin.
-- Verify that reconstruction uses only the reported path and keeps the exact
-- refinement key. Enemy, modded, and mismatching poses keep their scalars.
do
    local fixture = dofile(root .. "/tests/fixtures/codec_view.lua")(root)
    local E, S, L = fields.entity, fields.sprite, fields.laser
    local rotation = fields.entityCommon.spriteRotation
    local beams = { fixture.entity(1) }
    local scene = fixture.view(1, beams)
    scene.modStates = false
    local owner = scene.actors[1][Actor.entity][E.id]
    local path = function(bytes, player)
        return bytes, player ~= false, 13.0, 14.0, 10.0, 10.0
    end
    local split = dofile(root .. "/src/bridge/sync/layers.lua")(fields, path, path)
    local angle = math.deg(math.atan(4, 3))
    for i = 2, 8 do
        local beam = fixture.entity(i)
        beams[i] = beam
        beam[E.type], beam[E.laserPath] = types.ENTITY_LASER, "arc"
        beam[E.spawner], beam[E.parent] = owner, beams[1][E.id]
        beam[E.position], beam[E.laserEndPoint] = { 10.0, 10.0 }, { 13.0, 14.0 }
        local degrees = angle + 0.00001
        beam[E.typed] = { degrees, degrees, degrees, 5.00001 }
        beam[E.common][rotation] = degrees - 90.0
        beam[E.sprite][S.path] = "gfx/007.010_Electric Laser.anm2"
        beam[E.sprite][S.rotation] = degrees - 90.0
    end
    beams[3][E.spawner] = enemyId
    beams[4][E.compatibility] = { 1 }
    beams[5][E.sprite][S.path] = "mods/beam.anm2"
    beams[6][E.typed][L.maxDistance] = 5.001
    beams[7][E.typed][L.angle] = angle + 0.001
    beams[8][E.common][rotation] = angle
    local original = codec.encode(beams)
    local realtime, dependency = split.split(scene)
    local projected = realtime.room[Room.entities]
    assert(projected[2][E.typed][L.angle] == true and projected[2][E.typed][L.maxDistance] == true)
    assert(projected[2][E.common][rotation] == true)
    for i = 3, #beams do
        assert(projected[i][E.typed][L.angle] == beams[i][E.typed][L.angle])
    end
    local function decode()
        return schema.unpack(codec.decode(codec.encode(schema.pack(realtime))), scene.tick)
    end
    local rebuilt = split.join(decode(), dependency)
    local actual = rebuilt.room[Room.entities]
    local arc = actual[2]
    assert(arc[E.position][1] == 10 and arc[E.laserEndPoint][2] == 14)
    assert(arc[E.parent] == 1 and rebuilt.laserRefinements[2] == "arc")
    for _, key in ipairs({ L.angle, L.degrees, L.lastDegrees }) do
        assert(arc[E.typed][key] == angle)
    end
    assert(arc[E.typed][L.maxDistance] == 5 and arc[E.sprite][S.rotation] == angle - 90)
    for i = 3, #beams do
        assert(codec.encode(actual[i]) == codec.encode(beams[i]))
    end
    local malformed = decode()
    malformed.room[Room.entities][2][E.typed][L.maxDistance] = 4.0
    assert(not pcall(split.join, malformed, dependency))
    assert(codec.encode(beams) == original, "Projection mutated a shared pose")
end
