-- Host-owned gameplay, explicit portable state, and client-only presentation.
-- Mods publish portable values through their registered API contracts.
local native = assert(_IsaacLan)
function native.player_owner(player)
    return native.actor_owner(player:GetSprite(), player.ControllerIndex)
end
assert(_IsaacLanModules["core/party"].capacity == native.max_players)
local prediction = assert(_IsaacLanPrediction)
local state = {}
local challenges
function state.setChallenges(value)
    challenges = value
end
function state.challengeView()
    return challenges and challenges.viewState()
end
_IsaacLanState = state
local modules = assert(_IsaacLanModules)
local fields = assert(modules["sync/fields"])
local function component(name)
    return assert(modules[name])(fields)
end
local codec = assert(modules["sync/codec"])
local performance = modules["diagnostics/performance"]
        and modules["diagnostics/performance"](native, function()
            return Isaac.GetTime()
        end)
    or {
        wrap = function(_, fn)
            return fn
        end,
        counter = function() end,
        resources = function() end,
    }
state.configurePerformance = performance.configure
local encode = performance.wrap("encode", native.state_encode or codec.encode)
local decode = performance.wrap("decode", native.state_decode or codec.decode)
local decodeView =
    performance.wrap("decode", native.state_decode_view or native.state_decode or codec.decode)
local reconcileEntities =
    performance.wrap("apply.entities", component("sync/entities")(EntityType, PickupVariant))
local reconcileGrids = performance.wrap("apply.grids", component("sync/grids"))
local npcState = assert(modules["sync/npc"])
local curses = assert(modules["sync/curses"])
local deals = component("sync/deals")(native)
local pills = assert(modules["sync/pills"])(native)
local bossRush = assert(modules["compat/routes/boss_rush"])(native, RoomType.ROOM_BOSSRUSH)
local megaSatan = assert(modules["compat/bosses/mega_satan"])(BackdropType.MEGA_SATAN, function()
    return assert(native.room_floor_sprite(Isaac.GetPlayer(0):GetSprite()))
end)
local greed = assert(modules["compat/routes/greed"])(function()
    return Game()
end)
local crawlspace = assert(modules["compat/routes/crawlspace"])(function()
    return Game():GetLevel()
end, Vector, RoomType.ROOM_DUNGEON)
local forgotten = assert(modules["compat/characters/forgotten"])(PlayerType, native)
local forms = component("compat/characters/lazarus")(native, function(index)
    return Isaac.GetPlayer(index)
end, PlayerType)
local poop = assert(modules["compat/characters/blue_baby"])(native, PlayerType)
local glitched = assert(modules["compat/items/glitched"])(native)
local craftingBag = assert(modules["compat/items/crafting_bag"])(native, CollectibleType)
local incubus = assert(modules["compat/items/incubus"])(
    native,
    EntityType,
    FamiliarVariant,
    Sprite,
    Game,
    Isaac.WorldToScreen,
    Options,
    Vector,
    RenderMode
)
local temporaryEffects = component("sync/temporary_effects")
local keeper = assert(modules["compat/characters/keeper"])(native, RoomType, PickupVariant)
state.encode, state.decode = encode, decode
local tethers =
    modules["presentation/tethers"](native, Vector, Sprite, EntityType, EntityPtr, GetPtrHash)
