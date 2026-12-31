-- Embedded in the native extension. No Workshop registration or mod directory.
local native = assert(_IsaacLan)
local endpoint = _IsaacLanModules["core/endpoint"]
local party = _IsaacLanModules["core/party"]
local Phase = native.net_phases()
local integration = assert(_IsaacLanModules)["api/public"]
local registry = _IsaacLanModules["compat/mods/registry"]
local game
local owner = { Name = "Isaac LAN native extension" }
local battleHud
local function callback(id, fn, ...)
    Isaac.AddCallback(owner, id, fn, ...)
end
callback(ModCallbacks.MC_PRE_MOD_UNLOAD, function(_, mod)
    local handle = integration.modHandles[mod]
    if handle then
        handle:Close()
    end
end)
callback(ModCallbacks.MC_POST_FAMILIAR_RENDER, function(_, familiar, offset)
    if _IsaacLanState then
        _IsaacLanState.renderTether(familiar, offset)
        if familiar.Variant == FamiliarVariant.INCUBUS then
            _IsaacLanState.renderIncubus(familiar, offset)
        end
    end
end)
callback(ModCallbacks.MC_POST_RENDER, function()
    if _IsaacLanState then
        _IsaacLanState.render()
    end
    if battleHud then
        battleHud.render()
    end
end)
function _IsaacLanMinimapRender()
    if battleHud then
        battleHud.renderMap()
    end
end
local devilCombat = _IsaacLanModules["compat/routes/devil_combat"](
    native,
    _IsaacLanModules["compat/items/door_stop"]
)
callback(ModCallbacks.MC_POST_PEFFECT_UPDATE, devilCombat.update)
local keeper = _IsaacLanModules["compat/characters/keeper"](native, RoomType, PickupVariant)
local bossRewards = _IsaacLanModules["compat/rules/boss_rewards"]({
    native = native,
    game = Game,
    find = Isaac.FindByType,
    pickup = EntityType.ENTITY_PICKUP,
    collectible = PickupVariant.PICKUP_COLLECTIBLE,
    boss = RoomType.ROOM_BOSS,
    pool = ItemPoolType.POOL_BOSS,
})
local refreshFlatFileDoors = _IsaacLanModules["compat/items/flat_file"]({
    native = native,
    game = Game,
    player = Isaac.GetPlayer,
    trinket = TrinketType.TRINKET_FLAT_FILE,
    curseRoom = RoomType.ROOM_CURSE,
    doorSlots = DoorSlot.NUM_DOOR_SLOTS,
})
-- Game:IsPaused also reports a local versus screen, even while another
-- room is simulating. Only the shared pause menu suspends a lockstep tick.
local function simulationPaused(info)
    if info.lockstep == 1 then
        return info.menuPaused == 1
    end
    return Game():IsPaused()
end
local friendlyFire = _IsaacLanModules["compat/rules/friendly_fire"]({
    policy = _IsaacLanModules["compat/rules/pvp_damage"],
    attacks = _IsaacLanModules["compat/rules/pvp_attacks"],
    homing = _IsaacLanModules["compat/rules/pvp_homing"],
    vector = Vector,
    room = function()
        return Game():GetRoom()
    end,
    health = _IsaacLanModules["compat/rules/pvp_health"],
    items = _IsaacLanModules["compat/items/pvp"],
    native = native,
    player = Isaac.GetPlayer,
    entities = Isaac.GetRoomEntities,
    hash = GetPtrHash,
    ref = EntityRef,
    frame = function()
        return Game():GetFrameCount()
    end,
    paused = simulationPaused,
    contact = _IsaacLanModules["core/contacts"],
    enums = {
        entity = EntityType,
        tear = TearFlags,
        damage = DamageFlag,
        collectible = CollectibleType,
        effect = EffectVariant,
    },
})
callback(ModCallbacks.MC_ENTITY_TAKE_DMG, function(_, entity, amount, flags, source)
    return friendlyFire.damage(entity, amount, flags, source)
end)
callback(ModCallbacks.MC_USE_ITEM, function(_, item, _, player)
    friendlyFire.useItem(item, player)
end)
callback(ModCallbacks.MC_PRE_USE_ITEM, function(_, item, _, player)
    friendlyFire.beforeUseItem(item, player)
    bossRewards.beforeUse()
end)
local chat, feedback
local function frameRandom()
    return _IsaacLanModules["sync/lockstep_random"](RNG, function()
        return Game():GetSeeds():GetStartSeed()
    end)
