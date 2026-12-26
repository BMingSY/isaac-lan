-- Loaded by run_lockstep.py only with the original Workshop GoodTrip fixture.
-- Only the indicated peer submits a command. Both peers check native outcomes.
local setupTicks, actionTicks = 60, 1230
local function actionScenario(host, report)
    local origin, other, target, previousEpoch, pickups
    local step = _IsaacLanActionStep
    function _IsaacLanActionStep(packet)
        if packet then
            report(
                ("LOCKSTEP_ACTION tick=%d kind=%s slot=%d"):format(
                    _IsaacLan.api_info().tick,
                    packet:sub(1, 1),
                    packet:byte(2)
                )
            )
        end
        return step(packet)
    end
    local function submit(fromHost, text)
        if host == fromHost then
            assert(_IsaacLanChatSubmit(text), text)
            report("LOCKSTEP_SUBMIT " .. text)
        end
    end
    local function travel(fromHost, index)
        if host == fromHost then
            report("LOCKSTEP_GOODTRIP request=" .. index)
            gt:teleport_to_grid_index(index)
        end
    end
    local function count()
        return #Isaac.FindByType(EntityType.ENTITY_PICKUP, PickupVariant.PICKUP_COLLECTIBLE, 1)
    end
    return function(t, position, roomIndex)
        local game = Game()
        local level, room = game:GetLevel(), game:GetRoom()
        local a, b = Isaac.GetPlayer(0), Isaac.GetPlayer(1)
        a:SetMinDamageCooldown(120)
        b:SetMinDamageCooldown(120)
        if t == 0 then
            submit(false, "/tp start")
        end
        t = t - setupTicks
        if t == 0 then
            assert(gt and gt.teleport_to_grid_index, "Missing GoodTrip")
            local active
            for _, adapter in ipairs(IsaacLAN:GetAdapters()) do
                if adapter.id == "isaac-lan.compat.goodtrip" then
                    active = adapter.state == "active"
                end
            end
            assert(active, "GoodTrip adapter inactive")
            origin, other = position.index, roomIndex
            assert(origin == level:GetStartingRoomIndex() and origin ~= other, "Unexpected start")
            assert(not _IsaacLanChatSubmit("/c lua print(1)"), "Unsupported command accepted")
            submit(false, "/c g 1")
        elseif t == 45 then
            assert(
                a:GetCollectibleNum(1) == 0 and b:GetCollectibleNum(1) == 1,
                "Guest item ownership"
            )
            submit(true, "/c g c1")
        elseif t == 90 then
            assert(
                a:GetCollectibleNum(1) == 1 and b:GetCollectibleNum(1) == 1,
                "Host item ownership"
            )
            submit(false, "/c remove c1")
        elseif t == 135 then
            assert(a:GetCollectibleNum(1) == 1 and b:GetCollectibleNum(1) == 0, "Guest removal")
            pickups = count()
            submit(false, "/c spawn 5.100.1")
        elseif t == 165 then
            assert(count() == pickups + 1, "Missing or duplicate spawn")
            report("LOCKSTEP_COMMANDS give remove spawn")
            local center = room:GetCenterPos()
            a.Position, b.Position = center - Vector(120, 0), center + Vector(120, 0)
            a.Velocity, b.Velocity = Vector.Zero, Vector.Zero
        elseif t == 180 then
            target = b.Position
            assert(a.Position:Distance(target) > 150, "Players already together")
            submit(true, "/tp 2p")
        elseif t == 215 then
            assert(
                a.Position:Distance(target) < 55 and b.Position:Distance(target) < 15,
                "Wrong /tp player"
            )
            report("LOCKSTEP_TP player")
            submit(
                false,
                ("/tp r %d %d"):format(other % 13 - origin % 13, origin // 13 - other // 13)
            )
        elseif t == 270 then
            assert(position.index == other, "Party did not move to coordinates")
            -- Prepare an eligible visited, cleared destination for GoodTrip.
            for _, entity in ipairs(Isaac.GetRoomEntities()) do
                if entity:IsActiveEnemy(false) then
                    entity:Remove()
                end
            end
            room:SetClear(true)
        elseif t == 305 then
            assert(level:GetCurrentRoomDesc().Clear, "GoodTrip source still occupied")
            travel(false, origin)
        elseif t == 390 then
            assert(position.index == origin, "Guest GoodTrip failed")
            report("LOCKSTEP_GOODTRIP guest arrived")
            travel(true, other)
        elseif t == 475 then
            assert(position.index == other, "Host GoodTrip failed")
            report("LOCKSTEP_GOODTRIP host arrived")
            previousEpoch = _IsaacLan.api_info().worldEpoch
            submit(true, "/c rewind")
        elseif t == 605 then
            assert(
                position.index == origin and _IsaacLan.api_info().worldEpoch > previousEpoch,
                "Wrong initiator rewind"
            )
            report("LOCKSTEP_REWIND arrived")
            submit(false, "/tp boss")
        elseif t == 680 then
            assert(room:GetType() == RoomType.ROOM_BOSS, "Party did not reach boss room")
            report("LOCKSTEP_TP boss")
            submit(true, "/tp start")
        elseif t == 760 then
            assert(position.index == origin, "Party did not return")
            previousEpoch = _IsaacLan.api_info().worldEpoch
            submit(false, "/c stage 3")
            submit(false, "/c g 1") -- Stale even though both floors start at the same grid index.
        elseif t == 965 then
            assert(level:GetStage() == LevelStage.STAGE2_1, "Stage command failed")
            assert(
                _IsaacLan.api_info().worldEpoch > previousEpoch
                    and game:GetNumPlayers() == (_IsaacLanGoodTripBot and 3 or 2),
                "Floor did not commit"
            )
            assert(
                b:GetCollectibleNum(1) == 0 and a:GetCollectibleNum(1) == 1,
                "Cross-floor item leak"
            )
            previousEpoch = _IsaacLan.api_info().worldEpoch
            report("LOCKSTEP_COMMANDS stage")
            submit(true, "/tp boss")
        elseif t == 1025 then
            assert(room:GetType() == RoomType.ROOM_BOSS, "Post-stage room change failed")
            submit(true, "/c rewind")
        elseif t == 1155 then
            assert(
                level:GetStage() == LevelStage.STAGE2_1
                    and position.index == level:GetStartingRoomIndex()
                    and _IsaacLan.api_info().worldEpoch > previousEpoch,
                "Stale checkpoint after stage"
            )
            report("LOCKSTEP_REWIND new floor")
        end
    end
end
