-- One protected pair and lobby for the built-in challenges. All mutations in
-- the fixture run at the same simulation tick on each peer.
local native, input = assert(_IsaacLan), assert(_IsaacLanTestInput)
local host, port = _IsaacLanTest.host, _IsaacLanTest.port
local phases = native.net_phases()
local frame, gate = _IsaacLanFrame, native.net_gate
local index, frames, linked = 1, 0, false
local chosen, started, playing, checked, closing = false, false, false, false, false
local id = challengeIds[index]
local reconnectRequested = false
local function report(text)
    Isaac.DebugString("LAN_NETWORK CHALLENGE " .. id .. " " .. text)
end
local function actor(slot)
    return Isaac.GetPlayer(assert(native.rooms_heads()[tostring(slot)]))
end
local function verify(t)
    local game, info = Game(), native.api_info()
    assert(info.lockstep == 1 and info.challenge == id and game.Challenge == 0)
    if id == 1001 then
        assert(info.restrictedBags == 1)
        for slot = 0, 1 do
            assert(actor(slot):GetPlayerType() == PlayerType.PLAYER_CAIN_B)
        end
    elseif id == 1002 then
        for slot = 0, 1 do
            assert(actor(slot):HasTrinket(TrinketType.TRINKET_NO))
        end
    elseif id == 1003 then
        local state = _IsaacLanState.challengeView()
        if not state or state.round == 0 or state.elapsed <= 90 then
            assert(t < 600, "Missing survival phase")
            return
        end
        local positions = native.rooms_positions()
        assert(positions["0"].index ~= positions["1"].index)
        assert(game:GetLevel():GetRooms().Size >= 100)
        for slot = 0, 1 do
            assert(not actor(slot):HasCollectible(CollectibleType.COLLECTIBLE_D6))
        end
        report("zones=" .. table.concat(state.zones, ","))
    elseif id == 1004 then
        assert(game:GetLevel():GetRooms().Size >= 40, "Missing large floor")
    elseif id == 1005 then
        assert(
            actor(0):GetShootingInput().X > 0 and actor(1):GetShootingInput().X < 0,
            "Aim did not rotate"
        )
    elseif id == 1006 then
        for slot = 0, 1 do
            assert(actor(slot):HasCollectible(CollectibleType.COLLECTIBLE_TMTRAINER))
        end
    elseif id == 1007 then
        assert(game:GetSeeds():HasSeedEffect(SeedEffect.SEED_INVISIBLE_ISAAC))
        assert(game:GetSeeds():HasSeedEffect(SeedEffect.SEED_INVISIBLE_ENEMIES))
    elseif id == 1008 then
        assert(type(native.crime_view()) == "string")
    elseif id == 1009 then
        local effect = Seeds.GetSeedEffect("H0H0 H0H0")
        assert(effect == SeedEffect.SEED_CHRISTMAS and game:GetSeeds():HasSeedEffect(effect))
        local guest = actor(1)
        local tear = guest:FireTear(guest.Position, Vector(9, 0), false, true, false, guest, 1)
        assert(
            tear:GetSprite():GetFilename():lower() == "gfx/promo/xmas/002.000_snowball tear.anm2"
        )
        report("guest fired snowball")
    else
        error("Unknown challenge " .. id)
    end
    report("checked tick=" .. t .. " rooms=" .. game:GetLevel():GetRooms().Size)
    checked = t
end
local function target(stage, kind, boss, variant)
    return { stage = stage, kind = kind, boss = boss, variant = variant }
end
local lamb = target(LevelStage.STAGE6, StageType.STAGETYPE_ORIGINAL, EntityType.ENTITY_THE_LAMB)
local chest = target(LevelStage.STAGE6, StageType.STAGETYPE_WOTL, EntityType.ENTITY_ISAAC, 1)
local mom = target(LevelStage.STAGE3_2, StageType.STAGETYPE_ORIGINAL, EntityType.ENTITY_MOM)
local heart =
    target(LevelStage.STAGE4_2, StageType.STAGETYPE_ORIGINAL, EntityType.ENTITY_MOMS_HEART)
local goals = {
    [1001] = lamb,
    [1002] = mom,
    [1004] = heart,
    [1005] = mom,
    [1006] = chest,
    [1007] = lamb,
    [1008] = chest,
    [1009] = target(LevelStage.STAGE5, StageType.STAGETYPE_WOTL, EntityType.ENTITY_ISAAC, 0),
}
local function bossRoom(level, goal)
    local rooms = level:GetRooms()
    for i = 0, rooms.Size - 1 do
        local d = rooms:Get(i)
        if d.Data and d.Data.Type == RoomType.ROOM_BOSS then
            for j = 0, d.Data.SpawnCount - 1 do
                local spawn = d.Data.Spawns:Get(j)
                for k = 0, spawn.EntryCount - 1 do
                    local e = spawn.Entries:Get(k)
                    if e.Type == goal.boss and (not goal.variant or e.Variant == goal.variant) then
                        return d.SafeGridIndex
                    end
                end
            end
        end
    end
    error("Missing challenge boss " .. goal.boss)
