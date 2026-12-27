return function(
    native,
    bridge,
    nav,
    terrain,
    items,
    actorPose,
    networkStatus,
    weaponPose,
    royale,
    gridState
)
    local observe = {}
    terrain = terrain()
    local observedTick, observedAt
    local contactWorld, contactRoom, contactSpeeds = nil, nil, {}
    local claimWorld, claimRoom, claims = nil, nil, {}
    local rewardStarted
    local roomClaimTicks, greedClaimTicks = 120, 600
    local outward = { { -1, 0 }, { 0, -1 }, { 1, 0 }, { 0, 1 } }
    local maxDangers, threatHorizon = 64, 1 / 3
    local meleeReach, baseTearSpeed = 72, 300
    local unsafeBombItems = {
        CollectibleType.COLLECTIBLE_ROCKET_IN_A_JAR,
        CollectibleType.COLLECTIBLE_BOMBER_BOY,
        CollectibleType.COLLECTIBLE_SCATTER_BOMBS,
        CollectibleType.COLLECTIBLE_BRIMSTONE_BOMBS,
        CollectibleType.COLLECTIBLE_REMOTE_DETONATOR,
        CollectibleType.COLLECTIBLE_MR_MEGA,
        CollectibleType.COLLECTIBLE_BOBS_CURSE,
        CollectibleType.COLLECTIBLE_NANCY_BOMBS,
        CollectibleType.COLLECTIBLE_FAST_BOMBS,
        CollectibleType.COLLECTIBLE_HOT_BOMBS,
    }
    local chargeWeapons = {
        WeaponType.WEAPON_BRIMSTONE,
        WeaponType.WEAPON_KNIFE,
        WeaponType.WEAPON_TECH_X,
    }
    local framesPerTick, fallbackCycles, minimumHold = 2, 3, 30
    local function observeWeapon(p, player, authority, bytes)
        for _, kind in ipairs(chargeWeapons) do
            if player:HasWeaponType(kind) then
                p.weapon = kind
                break
            end
        end
        if p.weapon and weaponPose then
            if authority == 1 and native.actor_pose then
                bytes = native.actor_pose(player:GetSprite())
            end
            local weapon = bytes and weaponPose.read(bytes)[weaponPose.primarySlot]
            if
                weapon
                and weapon.kind == p.weapon
                and weapon.chargeLimit > 0
                and weapon.charge >= 0
            then
                -- Native charge counts 30 Hz updates. LANBot uses 60 Hz frame numbers.
                p.charge = math.ceil(weapon.chargeLimit) * framesPerTick
                p.chargeProgress = math.min(1, weapon.charge / weapon.chargeLimit)
                return
            end
        end
        if p.weapon or player:HasCollectible(CollectibleType.COLLECTIBLE_CHOCOLATE_MILK) then
            local estimate = (player.MaxFireDelay + 1) * fallbackCycles * framesPerTick
            p.charge = math.max(minimumHold, math.ceil(estimate))
        elseif
            player:HasWeaponType(WeaponType.WEAPON_BONE)
            or player:HasWeaponType(WeaponType.WEAPON_SPIRIT_SWORD)
        then
            p.melee, p.range, p.homing = true, math.min(meleeReach, p.range), false
        elseif
            not p.homing
            and player:HasWeaponType(WeaponType.WEAPON_TEARS)
            and player.ShotSpeed > 0
        then
            p.tearSpeed = player.ShotSpeed * baseTearSpeed
        end
    end
    local function closestApproach(p, danger, age, horizon)
        if danger.bx then
            return nav.segmentDistance(p.x, p.y, danger.x, danger.y, danger.bx, danger.by)
        end
        local vx, vy = danger.vx or 0, danger.vy or 0
        local x, y = danger.x + vx * age, danger.y + vy * age
        local endX, endY = x + vx * horizon, y + vy * horizon
        return math.min(
            nav.segmentDistance(p.x, p.y, x, y, endX, endY),
            nav.segmentDistance(p.x, p.y, x, y, endX - p.vx * horizon, endY - p.vy * horizon)
        )
    end
    local function trimDangers(obs)
        local dangers = obs.dangers
        if #dangers <= maxDangers then
            return
        end
        -- A fast receding projectile must not crowd out an approaching one.
        -- Rank once, considering both a stopped player and continued motion.
        for i, danger in ipairs(dangers) do
            -- Projectiles can be shared by observers. Keep ranking local.
            if danger.shared then
                danger = {
                    id = danger.id,
                    x = danger.x,
                    y = danger.y,
                    vx = danger.vx,
                    vy = danger.vy,
                    radius = danger.radius,
                }
                dangers[i] = danger
            end
            danger.clearance = closestApproach(
                obs.actor,
                danger,
                obs.age,
                obs.controlDelay + threatHorizon
            ) - danger.radius
            danger.order = i
        end
        table.sort(dangers, function(a, b)
            if a.clearance == b.clearance then
                return a.order < b.order
            end
            return a.clearance < b.clearance
        end)
        for i = #dangers, maxDangers + 1, -1 do
            dangers[i] = nil
        end
    end
    local function entity(e)
        return {
            id = tostring(e.InitSeed) .. ":" .. e.Type .. ":" .. e.Variant,
            x = e.Position.X,
            y = e.Position.Y,
            vx = e.Velocity.X * 30,
            vy = e.Velocity.Y * 30,
            radius = math.max(4, e.Size),
        }
    end
    local function friendly(e)
        return (e:GetEntityFlags() & (EntityFlag.FLAG_FRIENDLY | EntityFlag.FLAG_CHARM)) ~= 0
            or e.SpawnerType == EntityType.ENTITY_PLAYER
            or e.SpawnerType == EntityType.ENTITY_FAMILIAR
    end
    local function usefulHeart(player, subtype)
        if subtype == HeartSubType.HEART_SOUL or subtype == HeartSubType.HEART_HALF_SOUL then
            return player:CanPickSoulHearts()
        elseif subtype == HeartSubType.HEART_BLENDED then
            return player:CanPickRedHearts() or player:CanPickSoulHearts()
        elseif subtype == HeartSubType.HEART_BLACK then
            return player:CanPickBlackHearts()
        elseif subtype == HeartSubType.HEART_BONE then
            return player:CanPickBoneHearts()
        elseif subtype == HeartSubType.HEART_GOLDEN then
            return player:CanPickGoldenHearts()
        elseif subtype == HeartSubType.HEART_ROTTEN then
            return player:CanPickRottenHearts()
        elseif subtype == HeartSubType.HEART_ETERNAL then
            return true
        end
        return player:CanPickRedHearts()
    end
    local function reserveHeart(p, peers, pickup, subtype)
        if
            p.health > items.criticalHealth and not (p.protectRed and pickup.shield)
            or not pickup.recovery
        then
            return true
        end
        local distance = nav.distance(p, pickup)
        if distance >= items.recoveryRange then
            return true
        end
        for _, peer in ipairs(peers) do
            if
                items.yieldHeart(p, peer, distance, nav.distance(peer, pickup))
                and usefulHeart(peer.player, subtype)
            then
                return true
            end
        end
        return false
    end
    local function recipients(teammates, obs, roomKey)
        local party, represented = {}, 0
        for _, teammate in ipairs(teammates) do
            local bit = 1 << (teammate.owner - 1)
            -- Ordinary exploration can split the party for an entire floor.
            -- Keep the first living body of each seat, as in movement control.
            if obs.greed or (represented & bit) == 0 and roomKey(teammate.room) == obs.room then
                represented = represented | bit
                local peer = teammate.player
                local deficit = math.max(0, peer:GetEffectiveMaxHearts() - peer:GetHearts())
                party[#party + 1] = {
                    id = teammate.id,
                    player = peer,
                    items = peer:GetCollectibleCount(),
                    keys = peer:GetNumKeys(),
                    coins = peer:GetNumCoins(),
                    needsHeal = peer:CanPickRedHearts() and deficit > 0,
                    redDeficit = deficit,
                    available = peer:CanPickupItem(),
                }
            end
        end
        return party
    end
    function observe.read(frame, info, batch)
        if info.ready ~= 1 or not bridge.ready() then
            return nil, "view_not_ready"
        end
        local actors = batch and batch.actors or native.api_actors()
        local localPlayers, roomPlayers, remotePlayers = {}, {}, {}
        local teammates, localActor = {}, nil
        local locations = batch and batch.locations or native.rooms_positions()
        if batch then
            batch.actors, batch.locations = actors, locations
        end
        local position = locations[tostring(info.slot)]
        if not position then
            return nil, "view_not_ready"
        end
        local match
        if royale and royale.active(info) then
            match = royale.read(info, position)
            if not match then
                return nil, "view_not_ready"
            end
        end
        local bots = info.bots or 0
        local lead = batch and batch.lead
        local companion = not match and lead ~= info.slot and (bots & (1 << info.slot)) ~= 0
        local partyReady, humansReady = true, true
        for _, actor in ipairs(actors) do
            local player = Isaac.GetPlayer(actor.index)
            if actor.owner == info.slot + 1 then
                localPlayers[#localPlayers + 1] = player
                roomPlayers[#roomPlayers + 1] = player
            elseif
                (info.connected & (1 << (actor.owner - 1))) ~= 0
                and not player:IsCoopGhost()
                and not player:IsDead()
            then
                local at = locations[tostring(actor.owner - 1)]
                if not at or at.dimension ~= position.dimension then
                    partyReady = false
                    if (bots & (1 << (actor.owner - 1))) == 0 then
                        humansReady = false
                    end
                else
                    remotePlayers[#remotePlayers + 1] =
                        { player = player, index = at.index, owner = actor.owner }
                end
            end
            -- A follower will never collect a pedestal. Reserving Greed
            -- equipment for that seat would block a player using /lanbot.
            local at = locations[tostring(actor.owner - 1)]
            if
                not match
                and not companion
                and (bots & (1 << (actor.owner - 1))) == 0
                and (info.connected & (1 << (actor.owner - 1))) ~= 0
                and at
                and at.dimension == position.dimension
                and not player:IsCoopGhost()
                and not player:IsDead()
            then
                local teammate = {
                    player = player,
                    id = actor.owner .. ":" .. actor.index,
                    owner = actor.owner,
                    room = at.index,
                }
                teammates[#teammates + 1] = teammate
            end
        end
        local player
        for _, candidate in ipairs(localPlayers) do
            if not candidate:IsCoopGhost() and not candidate:IsDead() then
                player = candidate
                break
            end
        end
        if not player then
            return nil, "dead"
        end
        for _, teammate in ipairs(teammates) do
            if teammate.player == player then
                localActor = teammate.id
            end
        end
        local game = Game()
        if
            game:IsPaused()
            or not player.ControlsEnabled
            or not player:AreControlsEnabled()
            or player.ControlsCooldown > 0
        then
            return nil, "interface_or_transition"
        end
        if game.Challenge ~= 0 then
            return nil, "unsupported_run"
        end
        local age = 0
        if info.authority == 0 then
            local tick = info.runId .. ":" .. info.worldEpoch .. ":" .. info.tick
            if tick ~= observedTick then
                observedTick, observedAt = tick, info.nowMs
            end
            age = math.max(0, (info.nowMs - observedAt) / 1000)
            if age > 0.25 then
                return nil, "stale_view"
            end
        end
        local result
        bridge.withView(function()
            local room = game:GetRoom()
            local p = entity(player)
            -- Players integrate movement at 60 Hz; NPC/projectile velocities
            -- belong to the ordinary 30 Hz simulation updates.
            p.vx, p.vy = player.Velocity.X * 60, player.Velocity.Y * 60
            local pose, poseBytes
            if info.authority == 0 and actorPose then
                pose, poseBytes = actorPose(player)
                if not pose then
                    return
                end
                p.x, p.y, p.vx, p.vy = pose.x, pose.y, pose.vx, pose.vy
            end
            p.speed = math.max(0.1, player.MoveSpeed) * 264.705882
            p.keys, p.items = player:GetNumKeys(), player:GetCollectibleCount()
            p.coins, p.bombs = player:GetNumCoins(), player:GetNumBombs()
            local red, shield = player:GetHearts(), player:GetSoulHearts()
            p.redDeficit = math.max(0, player:GetEffectiveMaxHearts() - red)
            p.needsHeal = p.redDeficit > 0 and player:CanPickRedHearts()
            p.health, p.shield = red + shield, shield
            p.protectRed = red > 0
                and shield < items.fullHit
                and not match
                and not game:IsGreedMode()
            p.owner = info.slot + 1
            p.damage = player.Damage
            p.range = math.max(60, math.min(600, player.TearRange))
            p.homing = player:HasCollectible(CollectibleType.COLLECTIBLE_SACRED_HEART)
                or player:HasCollectible(CollectibleType.COLLECTIBLE_SPOON_BENDER)
            if player:GetPlayerType() == PlayerType.PLAYER_AZAZEL then
                p.range = math.min(p.range, 120)
            end
            observeWeapon(p, player, info.authority, poseBytes)
            local origin = room:GetGridPosition(0)
            local level = game:GetLevel()
            local function roomKey(index)
                local descriptor = index >= 0 and level:GetRoomByIdx(index, position.dimension)
                return position.dimension
                    .. ":"
                    .. (descriptor and descriptor.Data and descriptor.SafeGridIndex or index),
                    descriptor
            end
            local currentRoom, currentDescriptor = roomKey(position.index)
            local leader
            -- Count seats once even for characters with more than one body.
            local squad = companion and { count = 1, rank = 0, allies = {} } or nil
            local enemies = {}
            local peers, seen = {}, 0
            for _, entry in ipairs(remotePlayers) do
                local roomId = roomKey(entry.index)
                local bit = 1 << (entry.owner - 1)
                local bot = (bots & bit) ~= 0
                if
                    not match
                    and (not bot or entry.owner - 1 == lead)
                    and (not leader or entry.owner < leader.owner)
                then
                    leader = { owner = entry.owner, room = roomId }
                    if roomId == currentRoom then
                        local pos = entry.player.Position
                        leader.x, leader.y = pos.X, pos.Y
                    end
                end
                if roomId == currentRoom then
                    roomPlayers[#roomPlayers + 1] = entry.player
                    if match then
                        local rival = match:opponent(entry, info.authority == 0 and actorPose)
                        if rival then
                            enemies[#enemies + 1] = rival
                        end
                    elseif squad then
                        local actor = entry.player
                        local point = { x = actor.Position.X, y = actor.Position.Y }
                        local speed = actor.Velocity
                        if speed.X ~= 0 or speed.Y ~= 0 then
                            point.vx, point.vy = speed.X * 60, speed.Y * 60
                        end
                        squad.allies[#squad.allies + 1] = point
                        entry.x, entry.y = point.x, point.y
                        entry.health, entry.bot = actor:GetHearts() + actor:GetSoulHearts(), bot
                        peers[#peers + 1] = entry
                        if bot and (seen & bit) == 0 then
                            seen = seen | bit
                            squad.count = squad.count + 1
                            if entry.owner < p.owner then
                                squad.rank = squad.rank + 1
                            end
                        end
                    end
                else
                    partyReady = false
                    if not bot then
                        humansReady = false
                    end
                end
            end
            local map = {
                x = origin.X,
                y = origin.Y,
                step = 40,
                width = room:GetGridWidth(),
                height = math.ceil(room:GetGridSize() / room:GetGridWidth()),
                walk = {},
                zones = {},
                exitCells = {},
                speed = p.speed * 0.7,
            }
            result = {
                frame = frame,
                age = age,
                controlDelay = 1 / 30,
                world = info.runId .. ":" .. info.worldEpoch .. (match and ":" .. match.key or ""),
                royale = match,
                room = currentRoom,
                leader = leader,
                squad = squad,
                clear = room:IsClear(),
                boss = room:GetType() == RoomType.ROOM_BOSS,
                actor = p,
                map = map,
                enemies = enemies,
                dangers = {},
                pickups = {},
                shopOffers = {},
                doors = {},
                buttons = {},
                breakables = {},
                exits = {},
                partyReady = match ~= nil or partyReady,
                waitingForBots = not match and not partyReady and humansReady,
                shotLine = function(from, to)
                    local origin, destination = Vector(from.x, from.y), Vector(to.x, to.y)
                    if to.attackable and not to.breakable and not to.clearable then
                        -- Wall crawlers expose a body while their center lies
                        -- inside the wall. Test the first tear/body contact,
                        -- not a ray that must continue through the NPC to wall.
                        local dx, dy = from.x - to.x, from.y - to.y
                        local length = math.sqrt(dx ^ 2 + dy ^ 2)
                        if length > 0 then
                            local inset = math.min(length, (to.radius or 0) + 8)
                            destination =
                                Vector(to.x + dx / length * inset, to.y + dy / length * inset)
                        end
                    end
                    local clear, hit = room:CheckLine(origin, destination, 3, 0, false, false)
                    if not to.breakable or clear or not hit then
                        return clear
                    end
                    -- J510 can return the final free position just before the
                    -- blocked cell. Inspect at most the next cell along that
                    -- ray; never skip a rock or another poop to reach a target.
                    local dx, dy = to.x - hit.X, to.y - hit.Y
                    local length = math.sqrt(dx ^ 2 + dy ^ 2)
                    local reach = math.min(map.step, length)
                    local steps = math.max(1, math.ceil(reach / 4))
                    for i = 0, steps do
                        local distance = reach * i / steps
                        local index = room:GetGridIndex(
                            Vector(
                                hit.X + (length > 0 and dx / length * distance or 0),
                                hit.Y + (length > 0 and dy / length * distance or 0)
                            )
                        )
                        local collision = room:GetGridCollision(index)
                        if
                            collision ~= GridCollisionClass.COLLISION_NONE
                            and collision ~= GridCollisionClass.COLLISION_PIT
                        then
                            return index == to.cell - 1
                        end
                    end
                    return false
                end,
            }
            if game:IsGreedMode() then
                result.greed = {
                    stage = level:GetStage(),
                    wave = level.GreedModeWave,
                    bossWave = game.Difficulty == 3 and 11 or 10,
                }
            end
            if claimWorld ~= result.world or claimRoom ~= result.room then
                claimWorld, claimRoom, claims = result.world, result.room, {}
                rewardStarted = nil
            end
            local party, nextClaims = nil, {}
            local function reserveItem(value, pickup, meta)
                if not localActor or not value.itemScore or pickup.Price < 0 then
                    return
                end
                if
                    not result.greed
                    and (
                        (info.challenge or 0) ~= 0
                        or not result.clear
                        or pickup.Price ~= 0
                        or pickup.SubType <= 0
                        or #teammates < 2
                    )
                then
                    return
                end
                -- Only read team inventory when there is a pedestal to share.
                party = party or recipients(teammates, result, roomKey)
                if not result.greed and #party < 2 then
                    return
                end
                -- A cycling pedestal can change subtype many times per second.
                -- Refresh the ranking but never renew its deadline by rerolling.
                local first = claims[value.id] or info.tick
                nextClaims[value.id] = first
                local pending = info.tick - first
                    < (result.greed and greedClaimTicks or roomClaimTicks)
                if not result.greed and result.boss then
                    -- Native Boss pedestals refill for successive players. The
                    -- planner already limits each seat to one reward per room.
                    result.waitForLoot = result.waitForLoot or pending
                    return
                end
                for _, peer in ipairs(party) do
                    peer.owned = peer.player:HasCollectible(pickup.SubType)
                end
                local recipient = items.recipient(meta, party, pickup.Price)
                value.recipient = recipient and recipient.id
                value.reserved = pending and recipient and recipient.id ~= localActor
                if not result.greed and value.reserved then
                    result.waitForLoot = true
                end
            end
            result.shop = room:GetType() == RoomType.ROOM_SHOP
            if info.authority == 0 then
                local status = networkStatus and networkStatus() or {}
                local ping = status["ping" .. info.slot]
                result.pingMs, result.controlDelay = ping, nav.controlDelay(ping)
            end
            if contactWorld ~= result.world or contactRoom ~= result.room then
                contactWorld, contactRoom, contactSpeeds = result.world, result.room, {}
            end
            local nextSpeeds = {}
            terrain:reset(result.world, result.room, p.id)
            local tick = room:GetFrameCount()
            result.simulationTick = info.tick
            local function addExit(value, usable)
                value.id = value.id or "exit:" .. tostring(value.cell)
                value.radius = math.max(24, value.radius or 0)
                value.exit = true
                map.zones[#map.zones + 1] = value
                if value.cell then
                    map.walk[value.cell], map.exitCells[value.cell] = false, true
                end
                if
                    usable
                    and (
                        not match
                        or value == match.portal
                        or match.trophy and value.kind == "trophy"
                    )
                then
                    result.exits[#result.exits + 1] = value
                    if not result.exit or value.kind == "bigchest" then
                        result.exit = value
                    end
                end
            end
            if match and match.portal then
                local portal = match.portal
                rewardStarted = rewardStarted or info.tick
                portal.contactBlocked = nav.distance(p, portal) <= portal.contactRadius
                addExit(portal, true)
            end
            local cached = batch and batch.rooms[currentRoom]
            local terrainView = cached
                or batch and { ground = {}, air = {}, occupied = {}, entities = {} }
            for index = 0, room:GetGridSize() - 1 do
                local grid
                if cached then
                    map.walk[index + 1] = (player.CanFly and cached.air or cached.ground)[index]
                    if cached.occupied[index] then
                        grid = room:GetGridEntity(index)
                    end
                else
                    grid = room:GetGridEntity(index)
                    local collision = room:GetGridCollision(index)
                    -- Collision alone misses the cutouts in L-shaped rooms.
                    local inside = room:IsPositionInRoom(room:GetGridPosition(index), 0)
                    local ground = inside
                        and (
                            collision == GridCollisionClass.COLLISION_NONE
                            or collision == GridCollisionClass.COLLISION_WALL_EXCEPT_PLAYER
                        )
                    local air = ground
                        or inside
                            and (collision == GridCollisionClass.COLLISION_PIT or collision == GridCollisionClass.COLLISION_OBJECT)
                    map.walk[index + 1] = ground or player.CanFly and air
                    if terrainView then
                        terrainView.ground[index], terrainView.air[index] = ground, air
                        if grid then
                            terrainView.occupied[index] = true
                        end
                    end
                end
                if grid then
                    local kind, pos = grid:GetType(), room:GetGridPosition(index)
                    if kind == GridEntityType.GRID_POOP and grid.State < 1000 then
                        result.breakables[#result.breakables + 1] = {
                            id = "poop:" .. index,
                            x = pos.X,
                            y = pos.Y,
                            radius = 20,
                            cell = index + 1,
                            breakable = true,
                            attackable = true,
                        }
                    elseif
                        kind == GridEntityType.GRID_TRAPDOOR
                        or kind == GridEntityType.GRID_STAIRS
                    then
                        local usable, radius = false, 24
                        if kind == GridEntityType.GRID_TRAPDOOR then
                            usable, radius = terrain:trapdoor(grid, result.clear)
                        end
                        addExit({
                            x = pos.X,
                            y = pos.Y,
                            cell = index + 1,
                            radius = radius,
                            closed = kind == GridEntityType.GRID_TRAPDOOR and not usable,
                        }, usable)
                    elseif kind == GridEntityType.GRID_PRESSURE_PLATE then
                        local value = { id = "button:" .. index, x = pos.X, y = pos.Y, radius = 12 }
                        if terrain:button(grid, result.greed, result.clear) then
                            value.greed = result.greed ~= nil and grid:GetVariant() == 2
                            result.buttons[#result.buttons + 1] = value
                        elseif result.greed and grid:GetVariant() == 2 then
                            -- Avoid accidentally stopping a live wave or
                            -- starting the optional bonus round while kiting.
                            value.radius = 24
                            map.zones[#map.zones + 1] = value
                            result.dangers[#result.dangers + 1] = value
                        end
                    elseif
                        (
                            kind == GridEntityType.GRID_SPIKES
                            or kind == GridEntityType.GRID_SPIKES_ONOFF
                        ) and not player.CanFly
                    then
                        local timed = kind == GridEntityType.GRID_SPIKES_ONOFF
                        local spikes = grid:ToSpikes()
                        -- Solved pressure-plate rooms can freeze alternating
                        -- spikes with a positive timeout. Require both the
                        -- room's completion flag and a retracted spike.
                        local solved = result.clear
                            and currentDescriptor
                            and (
                                    currentDescriptor.Flags
                                    & RoomDescriptor.FLAG_PRESSURE_PLATES_TRIGGERED
                                )
                                ~= 0
                        local disabled = result.clear and spikes and (spikes.Timeout < 0 or solved)
                        local safeFor = 0
                        if timed or disabled then
                            local state, at = grid.State, tick
                            if info.authority == 0 and gridState then
                                state, at = gridState(index, kind)
                            end
                            if at then
                                safeFor = terrain:spikes(index, state, at, disabled)
                                if info.authority == 0 then
                                    safeFor = math.max(0, safeFor - result.controlDelay - age)
                                end
                            end
                        end
                        local zone = {
                            id = "spikes:" .. index,
                            spike = true,
                            x = pos.X,
                            y = pos.Y,
                            radius = 19,
                            timed = timed or safeFor == math.huge,
                            safeFor = safeFor,
                        }
                        map.zones[#map.zones + 1] = zone
                        map.timed = map.timed or timed
                        if safeFor <= 0 then
                            result.dangers[#result.dangers + 1] = zone
                        end
                    end
                end
            end
            for slot = 0, 7 do
                local door = room:GetDoor(slot)
                if door and (not match or match.survival) then
                    local cell = nav.cell(map, door.Position.X, door.Position.Y)
                    if cell then
                        map.walk[cell] = false
                    end
                    local direction = outward[slot % 4 + 1]
                    local targetType = door.TargetRoomType
                    result.doors[#result.doors + 1] = {
                        slot = slot,
                        x = door.Position.X,
                        y = door.Position.Y,
                        dx = direction[1],
                        dy = direction[2],
                        to = roomKey(door.TargetRoomIndex),
                        index = door.TargetRoomIndex,
                        open = door:IsOpen(),
                        locked = door:IsLocked(),
                        cost = door:IsLocked(),
                        boss = targetType == RoomType.ROOM_BOSS,
                        treasure = targetType == RoomType.ROOM_TREASURE,
                        shop = targetType == RoomType.ROOM_SHOP,
                        greedExit = result.greed ~= nil and targetType == RoomType.ROOM_GREED_EXIT,
                        skip = door.TargetRoomIndex < 0
                            or match and targetType == RoomType.ROOM_BOSS
                            or targetType == RoomType.ROOM_CURSE
                            or targetType == RoomType.ROOM_SACRIFICE
                            or targetType == RoomType.ROOM_SECRET
                            or targetType == RoomType.ROOM_SUPERSECRET
                            or targetType == RoomType.ROOM_CHALLENGE,
                    }
                end
            end
            local function copyEnemy(enemy)
                local value = {}
                for key, field in pairs(enemy) do
                    value[key] = field
                end
                return value
            end
            local function addEnemy(value)
                local speed = math.sqrt(value.vx ^ 2 + value.vy ^ 2)
                local peak = math.max(speed, contactSpeeds[value.id] or 0)
                nextSpeeds[value.id] = peak
                value.chaseSpeed = math.min(p.speed * 1.5, math.max(p.speed * 0.6, peak))
                result.enemies[#result.enemies + 1] = value
                if value.hiddenAmbush then
                    result.hiddenAmbush = true
                end
                -- Harmless bodies are not damage hazards. Their emitted
                -- projectiles remain independent dangers below.
                if value.contact then
                    result.dangers[#result.dangers + 1] = value
                end
            end
            for index, e in ipairs(Isaac.GetRoomEntities()) do
                if index > 1024 then
                    break
                end
                local known = cached and cached.entities[index]
                if
                    known
                    and known.seed == e.InitSeed
                    and known.kind == e.Type
                    and known.variant == e.Variant
                then
                    if known.enemy then
                        addEnemy(copyEnemy(known.enemy))
                    else
                        result.dangers[#result.dangers + 1] = known.shot
                    end
                elseif e:Exists() and not e:IsDead() then
                    local value = entity(e)
                    local npc, pickup, laser = e:ToNPC(), e:ToPickup(), e:ToLaser()
                    if npc and e.Type == EntityType.ENTITY_FIREPLACE then
                        -- Vanilla keeps the extinguished fireplace at 1 HP;
                        -- replica collision flags cannot distinguish its ash.
                        if e.HitPoints > 1 then
                            value.id = "fire:" .. value.id
                            value.health = e.HitPoints
                            value.radius = math.max(18, value.radius)
                            value.clearable = e.Variant == 0 or e.Variant == 1
                            value.attackable = value.clearable
                            map.zones[#map.zones + 1] = value
                            result.dangers[#result.dangers + 1] = value
                            if value.clearable then
                                result.breakables[#result.breakables + 1] = value
                            end
                        end
                    elseif
                        npc
                        and (
                            e.Type == EntityType.ENTITY_CONSTANT_STONE_SHOOTER
                            or e.Type == EntityType.ENTITY_STONEHEAD and result.clear
                        )
                    then
                        -- Replica invulnerability flags can be missing. Keep the
                        -- solid body here and observe its projectiles separately.
                        map.zones[#map.zones + 1] = value
                        if (e.CollisionDamage or 0) > 0 and not friendly(e) then
                            value.contact, value.chaseSpeed = true, 0
                            result.dangers[#result.dangers + 1] = value
                        end
                    elseif
                        npc
                        and e:IsActiveEnemy(false)
                        and e.HitPoints > 0
                        and not friendly(e)
                    then
                        local targetable = (e:GetEntityFlags() & EntityFlag.FLAG_NO_TARGET) == 0
                        -- Replica collision flags cannot identify invulnerable
                        -- mechanisms. Track their bodies but never lock aim on them.
                        if e.Type == EntityType.ENTITY_WIZOOB and e.Visible == false then
                            value.hiddenAmbush = true
                        end
                        value.attackable = targetable
                            and not value.hiddenAmbush
                            and e.Type ~= EntityType.ENTITY_STONEY
                            and e.Type ~= EntityType.ENTITY_GAPING_MAW
                            and e.Type ~= EntityType.ENTITY_BROKEN_GAPING_MAW
                            and not e:IsInvincible()
                            and (info.authority == 0 or e:IsVulnerableEnemy())
                        value.boss = e:IsBoss()
                        if value.boss then
                            value.hidden = not targetable or e.Visible == false
                        end
                        value.threat = value.boss and 2 or 1
                        value.health = e.HitPoints
                        -- Replica collision classes are deliberately disabled;
                        -- the synchronized damage value still describes danger.
                        value.contact = (e.CollisionDamage or 1) > 0
                        if terrainView then
                            terrainView.entities[index] = {
                                seed = e.InitSeed,
                                kind = e.Type,
                                variant = e.Variant,
                                enemy = value,
                            }
                            value = copyEnemy(value)
                        end
                        addEnemy(value)
                    elseif match and e.Type == EntityType.ENTITY_TEAR and match:threat(e) then
                        result.dangers[#result.dangers + 1] = value
                    elseif e.Type == EntityType.ENTITY_PROJECTILE and not friendly(e) then
                        if terrainView then
                            value.shared = true
                            terrainView.entities[index] = {
                                seed = e.InitSeed,
                                kind = e.Type,
                                variant = e.Variant,
                                shot = value,
                            }
                        end
                        result.dangers[#result.dangers + 1] = value
                    elseif laser and not friendly(e) then
                        local endpoint = laser:GetEndPoint()
                        value.bx, value.by, value.radius =
                            endpoint.X, endpoint.Y, math.max(8, e.Size)
                        result.dangers[#result.dangers + 1] = value
                    elseif e:ToBomb() then
                        -- Vanilla exposes SetExplosionCountdown but no read
                        -- property. Treat live bombs as ready to explode.
                        value.at, value.radius = 0, 85 * (e:ToBomb().RadiusMultiplier or 1)
                        result.liveBomb = true
                        result.dangers[#result.dangers + 1] = value
                    elseif e.Type == EntityType.ENTITY_SLOT then
                        -- Machines have entity collision rather than grid
                        -- collision. Avoid touching/operating them incidentally.
                        value.id, value.radius =
                            "machine:" .. value.id, math.max(24, value.radius) + 8
                        map.zones[#map.zones + 1] = value
                    elseif e.Type == EntityType.ENTITY_EFFECT then
                        local variant = e.Variant
                        if variant == EffectVariant.HEAVEN_LIGHT_DOOR then
                            value.cell = nav.cell(map, value.x, value.y)
                            addExit(value, result.clear)
                        elseif
                            not friendly(e)
                            and not player.CanFly
                            and (
                                variant == EffectVariant.CREEP_RED
                                or variant == EffectVariant.CREEP_GREEN
                                or variant == EffectVariant.CREEP_YELLOW
                                or variant == EffectVariant.CREEP_WHITE
                                or variant == EffectVariant.CREEP_BLACK
                            )
                        then
                            value.radius = math.max(20, value.radius)
                            result.dangers[#result.dangers + 1] = value
                            map.zones[#map.zones + 1] = value
                        end
                    elseif pickup and pickup.Variant == PickupVariant.PICKUP_TROPHY then
                        value.kind = "trophy"
                        value.cell = nav.cell(map, value.x, value.y)
                        addExit(value, result.clear and pickup.Wait <= 0)
                    elseif pickup and pickup.Variant == PickupVariant.PICKUP_BIGCHEST then
                        value.kind = "bigchest"
                        value.cell = nav.cell(map, value.x, value.y)
                        -- Vanilla has a separate collision drop delay that its
                        -- Lua Wait property does not expose. Contact during the
                        -- delay refreshes it: let every nearby actor leave first.
                        value.contactWait = pickup.State == 0
                        value.contactRadius = math.max(60, value.radius * 2)
                        for _, candidate in ipairs(roomPlayers) do
                            local accepted = info.authority == 0 and actorPose
                            local pose = accepted and actorPose(candidate)
                                or not accepted
                                    and { x = candidate.Position.X, y = candidate.Position.Y }
                            if
                                not candidate:IsCoopGhost()
                                and not candidate:IsDead()
                                and (
                                    not pose
                                    or nav.distance(pose, value)
                                        < value.contactRadius + candidate.Size + 12
                                )
                            then
                                value.contactBlocked = true
                            end
                        end
                        addExit(value, result.clear and pickup.Wait <= 0)
                    elseif pickup then
                        local variant = pickup.Variant
                        value.id = "pickup:" .. value.id
                        value.collectible = variant == PickupVariant.PICKUP_COLLECTIBLE
                        local config = value.collectible
                            and pickup.SubType ~= 0
                            and Isaac.GetItemConfig():GetCollectible(pickup.SubType)
                        local activeSwap = config
                            and config.Type == ItemType.ITEM_ACTIVE
                            and player:GetActiveItem() ~= 0
                        if config then
                            local flags = config.CacheFlags or 0
                            local meta = {
                                quality = config.Quality or 1,
                                active = config.Type == ItemType.ITEM_ACTIVE,
                                quest = config.QuestItem,
                                maxHearts = config.AddMaxHearts or 0,
                                hearts = config.AddHearts or 0,
                                soulHearts = config.AddSoulHearts or 0,
                                damage = (flags & CacheFlag.CACHE_DAMAGE) ~= 0,
                                fireRate = (flags & CacheFlag.CACHE_FIREDELAY) ~= 0,
                                owned = player:HasCollectible(pickup.SubType),
                            }
                            value.itemScore = items.score(meta, p)
                            reserveItem(value, pickup, meta)
                        end
                        value.key = variant == PickupVariant.PICKUP_KEY
                        local coin = variant == PickupVariant.PICKUP_COIN
                        local sticky = coin and pickup.SubType == CoinSubType.COIN_STICKYNICKEL
                        local locked = variant == PickupVariant.PICKUP_LOCKEDCHEST
                        local stone = variant == PickupVariant.PICKUP_BOMBCHEST
                        local chest = locked or stone or variant == PickupVariant.PICKUP_CHEST
                        value.bomb = variant == PickupVariant.PICKUP_BOMB
                            and (
                                pickup.SubType == BombSubType.BOMB_NORMAL
                                or pickup.SubType == BombSubType.BOMB_DOUBLEPACK
                                or pickup.SubType == BombSubType.BOMB_GOLDEN
                            )
                        value.nickel = coin and pickup.SubType == CoinSubType.COIN_NICKEL
                        value.shield = variant == PickupVariant.PICKUP_HEART
                            and (
                                pickup.SubType == HeartSubType.HEART_SOUL
                                or pickup.SubType == HeartSubType.HEART_HALF_SOUL
                                or pickup.SubType == HeartSubType.HEART_BLACK
                            )
                        value.recovery = variant == PickupVariant.PICKUP_HEART
                            and pickup.SubType ~= HeartSubType.HEART_GOLDEN
                            and pickup.SubType ~= HeartSubType.HEART_ETERNAL
                        value.heal = variant == PickupVariant.PICKUP_HEART
                            and usefulHeart(player, pickup.SubType)
                        -- Following or dodging can still trigger a pickup without
                        -- explicitly selecting it. Protect it throughout routing.
                        if companion then
                            value.reserved = value.collectible and pickup.SubType ~= 0
                                or variant == PickupVariant.PICKUP_TRINKET
                                or value.heal and reserveHeart(p, peers, value, pickup.SubType)
                        end
                        local useful = value.heal
                            or value.collectible and not activeSwap and pickup.SubType ~= 0 and player:CanPickupItem()
                            or coin and not sticky and p.coins < items.coinLimit
                            or variant == PickupVariant.PICKUP_KEY and p.keys < 99
                            or value.bomb and p.bombs < 99
                        -- Resource actions require an explicit plan, even when a
                        -- locked chest or shop item sits on a normal walking path.
                        if result.clear and not match and pickup.Wait <= 0 then
                            local kind
                            if pickup.Price == 0 then
                                if sticky and p.coins < items.coinLimit then
                                    kind = "nickel"
                                elseif chest and pickup.SubType ~= 0 then
                                    kind = locked and "locked" or stone and "stone" or "chest"
                                end
                            elseif
                                result.shop
                                and pickup.Price > 0
                                and not (result.greed and value.reserved and value.recipient)
                                and not activeSwap
                                and (
                                    value.key
                                    or value.bomb
                                    or value.recovery and value.heal
                                    or value.itemScore and player:CanPickupItem()
                                )
                            then
                                kind = "shop"
                            end
                            if kind then
                                value.kind, value.price = kind, pickup.Price
                                result.trades = result.trades or {}
                                result.trades[#result.trades + 1] = value
                                if locked then
                                    p.freeKey = player:HasGoldenKey()
                                        or player:HasTrinket(TrinketType.TRINKET_PAPER_CLIP)
                                elseif sticky or stone then
                                    result.blastTarget = true
                                end
                            end
                        end
                        if
                            result.greed
                            and result.shop
                            and pickup.Wait <= 0
                            and pickup.Price > 0
                            and (value.key or value.recovery or value.itemScore)
                        then
                            value.price = pickup.Price
                            result.shopOffers[#result.shopOffers + 1] = value
                        end
                        local paid = result.greed
                            and result.shop
                            and pickup.Price > 0
                            and pickup.Price <= p.coins
                            and (
                                value.key and p.keys < 1
                                or value.recovery and value.heal and p.needsHeal
                                or value.collectible
                                    and items.affordable(value.itemScore, pickup.Price, p)
                            )
                        if
                            pickup.Price ~= 0
                            or activeSwap
                            or value.reserved
                            or locked and pickup.SubType ~= 0
                        then
                            -- Walking across an ignored item still purchases
                            -- or swaps it natively. Open only the chosen paid
                            -- resource's zone, while protecting other pickups.
                            map.zones[#map.zones + 1] = {
                                id = value.id,
                                x = value.x,
                                y = value.y,
                                radius = math.max(20, value.radius) + 12,
                                purchase = true,
                            }
                        end
                        if
                            useful
                            and not value.reserved
                            and pickup.Wait <= 0
                            and (pickup.Price == 0 or paid)
                        then
                            value.paid, value.price = pickup.Price > 0, pickup.Price
                            result.pickups[#result.pickups + 1] = value
                        end
                    end
                end
            end
            if result.blastTarget then
                p.freeBomb = player:HasGoldenBomb()
                p.canBomb = #localPlayers == 1
                    and (p.freeBomb or p.bombs > 0)
                    and player:GetNumGigaBombs() == 0
                    and not player:HasTrinket(TrinketType.TRINKET_SHORT_FUSE)
                if p.canBomb then
                    for _, kind in pairs(unsafeBombItems) do
                        if player:HasCollectible(kind) then
                            p.canBomb = false
                            break
                        end
                    end
                end
                if p.canBomb then
                    result.bystanders = {}
                    for _, actor in ipairs(actors) do
                        if actor.owner ~= p.owner then
                            local at = locations[tostring(actor.owner - 1)]
                            if
                                not at
                                or at.dimension == position.dimension
                                    and at.index == position.index
                                    and (info.connected & (1 << (actor.owner - 1))) == 0
                            then
                                p.canBomb = false
                            end
                        end
                    end
                    -- Global actor indices can change meaning inside a local
                    -- room view. Reuse the bodies resolved before entering it.
                    for index = #localPlayers + 1, #roomPlayers do
                        local actor = roomPlayers[index]
                        local ally = entity(actor)
                        ally.vx, ally.vy = actor.Velocity.X * 60, actor.Velocity.Y * 60
                        result.bystanders[#result.bystanders + 1] = ally
                    end
                end
            end
            if match and match.survival and next(match.rivals) then
                result.clear = false
            elseif match and not match.survival then
                result.buttons = {}
                -- Take a useful passive before the next round, but never
                -- wait indefinitely for an inaccessible pedestal. At the
                -- trophy there is no next round to equip for.
                if match.portal or match.trophy then
                    local rewards = {}
                    if match.portal and info.tick - rewardStarted < match.portal.rewardTicks then
                        for _, item in ipairs(result.pickups) do
                            if item.collectible and item.itemScore and not item.paid then
                                rewards[#rewards + 1] = item
                            end
                        end
                    end
                    result.pickups = rewards
                end
            end
            claims = nextClaims -- Bound reservations to items still in this view.
            if result.clear and #result.exits > 0 then
                -- Defeated bosses can remain as a positive-HP statue. Replica
                -- collision disables its native vulnerability query; a clear
                -- room with an available ending/exit must not restart combat.
                for _, enemy in ipairs(result.enemies) do
                    enemy.attackable = false
                    enemy.chaseSpeed = 0
                end
            end
            contactSpeeds = nextSpeeds -- Bound history to enemies still in this view.
            if batch then
                batch.rooms[currentRoom] = terrainView
            end
            trimDangers(result)
            table.sort(result.pickups, function(a, b)
                return a.id < b.id
            end)
        end)
        return result, not result and "view_not_ready" or nil
    end
    return observe
end
