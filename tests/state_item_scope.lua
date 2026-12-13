-- Split before generating any rewards. The guest stays in the starting room.
local native, config = _IsaacLan, _IsaacLanTest
local frame, gate, phase = _IsaacLanFrame, native.net_gate, native.net_phases()
local linked, chosen, done, renders = false, false, false, 0
local items = CollectibleType
local cases = {
    { expected = 1 },
    { item = items.COLLECTIBLE_BIRTHRIGHT, expected = 2 },
    { item = items.COLLECTIBLE_BINGE_EATER, expected = 2 },
    { item = items.COLLECTIBLE_GLITCHED_CROWN, expected = 5 },
    { character = PlayerType.PLAYER_ISAAC_B, expected = 2 },
    { expected = 1 },
}
local start, duration = 200, 120
local baseline, observed, checked = nil, {}, 0
local function report(message)
    Isaac.DebugString("LAN_NETWORK SIDE item-scope " .. message)
end
local function room(slot, fn)
    assert(native.rooms_with_player(slot, function()
        assert(Game():GetNumPlayers() == 1, "Players must be in separate rooms")
        fn(Isaac.GetPlayer(0), Game():GetRoom())
    end))
end
local function split()
    local level = Game():GetLevel()
    level:RemoveCurses(level:GetCurses())
    local rooms = level:GetRooms()
    local origin = native.rooms_positions()["0"].index
    for i = 0, rooms.Size - 1 do
        local d = rooms:Get(i)
        if d.Data and d.Data.Type == RoomType.ROOM_DEFAULT and d.SafeGridIndex ~= origin then
            assert(native.rooms_move(0, d.SafeGridIndex, 0, -1))
            return
        end
    end
    error("No room for the owner")
end
local function pool(slot)
    local result = {}
    room(slot, function()
        for i = 1, 512 do
            result[i] = Game()
                :GetItemPool()
                :GetCollectible(ItemPoolType.POOL_BOSS, false, 100003 + i * 7919)
        end
    end)
    return table.concat(result, ",")
end
local function awards(slot)
    room(slot, function(p, r)
        local owner = slot == 0
        assert(p:HasCollectible(items.COLLECTIBLE_OPTIONS) == owner)
        local choice = false
        for _ = 1, 24 do
            r:SpawnClearAward()
            local options = 0
            for _, e in ipairs(Isaac.GetRoomEntities()) do
                local pickup = e:ToPickup()
                if pickup and pickup:Exists() then
                    if pickup.OptionsPickupIndex ~= 0 then
                        options = options + 1
                    end
                    pickup:Remove()
                end
            end
            choice = choice or options >= 2
            assert(owner or options == 0, "Remote Options? affected an ordinary clear")
        end
        assert(choice == owner, "Options? failed in its own room")
    end)
end
local function observe(i)
    local pedestals = Isaac.FindByType(EntityType.ENTITY_PICKUP, PickupVariant.PICKUP_COLLECTIBLE)
    assert(#pedestals == 1 and pedestals[1].SubType > 0, "Expected a single rotating pedestal")
    observed[i] = observed[i] or {}
    observed[i][pedestals[1].SubType] = true
    return pedestals[1]
end
local function advance(t)
    if t == 30 then
        split()
    elseif t == 45 then
        room(0, function(p)
            p:SetMinDamageCooldown(2000)
            p:ChangePlayerType(PlayerType.PLAYER_THELOST)
            for _, e in ipairs(Isaac.GetRoomEntities()) do
                if e:IsActiveEnemy(false) then
                    e:Remove()
                end
            end
        end)
    elseif t == 65 then
        baseline = pool(1)
        assert(baseline == pool(0))
        room(0, function(p)
            p:AddCollectible(items.COLLECTIBLE_BIRTHRIGHT, 0, false)
        end)
    elseif t == 95 then
        local filtered = pool(0)
        assert(
            filtered ~= baseline and filtered == pool(1),
            "Lost Birthright filter differs by room"
        )
        room(0, function(p)
            p:RemoveCollectible(items.COLLECTIBLE_BIRTHRIGHT)
        end)
    elseif t == 125 then
        assert(baseline == pool(1), "Lost Birthright filter survived removal")
        room(0, function(p)
            p:ChangePlayerType(PlayerType.PLAYER_ISAAC)
            p:AddCollectible(items.COLLECTIBLE_OPTIONS, 0, false)
        end)
    elseif t == 155 then
        awards(1)
        awards(0)
        room(0, function(p)
            p:RemoveCollectible(items.COLLECTIBLE_OPTIONS)
        end)
        report("pool and clear awards checked")
    end
    if t < start then
        return
    end
    local i, offset = (t - start) // duration + 1, (t - start) % duration
    local case = cases[i]
    if not case then
        return
    end
    if offset == 0 then
        room(0, function(p)
            if case.character then
                p:ChangePlayerType(case.character)
            end
            if case.item then
                p:AddCollectible(case.item, 0, false)
            end
        end)
    elseif offset == 5 then
        room(1, function(_, r)
            Isaac.Spawn(
                EntityType.ENTITY_PICKUP,
                PickupVariant.PICKUP_COLLECTIBLE,
                0,
                r:GetCenterPos() + Vector(-90, -85),
                Vector.Zero,
                nil
            )
        end)
    elseif offset >= 6 and offset <= 111 then
        room(1, function()
            local pickup = observe(i)
            if offset == 111 then
                pickup:Remove()
            end
        end)
    elseif offset == 114 then
        room(0, function(p)
            if case.item then
                p:RemoveCollectible(case.item)
            end
            if case.character then
                p:ChangePlayerType(PlayerType.PLAYER_ISAAC)
            end
        end)
    end
end
native.net_gate = function(capture, update, collect, restore, present, beginFloor)
    return gate(capture, function(t, ...)
        update(t, ...)
        advance(t)
    end, collect, restore, present, beginFloor)
end
function _IsaacLanFrame()
    renders = renders + 1
    local host = config.host
    if not linked and renders >= (host and 300 or 360) then
        linked = true
        _IsaacLanCommand(
            host and "host" or "join",
            host and config.port or "127.0.0.1:" .. config.port
        )
        Isaac.DebugString("LAN_NETWORK MENU_READY")
    end
    local s = frame()
    assert(s.phase ~= phase.failed and s.phase ~= phase.waiting, s.error)
    if s.phase == phase.lobby and not chosen then
        chosen = true
        _IsaacLanCommand("choose", "0:1")
    end
    if host and s.phase == phase.lobby and s.players == 2 and s.ready0 == 1 and s.ready1 == 1 then
        _IsaacLanCommand("start", "RA4P08PL:0:0:0:0:0")
    end
    local t = s.verified
    if s.prepared and not done and t >= start then
        local i, offset = (t - start) // duration + 1, (t - start) % duration
        if not host and cases[i] and offset >= 15 and offset < 105 then
            observe(i)
        end
        while checked < i - 1 and checked < #cases do
            checked = checked + 1
            local count = 0
            for _ in pairs(assert(observed[checked])) do
                count = count + 1
            end
            report("pedestal=" .. checked .. " candidates=" .. count)
            assert(count == cases[checked].expected, "Incorrect split-room pedestal cycle")
        end
        if checked == #cases then
            done = true
            report("PASS split-room generation and local clear awards")
        end
    end
    return s
end
return {
    done = function()
        return done
    end,
}