end
local function scoped(slot, action)
    assert(native.rooms_with_player(slot, function()
        action(Isaac.GetPlayer(0))
    end, 1))
end
local presentType, recipientSubtype, krampusVariant = 894, 99, 1
local treeVariant = 10
local function visitTree(t, state)
    local level = Game():GetLevel()
    local start = level:GetStartingRoomIndex()
    if t == 0 then
        local gift = assert(Isaac.FindByType(presentType)[1], "Missing starting present")
        state.giftSeed = gift.InitSeed
        actor(1).Position, actor(1).Velocity = gift.Position, Vector.Zero
    elseif t == 60 then
        local rooms = level:GetRooms()
        for i = 0, rooms.Size - 1 do
            local d = rooms:Get(i)
            if d.Data and d.Data.Type == RoomType.ROOM_DEFAULT and d.SafeGridIndex ~= start then
                assert(native.rooms_move(1, d.SafeGridIndex, 0, -1))
                return
            end
        end
        error("No room for gift transfer")
    elseif t == 110 then
        scoped(1, function(player)
            local held = native.actor_held_entity(player:GetSprite())
            for _, gift in ipairs(Isaac.FindByType(presentType)) do
                if gift.Index == held and gift.InitSeed == state.giftSeed and not gift.Visible then
                    report("guest carried gift across rooms")
                    return
                end
            end
            error("Guest lost or switched the held present")
        end)
        assert(native.rooms_move(1, start, 0, -1))
    elseif t == 150 then
        local tree = assert(Isaac.FindByType(EntityType.ENTITY_GENERIC_PROP, treeVariant)[1])
        actor(1).Position, actor(1).Velocity = tree.Position + Vector(0, -20), Vector.Zero
    elseif t >= 210 then
        assert(native.actor_held_entity(actor(1):GetSprite()) == -1)
        local gift = assert(Isaac.FindByType(presentType)[1])
        assert(gift.InitSeed == state.giftSeed and gift.Visible and gift.Parent)
        assert(
            gift.Parent.Type == EntityType.ENTITY_GENERIC_PROP
                and gift.Parent.Variant == treeVariant
        )
        report("starting gift at tree")
        return true
    end
