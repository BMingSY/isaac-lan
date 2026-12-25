local root = assert(arg[1])
local enums = dofile(root .. "/tests/fixtures/game_enums.lua")
local schemas = dofile(root .. "/src/bridge/sync/entity_schema.lua")(enums.EntityType)
local env = setmetatable({
    PickupVariant = enums.PickupVariant,
    Vector = function(x, y)
        return { X = x, Y = y }
    end,
    Color = function(...)
        return { table.unpack({ ... }) }
    end,
    EntityFlag = { FLAG_RENDER_FLOOR = 2, FLAG_RENDER_WALL = 4, FLAG_NO_DAMAGE_BLINK = 1 },
    EntityCollisionClass = { ENTCOLL_NONE = 0 },
    EntityGridCollisionClass = { GRIDCOLL_NONE = 0 },
}, { __index = _G })
local assets, probes = {}, 0
env.Sprite = function()
    probes = probes + 1
    return {
        Load = function(self, path)
            self.file = path
        end,
        IsLoaded = function(self)
            return assets[self.file] ~= nil
        end,
        ReplaceSpritesheet = function(self, layer, path)
            self.layer, self.sheet = layer, path
        end,
        LoadGraphics = function() end,
    }
end
local laserReads, laserWrites = 0, 0
local sizeWrites = 0
local spriteChanges = true
local geometry = string.pack(">ff", 520, -180)
local dogma = dofile(root .. "/src/bridge/compat/bosses/dogma.lua")(
    env.Vector,
    enums.EntityType,
    enums.EffectVariant
)
local npcState = assert(loadfile(root .. "/src/bridge/sync/npc.lua", "t", env))()
local component = assert(loadfile(root .. "/src/bridge/sync/entity_codec.lua", "t", env))()(
    dofile(root .. "/src/bridge/sync/fields.lua")
)(
    {
        presentation_local_effect = function(kind, variant, subtype)
            return kind == 1000 and variant == 99 and subtype == 1
        end,
        entity_prepare = function()
            return true
        end,
        entity_size = function(sprite, value)
            sizeWrites = sizeWrites + 1
            if sprite.setSize then
                sprite.setSize(value)
            else
                rawset(sprite.entity, "Size", value)
            end
            return true
        end,
        entity_shadow = function()
            return ""
        end,
        entity_npc_boss = function(sprite, boss)
            assert(sprite.entity:ToNPC(), "Boss classification reached another native class")
            sprite.entity.boss = boss
            return true
        end,
        sprite_graphics_loaded = function(sprite, layer)
            assert(layer == sprite.layer)
            return assets[sprite.sheet or sprite.file] == true
        end,
        sprite_state = function(sprite, bytes, useLocalPose)
            if not bytes then
                return ""
            end
            sprite.usedLocalPose = useLocalPose
            return useLocalPose or spriteChanges
        end,
        laser_path = function(_, bytes)
            if bytes then
                assert(bytes == "native laser path")
                laserWrites = laserWrites + 1
                return true
            end
            laserReads = laserReads + 1
            return "native laser path"
        end,
    },
    schemas,
    npcState,
    dogma,
    {
        capture = function()
            return 0
        end,
        captureHeld = function()
            return 0
        end,
        applyHeld = function() end,
        apply = function() end,
    }
)
local function entity(kind, flags, npc)
    local e = {
        Type = kind,
        Variant = 0,
        SubType = 0,
        InitSeed = 123,
        FrameCount = 40,
        Position = { X = 12, Y = 13 },
        Velocity = { X = 2, Y = 3 },
        SpriteOffset = { X = 0, Y = 0 },
        SpriteScale = { X = 1, Y = 1 },
        Color = { R = 1, G = 1, B = 1, A = 1, RO = 0, GO = 0, BO = 0 },
        EndPoint = { X = 51, Y = 52 },
        SampleLaser = {},
        flags = flags,
        data = {},
        sprite = {},
        V1 = { X = 0, Y = 0 },
        V2 = { X = 0, Y = 0 },
        TargetPosition = { X = 320, Y = 280 },
        boss = false,
    }
    e.sprite.entity = e
    for _, name in ipairs(schemas.common) do
        e[name] = 0
    end
    for _, name in ipairs(schemas.byType[kind] or schemas.byType.npc) do
        e[name] = 0
    end
    e.Visible, e.DepthOffset = true, 10
    function e:Exists()
        return true
    end
    function e:GetData()
        return self.data
    end
    function e:ToLaser()
        return self
    end
    function e:ToTear()
        return self
    end
    function e:ToPickup()
        return self
    end
    function e:ToPlayer()
        return self
    end
    function e:ToNPC()
        return (npc or kind == enums.EntityType.ENTITY_BEAST) and self or nil
    end
    function e:IsBoss()
        return self.boss
    end
    function e:ToEffect()
        return self
    end
    function e:GetSprite()
        return self.sprite
    end
    function e:GetEntityFlags()
        return self.flags
    end
    function e:ClearEntityFlags(mask)
        self.flags = self.flags & ~mask
    end
    function e:AddEntityFlags(mask)
        self.flags = self.flags | mask
    end
    return e