end
local function lootAllocation()
    return _IsaacLanModules["compat/rules/loot_roll"]({
        native = native,
        player = Isaac.GetPlayer,
        config = Isaac.GetItemConfig,
        random = math.random,
        frameRandom = frameRandom(),
        enums = { item = ItemType },
        chat = {
            output = function(...)
                return chat.output(...)
            end,
            roll = function(...)
                return chat.roll(...)
            end,
        },
    })
end
local allocation = lootAllocation()
local placeNear = _IsaacLanState.placeNear
local challenge
local roomRules = _IsaacLanModules["runtime/room_rules"]({
    native = native,
    allocation = allocation,
    allow = function(key)
        return not challenge or challenge.allow(key)
    end,
    gather = _IsaacLanModules["compat/rules/room_gather"]({
        native = native,
        game = Game,
        roomTypes = RoomType,
        player = Isaac.GetPlayer,
        placeNear = placeNear,
    }),
    charge = _IsaacLanModules["compat/rules/clear_charge"]({
        native = native,
        game = Game,
        party = allocation.party,
        scoped = allocation.scoped,
        enums = {
            shape = RoomShape,
            room = RoomType,
            trinket = TrinketType,
            collectible = CollectibleType,
            active = ActiveSlot,
            charge = ItemConfig,
        },
    }),
})
local function goalRoute(goal)
    return _IsaacLanModules["compat/routes/challenge_goal"]({
        game = Game,
        finish = native.net_finish_challenge,
        chestEnding = native.rooms_chest_ending,
        entities = Isaac.GetRoomEntities,
        spawn = Isaac.Spawn,
        zero = function()
            return Vector(0, 0)
        end,
        enums = {
            pickup = PickupVariant,
            entity = EntityType,
            grid = GridEntityType,
            effect = EffectVariant,
            room = RoomType,
            stage = LevelStage,
            stageType = StageType,
        },
    }, goal)
end
local battleRules = _IsaacLanModules["compat/challenges/battle_royale_rules"]
local battleEnums = {
    collectible = CollectibleType,
    stage = LevelStage,
    stageType = StageType,
    transition = RoomTransitionAnim,
    pool = ItemPoolType,
    entity = EntityType,
    pickup = PickupVariant,
    damage = DamageFlag,
    room = RoomType,
    shape = RoomShape,
    grid = GridEntityType,
    effect = EffectVariant,
}
local battleVisibility = _IsaacLanModules["sync/map_visibility"]({
    native = native,
    game = Game,
    fields = _IsaacLanModules["sync/fields"],
    levelFlags = LevelStateFlag,
})
local battleStream = frameRandom()
local function battleRandom(...)
    local info = native.api_info()
    return (info.lockstep == 1 and battleStream(info) or math.random)(...)
