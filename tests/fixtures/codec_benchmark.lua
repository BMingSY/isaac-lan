local root = assert(arg[1])
local verifyOnly = arg[2] == "--verify"
local iterations = not verifyOnly and assert(tonumber(arg[2]))
local native = assert(_IsaacLanCodec)
local reference = dofile(root .. "/src/bridge/sync/codec.lua")
local fields = dofile(root .. "/src/bridge/sync/fields.lua")
local schema = dofile(root .. "/src/bridge/sync/world_schema.lua")
local makeLayers = dofile(root .. "/src/bridge/sync/layers.lua")
local types = dofile(root .. "/tests/fixtures/game_enums.lua").EntityType
local frame = dofile(root .. "/src/bridge/sync/combat_frame.lua")(fields, types)
local layers, workloads, fixture
if arg[3] then
    -- Recorded player beams can be approximated for drawing. Retain the raw
    -- geometry here so only the declared motion projection can differ.
    layers = makeLayers(fields)
    local file = assert(io.open(arg[3], "rb"))
    local bytes = file:read("*a")
    file:close()
    workloads = {
        {
            name = "recorded",
            value = reference.decode(bytes),
            memo = function()
                return {}
            end,
        },
    }
else
    layers = makeLayers(fields, assert(native.laser_project), assert(native.laser_expand))
    fixture = dofile(root .. "/tests/fixtures/codec_view.lua")(root)
    workloads = dofile(root .. "/tests/fixtures/codec_workloads.lua")(root, fixture)
end
local function checkProjection(actual, expected, dynamic)
    if dynamic:sub(1, 4) == "IRF\2" then
        local E = fields.entity
        local rows = actual.room[fields.room.entities]
        for i, source in ipairs(expected.room[fields.room.entities]) do
            if source[E.type] == types.ENTITY_TEAR or source[E.type] == types.ENTITY_PROJECTILE then
                local row = rows[i]
                for key, limit in pairs({ [E.position] = 1 / 128, [E.velocity] = 1 / 2048 }) do
                    for axis = 1, 2 do
                        assert(math.abs(row[key][axis] - source[key][axis]) <= limit)
                    end
                    row[key] = source[key]
                end
            end
        end
    end
    assert(reference.encode(schema.pack(actual)) == reference.encode(schema.pack(expected)))
end
local function transferWorkload(case, peers, splitRooms)
    local source = reference.decode(reference.encode(case.value))
    local view = schema.unpack(source, source[2])
    if fixture then
        local items = view.actors[1][fields.actor.inventory][fields.inventory.items]
        for slot = 1, peers do
            view.actors[slot + 1] = fixture.actor(slot, #items)
        end
    end
    view.connected, view.locations = (1 << (peers + 1)) - 1, {}
    for slot = 0, peers do
        view.locations[#view.locations + 1] = { slot, 0, 84 + (splitRooms and slot or 0), 0, 0 }
    end
    local views, expected, size = {}, {}, 0
    for slot = 1, peers do
        local projection = {}
        for name, value in pairs(view) do
            projection[name] = value
        end
        projection.slot = slot
        if splitRooms then
            projection.room = reference.decode(reference.encode(view.room))
        end
        views[slot] = projection
        local realtime, stable = layers.split(projection)
        local dynamic, dependency =
            frame.encode(realtime, schema, reference.encode), reference.encode(stable)
        local packed = reference.encode(schema.pack(realtime))
        if case.dense then
            assert(dynamic ~= packed, "Missing dense combat frame")
        end
        local decoded = frame.decode(dynamic, schema, native.state_decode_view)
        local portable = frame.decode(dynamic, schema, reference.decode)
        assert(
            reference.encode(decoded) == reference.encode(portable),
            "Native view changed real-time fields"
        )
        checkProjection(schema.unpack(decoded, view.tick), realtime, dynamic)
        expected[slot] = { realtime = dynamic, stable = dependency }
        size = size + #dynamic + #dependency
        local restored =
            layers.join(schema.unpack(portable, view.tick), reference.decode(dependency))
        checkProjection(restored, projection, dynamic)
    end
    return {
        bytes = size,
        run = function(encode, verify)
            local memo, projections = { [view.map] = false, [view.locations] = false }, {}
            for slot, projection in ipairs(views) do
                for _, actor in ipairs(projection.actors) do
                    if memo[actor] == nil then
                        memo[actor] = false
                    end
                end
                if memo[projection.room] == nil then
                    memo[projection.room] = false
                end
                local realtime, stable = layers.split(projection, memo, projections)
                local dynamic, dependency =
                    frame.encode(realtime, schema, encode, memo), encode(stable, memo)
                if verify then
                    assert(
                        dynamic == expected[slot].realtime and dependency == expected[slot].stable,
                        "Layered memo changed wire bytes"
                    )
                end
            end
        end,
    }
end
local function measure(fn)
    for _ = 1, 3 do
        fn()
    end
    collectgarbage("collect")
    local samples, sum = {}, 0
    for i = 1, iterations do
        local start = os.clock()
        fn()
        local cost = (os.clock() - start) * 1000
        samples[i], sum = cost, sum + cost
    end
    table.sort(samples)
    return sum / #samples, samples[math.ceil(#samples * 0.95)]
end
local function exercise(case, implementation, bytes, transfers)
    local memo = case.memo()
    for _ = 1, 3 do
        assert(implementation.encode(case.value, memo) == bytes, "Peer memo changed wire bytes")
    end
    for _, transfer in pairs(transfers) do
        transfer.run(implementation.encode, true)
    end
    if verifyOnly then
        return
    end
    for _, operation in ipairs({
        "encode",
        "decode",
        "decode-view",
        "encode-three-peers",
        "transfer-one-peer",
        "transfer-three-peers",
        "transfer-split-rooms",
    }) do
        local transfer = transfers[operation]
        local mean, p95 = measure(function()
            if transfer then
                transfer.run(implementation.encode)
            elseif operation == "decode" then
                implementation.decode(bytes)
            elseif operation == "decode-view" then
                implementation.view(bytes)
            elseif operation == "encode" then
                implementation.encode(case.value)
            else
                local memo = case.memo()
                for _ = 1, 3 do
                    implementation.encode(case.value, memo)
                end
            end
        end)
        io.write(
            string.format(
                '{"case":"%s","implementation":"%s","operation":"%s","bytes":%d,"samples":%d,"mean_ms":%.6f,"p95_ms":%.6f}\n',
                case.name,
                implementation.name,
                operation,
                transfer and transfer.bytes or #bytes,
                iterations,
                mean,
                p95
            )
        )
    end
end
for _, case in ipairs(workloads) do
    local bytes = reference.encode(case.value)
    assert(native.state_encode(case.value) == bytes)
    assert(reference.encode(native.state_decode(bytes)) == bytes)
    assert(reference.encode(native.state_decode_view(bytes)) == bytes)
    local transfers = {
        ["transfer-one-peer"] = transferWorkload(case, 1, false),
        ["transfer-three-peers"] = transferWorkload(case, 3, false),
        ["transfer-split-rooms"] = transferWorkload(case, 3, true),
    }
    for _, implementation in ipairs({
        {
            name = "lua",
            encode = reference.encode,
            decode = reference.decode,
            view = reference.decode,
        },
        {
            name = "native",
            encode = native.state_encode,
            decode = native.state_decode,
            view = native.state_decode_view,
        },
    }) do
        exercise(case, implementation, bytes, transfers)
    end
end
