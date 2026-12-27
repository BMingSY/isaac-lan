-- Give the bot one bomb and a sticky nickel. Verify native consumption,
-- escape, collection, then a last-key chest and last-coin purchase.
local native, host, port = _IsaacLan, _IsaacLanTest.host, _IsaacLanTest.port
local frame, gate, input = _IsaacLanFrame, native.net_gate, native.input_bot
local phase = native.net_phases()
local renders, linked, chosen, done = 0, false, false, false
local bombPresses, wasHeld, startRoom, health, collected, companionCollected, unlocked = 0, false
local purchased
local function report(line)
    Isaac.DebugString("LAN_NETWORK SIDE lanbot-resources " .. line)
end
local function hp(player)
    return player:GetHearts() + player:GetSoulHearts()
end
local function nickel(center)
    local coin = Isaac.Spawn(
        EntityType.ENTITY_PICKUP,
        PickupVariant.PICKUP_COIN,
        CoinSubType.COIN_STICKYNICKEL,
        center - Vector(44, 0),
        Vector.Zero,
        nil
    ):ToPickup()
    assert(coin.SubType == CoinSubType.COIN_STICKYNICKEL)
    coin.Wait = 0
end
native.input_bot = function(active, buttons)
    local held = active == 1 and buttons & (1 << ButtonAction.ACTION_BOMB) ~= 0
    if held and not wasHeld then
        bombPresses = bombPresses + 1
        report("BOMB press=" .. bombPresses)
    end
    wasHeld = held
    return input(active, buttons)
end
local function shop(tick)
    if tick == 560 then
        local rooms = Game():GetLevel():GetRooms()
        for i = 0, rooms.Size - 1 do
            local room = rooms:Get(i)
            if room.Data and room.Data.Type == RoomType.ROOM_SHOP then
                assert(native.rooms_move(0, room.SafeGridIndex, 0, -1))
                return
            end
        end
        error("Resource fixture seed has no shop")
    end
    if tick < 600 or purchased then
        return
    end
    local p = Isaac.GetPlayer(native.rooms_heads()["0"])
    if tick == 600 then
        assert(native.rooms_with_player(0, function()
            local room = Game():GetRoom()
            assert(room:GetType() == RoomType.ROOM_SHOP)
            for _, entity in ipairs(Isaac.GetRoomEntities()) do
                if entity:ToPickup() or entity:IsActiveEnemy(false) then
                    entity:Remove()
                end
            end
            room:SetClear(true)
            p.Position, p.Velocity = room:GetCenterPos() - Vector(110, 0), Vector.Zero
            p:AddCoins(5 - p:GetNumCoins())
            p:AddKeys(-p:GetNumKeys())
            local key = Isaac.Spawn(
                EntityType.ENTITY_PICKUP,
                PickupVariant.PICKUP_KEY,
                KeySubType.KEY_NORMAL,
                room:GetCenterPos(),
                Vector.Zero,
                nil
            ):ToPickup()
            key.ShopItemId, key.AutoUpdatePrice, key.Price, key.Wait = 0, false, 5, 0
        end, 1))
        _IsaacLanBotCommand("on")
    elseif p:GetNumKeys() == 1 and p:GetNumCoins() == 0 then
        _IsaacLanBotCommand("off")
        purchased = true
        report("SHOP tick=" .. tick)
    end
