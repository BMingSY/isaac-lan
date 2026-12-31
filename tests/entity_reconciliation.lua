local root = assert(arg[1])
local fixture = dofile(root .. "/tests/fixtures/offline_entities.lua")(root)
local E = dofile(root .. "/src/bridge/sync/fields.lua").entity
local function entity(id, kind, parent, variant)
    return {
        [E.id] = id,
        [E.type] = kind,
        [E.variant] = variant or 0,
        [E.subtype] = 0,
        [E.parent] = parent or 0,
        [E.spawner] = parent or 0,
        [E.child] = 0,
        [E.target] = 0,
    }
end
local values = { entity(1, 2, -1), entity(2, 2, -1) }
fixture.apply("0:1", values)
local writes = fixture.linkWrites()
assert(writes == 4)
fixture.ref(1).data = 17
for _ = 1, 10 do
    fixture.apply("0:1", values)
end
assert(fixture.ref(1).data == 17, "Reconciliation replaced scalar entity data")
assert(fixture.linkWrites() == writes, "Repeated view rebound unchanged native references")
-- A native callback may change a link without changing the incoming snapshot.
fixture.ref(1).Parent = fixture.ref(2)
fixture.apply("0:1", values)
assert(fixture.ref(1).Parent == fixture.ref(-1), "Native link drift was not repaired")
-- An existing authoritative ID may now refer to a different native allocation.
values = { entity(1, 2, 2), entity(2, 10) }
values[1][E.child], values[1][E.target] = 2, 2
fixture.apply("0:1", values)
local oldTarget = fixture.ref(2)
values[2] = entity(2, 10, nil, 1)
fixture.apply("0:1", values)
assert(not oldTarget.alive and fixture.ref(2) ~= oldTarget)
assert(fixture.ref(1).Parent == fixture.ref(2))
assert(fixture.ref(1).SpawnerEntity == fixture.ref(2))
assert(fixture.ref(1).Child == fixture.ref(2))
assert(fixture.ref(1).Target == fixture.ref(2))
values[1] = entity(1, 2)
fixture.apply("0:1", { values[1] })
assert(not fixture.ref(1).Parent and not fixture.ref(1).SpawnerEntity)
assert(not fixture.ref(1).Child and not fixture.ref(1).Target)
-- A factory call can evict a previously validated allocation later in the view.
fixture.reset()
fixture.apply("0:1", { entity(1, 2, -1), entity(2, 2, -1) }, false, false, 2)
fixture.apply("0:1", { entity(3, 2, -1), entity(1, 2, -1), entity(2, 2, -1) }, false, false, 2)
assert(fixture.ref(1) and fixture.ref(2), "Borrowed refs survived a pool eviction")
assert(fixture.ref(1).Parent == fixture.ref(-1))
-- Applying one row may retire another cached native allocation. The next row
-- must recreate that identity before the field adapter sees its Sprite.
fixture.reset()
fixture.apply("0:1", { entity(1, 2, -1), entity(2, 2, -1) })
local retired = fixture.ref(2)
local previousSpawned = fixture.read()[2]
fixture.apply(
    "0:1",
    { entity(1, 2, -1), entity(2, 2, -1) },
    false,
    false,
    nil,
    nil,
    function(_, value)
        if value[1] == 1 then
            retired.alive = false
        end
    end
)
assert(fixture.ref(2) and fixture.ref(2) ~= retired, "Retired cached entity was reused")
assert(fixture.read()[2] == previousSpawned + 1, "Retired cached entity was not recreated")
-- View-local refs must not retain entities when another room is installed.
fixture.apply("0:2", { entity(4, 2, -1) })
assert(fixture.ref(4).Parent == fixture.ref(-1))
fixture.apply("0:1", {})
assert(not fixture.ref(1) and not fixture.ref(2))
-- Applying a later row invalidates an earlier cached allocation. Never
-- pass the retired Sprite to the link adapter, even without a new spawn.
fixture.reset()
local original = { entity(1, 3), entity(2, 3, 1) }
fixture.apply("0:1", original)
local stale = fixture.ref(1)
local ok, err = pcall(fixture.apply, "0:1", original, false, false, nil, nil, function(_, value)
    if value[E.id] == 2 then
        stale.alive = false
    end
end)
assert(not ok and err:find("identity missing id=1"))
fixture.apply("0:1", original)
assert(fixture.ref(1) ~= stale and fixture.ref(2).Parent == fixture.ref(1))
-- Both the initial factory call and a collectible Morph can synchronously
-- remove their result. The next allocation must own all writes and links.
local enums = dofile(root .. "/tests/fixtures/game_enums.lua")
local reconcile = dofile(root .. "/src/bridge/sync/entities.lua")(
    dofile(root .. "/src/bridge/sync/fields.lua")
)(enums.EntityType, enums.PickupVariant)
for _, phase in ipairs({ "spawn", "morph", "persistent" }) do
    local spawns, writes, bound, current = 0, 0, 0, nil
    local function active(e)
        assert(e.alive and e == current, "Touched expired pedestal")
        writes = writes + 1
    end
    local context = {
        ref = function(id)
            if id == 1 then
                return current
            end
        end,
        entities = function()
            return {}
        end,
        key = function(e)
            return e
        end,
        spawn = function()
            spawns = spawns + 1
            current = {
                Type = 5,
                Variant = 100,
                SubType = 1,
                alive = phase == "morph" or phase == "spawn" and spawns == 2,
                Exists = function(e)
                    return e.alive
                end,
                GetData = function(e)
                    active(e)
                    return {}
                end,
            }
            return current
        end,
        restorePedestal = function(e)
            assert(e.alive)
            e.alive = spawns == 2
        end,
        apply = active,
        link = function(e)
            assert(e == current and e.alive)
            bound = bound + 1
        end,
    }
    ok = pcall(reconcile, { entity(1, 5, 0, 100) }, context)
    assert(spawns == 2 and ok == (phase ~= "persistent"))
    assert(writes == (ok and 2 or 0) and bound == (ok and 1 or 0))
end
do
    fixture.reset()
    local projectile = entity(1, 9)
    projectile[E.minecart] = 0
    local skipped, reads = 0, 0
    fixture.linksEmpty = function(e)
        reads = reads + 1
        return not (e.Parent or e.Child or e.SpawnerEntity or e.minecart)
    end
    fixture.link = function(e, v, ref, unchanged)
        if unchanged then
            skipped = skipped + 1
        else
            e.minecart = ref(v[E.minecart])
        end
    end
    fixture.apply("0:1", { projectile })
    local shot = fixture.ref(1)
    assert(skipped == 1)
    for _, name in ipairs({ "Parent", "Child", "SpawnerEntity", "minecart", "Target" }) do
        shot[name] = fixture.ref(-1)
        fixture.apply("0:1", { projectile })
        assert(skipped == 1 and not shot[name], name)
    end
    projectile[E.spawner] = -1
    fixture.apply("0:1", { projectile })
    assert(shot.SpawnerEntity == fixture.ref(-1) and reads == 5)
end
print("Entity reconciliation preserves references and avoids repeated bindings")
