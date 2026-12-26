-- Two independent native simulations. Only the host config selects lockstep.
local native, input = assert(_IsaacLan), assert(_IsaacLanTestInput)
local host, port
local seats = _IsaacLanGoodTripBot and 3 or 2
local botMask = _IsaacLanGoodTripBot and 4 or 0
if _IsaacLanTest then
    host, port = _IsaacLanTest.host, _IsaacLanTest.port
else
    local role = assert(io.open("./lan-test-role.txt", "r"))
    host = role:read("*l") == "host"
    role:close()
    local file = assert(io.open("./lan-test-menu-port.txt", "r"))
    port = file:read("*l")
    file:close()
end
local function report(message)
    Isaac.DebugString("LAN_NETWORK " .. message)
end
local original, gate = _IsaacLanFrame, native.net_gate
local renders, linked, chosen, done = 0, false, false, false
local ticks, sawMovement, sawTears = 0, false, false
local origin, other
local changedFloor = false
local runs, requested, coins = 0, 0, nil
local away, returns, returnedAt, joined = nil, 0, nil, false
local mismatch, restored = _IsaacLanReplayMismatch, false
local phases = native.net_phases()
local soakFrames = _IsaacLanSoakFrames or 0
local roomInterval, switches, destination = 450, 0, nil
local split
local options = 0
for _, rule in ipairs(native.net_room_options()) do
    if rule.key == "autoTeleport" then
        options = options | rule.flag
        if splitScenario then
            for _, group in ipairs(rule.groups) do
                if group.key == "ordinary" or group.key == "boss" then
                    options = options & ~group.flag
                end
            end
        end
    elseif splitScenario then
        options = options | rule.flag
    end
