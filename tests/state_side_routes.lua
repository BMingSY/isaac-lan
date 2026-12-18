local testInput = assert(_IsaacLanTestInput)
-- Source floors are prepared once; route entrances, drops and exits are native.
local native = assert(_IsaacLan)
local host, port, route = _IsaacLanTest.host, _IsaacLanTest.port, _IsaacLanTest.route
local linked, chosen, finished, renders = false, false, false, 0
local snapshots, checkpoint, observed = 0, {}, {}
local endTick = route == "poop" and 1000 or route == "hush" and 2200 or 7000
local frame = _IsaacLanFrame
local lockstep = false
local guestType = route == "poop" and 25 or route == "knife" and 7 or 0
local reportRoute = _IsaacLanTest.abyssEscape and "abyss-escape" or route
local function report(s)
    Isaac.DebugString("LAN_NETWORK SIDE " .. reportRoute .. " " .. s)
end
local function actor(slot, call)
    assert(native.rooms_with_player(slot, function()
        call(Isaac.GetPlayer(assert(native.rooms_heads()[tostring(slot)])))
    end))
end
local abyssProbe = _IsaacLanTest.abyssEscape and createAbyssEscapeProbe(native, actor, report)
function _IsaacLanFrame()
    renders = renders + 1
    if EID and EID.Config then
        EID.Config.DisableStartOfRunWarnings = true
    end
    native.test_gamepad(0)
    local s = frame()
    assert(s.phase ~= 4 and s.phase ~= 9, s.error)
    local fixture = s.scene == 1
        and select(
            2,
            native.progress_values(
                _IsaacLanTestProgress.privateAchievement,
                _IsaacLanTestProgress.counterIndex
            )
        )
    if not linked and fixture == (host and 98765 or 321) and renders >= (host and 300 or 360) then
        linked = true
        _IsaacLanCommand(host and "host" or "join", host and port or "127.0.0.1:" .. port)
        Isaac.DebugString("LAN_NETWORK MENU_READY")
    end
    if s.phase == 2 and not chosen then
        lockstep = s.lockstep
        chosen = true
        _IsaacLanCommand("choose", (not host and tostring(guestType) or "0") .. ":1")
    end
    if host and s.phase == 2 and s.players == 2 and s.ready0 == 1 and s.ready1 == 1 then
        local seed = route == "knife" and Seeds.Seed2String(1477942995):gsub("%s", "") or "YPVLAR60"
        _IsaacLanCommand("start", seed .. ":0:0:" .. guestType .. ":0:0")
    end
    if
        not finished
        and (
            s.verified >= endTick
            or (host or lockstep) and checkpoint.complete
            or not host and observed.complete and snapshots > 200
        )
    then
        if host or lockstep then
            assert(checkpoint.complete, "Native route did not complete: " .. route)
        else
            assert(snapshots > 200, "Insufficient route snapshots")
            assert(observed.complete, "Replica missed route completion: " .. route)
        end
        if abyssProbe then
            abyssProbe.finish(host)
        end
        finished = true
        report("PASS native route snapshots=" .. snapshots)
    end
    return s
end
local step, stepAt, origin, other, boss = "init", 0
local firstMana, seenHush, exitPosition, cartRoom, cartPosition = nil, false
local rooms, roomNumber, buttons, visited = {}, 0, 0, {}
local knife, shadow = false, false
-- Escape belongs to the current Level, rather than the run-wide Game flags.
local escapeFlag = LevelStateFlag.STATE_MINESHAFT_ESCAPE
local minimumChaseTicks, tunnelWaitTicks = 11, 60
local chaseRooms, chaseMotion = {}, 0
local chaseRoom
local walkOrigin, walkDistance, walkSamples = nil, 0, 0
local walkPrevious, walkMotion = nil, 0
local function mark(name, t)
    step, stepAt = name, t
    report("STEP " .. name .. " tick=" .. t)
end
local function beginWalk(p, name, t)
    walkOrigin, walkDistance, walkSamples = p.Position, 0, 0
    walkPrevious, walkMotion = p.Position, 0
    mark(name, t)
