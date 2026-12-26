-- Main-bridge fixtures use real UI/lifecycle components with no local requests.
return function(root, native, modules)
    native.max_players = 8
    native.player_owner = function(p)
        return p.ControllerIndex
    end
    local enums = dofile(root .. "/tests/fixtures/game_enums.lua")
    RoomType = RoomType or enums.RoomType
    TrinketType = TrinketType or enums.TrinketType
    CollectibleType = CollectibleType or enums.CollectibleType
    SeedEffect = SeedEffect or enums.SeedEffect
    DoorSlot = DoorSlot or enums.DoorSlot
    RoomShape = RoomShape or enums.RoomShape
    GridRooms = GridRooms or enums.GridRooms
    GridCollisionClass = GridCollisionClass or enums.GridCollisionClass
    EntityType = EntityType or enums.EntityType
    PickupVariant = PickupVariant or enums.PickupVariant
    ItemPoolType = ItemPoolType or enums.ItemPoolType
    LevelStateFlag = LevelStateFlag
        or {
            STATE_COMPASS_EFFECT = 7,
            STATE_MAP_EFFECT = 8,
            STATE_BLUE_MAP_EFFECT = 9,
            STATE_FULL_MAP_EFFECT = 10,
        }
    if _IsaacLanState then
        _IsaacLanState.setChallenges = function() end
    end
    ModCallbacks.MC_PRE_MOD_UNLOAD = ModCallbacks.MC_PRE_MOD_UNLOAD or 73
    ModCallbacks.MC_PRE_SPAWN_CLEAN_AWARD = ModCallbacks.MC_PRE_SPAWN_CLEAN_AWARD or 9
    ModCallbacks.MC_ENTITY_TAKE_DMG = ModCallbacks.MC_ENTITY_TAKE_DMG or 11
    ModCallbacks.MC_USE_ITEM = ModCallbacks.MC_USE_ITEM or 12
    ModCallbacks.MC_PRE_USE_ITEM = ModCallbacks.MC_PRE_USE_ITEM or 13
    ModCallbacks.MC_POST_PEFFECT_UPDATE = ModCallbacks.MC_POST_PEFFECT_UPDATE or 14
    ModCallbacks.MC_POST_FAMILIAR_RENDER = ModCallbacks.MC_POST_FAMILIAR_RENDER or 25
    ModCallbacks.MC_POST_PLAYER_RENDER = ModCallbacks.MC_POST_PLAYER_RENDER or 1100
    ModCallbacks.MC_POST_NPC_RENDER = ModCallbacks.MC_POST_NPC_RENDER or 1101
    ModCallbacks.MC_PRE_NPC_UPDATE = ModCallbacks.MC_PRE_NPC_UPDATE or 69
    native.net_room_options = function()
        return {
            { flag = 1, key = "friendlyFire", name = "队友伤害" },
            { flag = 2, key = "sharedClearCharge" },
            { flag = 4, key = "lootRoll" },
            { key = "autoTeleport", flag = ((1 << 29) - 1) << 5, firstRoomFlag = 1 << 5 },
        }
    end
    native.menu_room_options = native.menu_room_options or function()
        return 0
    end
    native.menu_room_options_save = native.menu_room_options_save
        or function()
            return true
        end
    native.net_configure_options = native.net_configure_options
        or function()
            return true
        end
    native.chat_style = { opacity = 70, background = 0x231b18, border = 0x79604c, text = 0xe8dfcb }
    native.presentation_assets = dofile(root .. "/tests/fixtures/presentation_assets.lua")()
    native.player_opacity = native.player_opacity
        or function(...)
            return select("#", ...) == 0 and 100 or true
        end
    for _, name in ipairs({
        "core/party",
        "core/contacts",
        "core/endpoint",
        "core/room_types",
        "compat/rules/pvp_damage",
        "compat/rules/pvp_attacks",
        "compat/rules/pvp_homing",
        "compat/rules/pvp_health",
        "compat/items/pvp",
        "compat/items/flat_file",
        "compat/items/door_stop",
        "compat/routes/devil_combat",
        "compat/rules/friendly_fire",
        "compat/rules/boss_rewards",
        "compat/rules/loot_roll",
        "sync/lockstep_random",
        "compat/rules/clear_charge",
        "compat/rules/room_gather",
        "runtime/room_rules",
        "compat/challenges/luck_game",
        "compat/challenges/delete_this",
        "compat/challenges/chasing_shadows",
        "compat/challenges/crime_mode",
        "lanbot/royale",
        "compat/challenges/battle_royale_rules",
        "compat/challenges/battle_royale_locations",
        "compat/challenges/battle_royale_resources",
        "compat/challenges/battle_royale_rewards",
        "compat/challenges/battle_royale_map",
        "compat/challenges/battle_royale",
        "sync/fields",
        "sync/map_visibility",
        "presentation/battle_royale",
        "compat/items/glitched",
        "runtime/restart",
        "runtime/lifecycle_messages",
        "runtime/animation_skip",
        "runtime/chat_wire",
        "runtime/chat_dice",
        "runtime/teleport",
        "runtime/room_placement",
        "runtime/chat",
        "presentation/chat_layout",
        "presentation/fonts",
        "presentation/chat_completion",
        "presentation/chat",
        "presentation/player_opacity",
        "presentation/challenge_shadows",
        "diagnostics/feedback",
    }) do
        modules[name] = dofile(root .. "/src/bridge/" .. name .. ".lua")
    end
    native.net_lifecycle_receive = function() end
    native.animation_skip_kinds = function()
        return { none = 0, boss = 1, floor = 2, personal = 3 }
    end
    native.animation_skip_view = function()
        return { kind = 0, id = 0, epoch = 0, events = {}, floorReady = true }
    end
    native.animation_skip_request = function()
        return false
    end
    native.animation_skip = function()
        error("Unexpected animation skip")
    end
    native.net_lifecycle_send = function()
        return false
    end
    native.net_restart_request = function()
        return false
    end
    native.net_restart = function()
        error("Unexpected restart without a local request")
    end
    native.chat_limits = function()
        return { characters = 60, commandBytes = 2048, history = 200, dice = 999 }
    end
    modules["api/public"].chatCommands =
        dofile(root .. "/src/bridge/api/chat_commands.lua")(native.chat_limits().commandBytes)
    native.api_nonce = native.api_nonce or function()
        return string.rep("n", 32)
    end
    native.emote_count = function()
        return 59
    end
    native.emote_poll = function()
        return { open = false, selected = 0 }
    end
    native.emote_show = function() end
    native.chat_ui_pointer = function()
        return { x = -1000, y = -1000, down = false }
    end
    native.chat_ui_copy = function()
        return false
    end
    native.chat_receive = function() end
    native.chat_send = function()
        return false
    end
    native.chat_ui_available = function() end
    native.chat_ui_reset = function() end
    native.chat_ui_modal = function() end
    native.chat_ui_state = function()
        return { open = false, text = "", cursor = 0, anchor = 0, scroll = 0 }
    end
    native.chat_controls = function()
        return {}
    end
    native.feedback_submit = function()
        error("Unexpected feedback without a local request")
    end
    native.feedback_poll = function() end
end
