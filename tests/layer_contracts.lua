local root = assert(arg[1])
local testInput = dofile(root .. "/tests/support/input.lua")
local enums = dofile(root .. "/tests/fixtures/game_enums.lua")
local function module(name)
    return dofile(root .. "/src/bridge/" .. name .. ".lua")
end
local codec, schema = module("sync/codec"), module("sync/world_schema")
-- Split views require revision-matched dependencies and the current schema.
local tuple = {
    schema.VERSION,
    42,
    80,
    6,
    4,
    3,
    {},
    {},
    {},
    1,
    {},
    {},
    "progress",
    7,
    "events",
    {},
    5,
    false,
    { 1, 0.5 },
    string.rep(string.pack(">i4B", 0, 0), 15),
    "",
    0,
    string.pack(">I4", 0),
    false,
    false,
}
local view = schema.unpack(tuple, 42)
assert(view.slot == 1 and view.stage == 6 and view.epoch == 7 and view.curses == 5)
assert(view.modStates == false and codec.encode(schema.pack(view)) == codec.encode(tuple))
assert(not pcall(schema.unpack, tuple, 41))
local malformed = { table.unpack(tuple) }
for prior = 16, schema.VERSION - 1 do
    malformed[1] = prior
    assert(not pcall(schema.unpack, malformed, 42))
