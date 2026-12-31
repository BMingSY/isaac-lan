local newSprite = Sprite
return function(wire)
    local Entity, Sprite, Spritesheet = wire.entity, wire.sprite, wire.spritesheet
    local FLOOR_DEPTH_BIAS = 10000
    -- Engine values become explicit portable fields; this component owns no room or transport.
    return function(native, schemas, npcState, visualCompatibility, entityLinks, tethers, combat)
        local function localEffect(e, kind)
            kind = kind or e.Type
            return kind == schemas.types.ENTITY_EFFECT
                and native.presentation_local_effect(kind, e.Variant, e.SubType)
        end
        local function sameNumber(a, b)
            return a == b and math.type(a) == math.type(b) and (a ~= 0 or 1 / a == 1 / b)
        end
        local function vector(v, previous)
            if previous and sameNumber(v.X, previous[1]) and sameNumber(v.Y, previous[2]) then
                return previous
            end
            return { v.X, v.Y }
        end
        local function vec(v)
            return Vector(v[1], v[2])
        end
        local function color(c)
            return { c.R, c.G, c.B, c.A, c.RO, c.GO, c.BO }
        end
        local function col(c)
            return Color(table.unpack(c))
        end
        local nextID = 1
        local fallbackIDs = setmetatable({}, { __mode = "k" })
        local numericCapture = {}
        local function id(e, kind)
            if not e or not e:Exists() or localEffect(e, kind) then
                return 0
            end
            local data = e:GetData()
            local identifier
            if native.combat_identity then
                identifier = assert(native.combat_identity(e:GetSprite()))
            else
                identifier = fallbackIDs[e]
                    or (type(data) == "table" and rawget(data, "__isaac_lan_entity"))
                if not identifier then
                    identifier, nextID = nextID, nextID + 1
                end
                fallbackIDs[e] = identifier
            end
            -- The native registry owns the ID. Some entities expose a scalar as their Lua data.
            if type(data) == "table" then
                rawset(data, "__isaac_lan_entity", identifier)
            end
            return identifier
        end
        local common, schema = schemas.common, schemas.byType
        local types = schemas.types
        local plans, packedPlans = {}, {}
        local projectileFields, projectileAppearance
        if native.entity_fields_plan then
            for kind, names in pairs(schema) do
                if type(kind) == "number" then
                    local template = {
                        false, -- Entity.id
                        "Type",
                        "Variant",
                        "SubType",
                        "InitSeed",
                        "Position",
                        "Velocity",
                        common,
                        names,
                        false, -- Entity.sprite
                        false, -- Entity.parent
                        false, -- Entity.spawner
                        false, -- Entity.child
                        false, -- Entity.target
                        "SpriteOffset",
                        "SpriteScale",
                        "Color",
                        kind == types.ENTITY_TEAR and "FrameCount" or false, -- Prediction birth age.
                        "EntityFlags",
                        false, -- Entity.laserPath
                        false, -- Entity.laserEndPoint
                        false, -- Entity.shadow
                        false, -- Entity.npc
                        false, -- Entity.compatibility
                        false, -- Entity.minecart
                        false, -- Entity.nativeFields
                        false, -- Entity.held
                        false, -- Entity.tether
                        false, -- Entity.combat
                    }
                    local projectile = kind == types.ENTITY_PROJECTILE
                    if projectile then
                        template[Entity.typed] = false
                    elseif native.entity_fields_encode then
                        for _, field in ipairs({
                            Entity.common,
                            Entity.typed,
                            Entity.offset,
                            Entity.scale,
                            Entity.color,
                        }) do
                            template[field] = false
                        end
                    end
                    plans[kind] = native.entity_fields_plan(kind, template)
                    if plans[kind] and projectile then
                        -- Preserve the property order. The game's projectile
                        -- setters run between ordinary fields and appearance.
                        local body, appearance = {}, {}
                        for i, field in ipairs(template) do
                            local visual = i == Entity.offset
                                or i == Entity.scale
                                or i == Entity.color
                            body[i] = not visual and field or false
                            appearance[i] = visual and field or false
                        end
                        projectileFields = assert(native.entity_fields_plan(kind, body))
                        projectileAppearance = assert(native.entity_fields_plan(kind, appearance))
                    elseif plans[kind] and native.entity_fields_encode then
                        packedPlans[kind] = assert(native.entity_fields_plan(kind, {
                            common,
                            names,
                            "SpriteOffset",
                            "SpriteScale",
                            "Color",
                        }))
                    end
                end
            end
        end
        local function typed(e, kind)
            if kind == types.ENTITY_PLAYER then
                return e:ToPlayer(), schema[types.ENTITY_PLAYER]
            elseif kind == types.ENTITY_TEAR then
                return e:ToTear(), schema[types.ENTITY_TEAR]
            elseif kind == types.ENTITY_FAMILIAR then
                return e:ToFamiliar(), schema[types.ENTITY_FAMILIAR]
            elseif kind == types.ENTITY_BOMB then
                return e:ToBomb(), schema[types.ENTITY_BOMB]
            elseif kind == types.ENTITY_PICKUP then
                return e:ToPickup(), schema[types.ENTITY_PICKUP]
            elseif kind == types.ENTITY_LASER then
                return e:ToLaser(), schema[types.ENTITY_LASER]
            elseif kind == types.ENTITY_KNIFE then
                return e:ToKnife(), schema[types.ENTITY_KNIFE]
            elseif kind == types.ENTITY_PROJECTILE then
                return e:ToProjectile(), schema[types.ENTITY_PROJECTILE]
            elseif kind == types.ENTITY_EFFECT then
                return e:ToEffect(), schema[types.ENTITY_EFFECT]
            elseif e:ToNPC() then
                return e:ToNPC(), schema.npc
            end
            return e, {}
        end
        local function fields(object, names)
            local result = {}
            for i, name in ipairs(names) do
                local v = object[name]
                if type(v) ~= "number" and type(v) ~= "boolean" then
                    error(
                        "Unsupported entity field "
                            .. object.Type
                            .. "."
                            .. object.Variant
                            .. "."
                            .. object.SubType
                            .. "."
                            .. name
                            .. ": "
                            .. type(v)
                    )
                end
                if type(v) == "number" and (v ~= v or math.abs(v) == math.huge) then
                    error(
                        "Non-finite entity field "
                            .. object.Type
                            .. "."
                            .. object.Variant
                            .. "."
                            .. object.SubType
                            .. "."
                            .. name
                    )
                end
                result[i] = v
            end
            return result
        end
        local function writeFields(object, names, values)
            assert(#names == #values, "Entity schema mismatch")
            for i, name in ipairs(names) do
                if name == "Size" then
                    assert(native.entity_size(object:GetSprite(), values[i]))
                else
                    object[name] = values[i]
                end
            end
        end
        local spritePlan = native.sprite_fields_plan
            and native.sprite_fields_plan({
                "Filename",
                "Animation",
                "Frame",
                "OverlayAnimation",
                "OverlayFrame",
                "FlipX",
                "FlipY",
                "Rotation",
                "Scale",
                "Offset",
                false, -- Sprite Color is already complete in Sprite.native.
                false,
            })
        local function sprite(s, previous)
            local value
            if spritePlan then
                value = native.sprite_fields_capture(s, spritePlan, numericCapture)
                value[Sprite.native] = assert(native.sprite_state(s))
            else
                -- Preserve Lua array preallocation; positions follow sync/fields.
                value = {
                    s:GetFilename(), -- Sprite.path
                    s:GetAnimation(), -- Sprite.animation
                    s:GetFrame(), -- Sprite.frame
                    s:GetOverlayAnimation(), -- Sprite.overlay
                    s:GetOverlayFrame(), -- Sprite.overlayFrame
                    s.FlipX, -- Sprite.flipX
                    s.FlipY, -- Sprite.flipY
                    s.Rotation, -- Sprite.rotation
                    vector(s.Scale, previous and previous[Sprite.scale]), -- Sprite.scale
                    vector(s.Offset, previous and previous[Sprite.offset]), -- Sprite.offset
                    false, -- Reserved Sprite.color; carried once in Sprite.native.
                    assert(native.sprite_state(s)), -- Sprite.native
                }
            end
            if previous then
                for index, field in ipairs(value) do
                    if
                        field ~= previous[index]
                        or type(field) == "number" and not sameNumber(field, previous[index])
                    then
                        return value
                    end
                end
                return previous
            end
            return value
        end
        local visualAssets = {}
        local function assetAvailable(path, current, layer)
            local known = visualAssets[path]
            if known == nil then
                -- Loading a missing resource into the live sprite discards its working art.
                local probe = newSprite()
                if layer == nil then
                    probe:Load(path, true)
                    known = probe:IsLoaded() and native.sprite_graphics_loaded(probe)
                else
                    probe:Load(current, false)
                    probe:ReplaceSpritesheet(layer, path)
                    probe:LoadGraphics()
                    known = native.sprite_graphics_loaded(probe, layer)
                end
                visualAssets[path] = known
            end
            return known
        end
        local function prepareSprite(s, v, checkAssets, pedestal)
            local useLocalPose = false
            if s:GetFilename() ~= v[Sprite.path] then
                if v[Sprite.path] == "" then
                    s:Reset()
                elseif checkAssets and not assetAvailable(v[Sprite.path]) then
                    useLocalPose = true
                else
                    s:Load(v[Sprite.path], true)
                end
            end
            -- The local pedestal owns its item layer and animation names.
            -- A missing replacement ANM2 cannot drive either cursor.
            local preservePedestal = useLocalPose and pedestal
            if
                not preservePedestal
                and v[Sprite.animation] ~= ""
                and (useLocalPose or s:GetAnimation() ~= v[Sprite.animation])
            then
                s:SetFrame(v[Sprite.animation], v[Sprite.frame])
                if useLocalPose and s:GetAnimation() ~= v[Sprite.animation] then
                    s:SetFrame(s:GetDefaultAnimation(), v[Sprite.frame])
                end
            end
            if not preservePedestal then
                if v[Sprite.overlay] ~= "" then
                    if useLocalPose or s:GetOverlayAnimation() ~= v[Sprite.overlay] then
                        s:SetOverlayFrame(v[Sprite.overlay], v[Sprite.overlayFrame])
                    end
                elseif s:GetOverlayAnimation() ~= "" then
                    s:RemoveOverlay()
                end
            end
            return useLocalPose
        end
        local function applySprite(s, v, npc, pedestal)
            local checkAssets = npc or pedestal
            local useLocalPose = false
            -- Test the live filename and both animation names together with
            -- the numeric fields. A mismatch has no side effects: run the
            -- normal asset and animation handlers before applying the pose.
            if spritePlan and not native.sprite_fields_apply(s, spritePlan, v, true) then
                useLocalPose = prepareSprite(s, v, checkAssets, pedestal)
                assert(native.sprite_fields_apply(s, spritePlan, v))
            elseif not spritePlan then
                useLocalPose = prepareSprite(s, v, checkAssets, pedestal)
                s.FlipX, s.FlipY, s.Rotation = v[Sprite.flipX], v[Sprite.flipY], v[Sprite.rotation]
                s.Scale = vec(v[Sprite.scale])
                s.Offset = vec(v[Sprite.offset])
            end
            local changed = assert(native.sprite_state(s, v[Sprite.native], useLocalPose))
            if changed ~= true then
                local reload = false
                for _, layer in ipairs(changed) do
                    local id, path = layer[Spritesheet.layer], layer[Spritesheet.path]
                    if
                        not checkAssets
                        or path == ""
                        or assetAvailable(path, s:GetFilename(), id)
                    then
                        s:ReplaceSpritesheet(id, path)
                        reload = true
                    end
                end
                if reload then
                    s:LoadGraphics()
                end
            end
        end
        -- AddToFollowers owns both directions of this list. Assigning its links to a
        -- replica does not register its familiars. A native update during a floor
        -- change would then insert the same allocation again and create a cycle.
        local function nativeFollowerLink(familiar, other, reverse)
            if other and other:Exists() and other.Type == types.ENTITY_FAMILIAR then
                local peer = other:ToFamiliar()
                local back = peer[reverse]
                return peer.IsFollower and back and back.Index == familiar.Index
            end
            return false
        end
        local function entity(e, visual)
            if visual == nil then
                visual = true
            end
            local s = e:GetSprite()
            if visual then
                assert(native.entity_prepare(s))
            end
            local kind = e.Type
            local plan = plans[kind]
            local object, names
            if not plan then
                object, names = typed(e, kind)
            end
            -- Preserve Lua array preallocation; positions follow sync/fields.
            local value = plan and native.entity_fields_capture(s, plan, numericCapture)
                or {
                    false, -- Entity.id
                    kind, -- Entity.type
                    e.Variant, -- Entity.variant
                    e.SubType, -- Entity.subtype
                    e.InitSeed, -- Entity.seed
                    vector(e.Position), -- Entity.position
                    vector(e.Velocity), -- Entity.velocity
                    fields(e, common), -- Entity.common
                    fields(object, names), -- Entity.typed
                    false, -- Entity.sprite
                    false, -- Entity.parent
                    false, -- Entity.spawner
                    false, -- Entity.child
                    false, -- Entity.target
                    vector(e.SpriteOffset), -- Entity.offset
                    vector(e.SpriteScale), -- Entity.scale
                    false, -- Entity.color
                    kind == types.ENTITY_TEAR and e.FrameCount or false, -- Prediction birth age.
                    e:GetEntityFlags(), -- Entity.flags
                    kind == types.ENTITY_LASER and assert(native.laser_path(s)) or false, -- Entity.laserPath
                    kind == types.ENTITY_LASER and vector(e:ToLaser().EndPoint) or false, -- Entity.laserEndPoint
                    false, -- Entity.shadow
                    npcState.capture(e:ToNPC()), -- Entity.npc
                    false, -- Entity.compatibility
                    false, -- Entity.minecart
                    false, -- Entity.nativeFields
                    false, -- Entity.held
                    false, -- Entity.tether
                    false, -- Entity.combat
                }
            if plan and kind == types.ENTITY_PROJECTILE then
                object = e:ToProjectile()
                value[Entity.typed] = fields(object, schema[kind])
            end
            value[Entity.id] = id(e, kind)
            value[Entity.combat] = combat and combat(e, kind, object) or 0
            value[Entity.sprite] = visual and sprite(s) or false
            local parent, child = e.Parent, e.Child
            value[Entity.parent], value[Entity.spawner] = id(parent), id(e.SpawnerEntity)
            value[Entity.child], value[Entity.target] = id(child), id(e.Target)
            if kind == types.ENTITY_FAMILIAR and (parent or child) then
                local familiar = object or e:ToFamiliar()
                if familiar.IsFollower then
                    if nativeFollowerLink(familiar, parent, "Child") then
                        value[Entity.parent] = false
                    end
                    if nativeFollowerLink(familiar, child, "Parent") then
                        value[Entity.child] = false
                    end
                end
            end
            if not plan then
                value[Entity.color] = color(e.Color)
            end
            value[Entity.shadow] = visual and assert(native.entity_shadow(s)) or false
            value[Entity.compatibility] = visual
                    and visualCompatibility
                    and visualCompatibility.capture(
                        e,
                        id,
                        sprite,
                        kind,
                        value[Entity.variant],
                        value[Entity.subtype]
                    )
                or false
            value[Entity.minecart] = visual and entityLinks.capture(e, id) or 0
            value[Entity.held] = visual and entityLinks.captureHeld(e, id) or 0
            value[Entity.tether] = visual and tethers and tethers.capture(e, id, sprite) or false
            value[Entity.nativeFields] = packedPlans[kind]
                    and assert(native.entity_fields_encode(s, packedPlans[kind]))
                or false
            return value
        end
        local function applyEntity(e, v)
            if tethers and v[Entity.type] == types.ENTITY_FAMILIAR then
                tethers.apply(e, v[Entity.tether], applySprite)
            end
            local s = e:GetSprite()
            local kind = v[Entity.type]
            if kind == types.ENTITY_PICKUP then
                -- The native price setter removes Child as a price decoration. A haunted
                -- chest borrows that same slot for its live Polty. Reconciliation restores
                -- the authoritative link after both entities have received their fields.
                local child = e.Child
                if child and child:ToNPC() then
                    e.Child = nil
                end
            end
            local plan = plans[kind]
            if projectileFields and kind == types.ENTITY_PROJECTILE then
                assert(native.entity_fields_apply(s, projectileFields, v))
                writeFields(e:ToProjectile(), schema[kind], v[Entity.typed])
                assert(native.entity_fields_apply(s, projectileAppearance, v))
            elseif plan then
                assert(native.entity_fields_apply(s, plan, v))
                if packedPlans[kind] then
                    assert(type(v[Entity.nativeFields]) == "string", "Missing packed entity fields")
                    assert(native.entity_fields_apply(s, packedPlans[kind], v[Entity.nativeFields]))
                end
            else
                e.Variant, e.SubType = v[Entity.variant], v[Entity.subtype]
                e.Position = vec(v[Entity.position])
                e.Velocity = vec(v[Entity.velocity])
                writeFields(e, common, v[Entity.common])
                local object, names = typed(e, kind)
                writeFields(object, names, v[Entity.typed])
                e.SpriteOffset = vec(v[Entity.offset])
                e.SpriteScale = vec(v[Entity.scale])
                e.Color = col(v[Entity.color])
            end
            -- Entity.Color resets the Sprite color (including alpha/colorize). Apply
            -- the complete native visual state last so fading creep stays faded.
            if v[Entity.sprite] then
                local pedestal = kind == types.ENTITY_PICKUP
                    and v[Entity.variant] == PickupVariant.PICKUP_COLLECTIBLE
                applySprite(s, v[Entity.sprite], v[Entity.npc], pedestal)
            end
            if v[Entity.shadow] then
                assert(native.entity_shadow(s, v[Entity.shadow]))
            end
            if v[Entity.npc] then
                local npc = assert(e:ToNPC())
                npcState.apply(npc, v[Entity.npc], native.entity_npc_boss)
            end
            -- Floor/wall flags tell EntityList::Update to bake and retire a sprite.
            -- Replicas instead keep receiving its pose/lifetime from the host. Baking
            -- an earlier death pose leaves a permanent silhouette in their backdrop.
            local floor, wall = EntityFlag.FLAG_RENDER_FLOOR, EntityFlag.FLAG_RENDER_WALL
            if kind == types.ENTITY_PLAYER then
                -- Actor lifecycle/persistence flags belong to this native allocation.
                -- Copying the authority's lifecycle bits can retire a live actor when
                -- temporary forms change. Only the visual blink override is replicated.
                local blink = EntityFlag.FLAG_NO_DAMAGE_BLINK
                e:ClearEntityFlags(blink)
                e:AddEntityFlags(v[Entity.flags] & blink)
            else
                local current, desired = e:GetEntityFlags(), v[Entity.flags] & ~(floor | wall)
                if current ~= desired then
                    e:ClearEntityFlags(current)
                    e:AddEntityFlags(desired)
                end
            end
            if (v[Entity.flags] & floor) ~= 0 then
                e.DepthOffset = e.DepthOffset - FLOOR_DEPTH_BIAS
            end
            if kind == types.ENTITY_LASER then
                assert(native.laser_path(s, v[Entity.laserPath]))
                e:ToLaser().EndPoint = vec(v[Entity.laserEndPoint])
            end
            if visualCompatibility then
                visualCompatibility.apply(
                    e,
                    v[Entity.compatibility],
                    applySprite,
                    kind,
                    v[Entity.variant],
                    v[Entity.subtype]
                )
            end
            e.EntityCollisionClass = EntityCollisionClass.ENTCOLL_NONE
            e.GridCollisionClass = EntityGridCollisionClass.GRIDCOLL_NONE
        end
        return {
            localEffect = localEffect,
            capture = entity,
            apply = applyEntity,
            link = function(e, v, ref, unchanged)
                if tethers and v[Entity.tether] then
                    tethers.link(e, v[Entity.tether], ref)
                end
                if not unchanged then
                    entityLinks.apply(e, v[Entity.minecart], ref)
                end
                entityLinks.applyHeld(e, v[Entity.held], ref)
                if visualCompatibility and visualCompatibility.link then
                    visualCompatibility.link(
                        e,
                        v[Entity.compatibility],
                        ref,
                        v[Entity.type],
                        v[Entity.variant],
                        v[Entity.subtype]
                    )
                end
            end,
            sprite = sprite,
            applySprite = applySprite,
            vector = vector,
            vec = vec,
            reset = function()
                visualAssets = {}
                nextID, numericCapture = 1, {}
                fallbackIDs = setmetatable({}, { __mode = "k" })
                if tethers then
                    tethers.reset()
                end
            end,
            resetView = function()
                visualAssets = {}
                if tethers then
                    tethers.reset()
                end
            end,
            beginView = function()
                if tethers then
                    tethers.beginView()
                end
            end,
            endView = function()
                if tethers then
                    tethers.endView()
                end
            end,
        }
    end
end