end
local source, target = entity(7, 7), entity(7, 255)
local state = component.capture(source, false)
local codec = dofile(root .. "/src/bridge/sync/codec.lua")
local common, typed = {}, {}
for _, name in ipairs(schemas.common) do
    common[#common + 1] = source[name]
end
for _, name in ipairs(schemas.byType[7]) do
    typed[#typed + 1] = source[name]
end
local expected = {
    1,
    7,
    0,
    0,
    123,
    { 12, 13 },
    { 2, 3 },
    common,
    typed,
    false,
    0,
    0,
    0,
    0,
    { 0, 0 },
    { 1, 1 },
    { 1, 1, 1, 1, 0, 0, 0 },
    false, -- Unused entity-local frame counter is not transmitted.
    7,
    "native laser path",
    { 51, 52 },
    false,
    false,
    false,
    0,
    false,
    0,
    false,
    0, -- contact eligibility
}
assert(codec.encode(state) == codec.encode(expected), "Compact entity contract changed")
assert(state[1] == 1 and state[10] == false and state[20] == "native laser path")
assert(laserReads == 1 and #state[9] == 11, "SampleLaser userdata must stay outside scalar fields")
component.apply(target, state)
assert(target.flags == 1 and target.DepthOffset == -9990, "Replica must not bake floor/wall flags")
assert(target.Position.X == 12 and target.Velocity.Y == 3 and target.EndPoint.X == 51)
assert(target.EntityCollisionClass == 0 and target.GridCollisionClass == 0 and laserWrites == 1)
component.apply(target, state)
assert(target.DepthOffset == -9990, "Repeated snapshots must not accumulate the floor offset")
-- Background bosses must keep their native sorting layer independently of
-- the order in which the replica allocated the actors and NPCs.
local background, backgroundReplica =
    entity(enums.EntityType.ENTITY_BEAST, 0), entity(enums.EntityType.ENTITY_BEAST, 0)
background.SortingLayer, background.RenderZOffset = 0, -80
backgroundReplica.SortingLayer, backgroundReplica.RenderZOffset = 2, 0
for _ = 1, 3 do
    component.apply(backgroundReplica, component.capture(background, false))
    assert(
        backgroundReplica.SortingLayer == 0 and backgroundReplica.RenderZOffset == -80,
        "A background entity retained its replica allocation's render order"
    )
end
background.SortingLayer, background.RenderZOffset = 2, 120
component.apply(backgroundReplica, component.capture(background, false))
assert(
    backgroundReplica.SortingLayer == 2 and backgroundReplica.RenderZOffset == 120,
    "A phase change retained the old background layer"
)
-- Custom NPC identity is independent of its numeric content type. Exercise
-- production capture, wire encoding and repeated scratch/classification apply.
for _, kind in ipairs({ 6617, 6621 }) do
    local custom, replica = entity(kind, 0, true), entity(kind, 0, true)
    custom.V1, custom.V2 = env.Vector(1, 2), env.Vector(3, 4)
    custom.TargetPosition = env.Vector(80, 120)
    for _, boss in ipairs({ true, true, false }) do
        custom.boss = boss
        local bytes = codec.encode(component.capture(custom, false))
        component.apply(replica, codec.decode(bytes))
        component.apply(replica, codec.decode(bytes))
        assert(replica.boss == boss and replica.V1.X == 1 and replica.V2.Y == 4)
        assert(replica.TargetPosition.X == 80 and replica.TargetPosition.Y == 120)
    end
end
local actor, actorReplica =
    entity(enums.EntityType.ENTITY_PLAYER, 0), entity(enums.EntityType.ENTITY_PLAYER, 0)
actor.SortingLayer, actor.RenderZOffset = 1, 50
actorReplica.SortingLayer, actorReplica.RenderZOffset = 2, -50
component.apply(actorReplica, component.capture(actor, false))
assert(
    actorReplica.SortingLayer == 1 and actorReplica.RenderZOffset == 50,
    "Actor render order was not restored"
)
-- A live slot can have no XML definition. Its Size getter works, while the
-- public property setter dereferences absent defaults even for the same value.
local slot, slotReplica = entity(7, 0), entity(7, 0)
slot.Type, slotReplica.Type, slot.Variant, slotReplica.Variant = 6, 6, 19, 19
local replicaRadius = 1
slotReplica.Size = nil
slotReplica.sprite.setSize = function(value)
    replicaRadius = value
end
setmetatable(slotReplica, {
    __index = function(_, name)
        assert(name == "Size")
        return replicaRadius
    end,
    __newindex = function(object, name, value)
        assert(name ~= "Size", "Replica called the unsafe XML-dependent Size setter")
        rawset(object, name, value)
    end,
})
local beforeSizes = sizeWrites
for _, radius in ipairs({ 1, 1, 5.5, 5.5, 1 }) do
    slot.Size = radius
    component.apply(slotReplica, component.capture(slot, false))
    assert(slotReplica.Size == radius, "Replica size did not follow the authority")
end
assert(sizeWrites == beforeSizes + 5, "Slot bypassed the native size adapter")
local actor, replica = entity(1, 1), entity(1, 128)
-- Replica Player::Update does not count down the native arrival/input lock.
-- An authoritative zero must release it, while a live cooldown remains locked.
actor.ControlsEnabled, replica.ControlsEnabled = true, true
for _, cooldown in ipairs({ 45, 12, 0, 0, 60, 0 }) do
    actor.ControlsCooldown, replica.ControlsCooldown = cooldown, 90
    component.apply(replica, component.capture(actor, false))
    assert(replica.ControlsCooldown == cooldown, "Replica retained an obsolete control lock")
end
component.apply(replica, component.capture(actor, false))
assert(replica.flags == 129, "Replica actor must retain its native lifecycle flags")
local warning, beam = entity(1000, 1), entity(1000, 0)
warning.Variant, warning.SubType, warning.TargetPosition = 172, 1, env.Vector(520, -180)
for _, e in ipairs({ warning, beam }) do
    local s = e.sprite
    s.Scale, s.Offset, s.Color = e.SpriteScale, e.SpriteOffset, e.Color
    s.FlipX, s.FlipY, s.Rotation = false, false, 0
    for _, name in ipairs({ "GetFilename", "GetAnimation", "GetOverlayAnimation" }) do
        s[name] = function()
            return ""
        end
    end
    for _, name in ipairs({ "GetFrame", "GetOverlayFrame" }) do
        s[name] = function()
            return 0
        end
    end
    function s:RemoveOverlay() end
end
local wire = dofile(root .. "/src/bridge/sync/codec.lua")
assert(component.capture(warning)[18] == false, "Unused entity frame counter reached the wire")
assert(component.capture(entity(2, 0), false)[18] == 40, "Tear prediction lost its birth age")
local sourceSprite = {
    GetFilename = function()
        return "test.anm2"
    end,
    GetAnimation = function()
        return "Walk"
    end,
    GetFrame = function()
        return 17
    end,
    GetOverlayAnimation = function()
        return "Glow"
    end,
    GetOverlayFrame = function()
        return 11
    end,
    FlipX = true,
    FlipY = false,
    Rotation = 45,
    Scale = env.Vector(2, 3),
    Offset = env.Vector(4, 5),
    Color = { R = 0.1, G = 0.2, B = 0.3, A = 0.4, RO = 0.5, GO = 0.6, BO = 0.7 },
}
local expectedSprite = {
    "test.anm2",
    "Walk",
    17,
    "Glow",
    11,
    true,
    false,
    45,
    { 2, 3 },
    { 4, 5 },
    false, -- Native Sprite blob already contains the complete color.
    "",
}
assert(
    wire.encode(component.sprite(sourceSprite)) == wire.encode(expectedSprite),
    "Compact sprite contract changed"
)
local animation, overlay = "Walk", "Glow"
local animationChanges, overlayChanges, overlayRemovals = 0, 0, 0
function sourceSprite:GetAnimation()
    return animation
end
function sourceSprite:GetOverlayAnimation()
    return overlay
end
function sourceSprite:SetFrame(name)
    animation, animationChanges = name, animationChanges + 1
end
function sourceSprite:SetOverlayFrame(name)
    overlay, overlayChanges = name, overlayChanges + 1
end
function sourceSprite:RemoveOverlay()
    overlay, overlayRemovals = "", overlayRemovals + 1
end
component.applySprite(sourceSprite, expectedSprite)
assert(animationChanges == 0 and overlayChanges == 0, "Unchanged animations restarted")
local switched = wire.decode(wire.encode(expectedSprite))
switched[2], switched[4] = "Idle", "Flash"
component.applySprite(sourceSprite, switched)
component.applySprite(sourceSprite, switched)
assert(animationChanges == 1 and overlayChanges == 1, "Animation switch did not occur once")
local emptyOverlay = wire.decode(wire.encode(switched))
emptyOverlay[4] = ""
component.applySprite(sourceSprite, emptyOverlay)
component.applySprite(sourceSprite, emptyOverlay)
assert(overlay == "" and overlayRemovals == 1, "Empty overlay was reset repeatedly")
component.applySprite(sourceSprite, switched)
assert(overlay == "Flash", "An overlay could not resume after removal")
local value = wire.decode(wire.encode(component.capture(warning)))
assert(value[24] == geometry)
component.apply(beam, value)
assert(
    beam.Variant == 172
        and beam.SubType == 1
        and string.pack(">ff", beam.TargetPosition.X, beam.TargetPosition.Y) == geometry
)
local replaced, loaded = {}, 0
function beam.sprite:ReplaceSpritesheet(layer, path)
    replaced[#replaced + 1] = { layer, path }
end
function beam.sprite:LoadGraphics()
    loaded = loaded + 1
end
spriteChanges = { { 2, "changed.png" }, { 0, "base.png" } }
component.apply(beam, value)
assert(wire.encode(replaced) == wire.encode(spriteChanges) and loaded == 1)
spriteChanges = true
component.apply(beam, value)
assert(#replaced == 2 and loaded == 1, "Unchanged sprite reloaded graphics")
-- Missing NPC resources must never replace the live local body. Exercise the
-- entity entry point so classification, not an entity-type whitelist, selects this path.
do
    local fields = dofile(root .. "/src/bridge/sync/fields.lua")
    local boss = entity(237, 0, true)
    local state = component.capture(boss, false)
    local desired = wire.decode(wire.encode(expectedSprite))
    state[fields.entity.sprite] = desired
    local live = setmetatable(
        { entity = boss, file = "local.anm2", loads = 0, sheets = {} },
        { __index = sourceSprite }
    )
    boss.sprite = live
    function live:GetFilename()
        return self.file
    end
    function live:Load(path)
        self.loads, self.file = self.loads + 1, path
    end
    function live:GetAnimation()
        return self.animation or "Idle"
    end
    function live:GetDefaultAnimation()
        return "Walk"
    end
    function live:SetFrame(name, frame)
        if name ~= "HostOnly" then
            self.animation, self.frame = name, frame
        end
    end
    function live:ReplaceSpritesheet(id, path)
        self.sheets[id] = path
    end
    function live:LoadGraphics()
        self.reloads = (self.reloads or 0) + 1
    end
    desired[fields.sprite.path], desired[fields.sprite.animation] = "host.anm2", "HostOnly"
    for _ = 1, 2 do
        component.apply(boss, state)
        assert(live.file == "local.anm2" and live.usedLocalPose and live.animation == "Walk")
        assert(live.frame == desired[fields.sprite.frame] and live.loads == 0 and probes == 1)
    end
    assets["host.anm2"] = false -- Metadata is present but its spritesheet is absent.
    component.resetView()
    component.apply(boss, state)
    assert(live.usedLocalPose and live.loads == 0 and probes == 2)
    assets["host.anm2"] = true
    component.resetView()
    desired[fields.sprite.animation] = "Walk"
    component.apply(boss, state)
    assert(not live.usedLocalPose and live.loads == 1 and live.file == "host.anm2")
    spriteChanges = { { 1, "absent.png" } }
    local before = probes
    for _ = 1, 3 do
        component.apply(boss, state)
    end
    assert(probes == before + 1 and not live.sheets[1] and not live.reloads)
    assets["shared.png"] = true
    spriteChanges = { { 1, "absent.png" }, { 2, "shared.png" }, { 3, "" } }
    component.apply(boss, state)
    assert(
        not live.sheets[1]
            and live.sheets[2] == "shared.png"
            and live.sheets[3] == ""
            and live.reloads == 1
    )
    assets["absent.png"] = true
    component.reset()
    spriteChanges = { { 1, "absent.png" } }
    component.apply(boss, state)
    assert(live.sheets[1] == "absent.png" and live.reloads == 2)
    spriteChanges = true
    -- A host-only cosmetic Mod animates the entire pedestal. The replica
    -- must not clear its local item art or select an absent animation.
    local pedestal = entity(enums.EntityType.ENTITY_PICKUP, 0)
    pedestal.Variant, pedestal.SubType = enums.PickupVariant.PICKUP_COLLECTIBLE, 42
    local pickup = component.capture(pedestal, false)
    local animated = wire.decode(wire.encode(expectedSprite))
    animated[fields.sprite.path] = "animated-pedestal.anm2"
    animated[fields.sprite.animation] = "AnimatedPedestal"
    animated[fields.sprite.overlay] = ""
    pickup[fields.entity.sprite] = animated
    pedestal.sprite = setmetatable({
        entity = pedestal,
        file = "local-item.anm2",
        loads = 0,
        animation = "Idle",
    }, { __index = live })
    local attempts = probes
    for _ = 1, 3 do
        component.apply(pedestal, pickup)
        assert(pedestal.sprite.file == "local-item.anm2" and pedestal.sprite.animation == "Idle")
        assert(pedestal.sprite.usedLocalPose and pedestal.sprite.loads == 0)
    end
    assert(probes == attempts + 1, "Missing collectible asset was probed every frame")
    component.resetView()
    assets["animated-pedestal.anm2"] = true
    component.apply(pedestal, pickup)
    assert(pedestal.sprite.animation == "AnimatedPedestal" and pedestal.sprite.loads == 1)
end
source.MaxDistance = {}
assert(not pcall(component.capture, source, false), "Unsupported userdata scalar must be rejected")
source.MaxDistance = math.huge
assert(not pcall(component.capture, source, false), "Non-finite scalar must be rejected")
local spray = entity(1000, 0)
spray.Variant, spray.SubType = 99, 1
assert(component.localEffect(spray) and not component.localEffect(warning))
actor.Parent, actor.SpawnerEntity, actor.Child, actor.Target = spray, spray, spray, spray
local linked = component.capture(actor, false)
for index = 11, 14 do
    assert(linked[index] == 0, "Local particle leaked an unresolved authority ID")
end
assert(spray:GetData().__isaac_lan_entity == nil)

-- Exercise the production packing branch. Opaque fields must survive the outer
-- codec and reach their own plan, while identity/motion remain available to Lua.
local unpacked = component.capture(warning, false)
local packedFields =
    codec.encode({ unpacked[8], unpacked[9], unpacked[15], unpacked[16], unpacked[17] })
local applied = {}
local packedNative = {
    entity_fields_plan = function(kind, template)
        return kind == 1000 and template or false
    end,
    entity_fields_capture = function(_, template)
        assert(#template == 29)
        local value = {}
        for i, field in ipairs(template) do
            value[i] = field ~= false and unpacked[i] or false
        end
        return value
    end,
    entity_fields_encode = function(_, template)
        assert(template[1] == schemas.common and template[2] == schemas.byType[1000])
        assert(
            template[3] == "SpriteOffset"
                and template[4] == "SpriteScale"
                and template[5] == "Color"
        )
        return packedFields
    end,
    entity_fields_apply = function(_, template, value)
        if #template == 29 then
            assert(value[2] == 1000 and value[6][1] == unpacked[6][1])
            applied[#applied + 1] = "outer"
        else
            assert(#template == 5 and value == packedFields)
            applied[#applied + 1] = "packed"
        end
        return true
    end,
    presentation_local_effect = function()
        return false
    end,
}
local packedComponent = assert(loadfile(root .. "/src/bridge/sync/entity_codec.lua", "t", env))()(
    dofile(root .. "/src/bridge/sync/fields.lua")
)(
    packedNative,
    schemas,
    {
        capture = function()
            return false
        end,
    },
    nil,
    {
        capture = function()
            return 0
        end,
        captureHeld = function()
            return 0
        end,
        applyHeld = function() end,
        apply = function() end,
    }
)
local packedState = codec.decode(codec.encode(packedComponent.capture(warning, false)))
for _, field in ipairs({ 8, 9, 15, 16, 17 }) do
    assert(packedState[field] == false, "Packed fields were also expanded into Lua arrays")
end
assert(packedState[26] == packedFields)
packedComponent.apply(beam, packedState)
assert(table.concat(applied, ",") == "outer,packed", "Packed plan was not restored")
packedState[26] = false
assert(not pcall(packedComponent.apply, beam, packedState), "Missing packed fields accepted")
-- Entity data can be nil or scalar. IDs and links still come from the native registry.
local ids, nextNativeID = {}, 100
packedNative.combat_identity = function(sprite)
    if not ids[sprite] then
        nextNativeID = nextNativeID + 1
        ids[sprite] = nextNativeID
    end
    return ids[sprite]
end
local sourceWithoutData = entity(enums.EntityType.ENTITY_TEAR, 0)
sourceWithoutData.data = nil
warning.data = nil
warning.Parent, warning.SpawnerEntity = sourceWithoutData, sourceWithoutData
local withoutData = packedComponent.capture(warning, false)
assert(withoutData[1] == ids[warning.sprite] and withoutData[11] == ids[sourceWithoutData.sprite])
assert(withoutData[11] == withoutData[12], "Missing Lua data changed a shared source identity")
for _, scalar in ipairs({ 0, 17, true, "mod data" }) do
    warning.data, sourceWithoutData.data = scalar, scalar
    local repeated = codec.decode(codec.encode(packedComponent.capture(warning, false)))
    assert(repeated[1] == withoutData[1] and repeated[11] == withoutData[11])
    assert(warning.data == scalar and sourceWithoutData.data == scalar)
end
warning.data = {}
packedComponent.capture(warning, false)
assert(warning.data.__isaac_lan_entity == withoutData[1], "Diagnostic mirror changed native ID")
sourceWithoutData.Exists = function()
    return false
end
local withoutSource = packedComponent.capture(warning, false)
assert(withoutSource[11] == 0 and withoutSource[12] == 0, "Nonexistent source retained a link")
local nativeIdentity = packedNative.combat_identity
packedNative.combat_identity = function()
    return false
end
assert(
    not pcall(packedComponent.capture, warning, false),
    "Native identity failure was hidden by the diagnostic guard"
)
packedNative.combat_identity = nativeIdentity
warning.Parent, warning.SpawnerEntity = nil, nil
packedNative.combat_identity = nil
local fallback = entity(enums.EntityType.ENTITY_TEAR, 0)
fallback.data = 17
local fallbackId = packedComponent.capture(fallback, false)[1]
assert(fallbackId > 0 and packedComponent.capture(fallback, false)[1] == fallbackId)
fallback.data = {}
assert(packedComponent.capture(fallback, false)[1] == fallbackId)
assert(fallback.data.__isaac_lan_entity == fallbackId)
packedNative.combat_identity = nativeIdentity
packedComponent.reset()
assert(packedComponent.capture(warning, false)[1] == withoutData[1])

-- Sprite reuse preserves the numeric wire representation, including signed zero.
beam.sprite.Rotation = -0.0
local negative = component.sprite(beam.sprite)
beam.sprite.Rotation = 0.0
local positive = component.sprite(beam.sprite, negative)
assert(positive ~= negative and 1 / positive[8] > 0 and 1 / negative[8] < 0)
-- Pickup.Price removes the current child as a price decoration, even on an
-- unchanged price. A haunted chest keeps its authoritative Polty in that slot.
do
    local fields = dofile(root .. "/src/bridge/sync/fields.lua")
    local kind = enums.EntityType.ENTITY_PICKUP
    local sourceChest, chest = entity(kind, 0), entity(kind, 0)
    sourceChest.Variant, chest.Variant = 58, 58
    sourceChest.ToPickup = function(self)
        return self
    end
    chest.ToPickup = sourceChest.ToPickup
    local sourceGhost, ghost = entity(816, 0, true), entity(816, 0, true)
    sourceChest.Child, sourceGhost.SpawnerEntity = sourceGhost, sourceChest
    local values = { component.capture(sourceChest, false), component.capture(sourceGhost, false) }
    local objects = { [values[1][fields.entity.id]] = chest, [values[2][fields.entity.id]] = ghost }
    local decoration = entity(enums.EntityType.ENTITY_EFFECT, 0)
    chest.Price, chest.Child = nil, decoration
    local priceWrites = 0
    setmetatable(chest, {
        __newindex = function(self, name, value)
            if name == "Price" then
                priceWrites = priceWrites + 1
                if self.Child then
                    self.Child.removed, self.Child = true, nil
                end
            else
                rawset(self, name, value)
            end
        end,
    })
    local reconcile = dofile(root .. "/src/bridge/sync/entities.lua")(fields)(enums.EntityType, {})
    for _ = 1, 3 do
        reconcile(values, {
            ref = function(id)
                return objects[id]
            end,
            key = function(e)
                return e
            end,
            entities = function()
                return { chest, ghost }
            end,
            apply = function(e, v)
                assert(not e.removed, "Price synchronization retired a live entity")
                component.apply(e, v)
            end,
        })
        assert(chest.Child == ghost and ghost.SpawnerEntity == chest and not ghost.removed)
    end
    assert(decoration.removed and priceWrites == 3)
end
do
    local fields = dofile(root .. "/src/bridge/sync/fields.lua")
    local E, familiar = fields.entity, enums.EntityType.ENTITY_FAMILIAR
    local function follower(index)
        local f = entity(familiar, 0)
        f.Index, f.IsFollower = index, true
        function f:ToFamiliar()
            return self
        end
        return f
    end
    local first, second, third = follower(1), follower(2), follower(3)
    first.Child, second.Parent, second.Child, third.Parent = second, first, third, second
    first.SpawnerEntity, second.Target = third, first
    local function snapshot()
        return codec.decode(codec.encode({
            component.capture(first, false),
            component.capture(second, false),
            component.capture(third, false),
        }))
    end
    local values = snapshot()
    local a, b, c = values[1][E.id], values[2][E.id], values[3][E.id]
    local fixture = dofile(root .. "/tests/fixtures/offline_entities.lua")(root)
    fixture.apply("0:1", values)
    local head, moon, jelly = fixture.ref(a), fixture.ref(b), fixture.ref(c)
    assert(not head.Child and not moon.Parent and not moon.Child and not jelly.Parent)
    assert(head.SpawnerEntity == jelly and moon.Target == head)
    -- During native floor loading the two new followers register in order.
    -- Pre-linking the tail would let the first insertion create a cycle.
    head.Child, moon.Parent, moon.Child, jelly.Parent = moon, head, jelly, moon
    local writes = fixture.linkWrites()
    fixture.apply("0:1", snapshot())
    assert(fixture.linkWrites() == writes and head.Child == moon and jelly.Parent == moon)
    fixture.apply("0:2", {})
    fixture.apply("0:1", snapshot())
    assert(head.Child == moon and jelly.Parent == moon)
    fixture.apply("0:1", {})
    fixture.apply("0:2", snapshot())
    assert(fixture.ref(a) ~= head)
    assert(not fixture.ref(a).Child and not fixture.ref(b).Parent and not fixture.ref(c).Parent)
    -- Non-list attachments still replicate, including one-way and removed links.
    second.IsFollower = false
    fixture.apply("0:2", snapshot())
    assert(fixture.ref(a).Child == fixture.ref(b) and fixture.ref(b).Child == fixture.ref(c))
    assert(fixture.ref(c).Parent == fixture.ref(b))
    second.IsFollower, first.Child, third.Parent = true, nil, nil
    fixture.apply("0:2", snapshot())
    assert(not fixture.ref(a).Child and not fixture.ref(c).Parent)
    assert(fixture.ref(b).Parent == fixture.ref(a) and fixture.ref(b).Child == fixture.ref(c))
end
print("PASS portable entity fields, native laser state and replica lifecycle flag ownership")