end
local function checkWalk(p, t)
    walkSamples = walkSamples + 1
    walkDistance = math.max(walkDistance, (p.Position - walkOrigin):Length())
    local delta = (p.Position - walkPrevious):Length()
    if p:IsExtraAnimationFinished() and delta > 0.01 and delta < 20 then
        walkMotion = walkMotion + 1
    end
    walkPrevious = p.Position
    if t - stepAt < 100 then
        return false
    end
    report(
        "MOVEMENT "
            .. step
            .. " distance="
            .. walkDistance
            .. " walking_ticks="
            .. walkMotion
            .. " controls="
            .. tostring(p.ControlsEnabled)
    )
    assert(
        p.ControlsEnabled and p:AreControlsEnabled() and p:IsExtraAnimationFinished(),
        "Native minecart arrival did not release the actor's controls: " .. step
    )
    assert(
        walkSamples > 60 and walkDistance > 10 and walkMotion > 10,
        "Guest direction input did not move: " .. step
    )
    return true
end
local function move(index, t)
    assert(native.rooms_move(1, index, 0, -1))
    mark("room-wait", t)
end
local function source(stage, kind, t)
    Game():SetStateFlag(GameStateFlag.STATE_SECRET_PATH, route == "knife")
    Game():GetLevel():SetStage(stage, kind)
    Game():StartStageTransition(true, 0, Isaac.GetPlayer(0))
    mark("source-wait", t)
end
local function trap()
    local result
    actor(1, function(p)
        local room = Game():GetRoom()
        for i = 0, room:GetGridSize() - 1 do
            local g = room:GetGridEntity(i)
            if
                g
                and (
                    g:GetType() == GridEntityType.GRID_TRAPDOOR
                    or g:GetType() == GridEntityType.GRID_STAIRS
                )
            then
                result = g.Position
                p.Position, p.Velocity = result, Vector.Zero
                report("NATIVE_EXIT grid=" .. g:GetType())
                break
            end
        end
    end)
    return result
end
local function protect()
    for slot = 0, 1 do
        actor(slot, function(p)
            p:SetMinDamageCooldown(10000)
            p:AddEntityFlags(EntityFlag.FLAG_NO_DAMAGE_BLINK)
        end)
    end
end
local function poop(t)
    if t == 40 then
        origin = Game():GetLevel():GetCurrentRoomIndex()
        local list = Game():GetLevel():GetRooms()
        for i = 0, list.Size - 1 do
            local d = list:Get(i)
            if d.SafeGridIndex ~= origin and d.Data.Type == RoomType.ROOM_DEFAULT then
                other = d.SafeGridIndex
                break
            end
        end
        assert(other)
        actor(1, function(p)
            p:AddPoopMana(10)
            firstMana = p:GetPoopMana()
            assert(firstMana > 0)
        end)
    elseif t == 220 then
        actor(1, function(p)
            assert(p:GetPoopMana() < firstMana, "Poop input did not consume mana")
        end)
        assert(native.rooms_move(1, other, 0, -1))
        report("SEPARATE_ROOMS")
    elseif t == 340 then
        actor(1, function(p)
            p:UsePoopSpell(PoopSpellType.SPELL_BURNING)
        end)
        report("NATIVE_SPELL fire")
    elseif t == 440 then
        assert(native.rooms_move(0, other, 0, -1))
        report("SHARED_ROOM")
    elseif t == 540 then
        actor(1, function(p)
            p:UsePoopSpell(PoopSpellType.SPELL_HOLY)
        end)
        report("NATIVE_SPELL holy")
    elseif t == 660 then
        source(3, StageType.STAGETYPE_REPENTANCE, t)
    elseif t == 880 then
        assert(Game():GetLevel():GetStage() == 3 and native.rooms_ready())
        checkpoint.complete = true
        report("CHECKED mana queue spells room and floor transfer")
    end
