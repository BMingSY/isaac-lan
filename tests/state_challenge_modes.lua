-- Run once per host mode. The guest has the same challenges in a different
-- order, with narrower capabilities. Only their common mode can start.
local native, frame = assert(_IsaacLan), assert(_IsaacLanFrame)
local host, port = _IsaacLanTest.host, tostring(_IsaacLanTest.port)
local phases = native.net_phases()
local lan = IsaacLAN:Attach({ Name = "Challenge fixture" }, "fixture.modes")
local steps, captures, applied, decisions, resets = 0, 0, 0, 0, 0
local previous, destination, moved, completed, disconnected
local selected, lockstep, accepting
local function report(s)
    Isaac.DebugString("LAN_NETWORK CHALLENGE_SDK " .. s)
end
local function anotherRoom()
    local level = Game():GetLevel()
    local rooms = level:GetRooms()
    for i = 0, rooms.Size - 1 do
        local d = rooms:Get(i)
        if
            d.Data
            and d.Data.Type == RoomType.ROOM_DEFAULT
            and d.SafeGridIndex ~= level:GetCurrentRoomIndex()
        then
            return d.SafeGridIndex
        end
    end
    error("No ordinary room")
end
local function step(ctx)
    assert((host or lockstep) and ctx.tick ~= previous)
    assert(resets == 0, "Challenge was reset during simulation")
    previous = ctx.tick
    steps = steps + 1
    if not ctx.players[2] then
        disconnected = true
    elseif steps == 40 then
        destination = anotherRoom()
        assert(not native.rooms_move(1, destination, 0, -1))
        accepting = true
        assert(native.rooms_move(1, destination, 0, -1))
    elseif steps == 80 then
        assert(decisions >= 2 and native.rooms_positions()["1"].index == destination)
        moved = true
        report("room decisions")
    elseif steps >= 210 and not completed and (not lockstep or disconnected) then
        assert(moved and captures > 0 and applied == 0)
        assert(selected:Finish())
        completed = true
        report("finish tick=" .. ctx.tick)
    end
    assert(steps < 600, "Missing guest return or completion")
end
local function register(id, modes)
    return lan:RegisterChallenge({
        id = id,
        name = id,
        syncModes = modes,
        players = 2,
        step = step,
        capture = function()
            captures = captures + 1
            return { steps = steps, moved = moved or false }
        end,
        apply = function(value)
            assert(not host and not lockstep and steps == 0 and decisions == 0)
            if value.moved then
                applied = applied + 1
            end
        end,
        canEnter = function(request)
            if request.slot == 1 and request.room == destination then
                decisions = decisions + 1
                return accepting == true
            end
            return true
        end,
        reset = function()
            resets = resets + 1
        end,
    })
end
local both = { "state", "lockstep" }
local state, frames
if host then
    state = register("state_pair", both)
    frames = register("frame_pair", both)
else
    frames = register("frame_pair", { "lockstep" })
    state = register("state_pair")
end
register("legacy")
register("frames_only", { "lockstep" })
register("explicit_state", { "state" })
local function checkLobby(s)
    lockstep = s.lockstep
    local ids = {}
    for _, def in pairs(native.net_challenges()) do
        if def.route == "external" then
            ids[def.name] = def
        end
    end
    assert((ids.legacy ~= nil) == not lockstep)
    assert((ids.explicit_state ~= nil) == not lockstep)
    assert((ids.frames_only ~= nil) == lockstep)
    local compatible = assert(ids[lockstep and "frame_pair" or "state_pair"])
    local incompatible = ids[lockstep and "state_pair" or "frame_pair"]
    assert(compatible.available and compatible.team_available)
    if host then
        assert(incompatible.available and not incompatible.team_available)
        assert(not native.net_challenge(incompatible.id))
        _IsaacLanCommand("challenge", tostring(compatible.id))
    else
        assert(not incompatible)
    end
    selected = lockstep and frames or state
    report(selected.id .. " slot=" .. compatible.id)
    return compatible.id
end
local renders, joined, slot, chosen, started, playing, done, reconnect = 0
function _IsaacLanFrame()
    local s = frame()
    if done then
        return s
    end
    renders = renders + 1
    assert(s.phase ~= phases.failed and s.phase ~= phases.waiting, s.error)
    if not joined and renders >= (host and 280 or 350) then
        joined = true
        _IsaacLanCommand(host and "host" or "join", host and port or "127.0.0.1:" .. port)
        Isaac.DebugString("LAN_NETWORK MENU_READY")
    end
    if s.phase == phases.running and s.prepared then
        playing = true
        if lockstep and not host and not reconnect and s.verified >= 100 then
            reconnect = true
            _IsaacLanCommand("reconnect")
        end
    elseif s.phase == phases.lobby and s.scene == 1 and not s.prepared then
        if playing then
            assert(resets == 1, "Challenge must reset once at game exit")
            if host or lockstep then
                assert(completed and (not lockstep or disconnected))
            else
                assert(steps == 0 and captures == 0 and decisions == 0 and applied > 0)
            end
            done = true
            report(
                ("steps=%d captures=%d applied=%d reset=%d"):format(
                    steps,
                    captures,
                    applied,
                    resets
                )
            )
            Isaac.DebugString("LAN_NETWORK PASS challenge sync modes")
        elseif s.players == 2 then
            if not slot then
                slot = checkLobby(s)
            elseif not chosen and s.challenge == slot then
                chosen = true
                _IsaacLanCommand("choose", "0:1")
            elseif host and not started and s.ready0 == 1 and s.ready1 == 1 then
                started = true
                _IsaacLanCommand("start", "N024KHNP:0:0:0:0:0")
            end
        end
    end
    return s
end
