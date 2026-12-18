-- Two independent native simulations. Only the host config selects lockstep.
local native, input = assert(_IsaacLan), assert(_IsaacLanTestInput)
local host, port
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
local ticks, samples, sawMovement, sawTears = 0, 0, false, false
local origin, other
local changedFloor = false
local runs, requested, coins, waited = 0, 0, nil, false
local phases = native.net_phases()
local soakFrames = _IsaacLanSoakFrames or 0
local roomInterval, switches, destination = 450, 0, nil
local exercise = actionScenario and actionScenario(host, report)
local actionStart = 90 + soakFrames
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
        report("MENU_READY")
    end
    local s = original()
    if s.phase == phases.lobby and not chosen then
        assert(s.lockstep, "Missing negotiated mode")
        _IsaacLanCommand("choose", "0:1")
        chosen = true
    end
    if
        host
        and runs == 0
        and s.phase == phases.lobby
        and s.players == 2
        and s.ready0 == 1
        and s.ready1 == 1
    then
        _IsaacLanCommand("start", "YV039KQF:0:0:0:0:0")
    end
    if s.phase == phases.failed then
        if not host and _IsaacLanTestDropLink and runs == 1 and s.prepared then
            report("LOCKSTEP_DISCONNECTED")
        else
            report("FAILED " .. s.error)
        end
    elseif s.phase == phases.waiting and not waited then
        waited = true
        report("LOCKSTEP_WAIT " .. runs)
    elseif s.phase == phases.running and s.prepared and not done and runs > 0 then
        local goal = runs == 1 and 450 or runs == 3 and (actionStart + (actionTicks or 0)) or 90
        if s.verified >= goal and requested < runs then
            assert(sawMovement and sawTears and changedFloor, "Missing native gameplay")
            assert(s.slot == (host and 0 or 1) and s.lockstep, "Changed seat or mode")
            if runs == 3 then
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
                report("PASS same-room lockstep")
            elseif not host then
                requested = runs
                if runs == 1 and _IsaacLanTestDropLink then
                    report("LOCKSTEP_DROP_LINK")
                else
                    _IsaacLanCommand("reconnect")
                end
            end
        end
    end
    return s
end

native.net_gate = function(capture, before, collect, restore, present, beginFloor)
    runs = runs + 1
    if runs > 1 then
        assert(sawMovement and sawTears and changedFloor and coins, "Missing initial run")
        assert(waited, "Skipped the reconnect barrier")
    end
    samples, ticks, sawMovement, sawTears, waited = 0, 0, false, false, false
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
    return gate(function()
        local t = samples
        samples = samples + 1
        if t >= 20 and t < 40 and not host then
            return input.buttons(1 << ButtonAction.ACTION_RIGHT)
        end
        if runs == 3 and soakFrames > 0 and t >= 90 and t < actionStart then
            if t % turnInterval == 0 then
                submitted[t] = native.api_info().nowMs
            end
            local offset = host and 0 or 2
            local move = walk[(math.floor(t / turnInterval) + offset) % #walk + 1]
            local shoot = fire[(math.floor(t / 30) + offset) % #fire + 1]
            return input.buttons((1 << move) | (1 << shoot))
        end
        if t >= 50 and t < 180 and not (exercise and runs == 3 and t >= actionStart) then
            return input.buttons(
                1 << (host and ButtonAction.ACTION_SHOOTLEFT or ButtonAction.ACTION_SHOOTRIGHT)
            )
        end
        return input.neutral
    end, function(t, n, bytes)
        before(t, n, bytes)
        assert(t == ticks and n == 2, "Gap in simulation")
        ticks = ticks + 1
        if submitted[t] then
            inputTimes[#inputTimes + 1] = native.api_info().nowMs - submitted[t]
            submitted[t] = nil
        end
        local positions = native.rooms_positions()
        local a, b = positions["0"], positions["1"]
        assert(a.index == b.index and a.dimension == b.dimension, "Party split")
        if t == 0 and runs > 1 then
            assert(level:GetStage() == LevelStage.STAGE1_2, "Lost the current floor")
            assert(Isaac.GetPlayer(0):GetNumCoins() == coins, "Lost post-transition progress")
            report("LOCKSTEP_RESUMED " .. runs .. " coins=" .. coins)
        elseif t == 30 then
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
        elseif runs == 3 and exercise and t >= actionStart then
            exercise(t - actionStart, a, other)
        elseif runs == 3 and soakFrames > 0 then
            for slot = 0, 1 do
                local p = Isaac.GetPlayer(native.rooms_heads()[tostring(slot)])
                assert(not p:IsDead() and not p:IsCoopGhost(), "Lost a player during the soak")
                p:SetMinDamageCooldown(120)
            end
            if destination and t % roomInterval == 10 then
                assert(a.index == destination, "Missing room change during the soak")
                switches = switches + 1
                report("LOCKSTEP_SWITCH n=" .. switches .. " tick=" .. t .. " room=" .. destination)
                destination = nil
            elseif t > 0 and t % roomInterval == 0 then
                destination = a.index == origin and other or origin
                assert(native.rooms_move(switches % 2, destination, 0, -1))
            end
        elseif runs > 1 then
            return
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
            Isaac.GetPlayer(0):AddCoins(17)
            coins = Isaac.GetPlayer(0):GetNumCoins()
        elseif t > 240 and not changedFloor and level:GetStage() == LevelStage.STAGE1_2 then
            changedFloor = true
            report("LOCKSTEP_FLOOR " .. level:GetStage())
        end
    end, unexpected, unexpected, unexpected, beginFloor)
end
