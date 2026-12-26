-- One native session for exit protection, arrivals, buttons, timed spikes and
-- projectile avoidance. Fixtures arrange the world; LANBOT supplies all input.
local native = assert(_IsaacLan)
local host, port = _IsaacLanTest.host, _IsaacLanTest.port
local baseFrame = _IsaacLanFrame
local renders, linked, chosen, done = 0, false, false, false
local ownerSeed
local origin, center, selectedDoor, arrivedRoom, damage = nil, nil, nil, nil, 0
local baseline, exitPosition, minimumExit, spikeDamage, dodgeDamage, spikes, timedPlate
local spikeTransitions, spikeState, occupant = 0, nil, nil
local poop, tears, poopTears = nil, 0, 0
local obstacleAt, firstObstacleShot, fire = nil, nil, nil
local fireDamage
local plates, spawned, results = {}, {}, {}
local targetStart, targetDuration = 2650, 240
local target, targetOrigin, targetHits, targetShots, targetSpeed
local weaponTrials = {
    { name = "brimstone", item = CollectibleType.COLLECTIBLE_BRIMSTONE },
    { name = "tech-x", item = CollectibleType.COLLECTIBLE_TECH_X },
    { name = "knife", item = CollectibleType.COLLECTIBLE_MOMS_KNIFE },
}
local weaponStart, weaponTicks = targetStart + targetDuration + 10, 180
local weaponInterval = weaponTicks + 30 -- Let the previous weapon finish releasing.
local weaponEnd = weaponStart + #weaponTrials * weaponInterval
local fullyCharged, cycles, firstRelease
local bossEnd = weaponEnd + 240
local boss, bossShots
local stoneyStart = bossEnd + 10
local stoneyEnd, passageEnd = stoneyStart + 110, stoneyStart + 320
local guestActive, seenHead, stone, guestStopped
local followStart, followEnd = passageEnd + 20, passageEnd + 120
local shopHeart, nearestShop
local bridge = assert(_IsaacLanModules["api/public"])
local trace = host and io and assert(io.open("./lan-test-digest-lanbot.csv", "w"))
if trace then
    trace:write("time_ms,tick,room,x,y,health,damage\n")
end
local function report(value)
    Isaac.DebugString("LAN_NETWORK " .. value)
end
local function command(value)
    local output = Isaac.ConsoleOutput
    if value == "status" then
        Isaac.ConsoleOutput = function(message)
            report((message:gsub("\n", "")))
            output(message)
        end
    end
    local ok, err = pcall(_IsaacLanBotCommand, value)
    Isaac.ConsoleOutput = output
    assert(ok, err)
