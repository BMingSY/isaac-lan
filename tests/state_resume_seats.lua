-- Run twice on the same three isolated profiles, restarting the games and
-- reversing the two client arguments for the second invocation.
local native, config = assert(_IsaacLan), _IsaacLanTest
local host, arrival = config.host, config.peerIndex
local characters = { PlayerType.PLAYER_ISAAC, PlayerType.PLAYER_MAGDALENA, PlayerType.PLAYER_CAIN }
local items = {
    CollectibleType.COLLECTIBLE_BROTHER_BOBBY,
    CollectibleType.COLLECTIBLE_SPOON_BENDER,
    CollectibleType.COLLECTIBLE_MOMS_KNIFE,
}
local marker = "./lan-test-original-seat.txt"
local previous = io.open(marker, "r")
local seat, room, private
if previous then
    seat, room, private = previous:read("*n", "*n", "*n")
    previous:close()
    assert(seat == (host and 0 or 3 - arrival), "Clients must join in reverse order")
else
    seat = arrival
end
local owner = { Name = "Isolated saved seat ownership" }
local function report(message)
    Isaac.DebugString("LAN_NETWORK " .. message)
end
local function privateProgress()
    local _, value = native.progress_values(0, _IsaacLanTestProgress.counterIndex)
    return value
end
local function checkActor(slot)
    local player = Isaac.GetPlayer(assert(native.rooms_heads()[tostring(slot)]))
    assert(player:GetPlayerType() == characters[slot + 1], "Wrong saved character")
    for index, item in ipairs(items) do
        assert(player:HasCollectible(item) == (index == slot + 1), "Wrong saved inventory")
    end
end
local started, exited = false, false
Isaac.AddCallback(owner, ModCallbacks.MC_POST_GAME_STARTED, function(_, continued)
    assert(continued == (previous ~= nil), "Unexpected native continuation flag")
    started = true
end)
Isaac.AddCallback(owner, ModCallbacks.MC_PRE_GAME_EXIT, function(_, save)
    if started then
        assert(not host or save, "Host did not save the run")
        exited = true
    end
end)
local gate = native.net_gate
native.net_gate = function(capture, apply, collect, restore, present, beginFloor)
    return gate(capture, function(t, n, input)
        apply(t, n, input)
        if not previous and t == 0 then
            local level = Game():GetLevel()
            local targets = {}
            for i = 0, level:GetRooms().Size - 1 do
                local d = level:GetRooms():Get(i)
                if
                    d.SafeGridIndex >= 0
                    and d.SafeGridIndex ~= level:GetCurrentRoomIndex()
                    and d.Data.Type == RoomType.ROOM_DEFAULT
                    and d.Data.Shape == RoomShape.ROOMSHAPE_1x1
                then
                    targets[#targets + 1] = d.SafeGridIndex
                end
            end
            assert(#targets >= 2)
            for slot = 0, 2 do
                local player = Isaac.GetPlayer(assert(native.rooms_heads()[tostring(slot)]))
                player:SetMinDamageCooldown(2000)
                player:AddCollectible(items[slot + 1])
            end
            for slot = 1, 2 do
                assert(native.rooms_move(slot, targets[slot], 0, 0))
            end
        end
    end, collect, restore, present, beginFloor)
end
local frame = _IsaacLanFrame
local renders, linked, chosen, launched, checked, done = 0, false, false, false, false, false
function _IsaacLanFrame()
    renders = renders + 1
    local status = frame()
    if not linked and renders >= 300 and status.scene == 1 then
        if previous then
            assert(
                privateProgress() == private,
                "Wrong personal progress after restarting the game"
            )
        else
            private = privateProgress()
        end
        linked = true
        _IsaacLanCommand(
            host and "host" or "join",
            host and config.port or "127.0.0.1:" .. config.port
        )
        report("MENU_READY")
    elseif linked and status.phase == 2 and not chosen and status.players == 3 then
        assert(status.slot == arrival, "Lobby did not assign the expected arrival seat")
        _IsaacLanCommand("choose", tostring(previous and 0 or characters[seat + 1]) .. ":1")
        chosen = true
    end
    if
        host
        and not launched
        and status.phase == 2
        and status.players == 3
        and status.ready0 == 1
        and status.ready1 == 1
        and status.ready2 == 1
    then
        launched = true
        if previous then
            _IsaacLanCommand("resume", "")
        else
            _IsaacLanCommand("start", "YV039KQF:0:" .. table.concat(characters, ":"))
        end
    end
    if started and not exited and status.prepared and status.verified >= 75 and not checked then
        assert(status.slot == seat and Game():GetNumPlayers() == 3, "Wrong running seat or roster")
        assert(native.rooms_with_player(seat, function()
            checkActor(seat)
        end))
        local positions = native.rooms_positions()
        local index = positions[tostring(seat)].index
        if host then
            assert(
                positions["0"].index ~= positions["1"].index
                    and positions["1"].index ~= positions["2"].index
                    and positions["0"].index ~= positions["2"].index,
                "Players did not occupy distinct rooms"
            )
        end
        if previous then
            assert(index == room, "Wrong personal room after resuming")
        else
            local f = assert(io.open(marker, "w"))
            f:write(seat, " ", index, " ", private, "\n")
            f:close()
        end
        checked = true
        report(
            string.format(
                "SEAT arrival=%d running=%d character=%d room=%d private=%d",
                arrival,
                seat,
                characters[seat + 1],
                index,
                private
            )
        )
    end
    if host and checked and not exited and status.verified >= 300 and not done then
        assert(native.net_command(3))
        done = true
    end
    if checked and exited and not status.prepared and status.scene == 1 then
        assert(privateProgress() == private, "Network exit replaced personal progress")
        report("PASS saved seat ownership")
        checked = false
    end
    return status
end