end
local battle = _IsaacLanModules["compat/challenges/battle_royale"]({
    native = native,
    paused = simulationPaused,
    game = Game,
    player = Isaac.GetPlayer,
    spawn = Isaac.Spawn,
    vector = Vector,
    ref = EntityRef,
    random = battleRandom,
    rules = battleRules,
    enums = battleEnums,
    visibility = battleVisibility,
    rewards = _IsaacLanModules["compat/challenges/battle_royale_rewards"]({
        game = Game,
        entities = Isaac.GetRoomEntities,
        config = Isaac.GetItemConfig,
        spawn = Isaac.Spawn,
        vector = Vector,
        random = battleRandom,
        enums = battleEnums,
    }),
    map = _IsaacLanModules["compat/challenges/battle_royale_map"]({
        native = native,
        rules = battleRules,
        enums = battleEnums,
        random = battleRandom,
        entities = Isaac.GetRoomEntities,
        resources = _IsaacLanModules["compat/challenges/battle_royale_resources"]({
            locations = _IsaacLanModules["compat/challenges/battle_royale_locations"],
            native = native,
            rules = battleRules,
            enums = battleEnums,
            random = battleRandom,
        }),
    }),
})
local shadows = _IsaacLanModules["compat/challenges/chasing_shadows"](Game, SeedEffect)
local renderShadow = _IsaacLanModules["presentation/challenge_shadows"](
    shadows.active,
    native.sprite_has_shadow_layer
)
callback(ModCallbacks.MC_POST_PLAYER_RENDER, renderShadow)
callback(ModCallbacks.MC_POST_NPC_RENDER, renderShadow)
challenge = _IsaacLanModules["runtime/challenges"]({
    native = native,
    game = Game,
    external = integration.challenges and integration.challenges.entries,
    routes = {
        lamb = goalRoute("lamb"),
        mom = goalRoute("mom"),
        heart = goalRoute("heart"),
        blue_baby = goalRoute("blue_baby"),
        christmas = goalRoute("christmas"),
        battle_royale = battle,
    },
    effects = {
        [battleRules.id] = battle,
        [1007] = shadows,
        [1008] = _IsaacLanModules["compat/challenges/crime_mode"](native),
        [1006] = _IsaacLanModules["compat/challenges/delete_this"]({
            party = allocation.party,
            scoped = allocation.scoped,
            tmtrainer = CollectibleType.COLLECTIBLE_TMTRAINER,
        }),
        [1002] = _IsaacLanModules["compat/challenges/luck_game"]({
            allocation = lootAllocation(),
            native = native,
            game = Game,
            config = Isaac.GetItemConfig,
            spawn = Isaac.Spawn,
            zero = function()
                return Vector(0, 0)
            end,
            items = _IsaacLanModules["compat/items/glitched"](native),
            enums = {
                item = ItemType,
                trinket = TrinketType,
                collectible = CollectibleType,
                use = UseFlag,
                active = ActiveSlot,
                pill = PillEffect,
                pickup = PickupVariant,
                entity = EntityType,
                stageType = StageType,
            },
        }),
    },
    maps = { [battleRules.id] = battle },
})
_IsaacLanState.setChallenges(challenge)
battleHud = _IsaacLanModules["presentation/battle_royale"]({
    native = native,
    rules = battleRules,
    view = challenge.viewState,
    game = Game,
    sprite = Sprite,
    vector = Vector,
    color = Color,
    screen = Isaac.WorldToScreen,
    width = Isaac.GetScreenWidth,
    height = Isaac.GetScreenHeight,
})
function _IsaacLanAllowChallengeEvent(event)
    return challenge.allow(event)
end
function _IsaacLanMapView(begin, slot, record)
    challenge.mapView(begin, slot, record)
end
callback(ModCallbacks.MC_PRE_NPC_UPDATE, function(_, npc)
    return challenge.preNpcUpdate(npc)
end, EntityType.ENTITY_ISAAC)
callback(ModCallbacks.MC_POST_PICKUP_INIT, function(_, pickup)
    challenge.pickup(pickup)
end)
callback(ModCallbacks.MC_POST_PICKUP_UPDATE, function(_, pickup)
    bossRewards.update(pickup)
    challenge.pickup(pickup)
end)
callback(ModCallbacks.MC_PRE_PICKUP_COLLISION, function(_, pickup, collider)
    bossRewards.collide(pickup, collider)
    keeper.collide(pickup, collider)
    return challenge.collide(pickup, collider)
end)
callback(ModCallbacks.MC_POST_NEW_LEVEL, function()
    bossRewards.reset()
    devilCombat.reset()
    challenge.level()
end)
callback(ModCallbacks.MC_PRE_SPAWN_CLEAN_AWARD, function()
    challenge.clearAward()
end)
function _IsaacLanCollectiblePickup(...)
    local accepted = challenge.collect(...)
    if accepted ~= nil then
        return accepted
    end
    return roomRules.collect(...)