end
Isaac.AddCallback({ Name = "LAN Christmas test" }, ModCallbacks.MC_POST_NPC_INIT, function(_, gift)
    if id == 1009 and Game():GetRoom():GetType() == RoomType.ROOM_BOSS then
        -- Keep the present away from Isaac until the guest picks it up.
        gift.Position, gift.Velocity = Vector(460, 260), Vector.Zero
    end
end, presentType)
local function deliverPresent(t, player, state)
    for _, e in ipairs(Isaac.GetRoomEntities()) do
        local isaac = e.Type == EntityType.ENTITY_ISAAC and e.SubType == 0
        local krampus = e.Type == EntityType.ENTITY_FALLEN and e.Variant == krampusVariant
        if krampus then
            state.krampus = true
        end
        if isaac or (krampus and e.FrameCount >= 25) then
            e:TakeDamage(1000000, DamageFlag.DAMAGE_IGNORE_ARMOR, EntityRef(player), 0)
        end
    end
    local recipient = Isaac.FindByType(EntityType.ENTITY_ISAAC, 0, recipientSubtype)[1]
    if not recipient or not Game():GetRoom():IsClear() then
        return
    end
    assert(#Isaac.FindByType(EntityType.ENTITY_PICKUP, PickupVariant.PICKUP_TROPHY) == 0)
    if recipient:ToNPC().StateFrame < 0 then
        assert(
            state.krampus and state.pickedUp,
            "Christmas ended before the guest delivered the gift"
        )
        closing = true
        report("delivered tick=" .. t)
        return
    end
    local gift = Isaac.FindByType(presentType)[1]
    if not gift then
        return
    end
    if not state.dropped then
        state.dropped = t
        report("present tick=" .. t)
    end
    if t - state.dropped >= 100 then
        player.Position, player.Velocity = recipient.Position + Vector(10, 0), Vector.Zero
    elseif t - state.dropped >= 55 then
        player.Position, player.Velocity = gift.Position, Vector.Zero
        state.pickedUp = true
    end
end
local function settle(t)
    if closing then
        return
    end
    scoped(1, function(player)
        local room = Game():GetRoom()
        if room:GetType() ~= RoomType.ROOM_BOSS then
            return
        end
        for _, e in ipairs(Isaac.GetRoomEntities()) do
            if e:IsActiveEnemy(false) then
                e:TakeDamage(1000000, DamageFlag.DAMAGE_IGNORE_ARMOR, EntityRef(player), 0)
            end
        end
        local trophies = Isaac.FindByType(EntityType.ENTITY_PICKUP, PickupVariant.PICKUP_TROPHY)
        if #trophies > 0 then
            assert(#trophies == 1 and room:IsClear())
            local trophy = trophies[1]:ToPickup()
            if trophy.Wait <= 0 then
                player.Position, player.Velocity = trophy.Position, Vector.Zero
                closing = true
                report("trophy tick=" .. t)
            end
        end
    end)
end
local function generatedItem(t)
    if t == 0 then
        local rooms = Game():GetLevel():GetRooms()
        for i = 0, rooms.Size - 1 do
            local room = rooms:Get(i)
            if room.Data and room.Data.Type == RoomType.ROOM_TREASURE then
                assert(native.rooms_move(1, room.SafeGridIndex, 0, -1))
                return
            end
        end
        error("Missing treasure room")
    elseif t == 60 then
        scoped(1, function(player)
            local items =
                Isaac.FindByType(EntityType.ENTITY_PICKUP, PickupVariant.PICKUP_COLLECTIBLE)
            local pickup = assert(items[1], "Missing generated pedestal")
            assert(pickup.SubType & 0x80000000 ~= 0)
            player.Position, player.Velocity = pickup.Position, Vector.Zero
        end)
    elseif t == 150 then
        local guest = actor(1)
        for item = -1, -#native.generated_items() / 4, -1 do
            if
                native.generated_item_count(guest:GetSprite(), item) > 0
                or guest:GetActiveItem(ActiveSlot.SLOT_PRIMARY) == item
            then
                report("generated item=" .. item)
                return true
            end
        end
        error("Guest did not obtain the generated item")
    end
end
local function pistol(t)
    if t == 0 then
        local weapon = Isaac.GetEntityVariantByName("Weapon")
        local pickup = assert(Isaac.FindByType(EntityType.ENTITY_PICKUP, weapon, 1)[1])
        actor(1).Position, actor(1).Velocity = pickup.Position, Vector.Zero
    elseif t > 30 then
        for _, tear in ipairs(Isaac.FindByType(EntityType.ENTITY_TEAR)) do
            local owner = tear.SpawnerEntity or tear.Parent
            local player = owner and owner:ToPlayer()
            if
                player
                and player.ControllerIndex == 2
                and tear:GetSprite():GetFilename():lower() == "gfx/promo/crime/bullet tear.anm2"
            then
                report("guest fired pistol")
                return true
            end
        end
        assert(t < 130, "Missing pistol shot")
    end
end
local function scenario()
    local changed, entered, lastRound, lastPhase, phaseAt, eliminatedRound
    local christmas = {}
    local disconnected = false
    return function(t)
        if not native.rooms_ready() then
            return
        end
        if t % 30 == 0 then
            if native.rooms_connected() & 2 ~= 0 then
                actor(1):SetMinDamageCooldown(120)
            end
            if id ~= 1003 then
                actor(0):SetMinDamageCooldown(120)
            end
        end
        if not checked and t >= 90 then
            verify(t)
        end
        if not checked then
            return
        end
        assert(t < 2400, "Challenge timed out")
        if id == 1003 then
            local state = _IsaacLanState.challengeView()
            if state.phase ~= lastPhase or state.round ~= lastRound then
                lastPhase, phaseAt, lastRound = state.phase, t, state.round
                report("round=" .. state.round .. " phase=" .. state.phase .. " tick=" .. t)
            end
            if
                state.phase == "survival"
                and state.elapsed >= 90
                and state.round ~= eliminatedRound
            then
                eliminatedRound = state.round
                scoped(0, function(p)
                    p:Kill()
                end)
            elseif state.phase == "reward" and state.portal then
                local p = state.portal
                actor(1).Position = Vector(p.x + (t - phaseAt < 65 and 60 or 0), p.y)
                actor(1).Velocity = Vector.Zero
            elseif (state.phase == "boss" and t - phaseAt > 110) or state.phase == "trophy" then
                settle(t)
            end
            return
        end
        if id == 1005 and not changed then
            -- Resume the existing simulation before testing the target floor.
            if native.rooms_connected() == 1 then
                disconnected = true
            end
            if not disconnected or native.rooms_connected() ~= 3 then
                assert(t < 600, "Guest did not reclaim its seat")
                return
            end
            report("rejoined tick=" .. t)
        end
        if not changed and id == 1006 and not generatedItem(t - checked) then
            return
        end
        if not changed and id == 1008 and not pistol(t - checked) then
            return
        end
        if not changed and id == 1009 and not visitTree(t - checked, christmas) then
            return
        end
        if id == 1002 then
            local item = CollectibleType.COLLECTIBLE_SAD_ONION
            if t == checked then
                local p = actor(1)
                local pickup = Isaac.Spawn(
                    EntityType.ENTITY_PICKUP,
                    PickupVariant.PICKUP_COLLECTIBLE,
                    item,
                    p.Position,
                    Vector.Zero,
                    nil
                ):ToPickup()
                pickup.Wait, pickup.Price, pickup.AutoUpdatePrice = 0, 0, false
            end
            if t < checked + 110 then
                return
            end
            if not changed then
                assert(
                    actor(0):GetCollectibleNum(item, true) + actor(1):GetCollectibleNum(item, true)
                        == 1
                )
                for slot = 0, 1 do
                    actor(slot):AddCollectible(CollectibleType.COLLECTIBLE_INNER_EYE, 0, false)
                end
            end
        end
        local goal, level = goals[id], Game():GetLevel()
        if not changed then
            changed = t
            level:SetStage(goal.stage, goal.kind)
            Game():StartStageTransition(true, RoomTransitionAnim.FADE, actor(0))
            report("target=" .. goal.stage)
        elseif not entered and t - changed > 120 and level:GetStage() == goal.stage then
            local index = bossRoom(level, goal)
            if id == 1002 then
                local grants, transfers = 0, 0
                for _, message in ipairs(_IsaacLanChatMessages()) do
                    if message.text:find("获得了道具", 1, true) then
                        grants = grants + 1
                    end
                    if message.text:find("交给了", 1, true) then
                        transfers = transfers + 1
                    end
                end
                assert(grants == 1 and transfers == 1, "Missing or duplicate loot roll")
                report("loot and transfer")
            end
            assert(native.rooms_move(1, index, 0, -1))
            report("boss room=" .. index)
            entered = t
        elseif entered and t - entered >= 110 then
            if id == 1009 then
                if not closing then
                    scoped(1, function(player)
                        deliverPresent(t, player, christmas)
                    end)
                end
            else
                settle(t)
            end
        end
    end
end

native.net_gate = function(capture, before, collect, restore, present, beginFloor)
    local step = scenario()
    playing = true
    report("playing")
    return gate(function(t)
        if id == 1005 and t >= 35 and t < 100 then
            return input.buttons(
                1 << (host and ButtonAction.ACTION_SHOOTLEFT or ButtonAction.ACTION_SHOOTRIGHT)
            )
        end
        if id == 1008 and not host and t >= 145 and t < 200 then
            local shot = 1 << ButtonAction.ACTION_SHOOTRIGHT
            return input.buttons(shot, t == 145 and shot or 0)
        end
        return input.neutral
    end, function(t, n, bytes)
        before(t, n, bytes)
        step(t)
    end, collect, restore, present, beginFloor)
end
function _IsaacLanFrame()
    frames = frames + 1
    local s = frame()
    if not id then
        return s
    end
    if not linked and frames >= (host and 280 or 350) then
        linked = true
        _IsaacLanCommand(host and "host" or "join", host and port or "127.0.0.1:" .. port)
        Isaac.DebugString("LAN_NETWORK MENU_READY")
    end
    assert(s.phase ~= phases.failed and s.phase ~= phases.waiting, s.error)
    if
        id == 1005
        and not host
        and checked
        and not reconnectRequested
        and s.phase == phases.running
        and s.verified > checked + 20
    then
        reconnectRequested = true
        _IsaacLanCommand("reconnect")
        return s
    end
    if s.phase == phases.lobby and not s.prepared and s.scene == 1 then
        assert(s.lockstep)
        if playing then
            assert(checked and closing, "Challenge ended before the objective was met")
            report("returned")
            index = index + 1
            id = challengeIds[index]
            chosen, started, playing, checked, closing = false, false, false, false, false
            if not id then
                Isaac.DebugString("LAN_NETWORK PASS lockstep challenges")
                return s
            end
        end
        local character = id == 1001 and PlayerType.PLAYER_CAIN_B or PlayerType.PLAYER_ISAAC
        if host and s.challenge ~= id then
            assert(native.net_challenges()[tostring(id)].team_available)
            _IsaacLanCommand("challenge", tostring(id))
        elseif s.challenge == id and not chosen then
            if id == 1003 then
                assert(native.net_challenges()[tostring(id)].roomOptionsLocked)
                if host then
                    assert(not native.net_configure_options(0))
                end
            end
            chosen = true
            _IsaacLanCommand("choose", character .. ":1")
        elseif
            host
            and s.challenge == id
            and s.players == 2
            and s.ready0 == 1
            and s.ready1 == 1
            and not started
        then
            started = true
            _IsaacLanCommand("start", ("N024KHNP:0:%d:%d:0:0"):format(character, character))
        end
    end
    return s
end
