-- Execute the actual accelerated campaign against a native lifecycle model.
-- Player motion and victory remain external engine events in this model.
local root = assert(arg[1])
local Phase = dofile(root .. "/tests/fixtures/net_phases.lua")
local testProgress = dofile(root .. "/tests/support/progress.lua")
for _, host in ipairs({ true, false }) do
    local hooks, callbacks, messages = nil, {}, {}
    local clock, stage, roomIndex, clear, phase, scene, tick = 0, 1, 84, false, 0, 1, 0
    local paused = false
    local returned = false
    local flags, extraAnimation = host and { 0, 1 } or { 1, 1 }, "Idle"
    local points, items, moves, nextCalls, confirms = { 0, 0 }, {}, {}, 0, 0
    local positions =
        { ["0"] = { index = 84, dimension = 0 }, ["1"] = { index = 84, dimension = 0 } }
    local vec = function(x, y)
        return {
            X = x,
            Y = y,
            Distance = function(a, b)
                return math.sqrt((a.X - b.X) ^ 2 + (a.Y - b.Y) ^ 2)
            end,
        }
    end
    local function sprite()
        return {
            GetAnimation = function()
                return "Idle"
            end,
            GetFrame = function()
                return 0
            end,
        }
    end
    local players, viewing = {}, false
    local health, backs = { 6, 6 }, 0
    for slot = 0, 1 do
        local index = slot
        local methods = {
            ControllerIndex = slot + 1,
            IsDead = function()
                return health[index + 1] <= 0
            end,
            IsCoopGhost = function()
                return false
            end,
            GetHearts = function()
                return health[index + 1]
            end,
            GetPlayerType = function()
                return 0
            end,
            GetCollectibleCount = function()
                return 0
            end,
            GetSoulHearts = function()
                return 0
            end,
            EntityCollisionClass = 4,
            Visible = true,
            GetEntityFlags = function()
                return flags[index + 1]
            end,
            AddEntityFlags = function(_, bits)
                flags[index + 1] = flags[index + 1] | bits
            end,
            ClearEntityFlags = function(_, bits)
                flags[index + 1] = flags[index + 1] & ~bits
            end,
            GetSprite = sprite,
            IsExtraAnimationFinished = function()
                return extraAnimation == "Idle"
            end,
            SetMinDamageCooldown = function() end,
            HasCollectible = function(_, id)
                return items[index .. ":" .. id]
            end,
            AddCollectible = function(_, id)
                items[index .. ":" .. id] = true
            end,
            AddKeys = function() end,
            AddCoins = function() end,
            AddBombs = function() end,
            GetNumKeys = function()
                return 99
            end,
            GetNumCoins = function()
                return 99
            end,
            GetNumBombs = function()
                return 99
            end,
            ToPlayer = function()
                return players[index]
            end,
            FireTear = function()
                error("Campaign synthesized player firing")
            end,
        }
        players[slot] = setmetatable({}, {
            __index = function(_, key)
                return key == "Position" and vec(points[index + 1], 280) or methods[key]
            end,
            __newindex = function(_, key)
                error("Campaign directly wrote actor " .. key)
            end,
        })
    end
    local progress = testProgress.fixture(host and 1 or 0, host and 98765 or 321)
    local baseline = progress
    local native = {
        net_phases = function()
            return Phase
        end,
        actor_sprites = function()
            local value = {
                GetAnimation = function()
                    return extraAnimation
                end,
            }
            return { value, value, value }
        end,
        api_info = function()
            return {
                ready = phase == 3 and 1 or 0,
                slot = host and 0 or 1,
                runId = 1,
                worldEpoch = stage,
                nowMs = clock,
            }
        end,
        input_bot = function()
            return true
        end,
        test_gamepad = function(buttons)
            if buttons == 0x2000 then
                backs = backs + 1
            elseif buttons == 4096 then
                assert(
                    host and stage == 11 and clear or scene == 3,
                    "Menu confirmation outside native terminal reward/ending"
                )
                confirms = confirms + 1
                paused = false
            end
        end,
        net_progress = function()
            return progress
        end,
        rooms_ready = function()
            return phase == 3
        end,
        rooms_positions = function()
            return positions
        end,
        rooms_heads = function()
            return { ["0"] = 0, ["1"] = 1 }
        end,
        rooms_with_player = function(slot, fn)
            assert(not viewing, "Nested player scope inside render view")
            fn()
            return true
        end,
        rooms_move = function(slot, destination)
            assert(destination == 100 and not clear)
            moves[slot] = destination
            return true
        end,
        net_gate = function(...)
            hooks = table.pack(...)
            return true
        end,
    }
    local game = {
        Difficulty = 0,
        IsGreedMode = function()
            return false
        end,
        GetNumPlayers = function()
            return 2
        end,
        IsPaused = function()
            return paused
        end,
        GetSeeds = function()
            return {
                GetStartSeedString = function()
                    return "N024 KHNP"
                end,
            }
        end,
        GetLevel = function()
            return {
                GetStage = function()
                    return stage
                end,
                GetRoomByIdx = function(_, index)
                    return { SafeGridIndex = index, Data = {} }
                end,
                GetCurrentRoomIndex = function()
                    return roomIndex
                end,
                SetStage = function()
                    error("Campaign skipped native floors")
                end,
                GetRooms = function()
                    return {
                        Size = 1,
                        Get = function()
                            return { SafeGridIndex = 100, Data = { Type = 5 } }
                        end,
                    }
                end,
            }
        end,
        GetRoom = function()
            return {
                GetType = function()
                    return roomIndex == 100 and 5 or 1
                end,
                IsClear = function()
                    return clear
                end,
                SetClear = function()
                    error("Campaign forced native clearing")
                end,
                GetGridSize = function()
                    return 1
                end,
                GetGridEntity = function()
                    return {
                        State = clear and 1 or 0,
                        GetType = function()
                            return 17
                        end,
                    }
                end,
            }
        end,
        StartStageTransition = function()
            error("Campaign directly changed floors")
        end,
        End = function()
            error("Campaign synthesized victory")
        end,
    }
    local env = setmetatable({
        _IsaacLan = native,
        _IsaacLanTestProgress = testProgress,
        _IsaacLanTest = { host = host, port = 30890 },
        _IsaacLanModules = {
            ["api/public"] = {
                ready = function()
                    return phase == 3
                end,
                withView = function(fn)
                    viewing = true
                    fn()
                    viewing = false
                end,
            },
        },
        Game = function()
            return game
        end,
        Vector = vec,
        PlayerType = { PLAYER_ISAAC = 0 },
        EntityType = {
            ENTITY_THE_LAMB = 273,
            ENTITY_ISAAC = 102,
            ENTITY_PICKUP = 5,
            ENTITY_EFFECT = 1000,
        },
        EntityFlag = { FLAG_NO_DAMAGE_BLINK = 1 },
        PickupVariant = { PICKUP_BIGCHEST = 340, PICKUP_COLLECTIBLE = 100 },
        EffectVariant = { HEAVEN_LIGHT_DOOR = 39 },
        GridEntityType = { GRID_TRAPDOOR = 17 },
        RoomType = { ROOM_BOSS = 5 },
        CollectibleType = {
            COLLECTIBLE_SPOON_BENDER = 3,
            COLLECTIBLE_POLAROID = 57,
            COLLECTIBLE_NEGATIVE = 78,
        },
        ModCallbacks = {
            MC_POST_FIRE_TEAR = 1,
            MC_POST_GAME_END = 2,
            MC_PRE_GAME_EXIT = 3,
            MC_PRE_PICKUP_COLLISION = 4,
        },
        Isaac = {
            AddCallback = function(_, id, fn)
                callbacks[id] = fn
            end,
            DebugString = function(text)
                messages[#messages + 1] = text
            end,
            ConsoleOutput = function() end,
            GetPlayer = function(slot)
                return players[slot]
            end,
            GetRoomEntities = function()
                if roomIndex ~= 100 then
                    return {}
                end
                if clear then
                    return {
                        {
                            Type = 5,
                            Variant = 340,
                            ToPickup = function()
                                return {
                                    Wait = 0,
                                    State = 0,
                                    EntityCollisionClass = 4,
                                    Touched = false,
                                    Position = vec(320, 280),
                                    GetSprite = sprite,
                                }
                            end,
                            ToNPC = function() end,
                        },
                    }
                end
                local npc = {
                    Type = stage == 11 and 273 or 20,
                    Variant = 0,
                    IsBoss = function()
                        return true
                    end,
                }
                npc.ToNPC = function()
                    return npc
                end
                return { npc }
            end,
        },
    }, { __index = _G })
    env._IsaacLanBotCommand = function(args)
        if args == "next" then
            nextCalls = nextCalls + 1
            if paused or nextCalls % 2 == 1 then
                env.Isaac.ConsoleOutput("LANBOT error=no_known_exit\n")
                return
            end
        end
        env.Isaac.ConsoleOutput("LANBOT running task=attack\n")
    end
    env._IsaacLanCommand = function(action)
        if action == "host" or action == "join" then
            phase = 2
        elseif action == "choose" or action == "start" then
            phase, scene = 3, 2
        end
    end
    env._IsaacLanFrame = function()
        if phase == 3 then
            native.input_bot(1, 17)
        end
        return {
            phase = phase,
            scene = scene,
            players = 2,
            ready0 = returned and 0 or 1,
            ready1 = returned and 0 or 1,
            prepared = phase == 3,
        }
    end
    local originalFrame, originalGate, originalInput =
        env._IsaacLanFrame, native.net_gate, native.input_bot
    local scenario = assert(loadfile(root .. "/tests/state_lanbot_campaign.lua", "t", env))()
    local inspect, observations = scenario.done, scenario.observations
    local coverage, terminal, fights, firing =
        observations.visited, observations.bosses, observations.fought, observations.shots
    native.net_gate(function() end, function() end, function() end, function()
        return true
    end, function() end, function()
        return true
    end)
    for _ = 1, 361 do
        clock = clock + 10
        env._IsaacLanFrame()
    end
    assert(phase == 3)
    for _, floor in ipairs({ 1, 2, 3, 4, 5, 6, 7, 8, 10, 11 }) do
        stage, roomIndex, clear = floor, 84, false
        moves = {}
        for slot = 0, 1 do
            positions[tostring(slot)].index = 84
        end
        if floor ~= 1 then
            hooks[6](floor, 0, false)
        end
        for offset = 1, 150 do
            clock, tick = clock + 10, tick + 1
            points[1], points[2] = points[1] + 2, points[2] + 2
            if host then
                hooks[2](tick, 2, {})
                assert(flags[1] == 1 and flags[2] == 1)
            else
                hooks[4]("snapshot", tick, 0)
                flags = { 1, 1 } -- Authority-provided blink flags.
            end
            if host and moves[0] and moves[1] or not host and offset > 91 then
                roomIndex = 100
                for slot = 0, 1 do
                    positions[tostring(slot)].index = 100
                end
            end
            if roomIndex == 100 then
                for slot = 0, 1 do
                    local tear = { SpawnerEntity = players[slot], CollisionDamage = 3.5 }
                    callbacks[1](nil, tear)
                    assert(not host or tear.CollisionDamage == 3.5 or tear.CollisionDamage == 100)
                end
            end
            if offset > 120 then
                if host and floor == 11 and not clear then
                    paused = true
                end
                clear = true
            end
            if not host and floor == 11 and offset == 1 then
                extraAnimation = "Pickup"
                assert(not pcall(env._IsaacLanFrame), "Unexpected Dark Room pickup was accepted")
                extraAnimation = "Idle"
            end
            env._IsaacLanFrame()
        end
        assert(roomIndex == 100 and nextCalls >= 2, "Native exit selection was never retried")
    end
    for _ = 1, 30 do
        env._IsaacLanFrame()
    end
    assert(
        host and confirms > 0 or not host and confirms == 0,
        "Victory Lap default No was not confirmed only by the authority"
    )
    stage = 12
    assert(not pcall(hooks[4], "snapshot", tick, 0), "Unexpected Void route was accepted")
    stage = 1
    assert(not pcall(hooks[4], "snapshot", tick, 0), "Victory Lap/repeated floors were accepted")
    stage = 11
    assert(not pcall(callbacks[2], nil, true), "Defeat was accepted")
    coverage[5] = nil
    assert(not pcall(callbacks[2], nil, false), "A skipped campaign floor was accepted")
    coverage[5] = true
    local savedTerminal = terminal["273:0"]
    terminal["273:0"] = nil
    assert(not pcall(callbacks[2], nil, false), "Missing terminal Boss was accepted")
    terminal["273:0"] = savedTerminal
    if host then
        local savedFight, savedShots = fights[5], firing[5]
        fights[5] = nil
        assert(not pcall(callbacks[2], nil, false), "Missing native floor Boss fight was accepted")
        fights[5], firing[5] = savedFight, { 0, 1 }
        assert(not pcall(callbacks[2], nil, false), "Floor without real firing was accepted")
        firing[5] = savedShots
    end
    callbacks[2](nil, false)
    assert(not pcall(callbacks[2], nil, false), "Duplicate victory was accepted")
    callbacks[3]()
    if host then
        assert(flags[1] == 0 and flags[2] == 1, "Fixture changed the original blink overrides")
    end
    phase, scene, clock, returned = Phase.lobby, 1, clock + 4000, true
    progress = testProgress.fixture(host and 1 or 0, 1)
    local ok, reason = pcall(env._IsaacLanFrame)
    assert(
        not ok and tostring(reason):find("Replaced private progress counter", 1, true),
        "Changed private progress counter did not fail its own guard: " .. tostring(reason)
    )
    -- Award metadata follows the native counters and may change independently.
    progress = baseline:sub(1, -2) .. "\1"
    env._IsaacLanFrame()
    assert(inspect())
    assert(table.concat(messages, "\n"):find("PASS full LANBOT campaign", 1, true))

    -- Replay the unassisted fixture in the same model. No scripted movement,
    -- extra items, or "next" command may supply progress for this scenario.
    scenario.cleanup()
    for _, reason in ipairs({ "stalled", "death", "win", "timeout" }) do
        env._IsaacLanFrame, native.net_gate = originalFrame, originalGate
        assert(native.input_bot == originalInput)
        moves, items, messages, nextCalls = {}, {}, {}, 0
        stage, phase, scene, roomIndex, clear = 1, 3, 2, 84, false
        clock, returned, backs, paused = 0, false, 0, false
        health[1], health[2] = 6, 6
        positions["0"].index, positions["1"].index = 84, 84
        local saves = 0
        native.net_commands = function()
            return dofile(root .. "/tests/fixtures/net_commands.lua")
        end
        native.net_command = function(id)
            assert(id == native.net_commands().saveExit)
            saves = saves + 1
            return true
        end
        env._IsaacLanTest.lanbotSeed = "N024KHNP"
        env._IsaacLanTest.lanbotCharacters = { "isaac", "isaac" }
        local run = assert(loadfile(root .. "/tests/state_lanbot_run.lua", "t", env))()
        native.net_gate(nil, function() end)
        env._IsaacLanFrame()
        hooks[2]()
        for slot = 0, 1 do
            callbacks[1](nil, { SpawnerEntity = players[slot] })
        end
        health[1], clear = 5, true
        hooks[2]()
        clock, positions["1"].index = 60000, 83
        hooks[2]()
        -- Returning to a previously visited room does not extend the deadline.
        clock, positions["1"].index = 120000, 84
        hooks[2]()
        assert(not run.done())
        if reason == "win" then
            stage = 11
            hooks[2]()
            callbacks[2](nil, false)
        elseif reason == "death" then
            callbacks[2](nil, true)
            scene, clock = 3, clock + 3500
            for _ = 1, 30 do
                env._IsaacLanFrame()
            end
            assert(backs > 0 and not run.done())
        elseif reason == "stalled" then
            clock = 151000
            hooks[2]()
        else
            clock = 1200000
            env._IsaacLanFrame()
        end
        env._IsaacLanFrame()
        assert(not run.done())
        assert(saves == (host and (reason == "timeout" or reason == "stalled") and 1 or 0))
        phase, scene = Phase.lobby, 1
        env._IsaacLanFrame()
        local text = table.concat(messages, "\n")
        local expected = reason == "death" and 32 or reason == "timeout" and 3 or 2
        local count = ("move_inputs=%d shoot_inputs=%d"):format(expected, expected)
        assert(run.done() and text:find("PASS attempt observed " .. count, 1, true), text)
        if host then
            assert(text:find("SUMMARY seed=N024KHNP longest_split_s=", 1, true))
            assert(text:find("FLOOR stage=1 ", 1, true))
            assert(
                text:find(
                    "RESULT outcome=" .. reason .. " cleared=" .. tostring(reason == "win"),
                    1,
                    true
                ),
                text
            )
            assert(text:find("shots0=1 shots1=1 hits0=1 hits1=0", 1, true), text)
            assert(text:find("split_s=0.03 deaths=0 coin_drops=0", 1, true), text)
            if reason ~= "win" then
                assert(text:find("rooms=2 cleared_rooms=1", 1, true), text)
            end
        else
            assert(not text:find("RESULT", 1, true))
        end
        assert(not next(moves) and not next(items) and nextCalls == 0)
        run.cleanup()
        assert(native.input_bot == originalInput)
    end
end
print("PASS LANBOT campaign native lifecycle, both actor shots, exit retry and cleanup guards")

-- Focused behavior diagnostics must also initialize in the Release sandbox
-- without io/LuaDebug; a missing set of behavior results cannot finish as PASS.
do
    local types = { ENTITY_ATTACKFLY = 18, ENTITY_STONEY = 302, ENTITY_STONEHEAD = 42 }
    local bridge = {
        ready = function()
            return true
        end,
        withView = function(fn)
            return fn()
        end,
    }
    local callbacks = { MC_ENTITY_TAKE_DMG = 1, MC_PRE_NPC_UPDATE = 2, MC_POST_FIRE_TEAR = 3 }
    local env = setmetatable({
        _IsaacLanTest = { host = true, port = "30000" },
        _IsaacLanModules = { ["api/public"] = bridge },
        _IsaacLan = {
            net_gate = function()
                return true
            end,
            test_gamepad = function() end,
        },
        _IsaacLanFrame = function()
            return { verified = math.huge, phase = 0 }
        end,
        _IsaacLanBotCommand = function() end,
        Isaac = {
            AddCallback = function(_, id, fn, filter)
                assert(id and type(fn) == "function")
                if id == callbacks.MC_PRE_NPC_UPDATE then
                    assert(filter == types.ENTITY_ATTACKFLY, "Expected an attack fly filter")
                end
            end,
            DebugString = function() end,
            ConsoleOutput = function() end,
        },
        EntityType = types,
        CollectibleType = {},
        ModCallbacks = callbacks,
    }, {
        __index = function(_, key)
            if key ~= "io" then
                return _G[key]
            end
        end,
    })
    assert(loadfile(root .. "/tests/state_lanbot.lua", "t", env))()
    local ok, reason = pcall(env._IsaacLanFrame)
    assert(
        not ok and tostring(reason):find("LANBOT behavior checks failed", 1, true),
        "Incomplete behavior checks were accepted"
    )
    env._IsaacLanTest.host = false
    env.Isaac.GetRoomEntities = function()
        return { { Type = types.ENTITY_STONEY }, { Type = types.ENTITY_ATTACKFLY } }
    end
    assert(loadfile(root .. "/tests/state_lanbot.lua", "t", env))()
    ok, reason = pcall(env._IsaacLanFrame)
    assert(not ok and tostring(reason):find("Guest did not observe both stone fixtures", 1, true))
end
print("PASS Release behavior fixture initializes without io and rejects missing results")