end
function _IsaacLanPlayerRoomCleared(...)
    roomRules.cleared(...)
end
function _IsaacLanChallengeStep()
    challenge.step()
    roomRules.step()
    friendlyFire.step()
    refreshFlatFileDoors()
end
function _IsaacLanCanEnterRoom(...)
    return challenge.canEnter(...)
end
local lifecycleMessages = _IsaacLanModules["runtime/lifecycle_messages"](
    native.net_lifecycle_send,
    native.net_lifecycle_receive
)
local restart = _IsaacLanModules["runtime/restart"]({
    capacity = party.capacity,
    running = Phase.running,
    now = function()
        return native.api_info().nowMs
    end,
    send = lifecycleMessages.restart.send,
    receive = lifecycleMessages.restart.receive,
    request = native.net_restart_request,
    restart = function()
        return native.net_restart(Seeds.Seed2String(Random()):gsub("%s", ""))
    end,
})
local animationSkip = _IsaacLanModules["runtime/animation_skip"]({
    capacity = party.capacity,
    running = Phase.running,
    kinds = native.animation_skip_kinds(),
    view = native.animation_skip_view,
    request = native.animation_skip_request,
    skip = native.animation_skip,
    send = lifecycleMessages.animation.send,
    receive = lifecycleMessages.animation.receive,
    log = Isaac.DebugString,
})
local status, tick = {}, 0
local lifecycle
local continuedRun = false
local savedPlayers = 0
local bindParty = _IsaacLanModules["runtime/party"](native, Isaac.GetPlayer)
local function log(s)
    Isaac.DebugString("ISAAC_LAN " .. s)
end
local royale = _IsaacLanModules["lanbot/royale"](battleRules, battle.view, GetPtrHash)
local function observer(view)
    return _IsaacLanModules["lanbot/observe"](
        native,
        view,
        _IsaacLanModules["lanbot/navigation"],
        _IsaacLanModules["lanbot/terrain"],
        _IsaacLanModules["lanbot/items"],
        _IsaacLanState.actorPose,
        function()
            return status
        end,
        _IsaacLanModules["sync/weapon_pose"],
        royale,
        _IsaacLanState.gridState
    )
end
local observation = observer(integration)
local bot = _IsaacLanModules["lanbot"]({
    info = native.api_info,
    input = function(active, buttons, bomb)
        if active and bomb then
            buttons = buttons | (1 << ButtonAction.ACTION_BOMB)
        end
        assert(native.input_bot(active and 1 or 0, buttons))
    end,
    observe = observation.read,
    clock = Isaac.GetTime,
    log = function(message)
        log("LANBOT " .. message)
    end,
}, _IsaacLanModules)
local takeover = native.menu_settings
    and _IsaacLanModules["lanbot/takeover"]({
        enabled = native.menu_settings()["players.disconnect_bot"] == "true",
        solo = royale.active,
        living = function()
            local mask = 0
            for _, actor in ipairs(native.api_actors()) do
                local player = Isaac.GetPlayer(actor.index)
                if player:Exists() and not player:IsDead() and not player:IsCoopGhost() then
                    mask = mask | (1 << (actor.owner - 1))
                end
            end
            return mask
        end,
        info = native.api_info,
        create = function(slot, input)
            local view = observer({
                ready = integration.ready,
                withView = function(fn)
                    return native.rooms_with_player(slot, fn)
                end,
            })
            return _IsaacLanModules.lanbot({
                info = function()
                    local info = native.api_info()
                    info.slot = slot
                    info.connected = info.connected | (1 << slot)
                    return info
                end,
                observe = view.read,
                input = input,
                clock = Isaac.GetTime,
                log = function(message)
                    log("LANBOT seat=" .. slot .. " " .. message)
                end,
            }, _IsaacLanModules)
        end,
    })
function _IsaacLanTakeover(tick, connected, players, bots)
    if takeover then
        return takeover.step(tick, connected, players, bots)
    end
    return "", 0