local entityCodec = component("sync/entity_codec")(
    native,
    assert(modules["sync/entity_schema"])(EntityType),
    npcState,
    assert(modules["compat/visuals"])(
        assert(modules["compat/bosses/dogma"])(Vector, EntityType, EffectVariant),
        assert(modules["compat/bosses/held_bombs"])(native, EntityType, function()
            return Isaac.GetRoomEntities()
        end),
        assert(modules["compat/items/split_body"])(native, EntityType, FamiliarVariant),
        assert(modules["compat/items/flip"])(native, EntityType, PickupVariant),
        incubus
    ),
    assert(modules["sync/entity_links"])(native, function()
        return Isaac.GetRoomEntities()
    end),
    tethers,
    modules["sync/combat_state"](fields, TearVariant, TearFlags, EntityFlag, {
        kind = EntityType.ENTITY_PROJECTILE,
        bounce = ProjectileFlags and ProjectileFlags.BOUNCE,
        normal = ProjectileVariant and ProjectileVariant.PROJECTILE_NORMAL,
        grid = EntityGridCollisionClass and EntityGridCollisionClass.GRIDCOLL_BULLET,
        free = EntityGridCollisionClass and EntityGridCollisionClass.GRIDCOLL_NONE,
    })
)
local entity, sprite, applySprite, vec =
    entityCodec.capture, entityCodec.sprite, entityCodec.applySprite, entityCodec.vec
entity = performance.wrap("capture.entity", entity)
sprite = performance.wrap("capture.sprite", sprite)
applySprite = performance.wrap("apply.sprite", applySprite)
entityCodec.apply = performance.wrap("apply.entity", entityCodec.apply)
local roomPlacement = assert(modules["runtime/room_placement"])({
    native = native,
    entities = Isaac.GetRoomEntities,
    entityTypes = EntityType,
    gridTypes = GridEntityType,
    game = Game,
    player = Isaac.GetPlayer,
    vector = Vector,
    collision = GridCollisionClass,
    canPlace = crawlspace.gridPlacement,
})
state.placeNear = roomPlacement.near
function _IsaacLanOrdinaryFloorDeparture()
    local game = Game()
    local room = game:GetRoom()
    for i = 0, game:GetNumPlayers() - 1 do
        forgotten.departTrapdoor(Isaac.GetPlayer(i), room)
    end
end
function _IsaacLanRoomLeaving()
    modules["compat/items/blue_key"](Game(), RoomDescriptor.FLAG_BLUE_REDIRECT)
end
function _IsaacLanRoomEntered(door)
    assert(roomPlacement.arrive(door), "Cannot find a safe room arrival")
    modules["compat/routes/mineshaft"](
        Game(),
        door,
        Isaac.GetRoomEntities,
        Isaac.Spawn,
        EntityType.ENTITY_MOTHERS_SHADOW,
        LevelStateFlag.STATE_MINESHAFT_ESCAPE,
        Vector,
        GetPtrHash
    )
    modules["compat/bosses/rotgut"](Game(), Isaac.GetPlayer, RoomType.ROOM_DUNGEON)
    modules["runtime/room_entry"](
        Game():GetRoom(),
        RoomType.ROOM_BOSS,
        modules["compat/bosses/room_entry"],
        GridEntityType.GRID_TRAPDOOR
    )
    modules["compat/items/room_entry"](
        Game(),
        Isaac.GetPlayer,
        RoomType,
        CollectibleType,
        TrinketType,
        modules["compat/items/door_stop"]
    )
end
local worldSchema = assert(modules["sync/world_schema"])
local combatFrame = modules["sync/combat_frame"](fields, EntityType, FamiliarVariant)
local combatVisuals = component("sync/combat_visuals")(
    EntityType,
    EffectVariant,
    EntityCollisionClass.ENTCOLL_NONE,
    modules["sync/effect_classes"]
)
local layers = modules["sync/layers"](fields, native.laser_project, native.laser_expand)
function state.decode(bytes, stable)
    local value = combatFrame.decode(bytes, worldSchema, decode)
    if stable and #stable > 0 then
        value = worldSchema.pack(layers.join(worldSchema.unpack(value, value[2]), decode(stable)))
    end
    return value