end
local function hush(t)
    if step == "init" and t >= 30 then
        local void, count = native.progress_values(320, 158)
        assert(void and count >= 3, "Hush continuation requires the host's previous completion")
        report("PREREQUISITE_FIXTURE host_hush_kills=" .. count .. " void_unlocked=true")
        source(9, 0, t)
    elseif step == "source-wait" and t - stepAt > 160 then
        origin = Game():GetLevel():GetCurrentRoomIndex()
        local list = Game():GetLevel():GetRooms()
        for i = 0, list.Size - 1 do
            local d = list:Get(i)
            if d.Data.Type == RoomType.ROOM_BOSS then
                boss = d.SafeGridIndex
                break
            end
        end
        assert(boss, "Blue Womb lacks a Boss room")
        assert(native.rooms_move(1, boss, 0, -1))
        mark("fight", t)
    elseif step == "fight" then
        local clear
        actor(1, function(p)
            for _, e in ipairs(Isaac.GetRoomEntities()) do
                if e:IsBoss() then
                    if e.Type == 407 then
                        seenHush = true
                    end
                    if e.FrameCount > 45 then
                        e:TakeDamage(1000000, DamageFlag.DAMAGE_IGNORE_ARMOR, EntityRef(p), 0)
                    end
                end
            end
            clear = Game():GetRoom():IsClear()
        end)
        if seenHush and clear then
            assert(native.rooms_move(0, boss, 0, -1))
            visited = {}
            mark("reward", t)
            report("CHECKED native Hush defeat and clear")
        end
    elseif (step == "reward" or step == "exit-room") and t - stepAt > 100 then
        if step == "reward" then
            actor(1, function()
                local light, void = false, false
                for _, e in ipairs(Isaac.GetRoomEntities()) do
                    assert(
                        e.Type ~= 5 or e.Variant ~= 340,
                        "Hush incorrectly spawned an ending chest"
                    )
                    if e.Type == 1000 and e.Variant == EffectVariant.HEAVEN_LIGHT_DOOR then
                        light = true
                    end
                end
                for slot = 0, 7 do
                    local door = Game():GetRoom():GetDoor(slot)
                    if door and door:IsOpen() and door.TargetRoomIndex ~= origin then
                        void = true
                        report("NATIVE_VOID_DOOR index=" .. door.TargetRoomIndex)
                    end
                end
                assert(light and void, "Hush lacks Cathedral light or Void doorway")
            end)
        end
        exitPosition = trap()
        if step == "reward" then
            assert(exitPosition, "Hush lacks its native Sheol trapdoor")
            report("CHECKED all three native Hush exits and no ending chest")
        end
        if exitPosition then
            mark("exit-wait", t)
        else
            actor(1, function(p)
                local room = Game():GetRoom()
                visited[Game():GetLevel():GetCurrentRoomIndex()] = true
                for slot = 0, 7 do
                    local door = room:GetDoor(slot)
                    if door and door:IsOpen() and not visited[door.TargetRoomIndex] then
                        report("NATIVE_EXIT_ROOM index=" .. door.TargetRoomIndex)
                        Game():StartRoomTransition(door.TargetRoomIndex, door.Direction, 0, p, 0)
                        mark("exit-room", t)
                        break
                    end
                end
            end)
        end
    elseif step == "exit-wait" then
        if Game():GetLevel():GetStage() ~= 9 and native.rooms_ready() then
            local pos = native.rooms_positions()
            assert(pos["0"].index == pos["1"].index, "Hush exit stranded one player")
            checkpoint.complete = true
            mark("done", t)
            report("CHECKED Hush continuation stage=" .. Game():GetLevel():GetStage())
        elseif exitPosition then
            actor(1, function(p)
                p.Position, p.Velocity = exitPosition, Vector.Zero
            end)
        end
    end
end
local knifeRoom, teleportTick, checkedTeleport

local function roomShadows()
    local seen, count, seed = {}, 0, nil
    for _, entity in ipairs(Isaac.GetRoomEntities()) do
        if
            entity.Type == EntityType.ENTITY_MOTHERS_SHADOW
            and entity:Exists()
            and not entity:IsDead()
        then
            local key = GetPtrHash(entity)
            if not seen[key] then
                seen[key] = true
                count, seed = count + 1, entity.InitSeed
            end
        end
    end
    return count, seed
