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
function _IsaacLanFrame()
    renders = renders + 1
    if not linked and renders >= (host and 300 or 360) then
        linked = true
        _IsaacLanCommand(host and "host" or "join", host and port or "127.0.0.1:" .. port)
        report("MENU_READY")
    end
    local s = original()
    if s.phase == 2 and not chosen then
        assert(s.lockstep, "Missing negotiated mode")
        _IsaacLanCommand("choose", "0:1")
        chosen = true
    end
    if host and s.phase == 2 and s.players == 2 and s.ready0 == 1 and s.ready1 == 1 then
        _IsaacLanCommand("start", "YV039KQF:0:0:0:0:0")
    end
    if s.phase == 4 or s.phase == 9 then
        report("FAILED " .. s.error)
    end
    if s.verified >= 450 and not done then
        assert(sawMovement and sawTears and ticks > 450 and changedFloor, "Missing native gameplay")
        done = true
        report("PASS same-room lockstep")
    end
    return s
end

native.net_gate = function(capture, before, collect, restore, present, beginFloor)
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
        if t == 30 then
            local p = Isaac.GetPlayer(native.rooms_heads()["1"])
            sawMovement = p.Velocity.X > 0
        elseif t == 80 then
            sawTears = #Isaac.FindByType(EntityType.ENTITY_TEAR) > 0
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
        elseif t > 240 and not changedFloor and level:GetStage() == LevelStage.STAGE1_2 then
            changedFloor = true
            report("LOCKSTEP_FLOOR " .. level:GetStage())
        end
    end, unexpected, unexpected, unexpected, beginFloor)
end
