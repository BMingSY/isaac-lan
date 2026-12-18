-- Loaded before state_lockstep.lua. The peers run the same scene changes,
-- but only the guest sends the input that walks through the first door.
local function splitScenario(host, report, input, native)
    local exit, start, nextRoom, other, saved
    local clocks, tears, health = {}, {}, {}
    local actions = {
        [0] = ButtonAction.ACTION_LEFT,
        ButtonAction.ACTION_UP,
        ButtonAction.ACTION_RIGHT,
        ButtonAction.ACTION_DOWN,
    }
    local function buttons(t)
        if not host and t >= 112 and t < 134 then
            return input.buttons(1 << actions[exit % 4])
        end
        if t >= 145 and t < 220 then
            return input.buttons(
                1 << (host and ButtonAction.ACTION_SHOOTLEFT or ButtonAction.ACTION_SHOOTRIGHT)
            )
        end
        return input.neutral
    end
    local function differentRoom(exclude, second)
        local rooms = Game():GetLevel():GetRooms()
        for i = 0, rooms.Size - 1 do
            local d = rooms:Get(i)
            if
                d.Data
                and d.Data.Type == RoomType.ROOM_DEFAULT
                and d.SafeGridIndex ~= exclude
                and d.SafeGridIndex ~= second
            then
                return d.SafeGridIndex
            end
        end
        error("Missing another ordinary room")
    end
    local function door()
        local game = Game()
        local room, level = game:GetRoom(), game:GetLevel()
        start = level:GetCurrentRoomIndex()
        for slot = 0, 7 do
            local d = room:GetDoor(slot)
            if d and d.TargetRoomIndex >= 0 and d:IsOpen() then
                local dest = level:GetRoomByIdx(d.TargetRoomIndex, 0)
                if dest.Data and dest.Data.Type == RoomType.ROOM_DEFAULT then
                    exit, nextRoom = slot, dest.SafeGridIndex
                    other = differentRoom(start, nextRoom)
                    local inward = ({
                        [0] = Vector(1, 0),
                        Vector(0, 1),
                        Vector(-1, 0),
                        Vector(0, -1),
                    })[slot % 4]
                    local guest = Isaac.GetPlayer(native.rooms_heads()["1"])
                    guest.Position = room:GetDoorSlotPosition(slot) + inward * 12
                    guest.Velocity = Vector.Zero
                    return
                end
            end
        end
        error("Missing first door")
    end
    local function checkRoom(slot, t, at)
        assert(native.rooms_with_player(slot, function()
            local game = Game()
            assert(game:GetLevel():GetCurrentRoomIndex() == at.index)
            assert(game:GetNumPlayers() == 1 and Isaac.GetPlayer(0).ControllerIndex == slot + 1)
            if t == 150 then
                clocks[slot] = at
            elseif t == 225 then
                assert(at.updates > clocks[slot].updates and at.halves > clocks[slot].halves)
                assert(tears[slot], "Missing shots in a split room")
            end
            if #Isaac.FindByType(EntityType.ENTITY_TEAR) > 0 then
                tears[slot] = true
            end
        end))
    end
    local epoch, introFrames = nil, 0
    local boss = native.animation_skip_kinds().boss
    local function observe()
        local watching = native.animation_skip_view().kind == boss
        if watching then
            assert(not host, "The guest's intro took over the host view")
            introFrames = introFrames + 1
        end
        local confirm = 0x1000
        native.test_gamepad(watching and introFrames >= 15 and introFrames <= 20 and confirm or 0)
    end
    local function afterReconnect(t, a, b)
        local item = CollectibleType.COLLECTIBLE_SAD_ONION
        if t == 105 then
            assert(native.rooms_with_player(0, function()
                local p = Isaac.GetPlayer(0)
                local pickup = Isaac.Spawn(
                    EntityType.ENTITY_PICKUP,
                    PickupVariant.PICKUP_COLLECTIBLE,
                    item,
                    p.Position,
                    Vector.Zero,
                    nil
                ):ToPickup()
                pickup:Morph(
                    EntityType.ENTITY_PICKUP,
                    PickupVariant.PICKUP_COLLECTIBLE,
                    item,
                    false,
                    true,
                    true
                )
                pickup.Wait, pickup.Price, pickup.AutoUpdatePrice = 0, 0, false
            end))
        elseif t == 210 then
            local count, grants = 0, 0
            for _, message in ipairs(_IsaacLanChatMessages()) do
                if message.text:find("获得了道具", 1, true) then
                    grants = grants + 1
                end
            end
            for slot = 0, 1 do
                assert(native.rooms_with_player(slot, function()
                    local p = Isaac.GetPlayer(0)
                    count = count + p:GetCollectibleNum(item, true)
                end, 1))
            end
            assert(count == 1 and grants == 1, "Loot roll was lost or applied twice")
            report("LOCKSTEP_SPLIT loot")
            if not host then
                assert(_IsaacLanChatSubmit("/tp treasure"))
            end
        elseif t == 310 then
            assert(
                a.index == b.index and Game():GetRoom():GetType() == RoomType.ROOM_TREASURE,
                "Selected treasure rooms did not gather the team"
            )
            report("LOCKSTEP_SPLIT gathered " .. a.index)
        elseif t == 380 then
            epoch = native.api_info().worldEpoch
            if not host then
                assert(_IsaacLanChatSubmit("/c rewind"))
            end
        elseif t == 550 then
            assert(
                native.api_info().worldEpoch > epoch and a.index == saved[1] and b.index == saved[2],
                "Rewind did not use the guest's own departure"
            )
            report("LOCKSTEP_SPLIT rewind " .. a.index .. "/" .. b.index)
            if not host then
                assert(_IsaacLanChatSubmit("/tp boss"))
            end
        elseif t == 740 then
            assert(
                a.index == saved[1] and b.index ~= a.index and b.updates > 20,
                "Guest-only boss room stalled or forced a gathering"
            )
            assert(
                host or (introFrames > 0 and introFrames < 90),
                "Guest failed to skip its boss intro"
            )
            assert(native.rooms_with_player(1, function()
                assert(Game():GetRoom():GetType() == RoomType.ROOM_BOSS)
                assert(Isaac.GetPlayer(0):AreControlsEnabled(), "Guest lost controls after intro")
            end))
            report("LOCKSTEP_SPLIT boss " .. a.index .. "/" .. b.index .. " intro=" .. introFrames)
        end
    end
    local function step(t, run, a, b)
        if (run > 1 or t >= 100) and t % 60 == 0 and native.rooms_ready() then
            for slot = 0, 1 do
                assert(native.rooms_with_player(slot, function()
                    local p = Isaac.GetPlayer(0)
                    assert(not p:IsDead() and not p:IsCoopGhost())
                    p:SetMinDamageCooldown(120)
                    p:AddEntityFlags(EntityFlag.FLAG_NO_DAMAGE_BLINK)
                end, 1))
            end
        end
        if run == 2 then
            -- A parked seat returns beside the host, just as in state sync.
            -- Split up again before the cold rejoin and the action checks.
            assert(a.index == saved[1] and b.index == a.index, "Bad return room")
            report("LOCKSTEP_SPLIT rejoined " .. a.index)
            assert(native.rooms_move(1, saved[2], 0, -1))
            return
        elseif run == 3 then
            if t == 0 then
                assert(a.index == saved[1] and b.index == saved[2], "Failed to split after rejoin")
                report("LOCKSTEP_SPLIT restored " .. a.index .. "/" .. b.index)
            else
                afterReconnect(t, a, b)
            end
            return
        end
        if t == 46 then
            -- The shared input fixture fires left from seat 0 and right from
            -- seat 1. Face each other before checking isolation in two rooms.
            local center = Game():GetRoom():GetCenterPos()
            for slot = 0, 1 do
                local player = Isaac.GetPlayer(native.rooms_heads()[tostring(slot)])
                player.Position = center + Vector(slot == 0 and 75 or -75, 0)
                player.Velocity = Vector.Zero
                player:ResetDamageCooldown()
                health[slot] = player:GetHearts()
            end
        elseif t == 100 then
            for slot = 0, 1 do
                local player = Isaac.GetPlayer(native.rooms_heads()[tostring(slot)])
                assert(player:GetHearts() < health[slot], "Missing friendly fire damage")
                player:SetMinDamageCooldown(120)
            end
            report("LOCKSTEP_SPLIT friendly fire")
            door()
        elseif t >= 150 and t <= 225 then
            assert(a.index == start and b.index == nextRoom, "Guest door moved the wrong players")
            checkRoom(0, t, a)
            checkRoom(1, t, b)
            if t == 225 then
                report("LOCKSTEP_SPLIT shots " .. a.index .. "/" .. b.index)
            end
        elseif t == 240 then
            assert(native.rooms_move(0, other, 0, -1))
            assert(native.rooms_move(1, start, 0, -1))
        elseif t == 280 then
            assert(a.index == other and b.index == start, "Dropped simultaneous move")
            report("LOCKSTEP_SPLIT simultaneous " .. a.index .. "/" .. b.index)
        elseif t == 285 then
            assert(native.rooms_with_player(0, function()
                local player = Isaac.GetPlayer(0)
                player:AddCollectible(CollectibleType.COLLECTIBLE_D6, 0, false, 0)
                player:SetActiveCharge(0)
            end))
            assert(native.rooms_with_player(1, function()
                local room = Game():GetRoom()
                room:SetClear(false)
                Isaac.Spawn(
                    EntityType.ENTITY_ATTACKFLY,
                    0,
                    0,
                    room:GetCenterPos(),
                    Vector.Zero,
                    nil
                )
                    :Die()
            end))
        elseif t == 320 then
            assert(native.rooms_with_player(0, function()
                assert(
                    Isaac.GetPlayer(0):GetActiveCharge() == 1,
                    "Missing or duplicate shared charge"
                )
            end))
            report("LOCKSTEP_SPLIT charge")
            assert(native.rooms_move(1, other, 0, -1))
        elseif t == 350 then
            assert(a.index == other and b.index == other, "Failed to reunite")
            report("LOCKSTEP_SPLIT together " .. a.index)
        elseif t == 360 then
            assert(native.rooms_move(1, nextRoom, 0, -1))
        elseif t == 410 then
            assert(a.index == other and b.index == nextRoom, "Failed to split again")
            Game():StartStageTransition(false, RoomTransitionAnim.FADE, Isaac.GetPlayer(0))
        elseif
            t > 410
            and not saved
            and native.rooms_ready()
            and Game():GetLevel():GetStage() == LevelStage.STAGE1_2
        then
            assert(a.index == b.index, "Failed to regroup on the new floor")
            saved = { a.index, differentRoom(a.index) }
            assert(native.rooms_move(1, saved[2], 0, -1))
        elseif t == 765 then
            assert(
                saved and a.index == saved[1] and b.index == saved[2],
                "Failed to explore the new floor"
            )
            report("LOCKSTEP_SPLIT next floor " .. a.index .. "/" .. b.index)
        end
    end
    return { buttons = buttons, step = step, observe = observe }
end