end
local itemPresentation = assert(modules["presentation/items"])(native, function()
    return Isaac.GetPlayer(0):GetSprite()
end, sprite, applySprite)
local inventoryState = component("sync/inventory")({
    config = function()
        return Isaac.GetItemConfig()
    end,
    extraCollectibles = glitched.extraCollectibles,
    collectibleCount = glitched.count,
    collectibleReader = glitched.reader,
    subplayer = forgotten.subplayer,
    restoreForm = forgotten.restoreForm,
    order = assert(modules["compat/characters/isaac"])(native, PlayerType),
    activeType = ItemType.ITEM_ACTIVE,
    allCacheFlags = CacheFlag.CACHE_ALL,
    smeltedTrinkets = function(player, value)
        if value == nil then
            return native.actor_smelted_trinkets(player:GetSprite())
        end
        return native.actor_smelted_trinkets(player:GetSprite(), value)
    end,
    curse = NullItemID.ID_LOST_CURSE,
    activeData = function(player, value)
        if value == nil then
            return native.items_active_data(player:GetSprite())
        end
        return native.items_active_data(player:GetSprite(), value)
    end,
    pockets = function(player, value)
        if value == nil then
            return native.actor_pockets(player:GetSprite())
        end
        return native.actor_pockets(player:GetSprite(), value)
    end,
})
state.passiveItems = inventoryState.passiveItems
modules["api/public"].readHUDCollectibles = inventoryState.passiveItems
local inventory = performance.wrap("capture.inventory", inventoryState.capture)
local applyInventory = performance.wrap("apply.inventory", inventoryState.apply)
local actorsPresentation = component("presentation/actors")(native, function(path)
    return Isaac.GetCostumeIdByPath(path)
end, applySprite)
local presentationTimeline = modules["presentation/timeline"]()
local tearTrajectory = modules["presentation/tear_motion"](Vector)
local entityVisuals = component("presentation/entity_visuals")(
    native,
    tearTrajectory,
    EntityType.ENTITY_TEAR,
    TearVariant,
    TearFlags.TEAR_NORMAL
)
actorsPresentation.apply = performance.wrap("present.actors", actorsPresentation.apply)
actorsPresentation.walk = performance.wrap("present.walk", actorsPresentation.walk)
local attachments = component("presentation/attachments")(native, Vector, EntityType, EffectVariant)
local attackPolicy = modules["compat/items/attack_preview"](
    WeaponType,
    CollectibleType,
    fields,
    TearFlags,
    PlayerForm,
    PlayerType
)
local attacks = component("presentation/attacks")({
    native = native,
    metrics = performance,
    vector = Vector,
    sprite = Sprite,
    screen = Isaac.WorldToScreen,
    screenWidth = Isaac.GetScreenWidth,
    player = Isaac.GetPlayer,
    encode = encode,
    applySprite = applySprite,
    pose = modules["sync/weapon_pose"],
    policy = attackPolicy,
    timeline = presentationTimeline,
    latency = function()
        local status = _IsaacLanStatus()
        return math.max(0, status["ping" .. status.slot] or 0) / 2000
    end,
    matching = modules["presentation/attack_matching"](tearTrajectory),
    volley = modules["presentation/attack_volley"](Vector, tearTrajectory),
    prediction = modules["presentation/attack_prediction"](attackPolicy),
    trajectory = tearTrajectory,
    tearType = EntityType.ENTITY_TEAR,
    tearVariants = TearVariant,
    room = function()
        return Game():GetRoom()
    end,
})
local hits = component("presentation/hits")({
    native = native,
    ledger = modules["presentation/event_ledger"],
    contact = modules["core/contacts"],
    candidates = modules["presentation/hit_candidates"],
    decode = modules["sync/combat_events"],
    metrics = performance,
    vector = Vector,
    room = function()
        return Game():GetRoom()
    end,
})
local doorPresentation = modules["presentation/doors"]({
    doorVariants = DoorVariant,
    gridTypes = GridEntityType,
    clock = Isaac.GetTime,
    sprite = Sprite,
    vector = Vector,
    color = Color,
    width = Isaac.GetScreenWidth,
    height = Isaac.GetScreenHeight,
})
attacks.present = performance.wrap("present.attacks", attacks.present)
hits.present = performance.wrap("present.hits", hits.present)
state.filterInput = doorPresentation.filterInput
local motionPresentation = component("presentation/motion")(native, actorsPresentation, {
    doors = doorPresentation,
    ricochet = modules["presentation/ricochet"](Vector, GridCollisionClass),
    stoneHeadType = EntityType.ENTITY_STONEHEAD,
    walkCollision = modules["presentation/walk_collision"](
        Vector,
        GridCollisionClass,
        GridEntityType
    ),
    timeline = presentationTimeline,
    metrics = performance,
    predictMovement = function(player, room)
        return forgotten.predictMovement(player) and crawlspace.predictMovement(room)
    end,
    attachments = attachments,
    attacks = attacks,
    hits = hits,
    visuals = entityVisuals,
    vector = Vector,
    player = function(index)
        return Isaac.GetPlayer(index)
    end,
    clock = function()
        return Isaac.GetTime()
    end,
    status = function()
        return _IsaacLanStatus()
    end,
    room = function()
        return Game():GetRoom()
    end,
})
local audioPresentation = assert(modules["presentation/audio"])(native, function()
    return SFXManager()
end, SoundEffect.SOUND_MOM_VOX_EVILLAUGH, SoundEffect)
local motionSample = component("sync/motion_sample")({
    motionHealth = inventoryState.motionHealth,
    native = native,
    audio = audioPresentation,
    items = itemPresentation,
    vector = Vector,
    track = motionPresentation.track,
    projectile = EntityType.ENTITY_PROJECTILE,
    player = function(index)
        return Isaac.GetPlayer(index)
    end,
    frame = function()
        return Game():GetRoom():GetFrameCount()
    end,
    shots = function()
        return Isaac.FindByType(EntityType.ENTITY_PROJECTILE, -1, -1, false, false)
    end,
})
local captureState = component("sync/capture")({
    motionSample = motionSample,
    modStates = modules["api/public"].states.capture,
    challenge = function()
        return challenges and challenges.snapshot() or false
    end,
    projectMap = function(map, slot)
        return challenges and challenges.projectMap(map, slot) or map
    end,
    native = native,
    encode = encode,
    schema = worldSchema,
    layers = layers,
    combatFrame = combatFrame,
    combatVisuals = combatVisuals,
    requiredEffects = modules["api/public"].effects.forPeer,
    clock = function()
        return Isaac.GetTime()
    end,
    game = function()
        return Game()
    end,
    player = function(index)
        return Isaac.GetPlayer(index)
    end,
    entity = entity,
    inventory = inventory,
    sprite = sprite,
    poop = poop,
    craftingBag = craftingBag,
    temporaryEffects = temporaryEffects,
    curses = curses,
    greed = greed,
    deals = deals,
    pills = pills,
    glitched = glitched,
    audio = audioPresentation,
    items = itemPresentation,
    reconcileShared = function(level, actors)
        component("compat/items/black_candle")(
            level,
            actors,
            CollectibleType.COLLECTIBLE_BLACK_CANDLE
        )
    end,
    roomFactory = function()
        return component("sync/room")(
            native,
            entity,
            sprite,
            crawlspace,
            EntityType,
            entityCodec.localEffect,
            bossRush,
            megaSatan,
            combatVisuals
        )
    end,
})
function state.capture(slot, tick)
    performance.resources()
    return captureState.capture(slot, tick)