end
local function fixture(tick)
    if tick >= 560 then
        return shop(tick)
    end
    local game = Game()
    local p, ally =
        Isaac.GetPlayer(native.rooms_heads()["0"]), Isaac.GetPlayer(native.rooms_heads()["1"])
    local follower = Isaac.GetPlayer(native.rooms_heads()["2"])
    local center = game:GetRoom():GetCenterPos()
    if tick == 30 then
        startRoom = game:GetLevel():GetCurrentRoomIndex()
        p.Position, p.Velocity = center - Vector(80, 0), Vector.Zero
        ally.Position, ally.Velocity = center + Vector(208, -112), Vector.Zero
        follower.Position, follower.Velocity = center + Vector(184, 96), Vector.Zero
        p:AddBombs(1 - p:GetNumBombs())
        p:AddCoins(-p:GetNumCoins())
        health = hp(p) + hp(ally) + hp(follower)
        nickel(center)
        _IsaacLanBotCommand("mode explore")
        _IsaacLanBotCommand("on")
    elseif tick > 30 and not collected then
        assert(startRoom == game:GetLevel():GetCurrentRoomIndex(), "Left the nickel behind")
        if p:GetNumCoins() == 5 then
            _IsaacLanBotCommand("off")
            assert(bombPresses == 1 and p:GetNumBombs() == 0, "Wrong blast cost")
            assert(hp(p) + hp(ally) + hp(follower) == health, "The exchange injured a player")
            collected = true
            report("NICKEL tick=" .. tick)
        elseif tick % 30 == 0 then
            report(
                ("WAIT tick=%d coins=%d bombs=%d x=%.1f y=%.1f"):format(
                    tick,
                    p:GetNumCoins(),
                    p:GetNumBombs(),
                    p.Position.X,
                    p.Position.Y
                )
            )
        end
    elseif tick == 240 then
        p.Position, p.Velocity = center, Vector.Zero
        follower.Position, follower.Velocity = center - Vector(80, 0), Vector.Zero
        follower:AddBombs(1 - follower:GetNumBombs())
        nickel(center)
    elseif tick > 240 and tick <= 270 then
        assert(follower:GetNumBombs() == 1, "Companion bombed near the host")
        if tick == 270 then
            p.Position, p.Velocity = center + Vector(184, 96), Vector.Zero
        end
    elseif tick > 270 and not companionCollected then
        if follower:GetNumCoins() == 10 then
            assert(follower:GetNumBombs() == 0 and bombPresses == 1)
            assert(hp(p) + hp(ally) + hp(follower) == health)
            report("COMPANION tick=" .. tick)
            companionCollected = true
        end
        if tick % 30 == 0 then
            report(
                ("FOLLOW tick=%d coins=%d bombs=%d"):format(
                    tick,
                    follower:GetNumCoins(),
                    follower:GetNumBombs()
                )
            )
        end
    elseif tick == 480 then
        p:AddKeys(1 - p:GetNumKeys())
        p.Position, p.Velocity = center - Vector(100, 0), Vector.Zero
        local chest = Isaac.Spawn(
            EntityType.ENTITY_PICKUP,
            PickupVariant.PICKUP_LOCKEDCHEST,
            1,
            center + Vector(80, 0),
            Vector.Zero,
            nil
        ):ToPickup()
        chest.Wait = 0
        _IsaacLanBotCommand("on")
    elseif tick > 480 and not unlocked and p:GetNumKeys() == 0 then
        _IsaacLanBotCommand("off")
        unlocked = true
        report("CHEST tick=" .. tick)
    end
end
native.net_gate = function(capture, before, collect, restore, present, stage)
    return gate(capture, function(tick, ...)
        before(tick, ...)
        if host and tick >= 30 then
            fixture(tick)
        end
    end, collect, restore, present, stage)
end
function _IsaacLanFrame()
    renders = renders + 1
    if not linked and renders >= (host and 300 or 360) then
        linked = true
        _IsaacLanCommand(host and "host" or "join", host and port or "127.0.0.1:" .. port)
        if host then
            _IsaacLanCommand("bots", { 0 })
        end
        Isaac.DebugString("LAN_NETWORK MENU_READY")
    end
    local s = frame()
    assert(s.phase ~= phase.failed and s.phase ~= phase.waiting, s.error)
    native.test_gamepad(0)
    if s.phase == phase.lobby and not chosen then
        chosen = true
        _IsaacLanCommand("choose", "0:1")
    end
    if
        host
        and s.phase == phase.lobby
        and s.players == 3
        and s.ready0 == 1
        and s.ready1 == 1
        and s.ready2 == 1
    then
        _IsaacLanCommand("start", "YV039KQF:0:0:0:0")
    end
    if s.verified >= 750 and not done then
        assert(
            not host
                or collected
                    and companionCollected
                    and unlocked
                    and purchased
                    and bombPresses == 1,
            "Exchange incomplete"
        )
        assert(host or bombPresses == 0, "Unexpected guest action")
        report("PASS")
        done = true
    end
    return s
end
return {
    done = function()
        return done
    end,
    cleanup = function()
        _IsaacLanBotCommand("off")
        native.net_gate, native.input_bot = gate, input
    end,
}
