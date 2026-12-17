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
        if s.verified >= (runs == 1 and 450 or 90) and requested < runs then
            assert(sawMovement and sawTears and changedFloor, "Missing native gameplay")
            assert(s.slot == (host and 0 or 1) and s.lockstep, "Changed seat or mode")
            if runs == 3 then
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
    origin = level:GetCurrentRoomIndex()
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
    return gate(function()
        local t = samples
        samples = samples + 1
        if t >= 20 and t < 40 and not host then
            return input.buttons(1 << ButtonAction.ACTION_RIGHT)
        end
        if t >= 50 and t < 180 then
            return input.buttons(
                1 << (host and ButtonAction.ACTION_SHOOTLEFT or ButtonAction.ACTION_SHOOTRIGHT)
            )
        end
        return input.neutral
    end, function(t, n, bytes)
        before(t, n, bytes)
        assert(t == ticks and n == 2, "Gap in simulation")
        ticks = ticks + 1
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
        elseif t == 80 then
            sawTears = #Isaac.FindByType(EntityType.ENTITY_TEAR) > 0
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