end
function state.captureTransfer(slot, tick, detailBudget, compactVisuals)
    performance.resources()
    return captureState.capture(slot, tick, true, detailBudget, compactVisuals)
end
state.captureMotion = captureState.motion
local home = assert(modules["compat/routes/home"])(LevelStage, StageType)
local floor = assert(modules["runtime/floor"])(native, home)
local transitions = assert(modules["compat/transitions"])({
    home,
    assert(modules["compat/items/hourglass"]),
    assert(modules["compat/items/r_key"]),
    assert(modules["compat/routes/victory_lap"]),
})
local replica = component("sync/replica")({
    motionSample = motionSample,
    timeline = presentationTimeline,
    log = Isaac.DebugString,
    applyChallenge = function(value)
        if challenges then
            challenges.apply(value)
        end
    end,
    native = native,
    encode = encode,
    decode = function(bytes)
        return combatFrame.decode(bytes, worldSchema, decodeView)
    end,
    schema = worldSchema,
    layers = layers,
    floor = floor,
    performance = performance,
    entityCodec = entityCodec,
    vec = vec,
    prediction = prediction,
    pointer = function(entity)
        return EntityPtr(entity)
    end,
    hash = function(entity)
        return GetPtrHash(entity)
    end,
    playerType = EntityType.ENTITY_PLAYER,
    projectileType = EntityType.ENTITY_PROJECTILE,
    game = function()
        return Game()
    end,
    now = function()
        return Isaac.GetTime() / 1000
    end,
    entities = function()
        return Isaac.GetRoomEntities()
    end,
    forms = forms,
    bossRush = bossRush,
    megaSatan = megaSatan,
    restoreActorRoster = component("sync/actor_roster")(native),
    applyInventory = applyInventory,
    motionHealth = inventoryState.motionHealth,
    sameInventory = inventoryState.sameItems,
    actors = actorsPresentation,
    motion = motionPresentation,
    attacks = attacks,
    hits = hits,
    attachments = attachments,
    poop = poop,
    craftingBag = craftingBag,
    temporaryEffects = temporaryEffects,
    crawlspace = crawlspace,
    pills = pills,
    glitched = glitched,
    curses = curses,
    greed = greed,
    deals = deals,
    entitiesApply = reconcileEntities,
    gridsApply = reconcileGrids,
    applySprite = applySprite,
    audio = audioPresentation,
    items = itemPresentation,
    pose = modules["sync/actor_pose"],
    roomPresentation = component("compat/routes/dice_floor")(function()
        return Game()
    end, RoomType.ROOM_DICE),
})
state.beginFloor = assert(modules["runtime/transitions"])(native, floor, transitions, function()
    return Game():GetLevel()
end, function()
    greed.reset()
    deals.reset()
    replica.resetView()
    state.modStates = nil
    captureState.reset()
end, function(animation, same, departureAnimations)
    local slot = _IsaacLanStatus().slot
    assert(native.rooms_with_player(slot, function()
        local index = assert(native.rooms_heads()[tostring(slot)])
        actorsPresentation.departFloor(Isaac.GetPlayer(index), animation, same, departureAnimations)
    end))
end)
function state.apply(bytes, tick, ack, betweenUpdates, stable, waitUs, paired, heldTicks)
    local applied, modStates, invalidated =
        replica.apply(bytes, tick, ack, betweenUpdates, stable, waitUs, paired, heldTicks)
    if not applied then
        if invalidated then
            state.lastTick, state.modStates = nil, nil
        end
        return false, invalidated
    end
    state.lastTick, state.modStates = tick, modStates
    return true
end
function state.present(input, sequence, detail, walking, sample, tick, ack, paired, heldTicks)
    greed.present()
    local status = _IsaacLanStatus()
    if native.api_info().ready == 1 then
        keeper.present(status.slot)
    end
    local applied, count
    if sample and status.pause == 0 then
        applied, count = replica.acceptMotion(sample, tick, ack, paired, heldTicks)
    end
    replica.present(input, sequence, detail, walking)
    return applied, count
end
state.actorPose = replica.actorPose
state.gridState = replica.gridState
state.renderTether = tethers.render
state.renderIncubus = incubus.render
function state.render()
    if state.lastTick ~= nil and native.api_info().ready == 1 and _IsaacLanStatus().pause == 0 then
        attacks.render()
        doorPresentation.render()
    end
end
function state.reset()
    assert(native.combat_reset())
    native.sound_reset()
    native.presentation_reset()
    native.rewind_reset()
    audioPresentation.reset()
    entityCodec.reset()
    replica.reset()
    state.lastTick, state.modStates = nil, nil
    greed.reset()
    deals.reset()
    floor.reset()
    captureState.reset()
end
