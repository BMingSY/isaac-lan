local root = assert(arg[1])
local runtime = dofile(root .. "/tests/fixtures/api_runtime.lua")(root)
local codec = dofile(root .. "/src/bridge/sync/codec.lua")
local schema = dofile(root .. "/src/bridge/sync/world_schema.lua")
local fields = dofile(root .. "/src/bridge/sync/fields.lua")
local layers = dofile(root .. "/src/bridge/sync/layers.lua")(fields)
local base = dofile(root .. "/tests/fixtures/codec_workloads.lua")(root)[1].value
-- The codec workload predates the later inventory slots moved to the stable layer.
for _, actor in ipairs(schema.unpack(base, 42).actors) do
    local inventory = actor[fields.actor.inventory]
    for field = #inventory + 1, fields.inventory.smeltedTrinkets do
        inventory[field] = false
    end
end
local host, guest = runtime.peer(0), runtime.peer(1)
host.positions["1"], guest.positions["1"] =
    { index = 91, dimension = 1 }, { index = 91, dimension = 1 }
local h, g = host.api:Attach({}, "fixture"), guest.api:Attach({}, "fixture")
local noop = function() end
local function unexpected()
    error("callback on the wrong peer")
end
local function body(hash, kind)
    return {
        hash = hash,
        type = kind,
        GetPlayerType = function(self)
            return self.type
        end,
    }
end
-- Different physical indices on each machine, including a second body owned by P2.
host.tick, guest.tick = 72, 72
host.actors = { body(22, 2), body(11, 1), body(23, 3) }
guest.actors = { body(101, 1), body(103, 3), body(102, 2) }
local function actor(index, owner, role)
    return { index = index, owner = owner, role = role }
end
host.env._IsaacLan.api_actors = function()
    return { actor(1, 1, 1), actor(0, 2, 1), actor(2, 2, 2) }
end
guest.env._IsaacLan.api_actors = function()
    return { actor(0, 1, 1), actor(2, 2, 1), actor(1, 2, 2) }
end
local resource = { amount = 9, obsolete = true, text = string.rep("x", 3000) }
local mirrors, changes, clears = {}, {}, {}
local function mirror(id)
    return function(value, ctx)
        local key = ctx.playerId or id
        if value == nil then
            assert(not ctx.player, "teardown retained an engine object")
            clears[key] = (clears[key] or 0) + 1
        else
            if ctx.playerId then
                assert(ctx.player and ctx.player:GetPlayerType() == value)
            end
            assert(ctx.runId == guest.env._IsaacLan.api_info().runId and ctx.tick == guest.tick)
            changes[key] = (changes[key] or 0) + 1
        end
        mirrors[key] = value
    end
end
local function register(handle, id, scope, capture, apply, version)
    return handle:RegisterState({
        id = id,
        scope = scope,
        version = version,
        capture = capture,
        apply = apply,
    })
end
local amountAtViewUpdate
g:On("ViewUpdated", function()
    amountAtViewUpdate = type(mirrors.resources) == "table" and mirrors.resources.amount
end)
local releaseRun = register(h, "resources", "run", function(ctx)
    assert(not ctx.playerId and not ctx.player and host.scope == nil)
    return resource
end, unexpected)
register(h, "attribute", "player", function(ctx)
    assert(ctx.ownerId == host.scope + 1 and ctx.player)
    return ctx.player:GetPlayerType()
end, unexpected)
local releaseGuestPlayer = register(g, "attribute", "player", unexpected, mirror("attribute"))
register(g, "resources", "run", unexpected, mirror("resources"))
register(h, "host-only", "run", function()
    return 7
end, unexpected)
register(g, "guest-only", "run", unexpected, unexpected)
register(h, "versioned", "run", function()
    return true
end, unexpected, 2)
register(g, "versioned", "run", unexpected, unexpected, 1)
register(h, "other-scope", "run", function()
    return 1
end, unexpected)
register(g, "other-scope", "player", unexpected, unexpected)
assert(not pcall(register, h, "resources", "run", noop, noop))
assert(not pcall(register, h, "bad scope", "entity", noop, noop))
assert(not pcall(register, h, "unsupported", "entity", noop, noop))
assert(not pcall(register, h, "zero", "run", noop, noop, 0))

-- Use independent wire trees, the same stable dependency and schema as normal play.
local function snapshot()
    local view = schema.unpack(codec.decode(codec.encode(base)), 42)
    view.modStates = host.bridge.states.capture()
    local fast, stable = layers.split(view)
    assert(fast.modStates == false)
    local bytes = codec.encode(stable)
    return layers.join(
        schema.unpack(codec.decode(codec.encode(schema.pack(fast))), 42),
        codec.decode(bytes)
    ).modStates,
        bytes