end
local function botCommand(args)
    local target = (args or ""):match("^lead%s+(%S+)$")
    if target and takeover then
        return takeover.command(target)
    end
    return bot.command(args)
end
local chatLimits = native.chat_limits()
local emotes = native.emote_count and native.emote_count() or 0
local playerOpacity = _IsaacLanModules["presentation/player_opacity"]({
    party = party,
    default = native.player_opacity(),
    info = native.api_info,
    apply = native.player_opacity,
})
chat = _IsaacLanModules["runtime/chat"]({
    party = party,
    limits = chatLimits,
    commands = integration.chatCommands,
    log = integration.log,
    nonce = native.api_nonce,
    clock = Isaac.GetTime,
    send = native.chat_send,
    receive = native.chat_receive,
    execute = native.chat_execute,
    validLockstepConsole = native.lockstep_console,
    revive = native.rooms_coop_revive,
    roll = native.chat_roll,
    dice = _IsaacLanModules["runtime/chat_dice"],
    teleport = _IsaacLanModules["runtime/teleport"]({
        party = party,
        roomDefinitions = _IsaacLanModules["core/room_types"],
        native = native,
        game = Game,
        player = Isaac.GetPlayer,
        hash = GetPtrHash,
        placeNear = placeNear,
        enums = {
            room = RoomType,
            shape = RoomShape,
            grid = GridRooms,
        },
        output = function(text, options)
            return chat.output(text, options)
        end,
    }),
    settings = function()
        native.chat_ui_open(false)
        _IsaacLanOpenSettings()
    end,
    bot = botCommand,
    opacity = playerOpacity.command,
    feedback = function(text)
        return feedback.submit(text, function(message)
            chat.output(message, { audience = "self" })
        end)
    end,
    emotes = emotes,
    info = function()
        local info = native.api_info()
        info.hosting = status.hosting or 0
        return info
    end,
    context = function(slot)
        return native.rooms_positions()[tostring(slot)]
    end,
}, _IsaacLanModules["runtime/chat_wire"])
local menuFonts = _IsaacLanModules["presentation/fonts"](native.presentation_assets.fonts)
local chatUI = _IsaacLanModules["presentation/chat"]({
    native = native,
    font = function()
        return menuFonts("small")
    end,
    game = Game,
    options = Options,
    chat = chat,
    phase = Phase,
    limits = chatLimits,
    clock = Isaac.GetTime,
    completion = _IsaacLanModules["presentation/chat_completion"](
        _IsaacLanModules["core/room_types"],
        chatLimits.commandBytes,
        integration.chatCommands,
        party
    ),
}, _IsaacLanModules["presentation/chat_layout"])
function _IsaacLanChatRender()
    if not (_IsaacLanSettingsVisible and _IsaacLanSettingsVisible()) then
        chatUI.render(status)
    end
end
function _IsaacLanChatSubmit(text)
    return chat.submit(text)
end
function _IsaacLanChatOutput(text, options)
    return chat.output(text, options)
end
function _IsaacLanChatMessages()
    return chat.messages
end
-- Automation entry for lab fixtures; players use /lanbot in the LAN chat.
function _IsaacLanBotCommand(args)
    Isaac.ConsoleOutput(botCommand(args) .. "\n")
end
function _IsaacLanBotFrame(frame)
    bot.step(frame)
end
local registeredMods = _IsaacLanModules["compat/mods/observation"](registry, native.debug or debug)
local phaseNames = {}
for name, value in pairs(Phase) do
    phaseNames[value] = name