end
local exercise = actionScenario and actionScenario(host, report)
local actionStart
local turnInterval, inputTimes = 12, {}
local walk = {
    ButtonAction.ACTION_LEFT,
    ButtonAction.ACTION_UP,
    ButtonAction.ACTION_RIGHT,
    ButtonAction.ACTION_DOWN,
}
local fire = {
    ButtonAction.ACTION_SHOOTLEFT,
    ButtonAction.ACTION_SHOOTUP,
    ButtonAction.ACTION_SHOOTRIGHT,
    ButtonAction.ACTION_SHOOTDOWN,
}
function _IsaacLanFrame()
    renders = renders + 1
    if not linked and renders >= (host and 300 or 360) then
        linked = true
        _IsaacLanCommand(host and "host" or "join", host and port or "127.0.0.1:" .. port)
        if host then
            assert(native.net_configure_options(options), "Host could not select room rules")
            if _IsaacLanGoodTripBot then
                _IsaacLanCommand("bots", { 0 })
            end
        end
        report("MENU_READY")
    end
    local s = original()
    if takeoverFixture and host then
        takeoverFixture(s)
    end
    if split and returns == 2 and s.prepared then
        split.observe()
    end
    if s.phase == phases.lobby and not chosen then
        assert(s.lockstep and s.roomOptions == options, "Missing negotiated mode or room rules")
        _IsaacLanCommand("choose", "0:1")
        chosen = true
    end
    if
        host
        and runs == 0
        and s.phase == phases.lobby
        and s.players == seats
        and s.ready0 == 1
        and s.ready1 == 1
    then
        assert(not _IsaacLanGoodTripBot or s.botCount == 1 and s.ready2 == 1)
        _IsaacLanCommand("start", "YV039KQF:0" .. string.rep(":0", seats))
    end
    if s.phase == phases.failed then
        if not host and _IsaacLanTestDropLink and requested == 1 then
            report("LOCKSTEP_DISCONNECTED")
        else
            report("FAILED " .. s.error)
        end
    elseif s.phase == phases.waiting and not mismatch then
        report("FAILED unexpected shared reload")
    elseif
        not host
        and requested == 2
        and not joined
        and s.phase == phases.idle
        and s.scene == 1
    then
        joined = true
        _IsaacLanCommand("join", "127.0.0.1:" .. port)
        report("LOCKSTEP_FRESH_JOIN")
    elseif s.phase == phases.running and s.prepared and not done and runs > 0 then
        if restored and s.verified >= 60 then
            assert(native.rooms_connected() == 3 and s.slot == (host and 0 or 1), "Missing seat")
            assert(Game():GetLevel():GetStage() == LevelStage.STAGE1_2, "Lost floor on restore")
            assert(Isaac.GetPlayer(0):GetNumCoins() == coins, "Restored divergent inventory")
            assert(Isaac.GetPlayer(1):GetNumKeys() == 7, "Lost guest inventory on restore")
            done = true
            report(split and "PASS split-room lockstep" or "PASS same-room lockstep")
        elseif not host and requested == 0 and s.verified >= (split and 790 or 450) then
            requested = 1
            if _IsaacLanTestDropLink then
                report("LOCKSTEP_DROP_LINK")
            else
                _IsaacLanCommand("reconnect")
            end
        elseif not host and requested == 1 and returns == 1 and s.verified >= returnedAt + 45 then
            requested = 2
            assert(native.net_command(native.net_commands().leave))
            report("LOCKSTEP_COLD_EXIT")
        elseif actionStart and s.verified >= actionStart + (split and 770 or actionTicks or 0) then
            assert(sawMovement and sawTears and changedFloor, "Missing native gameplay")
            assert(s.slot == (host and 0 or 1) and s.lockstep, "Changed seat or mode")
            assert(runs == (host and 1 or 2) and returns == 2, "Wrong restart count")
            assert(
                switches >= math.floor(soakFrames / roomInterval),
                "Missing room changes in long session"
            )
            if soakFrames > 0 then
                report("LOCKSTEP_SOAK ticks=" .. ticks .. " switches=" .. switches)
                assert(#inputTimes > 0, "No input timing samples")
                table.sort(inputTimes)
                report(
                    ("LOCKSTEP_INPUT samples=%d median_ms=%d p95_ms=%d max_ms=%d"):format(
                        #inputTimes,
                        inputTimes[math.ceil(#inputTimes * 0.5)],
                        inputTimes[math.ceil(#inputTimes * 0.95)],
                        inputTimes[#inputTimes]
                    )
                )
            end
            done = true
            report(split and "PASS split-room lockstep" or "PASS same-room lockstep")
        end
    end
    return s
end

native.net_gate = function(capture, before, collect, restore, present, beginFloor)
    runs = runs + 1
    restored = mismatch and runs == (host and 2 or 3)
    if restored then
        assert(coins and (host or joined), "Missing original run")
    elseif runs > 1 then
        assert(sawMovement and sawTears and changedFloor and coins, "Missing initial run")
        assert(not host and runs == 2 and joined, "Restarted a healthy simulation")
    end
    split = splitScenario and splitScenario(host, report, input, native)
    ticks, sawMovement, sawTears, changedFloor = 0, false, false, false
    away, returns, returnedAt, actionStart = nil, 0, nil, nil
    local level = Game():GetLevel()
    origin, other = level:GetCurrentRoomIndex(), nil
    for i = 0, level:GetRooms().Size - 1 do
        local d = level:GetRooms():Get(i)
        if d.Data and d.Data.Type == RoomType.ROOM_DEFAULT and d.SafeGridIndex ~= origin then
            other = d.SafeGridIndex
            break
        end
    end
    assert(other, "Missing destination")
    local function unexpected()
        error("World replication was invoked in lockstep")
    end
    -- Time local capture to application of the same numbered input. The
    -- wall clock is diagnostic only and never selects a gameplay action.
    local submitted = {}
    return gate(function(t)
        if restored then
            return input.neutral
        end
        if split and t >= 100 then
            return split.buttons(t)
        end
        if t >= 20 and t < 40 and not host then
            return input.buttons(1 << ButtonAction.ACTION_RIGHT)
        end
        if actionStart and soakFrames > 0 and t >= returnedAt + 90 and t < actionStart then
            if t % turnInterval == 0 then
                submitted[t] = native.api_info().nowMs
            end
            local offset = host and 0 or 2
            local move = walk[(math.floor(t / turnInterval) + offset) % #walk + 1]
            local shoot = fire[(math.floor(t / 30) + offset) % #fire + 1]
            return input.buttons((1 << move) | (1 << shoot))
        end
        if t >= 50 and t < 180 and not (exercise and actionStart and t >= actionStart) then
            return input.buttons(
                1 << (host and ButtonAction.ACTION_SHOOTLEFT or ButtonAction.ACTION_SHOOTRIGHT)
            )
        end
        return input.neutral
    end, function(t, n, bytes)
        before(t, n, bytes)
        assert(t == ticks and n == seats, "Gap in simulation")
        ticks = ticks + 1
        if restored then
            return
        end
        if mismatch and not host and runs == 2 and t == 30 then
            Isaac.GetPlayer(0):AddCoins(1)
            report("LOCKSTEP_INJECT_MISMATCH")
        end
        if submitted[t] then
            inputTimes[#inputTimes + 1] = native.api_info().nowMs - submitted[t]
            submitted[t] = nil
        end
        local positions = native.rooms_positions()
        local a, b = positions["0"], positions["1"]
        if t == 0 then
            assert(native.api_info().roomOptions == options, "Lost room rules")
            assert(native.api_info().bots == botMask, "Wrong companion roster")
        end
        local disconnected = native.api_info().connected == (1 | botMask)
        if disconnected and takeoverFixture then
            assert(native.rooms_connected() == 3 and b, "Assisted player was parked")
            if not away then
                checkStandInExplosion(native)
            end
        end
        if (takeoverFixture and disconnected) or native.rooms_connected() == (1 | botMask) then
            away = away or t
        else
            if not split and (t == 0 or t == 110 or t == 210) then
                assert(a.index == b.index and a.dimension == b.dimension, "Failed to gather")
            end
            if away then
                assert(t > away and level:GetStage() == LevelStage.STAGE1_2, "Bad handoff")
                assert(Isaac.GetPlayer(0):GetNumCoins() == coins, "Lost post-transition progress")
                assert(Isaac.GetPlayer(1):GetNumKeys() == 7, "Lost returning inventory")
                if split then
                    split.step(0, 2, a, b)
                end
                returns, returnedAt = returns + 1, t
                if returns == 2 then
                    actionStart = returnedAt + 90 + soakFrames
                    origin = a.index
                    for i = 0, level:GetRooms().Size - 1 do
                        local d = level:GetRooms():Get(i)
                        if
                            d.Data
                            and d.Data.Type == RoomType.ROOM_DEFAULT
                            and d.SafeGridIndex ~= origin
                        then
                            other = d.SafeGridIndex
                            break
                        end
                    end
                end
                report("LOCKSTEP_RESUMED " .. returns .. " tick=" .. t .. " away=" .. (t - away))
                away = nil
            end
        end
        if split then
            if t < 790 then
                split.step(t, 1, a, b)
            elseif actionStart and t >= actionStart then
                split.step(t - actionStart, 3, a, b)
            end
        end
        if t == 30 then
            local p = Isaac.GetPlayer(native.rooms_heads()["1"])
            sawMovement = p.Velocity.X > 0
            if _IsaacLanCheckCommonMods then
                assert(EID and EID.setPlayer, "Missing External Item Descriptions")
                EID:setPlayer()
                assert(
                    #EID.coopAllPlayers == 1
                        and EID.player.ControllerIndex == (host and 1 or 2)
                        and not EID.isMultiplayer,
                    "EID did not resolve the local player's view"
                )
                assert(ModConfigMenu and ModConfigMenu.GetSave, "Missing Mod Config Menu")
                assert(
                    PlanetariumChance and PlanetariumChance.initialized,
                    "Planetarium Chance not initialized"
                )
                report(
                    "LOCKSTEP_MODS run="
                        .. runs
                        .. " EID="
                        .. EID.ModVersion
                        .. " MCM PlanetariumChance"
                )
            end
        elseif t == 80 then
            sawTears = #Isaac.FindByType(EntityType.ENTITY_TEAR) > 0
        elseif actionStart and exercise and t >= actionStart then
            exercise(t - actionStart, a, other)
        elseif actionStart and soakFrames > 0 then
            for slot = 0, 1 do
                local p = Isaac.GetPlayer(native.rooms_heads()[tostring(slot)])
                assert(not p:IsDead() and not p:IsCoopGhost(), "Lost a player during the soak")
                p:SetMinDamageCooldown(120)
            end
            local elapsed = t - returnedAt
            if destination and elapsed % roomInterval == 10 then
                assert(a.index == destination, "Missing room change during the soak")
                switches = switches + 1
                report("LOCKSTEP_SWITCH n=" .. switches .. " tick=" .. t .. " room=" .. destination)
                destination = nil
            elseif elapsed > 0 and elapsed % roomInterval == 0 then
                destination = a.index == origin and other or origin
                assert(native.rooms_move(switches % 2, destination, 0, -1))
            end
        elseif split then
            if t == 740 then
                local guest = Isaac.GetPlayer(native.rooms_heads()["1"])
                guest:AddKeys(7 - guest:GetNumKeys())
                Isaac.GetPlayer(0):AddCoins(17)
                coins = Isaac.GetPlayer(0):GetNumCoins()
                changedFloor = level:GetStage() == LevelStage.STAGE1_2
            end
        elseif t == 100 then
            assert(native.rooms_move(1, other, 0, -1))
        elseif t == 110 then
            assert(a.index == other, "Guest move did not carry both players")
            report("LOCKSTEP_ENTERED " .. a.index)
        elseif t == 200 then
            assert(native.rooms_move(0, origin, 0, -1))
        elseif t == 210 then
            assert(a.index == origin, "Host move did not carry both players")
            report("LOCKSTEP_RETURNED " .. a.index)
        elseif t == 240 then
            Game():StartStageTransition(false, RoomTransitionAnim.FADE, Isaac.GetPlayer(0))
        elseif t == 410 then
            local guest = Isaac.GetPlayer(1)
            guest:AddKeys(7 - guest:GetNumKeys())
            Isaac.GetPlayer(0):AddCoins(17)
            coins = Isaac.GetPlayer(0):GetNumCoins()
        elseif t > 240 and not changedFloor and level:GetStage() == LevelStage.STAGE1_2 then
            changedFloor = true
            report("LOCKSTEP_FLOOR " .. level:GetStage())
        end
    end, unexpected, unexpected, unexpected, beginFloor)
end