end
local function transfer()
    host.bridge.commit()
    local records, stable = snapshot()
    guest.bridge.commit(records)
    assert(host.scope == nil and guest.scope == nil)
    return stable
end
local before = transfer()
assert(mirrors.resources.text == resource.text and mirrors["p2:2"] == 3 and amountAtViewUpdate == 9)
assert(mirrors["p1:1"] == 1 and mirrors["p2:1"] == 2)
mirrors.resources.text = "local"
assert(resource.text ~= "local" and transfer() == before)
assert(changes.resources == 1 and changes["p2:2"] == 1)
resource.amount, resource.obsolete = 2, nil
assert(transfer() ~= before and amountAtViewUpdate == 2 and mirrors.resources.obsolete == nil)

guest.actors[3] = body(202, 2)
transfer()
assert(changes["p2:1"] == 2 and changes.resources == 2)
guest.actors[3].type, host.actors[1].type = 4, 4
transfer()
assert(mirrors["p2:1"] == 4)
host.connected = 1
transfer()
assert(clears["p2:2"] == 1 and clears["p2:1"] == 1 and mirrors["p2:1"] == nil)
host.connected = 3
transfer()
assert(mirrors["p2:2"] == 3)
resource = false
transfer()
assert(mirrors.resources == false)
resource = nil
transfer()
assert(mirrors.resources == nil and clears.resources == 1)

-- A rewind can restore an earlier value even if its tick went backwards. An
-- equal value still needs to be applied again after the world was replaced.
resource = { amount = 9 }
transfer()
resource.amount = 4
transfer()
assert(mirrors.resources.amount == 4)
resource.amount = 9
local applications, bodyApplications = changes.resources, changes["p1:1"]
host.epoch, guest.epoch = 2, 2
host.tick, guest.tick = 0, 0
transfer()
assert(
    mirrors.resources.amount == 9
        and changes.resources == applications + 1
        and clears.resources == 2
)
assert(changes["p1:1"] == bodyApplications + 1)
guest.active, guest.ready = 0, 0
guest.bridge.poll()
assert(mirrors.resources == nil and mirrors["p2:1"] == nil)
guest.active, guest.ready = 1, 1
transfer()
assert(mirrors.resources.amount == 9 and mirrors["p2:1"] == 4)
releaseGuestPlayer()
releaseGuestPlayer()
assert(mirrors["p2:2"] == nil and mirrors.resources)
releaseRun()
transfer()
assert(not mirrors.resources)

for _, peer in ipairs({ host, guest }) do
    assert(not table.concat(peer.logs):find("state_disabled", 1, true))
end

-- A faulty producer or consumer must not stop other integrations or run again every tick.
local invalidCalls, badReads, goodReads = 0, 0, 0
register(h, "broken", "run", function()
    invalidCalls = invalidCalls + 1
    return { function() end }
end, unexpected)
local oversizeReads = 0
register(h, "oversized", "player", function()
    oversizeReads = oversizeReads + 1
    return string.rep("x", 6000)
end, unexpected)
register(h, "ok", "run", function()
    return 8
end, unexpected)
register(g, "ok", "run", unexpected, function(v)
    if v then
        goodReads = goodReads + 1
    end
end)
register(h, "broken-consumer", "run", function()
    return 8
end, unexpected)
register(g, "broken-consumer", "run", unexpected, function(v)
    if v then
        badReads = badReads + 1
        error("fixture")
    end
end)
transfer()
transfer()
assert(invalidCalls == 1 and badReads == 1 and goodReads == 1 and oversizeReads == 3)
assert(table.concat(host.logs):find("state_group_size", 1, true))
register(h, "late", "run", function()
    return true
end, unexpected)
local bytes = host.bridge.states.capture()
local observed = 0
register(g, "late", "run", unexpected, function(v)
    if v then
        observed = observed + 1
    end
end)
guest.bridge.commit(bytes)
assert(observed == 1)
transfer()
assert(observed == 1)
g:Close()
g:Close()
assert(next(mirrors) == nil)
h:Close()
assert(host.bridge.states.capture() == false)
local solo = host.env._IsaacLanModules["api/sdk"].create({}, "solo")
register(solo, "unused", "run", unexpected, unexpected)()
solo:Close()
print(
    "PASS Mod state snapshots, split rooms, body identity, late join, rewind, cleanup and isolation"
)