end
local function check(name, passed, detail)
    results[#results + 1] = { name = name, passed = passed, detail = detail }
    report("LANBOT_CASE " .. name .. " passed=" .. tostring(passed) .. " " .. detail)
end
local function health(player)
    return player:GetHearts() + player:GetSoulHearts()
end
local function clean()
    command("off")
    local room = Game():GetRoom()
    for _, index in ipairs(spawned) do
        room:RemoveGridEntity(index, 0, false)
    end
    spawned = {}
    for _, e in ipairs(Isaac.GetRoomEntities()) do
        if e.Type ~= EntityType.ENTITY_PLAYER then
            e:Remove()
        end
    end
    room:SetClear(true)
end
local function grid(position, kind)
    local room = Game():GetRoom()
    local index = room:GetGridIndex(position)
    room:RemoveGridEntity(index, 0, false)
    assert(room:SpawnGridEntity(index, kind, 0, 1234 + index, 0))
    spawned[#spawned + 1] = index
    return room:GetGridEntity(index)
end
local function heart(position)
    local pickup = Isaac.Spawn(
        EntityType.ENTITY_PICKUP,
        PickupVariant.PICKUP_HEART,
        HeartSubType.HEART_SOUL,
        position,
        Vector.Zero,
        nil
    ):ToPickup()
    pickup.Wait = 0
end
local function rockWall(room)
    for index = 0, room:GetGridSize() - 1 do
        local position = room:GetGridPosition(index)
        if
            math.abs(position.X - center.X) < 1
            and math.abs(position.Y - center.Y) > 1
            and room:GetGridCollision(index) == GridCollisionClass.COLLISION_NONE
        then
            grid(position, GridEntityType.GRID_ROCK)
        end
    end
end
local function spikeWall(room)
    spikes = grid(center, GridEntityType.GRID_SPIKES_ONOFF)
    rockWall(room)
end
function _IsaacLanFrame()
    renders = renders + 1
    if not linked and renders >= (host and 300 or 360) then
        linked = true
        _IsaacLanCommand(host and "host" or "join", host and port or "127.0.0.1:" .. port)
        report("MENU_READY")
    end
    local s = baseFrame()
    if s.phase == 2 and not chosen then
        chosen = true
        _IsaacLanCommand("choose", "0:1")
    end
    if host and s.phase == 2 and s.players == 2 and s.ready0 == 1 and s.ready1 == 1 then
        _IsaacLanCommand("start", "YV039KQF:0:0:0:0:0")
    end
    native.test_gamepad(0)
    if not host and s.verified >= stoneyStart and not seenHead and bridge.ready() then
        bridge.withView(function()
            local stoney, fly
            for _, e in ipairs(Isaac.GetRoomEntities()) do
                stoney = stoney or e.Type == EntityType.ENTITY_STONEY
                fly = fly or e.Type == EntityType.ENTITY_ATTACKFLY
                seenHead = seenHead or e.Type == EntityType.ENTITY_STONEHEAD
            end
            if stoney and fly and not guestActive then
                guestActive = true
                command("mode hold")
                command("on")
            end
        end)
    end
    if not host and guestActive and s.verified >= passageEnd and not guestStopped then
        command("off")
        guestStopped = true
    end
    if s.verified >= followEnd + 20 and not done then
        done = true
        command("off")
        if trace then
            trace:flush()
            trace:close()
            local file = assert(io.open("./lan-test-digest-lanbot.txt", "w"))
            for _, result in ipairs(results) do
                file:write(
                    result.name,
                    " passed=",
                    tostring(result.passed),
                    " ",
                    result.detail,
                    "\n"
                )
            end
            file:close()
        end
        local passed = not host or #results == 16 + #weaponTrials
        if host then
            for _, result in ipairs(results) do
                passed = passed and result.passed
            end
        else
            assert(guestActive and seenHead, "Guest did not observe both stone fixtures")
        end
        assert(passed, "LANBOT behavior checks failed; inspect LANBOT_CASE records")
        report("PASS lanbot behavior suite")
    end
    return s
end
local owner = { Name = "LANBOT damage observer" }
-- Only the target path is scripted. Shooting, tear flights and collisions
-- must all be native. Ignore damage from sources other than this bot's tears.
Isaac.AddCallback(owner, ModCallbacks.MC_PRE_NPC_UPDATE, function(_, npc)
    if target and npc.InitSeed == target.InitSeed then
        return true
    end
end, EntityType.ENTITY_ATTACKFLY)
local damageCallback = function(_, e, _, _, source)
    if target and e.InitSeed == target.InitSeed and source.Type == EntityType.ENTITY_TEAR then
        local tear = source.Entity
        local player = tear and tear.SpawnerEntity and tear.SpawnerEntity:ToPlayer()
        if player and player.InitSeed == ownerSeed then
            targetHits = targetHits + 1
        end
    end
    if host and e:ToPlayer() and e.InitSeed == ownerSeed then
        damage = damage + 1
    end
end
Isaac.AddCallback(owner, ModCallbacks.MC_ENTITY_TAKE_DMG, damageCallback)
local tearCallback = function(_, tear)
    local player = tear.SpawnerEntity and tear.SpawnerEntity:ToPlayer()
    if host and player and player.InitSeed == ownerSeed then
        tears = tears + 1
        if target then
            targetSpeed = targetSpeed or tear.Velocity:Length()
        end
        if obstacleAt and not firstObstacleShot then
            firstObstacleShot = Game():GetFrameCount() - obstacleAt
        end
    end
end
Isaac.AddCallback(owner, ModCallbacks.MC_POST_FIRE_TEAR, tearCallback)

local gate = native.net_gate
native.net_gate = function(capture, before, collect, restore, present, beginFloor)
    return gate(capture, function(t, n, b)
        before(t, n, b)
        if not host or done then
            return
        end
        local room, player = Game():GetRoom(), Isaac.GetPlayer(native.rooms_heads()["0"])
        if trace then
            trace:write(
                string.format(
                    "%.3f,%d,%d,%.3f,%.3f,%d,%d\n",
                    Isaac.GetTime(),
                    t,
                    Game():GetLevel():GetCurrentRoomIndex(),
                    player.Position.X,
                    player.Position.Y,
                    health(player),
                    damage
                )
            )
        end
        if t == 0 then
            ownerSeed = player.InitSeed
            clean()
            origin, center = Game():GetLevel():GetCurrentRoomIndex(), room:GetCenterPos()
            for index = 0, room:GetGridSize() - 1 do
                local value = room:GetGridEntity(index)
                if
                    value
                    and value:GetType() ~= GridEntityType.GRID_WALL
                    and value:GetType() ~= GridEntityType.GRID_DOOR
                then
                    room:RemoveGridEntity(index, 0, false)
                end
            end
        elseif t == 30 then
            clean()
            player.Position, player.Velocity = center - Vector(120, 0), Vector.Zero
            baseline, minimumExit = health(player), math.huge
            exitPosition = grid(center, GridEntityType.GRID_TRAPDOOR).Position
            heart(center + Vector(120, 0))
            command("mode hold")
            command("on")
        elseif t > 30 and t < 240 then
            minimumExit = math.min(minimumExit, player.Position:Distance(exitPosition))
        elseif t == 240 then
            check(
                "exit-pickup",
                health(player) > baseline
                    and minimumExit >= 24
                    and Game():GetLevel():GetCurrentRoomIndex() == origin,
                "health=" .. health(player) .. " minimum_exit=" .. minimumExit
            )
            clean()
        elseif t == 260 then
            for slot = 0, 7 do
                local door = room:GetDoor(slot)
                if door and door:IsOpen() then
                    selectedDoor = door
                    break
                end
            end
            assert(selectedDoor, "No doorway in LANBOT sandbox")
            local outward = ({ Vector(-1, 0), Vector(0, -1), Vector(1, 0), Vector(0, 1) })[selectedDoor.Slot % 4 + 1]
            player.Position, player.Velocity = selectedDoor.Position - outward * 28, outward * 2
            command("mode hold")
            command("on")
        elseif t == 350 then
            local distance = player.Position:Distance(selectedDoor.Position)
            check(
                "arrival",
                Game():GetLevel():GetCurrentRoomIndex() == origin and distance >= 60,
                "door_distance=" .. distance
            )
            clean()
        elseif t == 370 then
            player.Position, player.Velocity = center - Vector(120, 0), Vector.Zero
            plates = {
                grid(center, GridEntityType.GRID_PRESSURE_PLATE),
                grid(center + Vector(80, 80), GridEntityType.GRID_PRESSURE_PLATE),
            }
            room:SetClear(false)
            for slot = 0, 7 do
                local door = room:GetDoor(slot)
                if door then
                    door:Close(true)
                end
            end
            command("mode explore")
            command("on")
        elseif t > 370 and t < 610 and plates[1].State == 3 and plates[2].State == 3 then
            command("pause") -- Isolate the next fixture after the puzzle succeeds.
        elseif t == 610 then
            check(
                "buttons",
                plates[1].State == 3 and plates[2].State == 3,
                "states=" .. plates[1].State .. "," .. plates[2].State
            )
            clean()
        elseif t == 630 then
            player.Position, player.Velocity = center - Vector(120, 0), Vector.Zero
            baseline, spikeDamage = health(player), damage
            spikeWall(room)
            -- A wall with one gap forces actual timed crossing instead of a detour.
            heart(center + Vector(120, 0))
            command("mode hold")
            command("on")
        elseif t == 800 then
            check(
                "cleared-spikes",
                health(player) > baseline and damage == spikeDamage,
                "health=" .. health(player) .. " damage=" .. (damage - spikeDamage)
            )
            clean()
        elseif t == 810 then
            player.Position, player.Velocity = center - Vector(120, 0), Vector.Zero
            spikeDamage = damage
            local level = Game():GetLevel()
            local location = native.rooms_positions()["0"]
            -- GetCurrentRoomDesc and the room array expose const proxies.
            -- Use the same writable lookup as the production world adapter.
            local descriptor = level:GetRoomByIdx(location.index, location.dimension)
            -- Earlier button fixtures set this persistent flag, which keeps
            -- retracting spikes disabled independently of Room:IsClear().
            descriptor.Flags = descriptor.Flags & ~RoomDescriptor.FLAG_PRESSURE_PLATES_TRIGGERED
            -- Keep the room genuinely uncleared: an empty starting room is
            -- cleared again by the game even after Room:SetClear(false).
            occupant = Isaac.Spawn(
                EntityType.ENTITY_HOST,
                0,
                0,
                center - Vector(120, 160),
                Vector.Zero,
                nil
            )
                :ToNPC()
            occupant.State = NpcState.STATE_IDLE
            occupant:GetSprite():Play("Idle", true)
            occupant:AddFreeze(EntityRef(player), 60)
            occupant:AddEntityFlags(EntityFlag.FLAG_NO_TARGET)
            room:SetClear(false)
            spikeWall(room)
            -- Runtime grid spawns default to a disabled timer. Start one
            -- countdown; subsequent state changes must come from the game.
            spikes.State, spikes:ToSpikes().Timeout = 0, 30
            spikeTransitions, spikeState = 0, spikes.State
            timedPlate = grid(center + Vector(120, 0), GridEntityType.GRID_PRESSURE_PLATE)
            for slot = 0, 7 do
                local door = room:GetDoor(slot)
                if door then
                    door:Close(true)
                end
            end
            command("mode explore")
            command("on")
        elseif t > 810 and t < 1180 then
            -- Refresh the status duration: setting FLAG_FREEZE alone expires
            -- immediately, and the Host can remove NO_TARGET when opening.
            occupant:AddFreeze(EntityRef(player), 60)
            occupant:AddEntityFlags(EntityFlag.FLAG_NO_TARGET)
            if spikes.State ~= spikeState then
                spikeTransitions, spikeState = spikeTransitions + 1, spikes.State
            end
            if timedPlate.State == 3 then
                command("pause")
            elseif t % 30 == 0 then
                report(
                    "LANBOT_SPIKES tick="
                        .. t
                        .. " room_tick="
                        .. room:GetFrameCount()
                        .. " state="
                        .. spikes.State
                        .. " timeout="
                        .. spikes:ToSpikes().Timeout
                        .. " clear="
                        .. tostring(room:IsClear())
                )
                command("status")
            end
        elseif t == 1180 then
            check(
                "timed-spikes",
                timedPlate.State == 3 and damage == spikeDamage and spikeTransitions >= 3,
                "plate="
                    .. timedPlate.State
                    .. " damage="
                    .. (damage - spikeDamage)
                    .. " transitions="
                    .. spikeTransitions
            )
            clean()
        elseif t == 1190 then
            player.Position, player.Velocity = center, Vector.Zero
            dodgeDamage = damage
            command("mode hold")
            command("on")
        elseif t == 1210 then
            for _, direction in ipairs({ Vector(1, 0), Vector(0, 1) }) do
                local projectile = Isaac.Spawn(
                    EntityType.ENTITY_PROJECTILE,
                    0,
                    0,
                    center + direction * 180,
                    -direction * 5,
                    nil
                ):ToProjectile()
                projectile.Height, projectile.FallingSpeed, projectile.FallingAccel = -5, 0, 0
            end
        elseif t == 1290 then
            check(
                "crossing-projectiles",
                damage == dodgeDamage,
                "damage=" .. (damage - dodgeDamage)
            )
            clean()
        elseif t == 1300 then
            origin = Game():GetLevel():GetCurrentRoomIndex()
            command("mode explore")
            command("on")
        elseif t > 1300 and t < 1490 then
            local index = Game():GetLevel():GetCurrentRoomIndex()
            if index ~= origin and not arrivedRoom then
                arrivedRoom = index
                clean()
                command("mode hold")
                command("on")
            end
        elseif t == 1490 then
            local minimumDoor = math.huge
            for slot = 0, 7 do
                local door = room:GetDoor(slot)
                if door then
                    minimumDoor = math.min(minimumDoor, player.Position:Distance(door.Position))
                end
            end
            check(
                "door-transfer",
                arrivedRoom ~= nil
                    and Game():GetLevel():GetCurrentRoomIndex() == arrivedRoom
                    and minimumDoor >= 60,
                "arrived=" .. tostring(arrivedRoom) .. " minimum_door=" .. minimumDoor
            )
            clean()
            center, origin = room:GetCenterPos(), Game():GetLevel():GetCurrentRoomIndex()
            for index = 0, room:GetGridSize() - 1 do
                local value = room:GetGridEntity(index)
                if
                    value
                    and value:GetType() ~= GridEntityType.GRID_WALL
                    and value:GetType() ~= GridEntityType.GRID_DOOR
                then
                    room:RemoveGridEntity(index, 0, false)
                end
            end
        elseif t == 1510 then
            -- Let queued removals from the newly entered room settle before
            -- spawning the wall; otherwise they can remove the replacement.
            player.Position, player.Velocity = center - Vector(120, 0), Vector.Zero
            baseline, poopTears = health(player), tears
            obstacleAt, firstObstacleShot = Game():GetFrameCount(), nil
            -- A single breakable gap: the bot must shoot it normally before
            -- collecting the heart. Rocks cannot be crossed or torn down.
            poop = grid(center, GridEntityType.GRID_POOP)
            rockWall(room)
            heart(center + Vector(120, 0))
            command("mode hold")
            command("on")
        elseif t == 1530 or t == 1590 then
            local index = room:GetGridIndex(center)
            local actual = room:GetGridEntity(index)
            local clear, hit = room:CheckLine(player.Position, center, 3, 0, false, false)
            report(
                "LANBOT_POOP tick="
                    .. t
                    .. " grid="
                    .. (actual and actual:GetType() or -1)
                    .. " state="
                    .. (actual and actual.State or -1)
                    .. " collision="
                    .. room:GetGridCollision(index)
                    .. " x="
                    .. player.Position.X
                    .. " y="
                    .. player.Position.Y
                    .. " shot_clear="
                    .. tostring(clear)
                    .. " first_hit="
                    .. (hit and room:GetGridIndex(hit) or -1)
                    .. " target_index="
                    .. index
                    .. " hit_x="
                    .. (hit and hit.X or -1)
                    .. " hit_y="
                    .. (hit and hit.Y or -1)
            )
            command("status")
        elseif t == 1810 then
            check(
                "poop-obstacle",
                poop.State >= 1000
                    and tears > poopTears
                    and firstObstacleShot
                    and firstObstacleShot <= 10
                    and health(player) > baseline
                    and Game():GetLevel():GetCurrentRoomIndex() == origin,
                "state="
                    .. poop.State
                    .. " tears="
                    .. (tears - poopTears)
                    .. " health="
                    .. health(player)
                    .. " shot_delay_frames="
                    .. (firstObstacleShot or -1)
            )
            obstacleAt = nil
            clean()
        elseif t == 1840 or t == 2110 then
            player.Position, player.Velocity = center - Vector(120, 0), Vector.Zero
            baseline, poopTears = health(player), tears
            obstacleAt, firstObstacleShot = Game():GetFrameCount(), nil
            fireDamage = damage
            rockWall(room)
            fire = Isaac.Spawn(
                EntityType.ENTITY_FIREPLACE,
                t == 1840 and 0 or 1,
                0,
                center,
                Vector.Zero,
                nil
            )
                :ToNPC()
            heart(center + Vector(120, 0))
            command("mode hold")
            command("on")
        elseif t == 2080 or t == 2350 then
            check(
                t == 2080 and "brown-fire-obstacle" or "red-fire-obstacle",
                (fire:IsDead() or fire.HitPoints <= 1)
                    and tears > poopTears
                    and health(player) > baseline
                    and damage == fireDamage
                    and Game():GetLevel():GetCurrentRoomIndex() == origin,
                "hp="
                    .. fire.HitPoints
                    .. " tears="
                    .. (tears - poopTears)
                    .. " health="
                    .. health(player)
                    .. " shot_delay_frames="
                    .. (firstObstacleShot or -1)
                    .. " damage="
                    .. (damage - fireDamage)
            )
            obstacleAt = nil
            clean()
        elseif t == 2370 then
            local positions = native.rooms_positions()
            assert(positions["0"].index ~= positions["1"].index, "Expected split party")
            command("mode follow")
            command("on")
        elseif t == 2640 then
            local positions = native.rooms_positions()
            local together = positions["0"].index == positions["1"].index
                and positions["0"].dimension == positions["1"].dimension
            local leader = Isaac.GetPlayer(native.rooms_heads()["1"])
            local distance = player.Position:Distance(leader.Position)
            check(
                "follow-party",
                together and distance <= 150,
                "together=" .. tostring(together) .. " distance=" .. distance
            )
            command("off")
        elseif t == targetStart then
            clean()
            local mid = room:GetCenterPos()
            player.Position, player.Velocity = mid - Vector(100, 0), Vector.Zero
            targetOrigin = mid + Vector(90, 0)
            target = Isaac.Spawn(
                EntityType.ENTITY_ATTACKFLY,
                0,
                0,
                targetOrigin - Vector(0, 80),
                Vector(0, 2),
                nil
            )
            target.MaxHitPoints, target.HitPoints = 1000, 1000
            targetShots, targetHits = tears, 0
            room:SetClear(false)
            command("mode hold")
            command("on")
        elseif t > targetStart and t < targetStart + targetDuration then
            -- Travel 160 units across the firing lane and reverse every 80 ticks.
            local leg = (t - targetStart) % 160
            target.Position = targetOrigin + Vector(0, 80 - 2 * math.abs(leg - 80))
            target.Velocity = Vector(0, leg < 80 and 2 or -2)
        elseif t == targetStart + targetDuration then
            check(
                "moving-target",
                targetHits > 0 and tears > targetShots and target.HitPoints < target.MaxHitPoints,
                ("shots=%d hits=%d launch_speed=%.2f"):format(
                    tears - targetShots,
                    targetHits,
                    targetSpeed or 0
                )
            )
            target = nil
            clean()
        elseif t >= weaponStart and t < weaponEnd then
            local elapsed = t - weaponStart
            local trial = weaponTrials[1 + elapsed // weaponInterval]
            local tick = elapsed % weaponInterval
            if tick == 0 then
                clean()
                fullyCharged, cycles, firstRelease = false, 0, nil
                local mid = room:GetCenterPos()
                player.Position, player.Velocity = mid - Vector(100, 0), Vector.Zero
                player:AddCollectible(trial.item, 0, false)
                target = Isaac.Spawn(
                    EntityType.ENTITY_ATTACKFLY,
                    0,
                    0,
                    mid + Vector(90, 0),
                    Vector.Zero,
                    nil
                )
                target.MaxHitPoints, target.HitPoints = 1000, 1000
                room:SetClear(false)
                command("on")
            elseif tick == weaponTicks - 1 then
                local loss = target.MaxHitPoints - target.HitPoints
                check(
                    trial.name,
                    loss > 0 and cycles >= 2,
                    ("full_releases=%d first_release=%d damage=%.1f"):format(
                        cycles,
                        firstRelease or -1,
                        loss
                    )
                )
                target = nil
                player:RemoveCollectible(trial.item)
                clean()
            elseif tick < weaponTicks then
                local pose = _IsaacLanModules["sync/weapon_pose"]
                local w = pose.read(assert(native.actor_pose(player:GetSprite())))[pose.primarySlot]
                if w and w.chargeLimit > 0 then
                    if w.charge >= w.chargeLimit then
                        fullyCharged = true
                    elseif fullyCharged then
                        firstRelease = firstRelease or tick
                        cycles = cycles + 1
                        fullyCharged = false
                    end
                end
            end
        elseif t == weaponEnd then
            clean()
            local mid = room:GetCenterPos()
            player.Position, player.Velocity = mid - Vector(130, 0), Vector.Zero
            boss =
                Isaac.Spawn(EntityType.ENTITY_MONSTRO, 0, 0, mid + Vector(110, 0), Vector.Zero, nil)
            boss.MaxHitPoints, boss.HitPoints = 1000, 1000
            bossShots = tears
            room:SetClear(false)
            command("on")
        elseif t == bossEnd then
            local loss = boss.MaxHitPoints - boss.HitPoints
            check(
                "boss",
                boss:IsBoss() and tears > bossShots and loss > 0,
                "shots=" .. (tears - bossShots) .. " damage=" .. loss
            )
            clean()
        elseif t == stoneyStart then
            -- The guest must hit the fly before a stalled lock can expire.
            -- A closer Stoney occupies the other firing axis.
            local mid, guest = room:GetCenterPos(), Isaac.GetPlayer(native.rooms_heads()["1"])
            ownerSeed = guest.InitSeed
            player.Position, player.Velocity = mid - Vector(180, 80), Vector.Zero
            guest.Position, guest.Velocity = mid, Vector.Zero
            stone =
                Isaac.Spawn(EntityType.ENTITY_STONEY, 0, 0, mid - Vector(0, 80), Vector.Zero, nil)
            target = Isaac.Spawn(
                EntityType.ENTITY_ATTACKFLY,
                0,
                0,
                mid + Vector(180, 0),
                Vector.Zero,
                nil
            )
            target.MaxHitPoints, target.HitPoints = 1000, 1000
            targetShots, targetHits = tears, 0
            room:SetClear(false)
        elseif t > stoneyStart and t < stoneyEnd then
            stone.Position, stone.Velocity = room:GetCenterPos() - Vector(0, 80), Vector.Zero
        elseif t == stoneyEnd then
            check(
                "guest-stoney",
                stone:Exists() and targetHits > 0 and target.HitPoints < target.MaxHitPoints,
                ("shots=%d hits=%d"):format(tears - targetShots, targetHits)
            )
            target = nil
            clean()
        elseif t == stoneyEnd + 10 then
            local mid, guest = room:GetCenterPos(), Isaac.GetPlayer(native.rooms_heads()["1"])
            guest.Position, guest.Velocity = mid + Vector(140, 0), Vector.Zero
            baseline = health(guest)
            stone = Isaac.Spawn(EntityType.ENTITY_STONEHEAD, 0, 0, mid, Vector.Zero, nil)
            room:SetClear(true)
            heart(mid - Vector(140, 0))
        elseif t == passageEnd then
            local guest = Isaac.GetPlayer(native.rooms_heads()["1"])
            check(
                "guest-stonehead",
                room:IsClear()
                    and stone:Exists()
                    and health(guest) > baseline
                    and guest.Position.X < room:GetCenterPos().X,
                ("health=%d x=%.1f"):format(health(guest), guest.Position.X)
            )
            clean()
        elseif t == followStart then
            local leader = Isaac.GetPlayer(native.rooms_heads()["1"])
            local mid = room:GetCenterPos()
            player.Position, player.Velocity = mid - Vector(120, 0), Vector.Zero
            leader.Position, leader.Velocity = mid + Vector(120, 0), Vector.Zero
            shopHeart = Isaac.Spawn(
                EntityType.ENTITY_PICKUP,
                PickupVariant.PICKUP_HEART,
                HeartSubType.HEART_SOUL,
                leader.Position,
                Vector.Zero,
                nil
            ):ToPickup()
            shopHeart.ShopItemId, shopHeart.AutoUpdatePrice, shopHeart.Price = 3, false, 15
            nearestShop = math.huge
            command("mode follow")
            command("on")
        elseif t > followStart and t <= followEnd then
            if shopHeart:Exists() then
                nearestShop = math.min(nearestShop, player.Position:Distance(shopHeart.Position))
            end
            if t == followEnd then
                local leader = Isaac.GetPlayer(native.rooms_heads()["1"])
                local gap = player.Position:Distance(leader.Position)
                check(
                    "follow-shop",
                    shopHeart:Exists()
                        and shopHeart.Price > 0
                        and leader.Position:Distance(shopHeart.Position) < 40
                        and gap < 125
                        and nearestShop > 26,
                    ("distance=%.1f nearest=%.1f"):format(gap, nearestShop)
                )
                clean()
            end
        end
    end, collect, restore, present, beginFloor)
end

-- Explicit test-only lifecycle consumed by both suite coordinators.
return {
    done = function()
        return done
    end,
    cleanup = function()
        command("off")
    end,
}