end
malformed[1], malformed[#tuple + 1] = schema.VERSION, true
assert(not pcall(schema.unpack, malformed, 42))
view.room = nil
assert(not pcall(schema.pack, view))

local order, ready, stage, stageType = {}, true, 6, 4
local sourceRoom
local native = {
    rooms_ready = function()
        return ready
    end,
    rooms_begin_floor = function(same, animation, source)
        sourceRoom = source
        order[#order + 1] = "floor:" .. same .. ":" .. animation
        return true
    end,
    rewind_begin = function(bytes)
        assert(bytes == "native checkpoint")
        order[#order + 1] = "rewind"
        return true
    end,
    r_key_begin = function()
        order[#order + 1] = "r-key"
        return true
    end,
    victory_lap_begin = function()
        order[#order + 1] = "victory-lap"
        return true
    end,
    rooms_begin_cinematic = function()
        order[#order + 1] = "cinematic"
        return true
    end,
}
local level = {
    GetStage = function()
        return stage
    end,
    GetStageType = function()
        return stageType
    end,
    SetStage = function(_, s, t)
        stage, stageType = s, t
        order[#order + 1] = "set-stage"
    end,
}
local home = module("compat/routes/home")(enums.LevelStage, enums.StageType)
local floor = module("runtime/floor")(native, home)
local adapters = {
    home,
    module("compat/items/hourglass"),
    module("compat/items/r_key"),
    module("compat/routes/victory_lap"),
}
local compatibility = module("compat/transitions")(adapters)
assert(not pcall(module("compat/transitions"), { home, home }))
local begin = module("runtime/transitions")(native, floor, compatibility, function()
    return level
end, function()
    order[#order + 1] = "reset"
end, function(animation, same, departure)
    order[#order + 1] = "departure:"
        .. animation
        .. ":"
        .. tostring(same)
        .. ":"
        .. table.concat(departure or {}, ":")
end)
assert(begin(8, 4, 4, 0, false, nil, 0, 0, -8, { "LightTravel" }))
assert(sourceRoom == -8, "Floor event lost the authoritative departure room")
assert(table.concat(order, ",") == "reset,set-stage,floor:0:0,departure:0:false:LightTravel")
assert(not begin(8, 1, 0, 0, false, false, 1) and #order == 4)
assert(not begin(7, 1, 0, 0, false) and #order == 4)
assert(sourceRoom == -8, "Rejected events replaced the pending floor source")
ready = false
assert(floor.waiting() and not floor.ready(level, 8, 4, 4))
ready = true
assert(floor.ready(level, 8, 4, 4))
for index, event in ipairs({
    { "native checkpoint", false, 0, "rewind" },
    { false, 1, 0, "r-key" },
    { false, 2, 0, "victory-lap" },
    { false, 0, 25, "cinematic" },
    -- Preserve the existing precedence for an event carrying overlapping flags.
    { "native checkpoint", 1, 25, "cinematic" },
    { "native checkpoint", 1, 0, "rewind" },
}) do
    order = {}
    assert(begin(8 + index, 1, 0, 12, true, event[1], event[2], event[3]))
    assert(table.concat(order, ",") == "reset," .. event[4])
end
native.rewind_begin = function()
    return false
end
order = {}
assert(not pcall(begin, 20, 1, 0, 12, false, "native checkpoint"))
assert(
    table.concat(order, ",") == "reset",
    "Native failure must not fall through to another operation"
)
assert(not begin(20, 1, 0, 0, false), "A failed accepted epoch must not run twice")
floor.reset()
assert(begin(1, 1, 0, 0, false, nil, 0, 0, 84), "A new run must clear the previous epoch barrier")
assert(sourceRoom == 84, "A new run retained the previous special-room source")

-- Execute the extracted render entry with no entity updates. It must still
-- decode native held input and select the local room without global unpack.
local rendered, now, statusCalls = 0, 1000, 0
local env = setmetatable({
    Vector = function(x, y)
        return {
            X = x,
            Y = y,
            Length = function()
                return 0
            end,
        }
    end,
    Isaac = {
        GetTime = function()
            return now
        end,
    },
    Game = function()
        return {
            GetRoom = function()
                return {
                    IsMirrorWorld = function()
                        return false
                    end,
                }
            end,
        }
    end,
    _IsaacLanStatus = function()
        statusCalls = statusCalls + 1
        return { pause = 0, slot = 1 }
    end,
}, { __index = _G })
local motion = assert(loadfile(root .. "/src/bridge/presentation/motion.lua", "t", env))()(
    dofile(root .. "/src/bridge/sync/fields.lua")
)({
    rooms_with_player = function(slot, fn)
        assert(slot == 1)
        fn()
        rendered = rendered + 1
        return true
    end,
}, {}, {
    vector = env.Vector,
    player = function()
        error("An empty view must not access actors")
    end,
    clock = env.Isaac.GetTime,
    status = env._IsaacLanStatus,
    room = function()
        return env.Game():GetRoom()
    end,
})
local input = testInput.buttons(1 << 1)
motion.present(input, 1, {}, {}, function() end, -1)
assert(rendered == 0 and statusCalls == 0)
motion.present(input, 1, {}, {}, function() end, 1)
assert(rendered == 0 and statusCalls == 1)
now = 1016
motion.present(input, 2, {}, {}, function() end, 1)
assert(rendered == 0, "An empty view must not enter a player room")
motion.reset()

-- Consolidated native fixtures must initialize in the ordinary game sandbox.
-- File exports are optional diagnostics; they cannot gate movement assertions.
for _, name in ipairs({ "state_motion", "state_floor_items", "state_mod_integrations" }) do
    local capturedInput
    local frame, gate = function() end, function(capture)
        capturedInput = capture
    end
    local sandbox = setmetatable({
        io = false,
        _IsaacLanTest = { host = false, port = "30320", movementPrediction = true },
        _IsaacLanTestInput = testInput,
        _IsaacLanFrame = frame,
        _IsaacLan = {
            net_gate = gate,
            api_send = function() end,
            api_receive = function() end,
            movement_prediction = true,
        },
        _IsaacLanModules = { ["api/codec"] = module("api/codec") },
        IsaacLAN = {
            Attach = function()
                return {
                    Close = function() end,
                    Action = function()
                        return {}
                    end,
                    OnLocalRender = function() end,
                }
            end,
        },
        Isaac = { AddCallback = function() end },
        ModCallbacks = { MC_POST_RENDER = 1 },
        GridEntityType = { GRID_ROCK = 2, GRID_POOP = 14 },
        EntityType = { ENTITY_STONEHEAD = 42 },
        Vector = env.Vector,
    }, { __index = _G })
    assert(loadfile(root .. "/tests/" .. name .. ".lua", "t", sandbox))()
    assert(sandbox._IsaacLanFrame ~= frame and sandbox._IsaacLan.net_gate ~= gate)
    if name == "state_mod_integrations" then
        sandbox._IsaacLan.net_gate()
        assert(testInput.decode(capturedInput()).triggered == 0)
    end
end
print("PASS stable world wire fields and coordinated compatibility transitions")