end
local aheadRoom, reunionStep, reunionTick, residentSeed = nil, 0, 0, nil
local reunionMoves = { { 0, true }, { 1, false }, { 0, false }, { 1, true } }
local reunionCycles = 5
local reunionTotal = reunionCycles * #reunionMoves
local checkedReunion = false
local function reunion(t, party)
    if t < reunionTick + 14 then
        return true
    end
    local function movement(index)
        local move = reunionMoves[(index - 1) % #reunionMoves + 1]
        return move[1], move[2] and aheadRoom or knifeRoom
    end
    if reunionStep > 0 then
        local slot, target = movement(reunionStep)
        local pos = party[tostring(slot)]
        if pos.dimension ~= 1 or pos.index ~= target then
            assert(t - reunionTick < 85, "Reunion transition did not finish")
            return true
        end
        actor(slot, function()
            local count, seed = roomShadows()
            assert(count == 1, "Reunion room had " .. count .. " living Shadows")
            assert(not residentSeed or residentSeed == seed, "Reunion replaced its resident Shadow")
        end)
    end
    if reunionStep == reunionTotal then
        checkedReunion = true
        report("CHECKED repeated escape splits and reunions transfers=" .. reunionStep)
        return false
    end
    reunionStep, reunionTick = reunionStep + 1, t
    local slot, target = movement(reunionStep)
    residentSeed = nil
    local other = party[tostring(1 - slot)]
    if other.dimension == 1 and other.index == target then
        actor(1 - slot, function()
            local count, seed = roomShadows()
            assert(count == 1, "Reunion destination did not have its own Shadow")
            residentSeed = seed
        end)
    end
    assert(native.rooms_move(slot, target, 1, -1))
    return true
end
local function splitEscape(t)
    local party = native.rooms_positions()
    local first, second = party["0"], party["1"]
    if not knifeRoom then
        assert(second.dimension == 1)
        knifeRoom = second.index
        assert(native.rooms_move(0, knifeRoom, second.dimension, -1))
    elseif
        not checkedReunion
        and (
            aheadRoom
            or first.index == knifeRoom and second.index ~= knifeRoom and second.dimension == 1
        )
    then
        aheadRoom = aheadRoom or second.index
        if reunion(t, party) then
            stepAt = t
            return true
        end
    elseif
        not teleportTick
        and first.index == knifeRoom
        and second.index ~= knifeRoom
        and second.dimension == 1
    then
        actor(0, function(p)
            assert(#Isaac.FindByType(EntityType.ENTITY_MOTHERS_SHADOW) == 1)
            p:UseCard(Card.CARD_FOOL, UseFlag.USE_NOANIM)
        end)
        teleportTick = t
    elseif teleportTick and t > teleportTick + 32 then
        assert(first.dimension == 0 and second.dimension == 1, "Fool did not split the party")
        actor(0, function()
            assert(
                #Isaac.FindByType(EntityType.ENTITY_MOTHERS_SHADOW) == 0,
                "Shadow followed the Fool out of the shaft"
            )
        end)
        actor(1, function()
            local shadows = Isaac.FindByType(EntityType.ENTITY_MOTHERS_SHADOW)
            assert(
                #shadows == 1 and not shadows[1]:IsDead(),
                "Escape lost its pursuer after the Fool"
            )
        end)
        checkedTeleport = true
        report("CHECKED native Fool left a single Shadow with the escaping player")
    end
end
local function mines(t)
    if abyssProbe then
        abyssProbe.observe(t)
    elseif knife and not checkedTeleport and splitEscape(t) then
        return
    end
    if knife then
        actor(1, function()
            local position = native.rooms_positions()["1"]
            if position.dimension ~= 1 then
                return
            end
            assert(
                Game():GetLevel():GetStateFlag(escapeFlag),
                "Knife pickup did not start the native mineshaft escape"
            )
            assert(roomShadows() <= 1, "Host escape view duplicated Mother's Shadow")
            local tracked
            for _, e in ipairs(Isaac.GetRoomEntities()) do
                if e.Type == 867 and e:Exists() and not e:IsDead() then
                    tracked = e
                    break
                end
            end
            local sample = chaseRooms[position.index]
            if not sample then
                sample = { motion = 0 }
                chaseRooms[position.index] = sample
            end
            if chaseRoom ~= position.index then
                chaseRoom = position.index
                sample.start, sample.previous = t, nil
            end
            if tracked then
                if not sample.previous then
                    report(
                        "CHASE_SHADOW room="
                            .. position.index
                            .. " state="
                            .. tracked:ToNPC().State
                            .. " persistent="
                            .. tostring(tracked:HasEntityFlags(EntityFlag.FLAG_PERSISTENT))
                    )
                else
                    local delta = tracked.Position:Distance(sample.previous)
                    if delta > 0.01 and delta < 40 then
                        sample.motion = sample.motion + 1
                        chaseMotion = chaseMotion + 1
                    end
                end
                sample.previous = tracked.Position
            end
            if
                t - sample.start > 50 and (position.index ~= knifeRoom or t - sample.start > 150)
            then
                assert(tracked, "Mother's Shadow disappeared after leaving the knife room")
                assert(
                    sample.motion >= minimumChaseTicks,
                    "Mother's Shadow did not chase in room " .. position.index
                )
            end
        end)
    end
    if step == "init" and t >= 30 then
        actor(1, function(p)
            p:AddCollectible(CollectibleType.COLLECTIBLE_KNIFE_PIECE_1)
        end)
        report("PREREQUISITE_FIXTURE knife_piece_1=626")
        source(4, StageType.STAGETYPE_REPENTANCE, t)
    elseif step == "source-wait" and t - stepAt > 160 then
        assert(Game():GetLevel():GetStage() == 4)
        if abyssProbe then
            abyssProbe.prepare()
        end
        origin = Game():GetLevel():GetCurrentRoomIndex()
        local list = Game():GetLevel():GetRooms()
        for i = 0, list.Size - 1 do
            local d = list:Get(i)
            report(
                "FLOOR_ROOM index="
                    .. d.SafeGridIndex
                    .. " type="
                    .. d.Data.Type
                    .. " name="
                    .. d.Data.Name
            )
            if
                d.SafeGridIndex >= 0
                and d.SafeGridIndex < 169
                and d.Data.Type ~= RoomType.ROOM_BOSS
            then
                local mapped = Game():GetLevel():GetRoomByIdx(d.SafeGridIndex, 0)
                if mapped and mapped.Data and mapped.ListIndex == d.ListIndex then
                    rooms[#rooms + 1] = d.SafeGridIndex
                end
            end
        end
        roomNumber = 1
        move(rooms[roomNumber], t)
    elseif step == "room-wait" and t - stepAt > 40 then
        local button
        actor(1, function(p)
            local room = Game():GetRoom()
            for _, e in ipairs(Isaac.GetRoomEntities()) do
                if e.Type == 965 and e.Variant == 10 then
                    cartRoom = Game():GetLevel():GetCurrentRoomIndex()
                    report("NATIVE_CART type=" .. e.Type .. " variant=" .. e.Variant)
                elseif e:IsActiveEnemy(false) then
                    e:Kill()
                end
            end
            for i = 0, room:GetGridSize() - 1 do
                local g = room:GetGridEntity(i)
                if
                    g
                    and g:GetType() == GridEntityType.GRID_PRESSURE_PLATE
                    and not visited[room:GetDecorationSeed() .. ":" .. i]
                then
                    visited[room:GetDecorationSeed() .. ":" .. i] = true
                    button = g.Position
                    report("NATIVE_BUTTON variant=" .. g:GetVariant() .. " index=" .. i)
                    break
                end
            end
            if button then
                p.Position, p.Velocity = button, Vector.Zero
            end
        end)
        if button then
            exitPosition = button
            buttons = buttons + 1
            mark("button", t)
        else
            roomNumber = roomNumber + 1
            if roomNumber <= #rooms then
                move(rooms[roomNumber], t)
            else
                assert(
                    cartRoom and buttons >= 3,
                    "Mines II did not expose three switches and a cart"
                )
                assert(native.rooms_move(1, cartRoom, 0, -1))
                mark("cart", t)
            end
        end
    elseif step == "button" then
        actor(1, function(p)
            p.Position, p.Velocity = exitPosition, Vector.Zero
        end)
        if t - stepAt > 40 then
            mark("room-wait", t)
        end
    elseif step == "cart" and t - stepAt > 60 then
        actor(1, function(p)
            for _, e in ipairs(Isaac.GetRoomEntities()) do
                if e.Type == 965 and e.Variant == 10 then
                    cartPosition = e.Position
                    break
                end
            end
            assert(cartPosition, "Native empty cart disappeared")
            p.Position, p.Velocity = cartPosition, Vector.Zero
        end)
        mark("cart-wait", t)
    elseif step == "cart-wait" then
        local pos = native.rooms_positions()["1"]
        if pos.dimension ~= 0 or pos.index ~= cartRoom then
            report("CHECKED native minecart entrance index=" .. pos.index)
            visited = {}
            actor(1, function(p)
                beginWalk(p, "shaft-walk", t)
            end)
        else
            actor(1, function(p)
                p.Position, p.Velocity = cartPosition, Vector.Zero
            end)
        end
    elseif step == "shaft-walk" or step == "return-walk" then
        actor(1, function(p)
            if checkWalk(p, t) then
                if step == "shaft-walk" then
                    mark("tunnel", t)
                    report("CHECKED guest direction input after minecart entrance")
                else
                    local count = 0
                    for index, sample in pairs(chaseRooms) do
                        report("CHASE_ROOM index=" .. index .. " motion=" .. sample.motion)
                        assert(
                            sample.motion >= minimumChaseTicks,
                            "Escape room lacked actual Shadow movement: " .. index
                        )
                        count = count + 1
                    end
                    assert(count >= 2 and chaseMotion > 20, "Shadow did not chase across rooms")
                    assert(abyssProbe or checkedTeleport, "Party teleport was not exercised")
                    report("CHECKED chase_rooms=" .. count .. " movement_ticks=" .. chaseMotion)
                    checkpoint.complete = true
                    mark("done", t)
                    report("CHECKED knife piece chase and original floor return with movement")
                end
            end
        end)
    elseif step == "tunnel" then
        actor(1, function(p)
            local room = Game():GetRoom()
            local position = native.rooms_positions()["1"]
            if knife and shadow and position.dimension == 0 and position.index == cartRoom then
                assert(p:HasCollectible(627), "Native shaft return lost knife piece 2")
                beginWalk(p, "return-walk", t)
                return
            end
            if t - stepAt <= tunnelWaitTicks then
                return
            end
            -- The pickup room can still be waking the Shadow when the door
            -- opens. Keep sampling under the room's existing chase deadline.
            if knife and position.dimension == 1 then
                local sample = assert(chaseRooms[position.index])
                if sample.motion < minimumChaseTicks then
                    if t - stepAt == tunnelWaitTicks + 1 then
                        report("CHASE_WAIT index=" .. position.index .. " motion=" .. sample.motion)
                    end
                    return
                end
            end
            for _, e in ipairs(Isaac.GetRoomEntities()) do
                if e.Type == 5 and e.Variant == 100 and e.SubType == 627 then
                    e:ToPickup().Wait = 0
                    p.Position, p.Velocity = e.Position, Vector.Zero
                    mark("knife-wait", t)
                    report("NATIVE_KNIFE_PICKUP")
                    return
                end
                if e:GetSprite():GetFilename():lower():find("shadow", 1, true) then
                    shadow = true
                    report("NATIVE_SHADOW type=" .. e.Type)
                end
            end
            visited[room:GetDecorationSeed()] = true
            for slot = 0, 7 do
                local door = room:GetDoor(slot)
                if door and door:IsOpen() then
                    local desc = Game():GetLevel():GetRoomByIdx(door.TargetRoomIndex, -1)
                    if desc and desc.Data and not visited[desc.DecorationSeed] then
                        Game():StartRoomTransition(door.TargetRoomIndex, door.Direction, 0, p, -1)
                        stepAt = t
                        report("NATIVE_TUNNEL_DOOR index=" .. door.TargetRoomIndex)
                        return
                    end
                end
            end
        end)
    elseif step == "knife-wait" then
        local acquired, escaping = false, false
        actor(1, function(p)
            acquired = p:HasCollectible(627)
            escaping = Game():GetLevel():GetStateFlag(escapeFlag)
            if (t - stepAt) % 60 == 1 then
                for _, e in ipairs(Isaac.GetRoomEntities()) do
                    if e.Type == 867 then
                        report(
                            "KNIFE_TRIGGER state="
                                .. e:ToNPC().State
                                .. " animation="
                                .. e:GetSprite():GetAnimation()
                                .. " acquired="
                                .. tostring(acquired)
                                .. " escape="
                                .. tostring(escaping)
                        )
                    end
                end
            end
            if t - stepAt > 180 then
                assert(acquired, "Native knife collision did not grant piece 2")
            end
            assert(t - stepAt < 600, "Mother's Shadow never started the native escape")
        end)
        -- Native collectible pickup grants the item after its lift animation.
        -- The original Shadow also waits for every scoped pickup queue and
        -- its wake-up animation before changing the escape rooms.
        if acquired and escaping then
            knife = true
            visited = {}
            mark("tunnel", t)
            report("CHECKED native knife piece 2 acquired")
        end
    end
    if checkpoint.complete and abyssProbe then
        abyssProbe.returned()
    end
end
local gate = native.net_gate
native.net_gate = function(capture, before, collect, restore, present, beginFloor)
    local inputTick = 0
    return gate(
        function()
            local values = {}
            local walk = false
            if not host and route == "knife" and native.rooms_ready() then
                local position = native.rooms_positions()["1"]
                local head = native.rooms_heads()["1"]
                walk = position
                    and (
                        position.dimension == 1
                        or head and Isaac.GetPlayer(head):HasCollectible(627)
                    )
            end
            local direction = ({ 0, 2, 1, 3 })[math.floor(inputTick / 12) % 4 + 1]
            local use = not host
                and route == "poop"
                and (inputTick == 120 or inputTick == 320 or inputTick == 520)
            for action = 0, testInput.actionCount - 1 do
                values[action] = (
                    use and action == ButtonAction.ACTION_PILLCARD
                    or walk and action == direction
                    or not host and route == "poop" and action == 5 and inputTick % 200 > 140
                )
                        and testInput.maxValue
                    or 0
            end
            local triggered = use and 1 << ButtonAction.ACTION_PILLCARD or 0
            inputTick = inputTick + 1
            return testInput.encode({ values = values, triggered = triggered })
        end,
        function(t, n, bytes)
            before(t, n, bytes)
            if not native.rooms_ready() then
                return
            end
            protect()
            if route == "poop" then
                poop(t)
            elseif route == "hush" then
                hush(t)
            else
                mines(t)
            end
        end,
        collect,
        function(bytes, t, ack, betweenUpdates, stable)
            if restore(bytes, t, ack, betweenUpdates, stable) == false then
                return false
            end
            snapshots = snapshots + 1
            if abyssProbe then
                abyssProbe.replica(t)
            end
            local value = _IsaacLanState.decode(bytes, stable)
            if route == "poop" then
                for _, a in ipairs(value[9]) do
                    if a[4][1] == 25 then
                        local p = Isaac.GetPlayer(a[1])
                        local mana = string.unpack(">I4", a[7])
                        assert(p:GetPoopMana() == mana, "Replica poop mana differs")
                        for i = 0, 5 do
                            assert(p:GetPoopSpell(i) == a[7]:byte(5 + i), "Replica queue differs")
                        end
                    end
                end
                if value[4] == 3 and t > 800 then
                    observed.complete = true
                end
            elseif route == "hush" then
                if value[4] ~= 9 and t > 300 then
                    observed.complete = true
                end
            else
                local p = Isaac.GetPlayer(assert(native.rooms_heads()["1"]))
                local position = native.rooms_positions()["1"]
                if position.dimension == 1 and route == "knife" then
                    assert(roomShadows() <= 1, "Replica escape view duplicated Mother's Shadow")
                end
                local name = position.dimension == 1 and "shaft"
                    or p:HasCollectible(627) and "return"
                if name then
                    local walk = observed[name]
                    if not walk then
                        walk = {
                            origin = p.Position,
                            previous = p.Position,
                            start = t,
                            distance = 0,
                            motion = 0,
                        }
                        observed[name] = walk
                    end
                    walk.distance = math.max(walk.distance, (p.Position - walk.origin):Length())
                    local delta = (p.Position - walk.previous):Length()
                    if p:IsExtraAnimationFinished() and delta > 0.01 and delta < 40 then
                        walk.motion = walk.motion + 1
                    end
                    walk.previous = p.Position
                    if t - walk.start > 90 and not walk.checked then
                        assert(
                            p.ControlsEnabled
                                and p:AreControlsEnabled()
                                and p:IsExtraAnimationFinished(),
                            "Replica minecart controls remain disabled: " .. name
                        )
                        assert(
                            walk.distance > 10 and walk.motion > 5,
                            "Replica missed authoritative input movement: " .. name
                        )
                        walk.checked = true
                        report("CHECKED replica " .. name .. " movement distance=" .. walk.distance)
                    end
                end
                if p:HasCollectible(627) and position.dimension == 0 and position.index >= 0 then
                    observed.complete = observed.shaft
                        and observed.shaft.checked
                        and observed["return"]
                        and observed["return"].checked
                end
            end
        end,
        present,
        beginFloor
    )
end

-- Explicit test-only lifecycle consumed by both suite coordinators.
return {
    done = function()
        return finished
    end,
}