end
feedback = _IsaacLanModules["diagnostics/feedback"]({
    submit = native.feedback_submit,
    poll = native.feedback_poll,
    mods = function()
        local names = {}
        for _, mod in ipairs(registeredMods) do
            names[#names + 1] = mod.Name or ""
        end
        return names
    end,
    context = function()
        local info = native.api_info()
        return table.concat({
            "phase=" .. tostring(phaseNames[status.phase] or status.phase),
            "hosting=" .. tostring(status.hosting or 0),
            "sync_mode=" .. (info.syncMode or "unknown"),
            "protocol=" .. tostring(status.protocolVersion),
            "players=" .. tostring(info.players),
            "slot=" .. tostring(info.slot),
            "ready=" .. tostring(info.ready),
        }, "\n")
    end,
})
function _IsaacLanViewCommitted()
    challenge.view()
    integration.commit(_IsaacLanState.modStates)
end
function _IsaacLanActionStep(packet)
    challenge.step()
    roomRules.step()
    friendlyFire.prepare()
    refreshFlatFileDoors()
    local info = native.api_info()
    if info.ready == 1 then
        _IsaacLanModules["compat/mods/goodtrip/authority"].observe()
    end
    _IsaacLanModules["runtime/frame_actions"](
        info,
        packet,
        integration.actions,
        chat,
        native.lockstep_schedule
    )
end
local function modFingerprint()
    local parts = {}
    for _, mod in ipairs(registeredMods) do
        local name = mod.Name or ""
        parts[#parts + 1] = string.pack(">I4", #name) .. name
    end
    local result = native.configuration_hash(table.concat(parts))
    log("MOD_FINGERPRINT " .. (result ~= "" and result or "unknown"))
    -- This second digest only explains a rejection. Keep the original
    -- registration order in the fingerprint used for admission.
    table.sort(parts)
    return result, native.configuration_hash(table.concat(parts))
end
function _IsaacLanLockstepDigest()
    local rooms, details = _IsaacLanModules["sync/lockstep"](
        game,
        Isaac.GetPlayer,
        Isaac.GetRoomEntities,
        native,
        _IsaacLanState.passiveItems
    )
    local effect = challenge.snapshot()
    return effect and rooms .. _IsaacLanState.encode(effect) or rooms, details
end
local shotSeeds
local function clearShotSeeds()
    if shotSeeds then
        shotSeeds.clear()
        shotSeeds = nil
    end
end
local function apply(frame)
    tick = frame
    if shotSeeds then
        shotSeeds.step(frame)
    end
end
local function capture()
    return _IsaacLanState.filterInput(assert(native.input_capture(-1)))
end
lifecycle = assert(_IsaacLanModules["runtime/session"])({
    canStart = function()
        return native.input_ready()
    end,
    fail = native.net_fail,
    start = function()
        assert(native.net_engine_start())
    end,
    bindPlayers = function(restoredOrder)
        bindParty(status, continuedRun, restoredOrder)
    end,
    enableRooms = function()
        assert(native.rooms_enable())
    end,
    gate = function()
        assert(
            native.net_gate(
                capture,
                apply,
                _IsaacLanState.captureTransfer,
                _IsaacLanState.apply,
                _IsaacLanState.present,
                _IsaacLanState.beginFloor,
                _IsaacLanState.captureMotion
            )
        )
    end,
    restoreRooms = function()
        assert(native.net_restore_rooms())
    end,
    close = function(preserve)
        if preserve == nil then
            native.net_close()
        else
            native.net_close(preserve)
        end
        continuedRun = false
    end,
})
local function prepareCheckpoint()
    if lifecycle.prepare() then
        log("READY players=" .. status.players)
    end
end
callback(ModCallbacks.MC_POST_GAME_STARTED, function(_, continued)
    clearShotSeeds()
    bossRewards.reset()
    devilCombat.reset()
    friendlyFire.reset()
    roomRules.reset()
    game = Game()
    if native.diagnostics_begin then
        native.diagnostics_begin(
            game:GetSeeds():GetStartSeedString(),
            lifecycle.active() and (status.hosting == 1 and "host" or "client") or "solo",
            continued and 1 or 0
        )
    end
    challenge.reset()
    _IsaacLanState.reset()
    continuedRun = continued
    if lifecycle.gameStarted(continued) then
        challenge.gameStarted()
        local seed = game:GetSeeds():GetStartSeed()
        math.randomseed(seed)
        if status.lockstep then
            shotSeeds = _IsaacLanModules["sync/lockstep_seeds"](
                owner,
                Isaac,
                ModCallbacks.MC_PRE_ENTITY_SPAWN,
                CallbackPriority.LATE,
                EntityType,
                RNG
            )
            shotSeeds.start(seed)
        end
        log("GAME_STARTED " .. game:GetSeeds():GetStartSeedString())
        -- Both a fresh starting room and a restored room can have active
        -- enemies. Lockstep must gate their very first native update.
        if status.firstTick > 0 or status.lockstep then
            prepareCheckpoint()
        end
    end
end)
callback(ModCallbacks.MC_POST_UPDATE, function()
    keeper.update()
    if not lifecycle.initializing() or game:GetRoom():GetFrameCount() < 10 then
        return
    end
    prepareCheckpoint()
end)
callback(ModCallbacks.MC_PRE_GAME_EXIT, function()
    clearShotSeeds()
    bossRewards.reset()
    devilCombat.reset()
    friendlyFire.reset()
    roomRules.reset()
    challenge.reset()
    bot.reset()
    if takeover then
        takeover.reset()
    end
    integration.reset("session_ended")
    if lifecycle.active() then
        -- The native exit tail still owns save/progress guards, including
        -- cancellation before the bridge has finished preparing.
        lifecycle.close(1)
    end
    if native.diagnostics_end then
        native.diagnostics_end()
    end
end)
local resumeErrors = {
    mods = "帧同步续玩需要全员使用相同的 Mod",
    game_format = "当前游戏版本无法读取这份联机存档",
    archive = "无法读取联机存档",
    host = "请由上次的房主创建房间",
    party = "请与上次的队友一起续玩",
    steam = "请使用 Steam 联机续玩",
    direct = "请使用局域网联机续玩",
    character = "上次的角色不可用，请核对解锁状态",
}
function _IsaacLanSaveSetting(key, value)
    local ok, result, warning = native.menu_setting_save(key, value)
    if not ok then
        return false, result
    end
    if key == "players.others_opacity" then
        playerOpacity.setDefault(tonumber(value))
    elseif key == "diagnostics.performance" then
        _IsaacLanState.configurePerformance(value == "true")
    elseif key == "players.disconnect_bot" then
        takeover.configure(value == "true")
    elseif key == "players.movement_prediction" then
        native.movement_prediction = value == "true"
    elseif type(result) == "table" then
        native.chat_style = result
        chatUI.refreshStyle(result)
    end
    return true, warning
end
local function refreshSave()
    local count, _, bots = native.net_saved_info()
    savedPlayers = count - bots
end
local function setBots(characters)
    assert(native.net_bots(table.unpack(characters)), "房间已满或角色不可用")
end
function _IsaacLanCommand(action, value)
    if action == "host" then
        bot.reset()
        playerOpacity.reset()
        chat.reset()
        chatUI.reset()
        lifecycle.close()
        assert(native.input_virtual())
        local port, mode = tostring(value):match("^(%d+) (%a+)$")
        local mods, registrations = modFingerprint()
        assert(
            native.net_host(
                tonumber(port or value),
                _IsaacLanFingerprint,
                mods,
                registrations,
                mode or ""
            )
        )
        assert(native.net_configure_options(native.menu_room_options()), "无法载入房间规则")
    elseif action == "join" then
        bot.reset()
        playerOpacity.reset()
        chat.reset()
        chatUI.reset()
        lifecycle.close()
        assert(native.input_virtual())
        local ip, port = endpoint.parse(value)
        assert(ip, "无效的房主地址或端口")
        assert(native.net_join(ip, port, _IsaacLanFingerprint, modFingerprint()))
    elseif action:sub(1, 6) == "steam_" then
        local operation = action:sub(7)
        local mods, registrations = "", ""
        if
            operation == "create"
            or operation == "join"
            or operation == "accept"
            or operation == "rejoin"
        then
            bot.reset()
            playerOpacity.reset()
            chat.reset()
            chatUI.reset()
            assert(native.input_virtual())
            mods, registrations = modFingerprint()
        end
        assert(native.net_steam(operation, value or "", mods, registrations))
    elseif action == "challenge" then
        assert(native.net_challenge(assert(tonumber(value))), "无法选择联机挑战")
    elseif action == "bots" then
        setBots(value)
    elseif action == "room_options" then
        assert(native.net_configure_options(assert(tonumber(value))), "无法修改房间规则")
        assert(
            native.menu_room_options_save(tonumber(value)),
            "规则已应用，但本机保存失败"
        )
    elseif action == "start" then
        local seed, difficulty, roster = value:match("^([%w]+):(%d+):(%d[%d:]*)$")
        local characters = {}
        if roster and not roster:find("::", 1, true) and roster:sub(-1) ~= ":" then
            for entry in roster:gmatch("%d+") do
                characters[#characters + 1] = tonumber(entry)
            end
        end
        if seed == "RANDOM" then
            seed = Seeds.Seed2String(Random()):gsub("%s", "")
        end
        assert(
            seed and #seed == 8 and Seeds.String2Seed(seed:sub(1, 4) .. " " .. seed:sub(5)) ~= 0,
            "种子无效，请输入八位有效种子或留空随机生成"
        )
        assert(
            #characters >= 1
                and native.net_start(seed, tonumber(difficulty), table.unpack(characters))
        )
    elseif action == "retry_save" then
        assert(native.net_retry_save(), "联机存档保存失败")
        refreshSave()
    elseif action == "resume" then
        local ok, reason = native.net_resume()
        if reason == "waiting" then
            return false
        end
        assert(ok, resumeErrors[reason] or "暂时无法续玩，请重试")
    elseif action == "control" then
        assert(native.net_command(tonumber(value)), "当前玩家没有执行此操作的权限")
    elseif action == "reconnect" then
        assert(native.net_reconnect(), "当前无法重连游戏")
    elseif action == "leave" then
        if lifecycle.active() then
            assert(native.net_leave(), "当前无法离开游戏")
        else
            lifecycle.close()
        end
    elseif action == "choose" then
        local character, ready = value:match("^(%d+):([01])$")
        assert(character and native.net_choose(tonumber(character), tonumber(ready)))
    elseif action == "choose_random" then
        local group, ready = value:match("^([01]):([01])$")
        assert(group and native.net_choose_random(tonumber(group), tonumber(ready)))
    elseif action == "close" then
        assert(not lifecycle.ready(), "A running game must exit through the shared pause menu")
        lifecycle.close()
    end
end
local chatSession = false
function _IsaacLanFrame()
    local previousPhase = status.phase
    local clear = status.lockstep
        and status.hosting == 1
        and lifecycle.ready()
        and game:GetRoom():IsClear()
    status = native.net_poll(_IsaacLanFingerprint, clear)
    if status.steamCreated then
        assert(native.net_configure_options(native.menu_room_options()), "无法载入房间规则")
    end
    if status.phase == Phase.lobby and previousPhase ~= Phase.lobby and status.hosting == 1 then
        refreshSave()
    end
    if
        status.phase == Phase.lobby
        or status.phase == Phase.running
        or status.phase == Phase.waiting
    then
        chatSession = true
    elseif
        chatSession
        and (
            status.phase == Phase.idle
            or status.phase == Phase.closed
            or status.phase == Phase.failed
        )
    then
        chatSession = false
        playerOpacity.reset()
        chat.reset()
        chatUI.reset()
    end
    playerOpacity.step()
    lifecycleMessages.poll()
    restart.poll(status)
    animationSkip.poll(status)
    integration.poll()
    chat.poll()
    feedback.poll()
    bot.poll()
    if status.phase == Phase.running then
        lifecycle.launch()
    end
    status.prepared = lifecycle.ready()
    if _IsaacLanSettingsVisible and _IsaacLanSettingsVisible() then
        native.chat_ui_available(false)
    else
        chatUI.step(status)
    end
    status.savedPlayers = savedPlayers
    if lifecycle.ready() then
        status.positions = native.rooms_positions()
    end
    return status
end
function _IsaacLanStatus()
    return status
end
log("EMBEDDED_BRIDGE ready")
