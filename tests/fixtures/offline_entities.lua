-- Allocations differ from authoritative IDs; only selected-room entities are enumerated.
return function(root)
    local enums = dofile(root .. "/tests/fixtures/game_enums.lua")
    local reconcile = dofile(root .. "/src/bridge/sync/entities.lua")(
        dofile(root .. "/src/bridge/sync/fields.lua")
    )(enums.EntityType, enums.PickupVariant)
    local fixture, allocations, refs, spawned, removed, room = {}, {}, {}, 0, 0, "0:1"
    local linkNames = { Parent = true, SpawnerEntity = true, Child = true, Target = true }
    local linkWrites = 0
    local function new(id, kind, variant, subtype, selectedRoom)
        local links = {}
        local e = setmetatable({
            Type = kind,
            Variant = variant,
            SubType = subtype,
            room = selectedRoom,
            data = { __isaac_lan_replica = id },
            identifier = id,
            alive = true,
            allocated = true,
        }, {
            __index = function(_, name)
                return links[name]
            end,
            __newindex = function(self, name, value)
                if linkNames[name] then
                    linkWrites = linkWrites + 1
                    links[name] = value
                else
                    rawset(self, name, value)
                end
            end,
        })
        function e:Exists()
            return self.alive
        end
        function e:GetData()
            return self.data
        end
        function e:GetSprite()
            return self
        end
        allocations[#allocations + 1] = e
        return e
    end
    local function ref(id)
        local e = refs[id]
        return e and e.alive and e or nil
    end
    local function identifier(e)
        return e and e.identifier or 0
    end
    function fixture.reset()
        allocations, refs, spawned, removed, room = {}, {}, 0, 0, "0:1"
        linkWrites = 0
        -- An unrelated player and a second room must survive reconciliation.
        refs[-1] = new(-1, 1, 0, 0, room)
        refs[900] = new(900, 10, 0, 0, "0:2")
    end
    fixture.ref = ref
    function fixture.linkWrites()
        return linkWrites
    end
    function fixture.apply(
        selectedRoom,
        values,
        implicitSegments,
        invalidateData,
        factoryLimit,
        failedSpawn,
        onApply
    )
        room = selectedRoom
        reconcile(values, {
            ref = ref,
            linksEmpty = fixture.linksEmpty,
            link = fixture.link,
            key = function(e)
                return e
            end,
            spawn = function(v, _, subtype)
                spawned = spawned + 1
                if v[1] == failedSpawn then
                    return nil
                end
                if factoryLimit then
                    local active = {}
                    for _, existing in ipairs(allocations) do
                        if existing.allocated and existing.Type == v[2] then
                            active[#active + 1] = existing
                        end
                    end
                    if #active >= factoryLimit then
                        active[1].alive, active[1].allocated = false, false
                    end
                end
                if invalidateData then
                    for _, existing in ipairs(allocations) do
                        existing.data = {}
                    end
                end
                local e = new(v[1], v[2], v[3], subtype, room)
                e.spawnSubtype = subtype
                if implicitSegments and v[2] == 62 and subtype == 0 then
                    local child = new(nil, 62, v[3], 1, room)
                    child.Parent, e.Child = e, child
                end
                return e
            end,
            discard = function(e)
                if e.Parent then
                    e.Parent.Child = nil
                end
                e.alive = false
                removed = removed + 1
            end,
            reclaim = function()
                for _, existing in ipairs(allocations) do
                    if not existing.alive then
                        existing.allocated = false
                    end
                end
            end,
            apply = function(e, v)
                e.Variant, e.SubType, e.room = v[3], v[4], room
                e.identifier = v[1]
                refs[v[1]] = e
                if onApply then
                    onApply(e, v)
                end
            end,
            entities = function()
                local values = {}
                for _, e in ipairs(allocations) do
                    if e.room == room and e.alive then
                        values[#values + 1] = e
                    end
                end
                return values
            end,
        })
        return fixture.read()
    end
    function fixture.read()
        local values = {}
        for _, e in ipairs(allocations) do
            if e.alive then
                values[#values + 1] = {
                    identifier(e),
                    e.Type,
                    e.Variant,
                    e.SubType,
                    identifier(e.Parent),
                    identifier(e.SpawnerEntity),
                    identifier(e.Child),
                    identifier(e.Target),
                    e.room,
                    e.spawnSubtype or 0,
                }
            end
        end
        table.sort(values, function(a, b)
            return a[1] < b[1]
        end)
        return { values, spawned, removed }
    end
    fixture.reset()
    return fixture
end
