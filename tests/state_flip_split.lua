-- A teammate opens the treasure room before Flip's owner arrives. Exercise
-- the actual guest trigger both before and after taking the front item.
local native, config = _IsaacLan, _IsaacLanTest
local frame, gate = _IsaacLanFrame, native.net_gate
local phase = native.net_phases()
local flip = CollectibleType.COLLECTIBLE_FLIP
local linked, chosen, done, renders = false, false, false, 0
local treasure, first, second, empty
local function actor(slot, fn)
    assert(native.api_with_owner(slot, function()
        fn(Isaac.GetPlayer(0))
    end))
end
local function pedestal()
    local items = Isaac.FindByType(EntityType.ENTITY_PICKUP, PickupVariant.PICKUP_COLLECTIBLE)
    assert(#items == 1, "Expected the seeded single pedestal")
    return items[1]
end
local function check(t)
    local pickup = pedestal()
    local visible = native.pickup_flip_visual(pickup:GetSprite())
    if t < 190 then
        assert(visible and pickup.SubType > 0, "Remote owner's Flip alternate is missing")
        first = pickup.SubType
    elseif t < 290 then
        assert(visible and first and pickup.SubType > 0 and pickup.SubType ~= first)
        second = pickup.SubType
    elseif t < 410 then
        assert(visible and second and pickup.SubType == first, "Second use did not flip back")
    elseif t < 550 then
        assert(visible and pickup.SubType == 0, "Taking the front lost the alternate")
        empty = true
    else
        assert(
            empty and second and pickup.SubType == second and not visible,
            "Empty pedestal did not flip"
        )
    end
end
native.net_gate = function(capture, update, collect, restore, present, beginFloor)
    return gate(capture, function(t, ...)
        update(t, ...)
        if t == 25 then
            local level = Game():GetLevel()
            level:RemoveCurses(level:GetCurses())
            local rooms = level:GetRooms()
            for i = 0, rooms.Size - 1 do
                local d = rooms:Get(i)
                if d.Data and d.Data.Type == RoomType.ROOM_TREASURE then
                    treasure = d.SafeGridIndex
                    break
                end
            end
            actor(1, function(p)
                p:AddCollectible(flip, 6)
            end)
        elseif t == 65 then
            assert(native.rooms_move(0, assert(treasure), 0, -1))
        elseif t == 100 then
            assert(native.rooms_positions()["1"].index ~= treasure)
            actor(0, function(p)
                assert(not p:HasCollectible(flip, true))
                check(t)
            end)
        elseif t == 127 then
            assert(native.rooms_move(1, treasure, 0, -1))
        elseif t == 250 or t == 355 or t == 615 then
            actor(1, function(p)
                assert(p:GetActiveItem() == flip and p:GetActiveCharge() == 0)
                check(t)
                if t < 615 then
                    p:SetActiveCharge(6)
                end
            end)
        elseif t >= 412 and t < 438 then
            actor(0, function(p)
                p.Position, p.Velocity = pedestal().Position, Vector.Zero
            end)
        elseif t == 460 then
            actor(0, function(p)
                p.Position = Game():GetRoom():GetCenterPos() + Vector(-120, 55)
            end)
        elseif t == 490 then
            actor(1, function()
                check(t)
            end)
        end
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
    if s.prepared and not done then
        if not host then
            local pressed = (t >= 190 and t < 196)
                or (t >= 290 and t < 296)
                or (t >= 550 and t < 556)
            native.test_gamepad(0, pressed and 255 or 0)
            if
                (t >= 155 and t < 183)
                or (t >= 225 and t < 270)
                or (t >= 340 and t < 390)
                or (t >= 485 and t < 530)
                or (t >= 600 and t < 640)
            then
                check(t)
            end
        end
        if t >= 650 then
            assert(first and second and empty)
            done = true
            Isaac.DebugString(
                "LAN_NETWORK FLIP PASS split-room pedestal " .. first .. " to " .. second
            )
        end
    end
    return s
end
return {
    done = function()
        return done
    end,
}
