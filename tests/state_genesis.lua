-- P2 takes Genesis from a real Death Certificate pedestal with option-group
-- return behavior, then uses the active button. This exercises the native
-- hidden departure that calling UseActiveItem directly can bypass.
local native = assert(_IsaacLan)
local host, port = _IsaacLanTest.host, _IsaacLanTest.port
local frame, gate, phase = _IsaacLanFrame, native.net_gate, native.net_phases()
local renders, linked, chosen, sent, finished = 0, false, false, false, false
local certificate, genesis =
    CollectibleType.COLLECTIBLE_DEATH_CERTIFICATE, CollectibleType.COLLECTIBLE_GENESIS
local annex, optionGroup, genesisRoom = 2, 1, -12
local target, health, teammateCount
local function report(text)
    Isaac.DebugString("LAN_NETWORK " .. text)
end
local function holder()
    return Isaac.GetPlayer(assert(native.rooms_heads()["1"]))
end
local function teammate()
    return Isaac.GetPlayer(assert(native.rooms_heads()["0"]))
end
local function withHolder(fn)
    assert(native.rooms_with_player(1, function()
        fn(holder(), Game():GetRoom())
    end, 1))
end
local function checkArrival()
    local p = holder()
    assert(native.rooms_positions()["1"].index == genesisRoom, "Genesis room not reached")
    assert(native.rooms_positions()["0"].index == genesisRoom, "Genesis left a teammate behind")
    assert(
        teammate().Visible and teammate():AreControlsEnabled(),
        "Teammate hidden or controls locked"
    )
    assert(p.Visible and p:AreControlsEnabled(), "Genesis user hidden or controls locked")
    assert(p:GetActiveItem() == 0, "Genesis was not consumed")
end
function _IsaacLanFrame()
    renders = renders + 1
    if not linked and renders >= (host and 300 or 360) then
        linked = true
        _IsaacLanCommand(host and "host" or "join", host and port or "localhost:" .. port)
        report("MENU_READY")
    end
    local s = frame()
    assert(s.phase ~= phase.failed and s.phase ~= phase.waiting, s.error)
    if s.phase == phase.lobby and not chosen then
        chosen = true
        _IsaacLanCommand("choose", "0:1")
    end
    if host and s.phase == phase.lobby and s.players == 2 and s.ready0 == 1 and s.ready1 == 1 then
        _IsaacLanCommand("start", "LBCD0G4M:0:0:0:0:0")
    end
    if s.prepared and s.phase == phase.running then
        local t = s.verified
        if not host and not sent and t >= 50 then
            sent = true
            for _ = 1, 5 do
                assert(
                    _IsaacLanChatSubmit("/c giveitem c" .. CollectibleType.COLLECTIBLE_SAD_ONION)
                )
            end
            assert(_IsaacLanChatSubmit("/c giveitem c" .. certificate))
        end
        if not health and t >= 530 then
            checkArrival()
            health = holder():GetHearts()
            teammateCount = teammate():GetCollectibleCount()
            assert(
                teammate():HasCollectible(CollectibleType.COLLECTIBLE_SAD_ONION),
                "Genesis reset the teammate's items"
            )
            assert(
                not holder():HasCollectible(CollectibleType.COLLECTIBLE_SAD_ONION),
                "Genesis did not reset its user's items"
            )
        end
        local press = (t >= 135 and t < 145) or (t >= 430 and t < 440)
        native.test_gamepad(0, not host and press and 255 or 0)
        if t >= 665 and not finished then
            checkArrival()
            assert(holder():GetHearts() < health, "Genesis user did not receive explosion damage")
            assert(
                teammate():GetCollectibleCount() > teammateCount,
                "P1 could not take a Genesis choice from P2"
            )
            finished = true
            report("PASS Genesis after Death Certificate")
        end
    end
    return s
end
local function advance(t)
    if t == 215 then
        assert(native.rooms_positions()["1"].dimension == annex)
        local chamber
        withHolder(function(_, room)
            for slot = 0, 7 do
                local door = room:GetDoor(slot)
                if door and door.TargetRoomIndex >= 0 then
                    chamber = door.TargetRoomIndex
                    break
                end
            end
        end)
        assert(native.rooms_move(1, assert(chamber), annex, -1))
    elseif t == 275 then
        withHolder(function()
            for _, entity in ipairs(Isaac.GetRoomEntities()) do
                local pickup = entity:ToPickup()
                if
                    pickup
                    and pickup.Variant == PickupVariant.PICKUP_COLLECTIBLE
                    and pickup.SubType > 0
                    and pickup.OptionsPickupIndex == optionGroup
                then
                    pickup:Morph(
                        EntityType.ENTITY_PICKUP,
                        PickupVariant.PICKUP_COLLECTIBLE,
                        genesis,
                        false,
                        false,
                        false
                    )
                    assert(pickup.SubType == genesis and pickup.OptionsPickupIndex == optionGroup)
                    target = EntityPtr(pickup)
                    return
                end
            end
            error("Missing Death Certificate pedestal")
        end)
    elseif t > 275 and t < 330 and native.rooms_positions()["1"].dimension == annex then
        withHolder(function(p)
            if target.Ref and target.Ref:Exists() then
                p.Position, p.Velocity = target.Ref.Position - Vector(10, 0), Vector(1, 0)
            end
        end)
    elseif t == 420 then
        assert(native.rooms_positions()["1"].dimension == 0 and holder():GetActiveItem() == genesis)
        assert(native.rooms_with_player(0, function()
            teammate():AddCollectible(CollectibleType.COLLECTIBLE_SAD_ONION, 0, false)
        end, 1))
    elseif t == 580 then
        checkArrival()
        withHolder(function(p)
            p:FireBomb(p.Position, Vector.Zero):SetExplosionCountdown(2)
        end)
    elseif t == 610 then
        -- A regular collision by P1 must still consume one of P2's choices.
        assert(native.rooms_with_player(0, function()
            for _, e in ipairs(Isaac.GetRoomEntities()) do
                if
                    e.Type == EntityType.ENTITY_PICKUP
                    and e.Variant == PickupVariant.PICKUP_COLLECTIBLE
                    and e.SubType > 0
                then
                    local p = teammate()
                    p.Position, p.Velocity = e.Position, Vector.Zero
                    report("GENESIS teammate selecting item=" .. e.SubType)
                    return
                end
            end
            error("Missing Genesis choice")
        end, 1))
    end
end
native.net_gate = function(capture, before, collect, restore, present, beginFloor)
    return gate(capture, function(t, n, bytes)
        before(t, n, bytes)
        advance(t)
    end, collect, restore, present, beginFloor)
end
