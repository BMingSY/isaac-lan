-- Native Continue can remap saved devices before MC_POST_GAME_STARTED.
-- Exercise the production bootstrap with ambiguous physical controller IDs.
local root = assert(arg[1])
local originalRegisterMod, originalRequire = RegisterMod, require
for _, controllers in ipairs({ { 0, 1 }, { 0, -1 }, { 1, 1 } }) do
    local callbacks, assigned = {}, {}
    local phase, frame, gates, restores, cancelGate = 3, 9, 0, 0, false
    local closes, opacityValues = {}, nil
    local players = { { ControllerIndex = controllers[1] }, { ControllerIndex = controllers[2] } }
    ModCallbacks = {
        MC_EXECUTE_CMD = 1,
        MC_POST_GAME_STARTED = 2,
        MC_POST_UPDATE = 3,
        MC_PRE_GAME_EXIT = 4,
        MC_PRE_PICKUP_COLLISION = 5,
        MC_POST_PICKUP_INIT = 6,
        MC_POST_PICKUP_UPDATE = 7,
        MC_POST_NEW_LEVEL = 8,
        MC_PRE_SPAWN_CLEAN_AWARD = 9,
        MC_POST_RENDER = 10,
    }
    Isaac = {
        AddCallback = function(_, id, fn)
            callbacks[id] = fn
        end,
        DebugString = function() end,
        GetTime = function()
            return 100
        end,
        GetPlayer = function(index)
            return players[index + 1]
        end,
    }
    Game = function()
        return {
            GetRoom = function()
                return {
                    GetFrameCount = function()
                        return frame
                    end,
                }
            end,
            GetSeeds = function()
                return {
                    GetStartSeed = function()
                        return 123
                    end,
                    GetStartSeedString = function()
                        return "test"
                    end,
                }
            end,
        }
    end
    local noop = function() end
    _IsaacLan = {
        input_ready = function()
            return true
        end,
        net_fail = function(reason)
            error(reason)
        end,
        net_phases = function()
            return dofile(root .. "/tests/fixtures/net_phases.lua")
        end,
        net_commands = function()
            return dofile(root .. "/tests/fixtures/net_commands.lua")
        end,
        net_challenges = function()
            return {}
        end,
        api_info = function()
            return { ready = 0, nowMs = 0, slot = 0, players = 2, connected = 3, hosting = 1 }
        end,
        player_opacity = function(...)
            if select("#", ...) == 0 then
                return 50
            end
            opacityValues = { ... }
            return true
        end,
        net_poll = function()
            return {
                phase = phase,
                players = 2,
                firstTick = 0,
                runId = string.rep("a", 32),
                connected = 3,
                hosting = 1,
                slot = 0,
            }
        end,
        net_engine_start = function()
            return true
        end,
        rooms_connected = function()
            return 3
        end,
        rooms_heads = function(restoredOrder)
            -- Physical IDs are ambiguous until the bridge explicitly rebinds.
            if restoredOrder == 1 or (assigned[1] == 1 and assigned[2] == 2) then
                return { ["0"] = 0, ["1"] = 1 }
            end
            return { ["0"] = 1 }
        end,
        input_assign = function(index, controller)
            players[index + 1].ControllerIndex = controller
            assigned[index + 1] = controller
            return true
        end,
        rooms_enable = function()
            return true
        end,
        rooms_positions = function()
            return {}
        end,
        net_gate = function(...)
            assert(select("#", ...) == 7)
            for index, callback in ipairs({
                _IsaacLanState.captureTransfer,
                _IsaacLanState.apply,
                _IsaacLanState.present,
                _IsaacLanState.beginFloor,
                _IsaacLanState.captureMotion,
            }) do
                assert(select(index + 2, ...) == callback)
            end
            gates = gates + 1
            if cancelGate then
                callbacks[ModCallbacks.MC_PRE_GAME_EXIT]()
            end
            return true
        end,
        net_restore_rooms = function()
            restores = restores + 1
            return true
        end,
        net_close = function(...)
            -- The real native API rejects an explicitly supplied nil argument.
            local n, gameExit = select("#", ...), ...
            assert(n == 0 or (n == 1 and gameExit == 1))
            closes[#closes + 1] = n
            phase = 0
        end,
    }
    _IsaacLanState = {
        reset = noop,
        capture = noop,
        captureTransfer = function() end,
        apply = function() end,
        present = function() end,
        beginFloor = function() end,
        captureMotion = function() end,
    }
    _IsaacLanModules = {
        ["runtime/challenges"] = dofile(root .. "/src/bridge/runtime/challenges.lua"),
        ["compat/routes/challenge_goal"] = dofile(
            root .. "/src/bridge/compat/routes/challenge_goal.lua"
        ),
        ["runtime/session"] = dofile(root .. "/src/bridge/runtime/session.lua"),
        ["runtime/party"] = dofile(root .. "/src/bridge/runtime/party.lua"),
        ["compat/characters/keeper"] = dofile(root .. "/src/bridge/compat/characters/keeper.lua"),
        ["compat/mods/observation"] = dofile(root .. "/src/bridge/compat/mods/observation.lua"),
        ["api/public"] = { poll = noop, commit = noop, reset = noop, actions = { step = noop } },
        ["compat/mods/registry"] = { observeMod = noop, observeRequire = noop },
        ["lanbot/observe"] = function()
            return { read = noop }
        end,
        ["lanbot/navigation"] = {},
        lanbot = function()
            return { command = noop, step = noop, poll = noop, reset = noop }
        end,
    }
    RegisterMod, require = originalRegisterMod, originalRequire
    dofile(root .. "/tests/fixtures/app_bridge.lua")(root, _IsaacLan, _IsaacLanModules)
    dofile(root .. "/src/bridge/app/main.lua")
    _IsaacLanFrame()
    assert(table.concat(opacityValues, ",") == "100,50,50,50,50,50,50,50")
    assert(_IsaacLanChatSubmit("/opacity 2p 20"))
    phase = _IsaacLan.net_phases().waiting
    _IsaacLanFrame()
    assert(opacityValues[2] == 20, "Waiting for a peer discarded local opacity")
    phase = _IsaacLan.net_phases().running
    _IsaacLanFrame()
    callbacks[ModCallbacks.MC_POST_GAME_STARTED](nil, true)
    assert(assigned[1] == 1 and assigned[2] == 2, "Continue lost or duplicated a LAN slot")
    callbacks[ModCallbacks.MC_POST_UPDATE]()
    assert(gates == 0 and not _IsaacLanFrame().prepared)
    frame = 10
    callbacks[ModCallbacks.MC_POST_UPDATE]()
    callbacks[ModCallbacks.MC_POST_UPDATE]()
    assert(gates == 1 and restores == 1 and _IsaacLanFrame().prepared)
    assert(opacityValues[2] == 20, "Preparing a run discarded local opacity")
    callbacks[ModCallbacks.MC_PRE_GAME_EXIT]()
    assert(closes[1] == 1 and not _IsaacLanFrame().prepared)
    assert(
        table.concat(opacityValues, ",") == "100,50,50,50,50,50,50,50",
        "Session exit retained overrides"
    )
    -- An inline native exit during gate must retain the native save guard and
    -- cancel restore. Repeated updates must not resurrect the old preparation.
    phase, cancelGate = 3, true
    _IsaacLanFrame()
    callbacks[ModCallbacks.MC_POST_GAME_STARTED](nil, true)
    callbacks[ModCallbacks.MC_POST_UPDATE]()
    callbacks[ModCallbacks.MC_POST_UPDATE]()
    assert(closes[2] == 1 and gates == 2 and restores == 1 and not _IsaacLanFrame().prepared)
    _IsaacLanCommand("close")
    assert(closes[3] == 0)
end
RegisterMod, require = originalRegisterMod, originalRequire
print("PASS continued roster binding, startup gates, cancellation and native close arguments")
