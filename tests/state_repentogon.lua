-- Both runtimes exercise the public state API. The REPENTOGON completion also requires its HUD callback.
local native, config = assert(_IsaacLan), assert(_IsaacLanTest)
local phase = native.net_phases()
local observer = RegisterMod("Isaac LAN REPENTOGON integration fixture", 1)
local hudFrames = 0
if REPENTOGON then
    assert(_VERSION == "Lua 5.4", "Expected the REPENTOGON Lua runtime")
    observer:AddCallback(ModCallbacks.MC_POST_HUD_RENDER, function()
        hudFrames = hudFrames + 1
    end)
end
local lan = IsaacLAN:Attach(observer, "fixture.repentogon")
local resources = { coins = 2, temporary = true }
local mirrored, bodies, receivedInitial = nil, {}, false
lan:RegisterState({
    id = "resources",
    scope = "run",
    capture = function()
        assert(config.host)
        return resources
    end,
    apply = function(value)
        assert(not config.host)
        mirrored = value
    end,
})
lan:RegisterState({
    id = "charge",
    scope = "player",
    capture = function(ctx)
        assert(config.host)
        local charge = ctx.player:GetData().fixtureCharge
        if charge then
            return { charge = charge, room = Game():GetLevel():GetCurrentRoomIndex() }
        end
    end,
    apply = function(value, ctx)
        assert(not config.host and (not value or lan:GetPlayerId(ctx.player) == ctx.playerId))
        bodies[ctx.playerId] = value
    end,
})
local function advanceState(status)
    if config.host then
        if not resources.origin and status.verified >= 10 then
            resources.origin = native.rooms_positions()["0"].index
            for _, actor in ipairs(native.api_actors()) do
                Isaac.GetPlayer(actor.index):GetData().fixtureCharge = actor.owner * 10
            end
        elseif resources.origin and not resources.destination and status.verified >= 120 then
            local rooms = Game():GetLevel():GetRooms()
            for i = 0, rooms.Size - 1 do
                local room = rooms:Get(i)
                if
                    room.Data
                    and room.Data.Type == RoomType.ROOM_DEFAULT
                    and room.SafeGridIndex ~= resources.origin
                then
                    assert(native.rooms_move(1, room.SafeGridIndex, 0, -1))
                    resources.destination, resources.coins, resources.temporary =
                        room.SafeGridIndex, 7, nil
                    break
                end
            end
            assert(resources.destination, "Missing split-room destination")
        end
        return resources.destination
            and status.verified >= 150
            and native.rooms_positions()["1"].index == resources.destination
    end
    local first, second = bodies["p1:1"], bodies["p2:1"]
    if not (mirrored and first and second and first.charge == 10 and second.charge == 20) then
        return false
    end
    if mirrored.coins == 2 and mirrored.temporary and first.room == second.room then
        receivedInitial = true
    end
    return receivedInitial
        and mirrored.coins == 7
        and mirrored.temporary == nil
        and first.room == mirrored.origin
        and second.room == mirrored.destination
        and first.room ~= second.room
end
local frame = _IsaacLanFrame
local joined, chosen, started, finished = false, false, false, false
function _IsaacLanFrame()
    local status = frame()
    assert(status.phase ~= phase.failed, status.error)
    if status.scene == 1 and not joined then
        joined = true
        _IsaacLanCommand(
            config.host and "host" or "join",
            config.host and config.port or "127.0.0.1:" .. config.port
        )
        Isaac.DebugString("LAN_NETWORK MENU_READY")
    end
    if status.phase == phase.lobby and not chosen then
        chosen = true
        _IsaacLanCommand("choose", "0:1")
    end
    if
        config.host
        and not started
        and status.players == 2
        and status.ready0 == 1
        and status.ready1 == 1
    then
        started = true
        _IsaacLanCommand("start", "N024KHNP:0:0:0:0:0")
    end
    if
        not finished
        and status.prepared
        and status.connected == 3
        and (not REPENTOGON or hudFrames > 0)
        and advanceState(status)
    then
        assert(Game():GetNumPlayers() == 2)
        finished = true
        Isaac.DebugString(
            "LAN_NETWORK MOD STATE PASS " .. _VERSION .. " split verified=" .. status.verified
        )
        if REPENTOGON then
            Isaac.DebugString(
                "LAN_NETWORK REPENTOGON PASS verified=" .. status.verified .. " hud=" .. hudFrames
            )
        end
    end
    return status
end
