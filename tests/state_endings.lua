local testInput = assert(_IsaacLanTestInput)
-- Six terminal routes, one owned pair. Native bosses, loot, doors, exits and
-- win callbacks are required; debug stage changes only prepare source floors.
-- Knife/key pieces are declared prerequisites, not knife-chase/angel tests.
local assert = assert
local native = assert(_IsaacLan)
local host, port = _IsaacLanTest.host, _IsaacLanTest.port
local lockstep = false
local frame = _IsaacLanFrame
local owner = { Name = "Six native ending routes" }
local cases = _IsaacLanTest.endingRoutes
    or { "lamb", "blue-baby", "delirium", "mega-satan", "mother", "ascent" }
local caseIndex, wins, renders, lastExit = 1, 0, 0, 0
local lastExitMs = 0
local localProgress
local linked, chosen, started, finished = false, false, false, false
local step, stepAt, floorAt, seenBoss, photo, contact, shoot = "init", 0, 0, false, nil, nil, -1
local previousStage, previousType, lastFloor, bedroom, living
local exitContact, exitDirection
local EXIT_APPROACH_DISTANCE, EXIT_CONTACT_OFFSET = 60, 4
local chestMove = -1
local lastChestInput = -1
local observed, snapshots, floorEvents = {}, 0, 0
local bosses = {}
local appeared = {}
local scratchReported = {}
local homeOnly = _IsaacLanTest.homeOnly
local debug10 = _IsaacLanTest.debug10
local dogmaWarning = _IsaacLanTest.dogmaWarning
local warningFrames, attackFrames, warningAt = 0, 0, nil
local dogmaAngelSeen = false
local crawlspaceTest = _IsaacLanTest.crawlspace
local function campaignRoute()
    return _IsaacLanTest.campaign or _IsaacLanTest.firstFloor and cases[caseIndex] == "lamb"
end
local campaign = campaignRoute()
local victoryLapTest, promptFrames = _IsaacLanTest.victoryLap, 0
local victoryNoTest = _IsaacLanTest.victoryNo
local visitedFloors = {}
local visitedRouteFloors = {}
local crawlspaceReturns, crawlspaceSource, crawlspaceBoss = 0, nil, nil
local crawlspaceEntrance, crawlspaceExit, crawlspaceDirection, crawlspaceAction
local returnContext = crawlspaceTest
    and _IsaacLanModules["compat/routes/crawlspace"](function()
        return Game():GetLevel()
    end, Vector)
local debug10Enabled = false
local debug10BeastWalking = false
local homeVisuals = { sleep = 0, television = 0 }
local homeWalking, homeMovement, homeOrigin = false, false, nil
local homeWakeMovement = false
local homeDistance = 0
local homeWalkReadyAt, homeWalkPrevious, homeWalkMotion = nil, nil, 0
local replicaWakeOrigin, replicaWakePrevious, replicaWakeDistance, replicaWakeMotion =
    nil, nil, 0, 0
local dreamFrames = {}
local terminalWalking, terminalVerified, terminalWalkStart, terminalWalkAt = false, false, nil, nil
local terminalWalk = {}
local terminalDoor, terminalDoorChecked = nil, false
local function checkHomeVisual(value)
    assert(native.home_scene_pose() == value[5], "Home scene state differs from authority")
    if value[6] then
        local sprite = assert(native.home_scene_sprite(Isaac.GetPlayer(0):GetSprite()))
        assert(sprite:GetFilename() == value[6][1] and sprite:GetFrame() == value[6][3])
        assert(native.sprite_state(sprite) == value[6][12], "Home scene layers differ")
        local id = value[5]:byte(2)
        if id == 2 or id == 3 then
            homeVisuals.television = homeVisuals.television + 1
        end
    end
end
local terminal = {
    lamb = 273,
    ["blue-baby"] = 102,
    delirium = 412,
    ["mega-satan"] = 275,
    mother = 912,
    ascent = 951,
}
local function report(s)
    Isaac.DebugString("LAN_NETWORK ENDINGS " .. cases[caseIndex] .. " " .. s)
end
local protectedDamage = {}
-- Route checks hold actors in scripted positions and do not dodge attacks.
-- Protect both players throughout floor transitions and native Boss phases.
Isaac.AddCallback(owner, ModCallbacks.MC_ENTITY_TAKE_DMG, function(_, _, _, flags, source)
    if (host or lockstep) and not finished then
        local signature = cases[caseIndex]
            .. ":"
            .. flags
            .. ":"
            .. source.Type
            .. ":"
            .. source.Variant
        if not protectedDamage[signature] then
            protectedDamage[signature] = true
            report(
                "DAMAGE_BLOCKED flags="
                    .. flags
                    .. " source="
                    .. source.Type
                    .. ":"
                    .. source.Variant
            )
        end
        return false
    end
end, EntityType.ENTITY_PLAYER)
local function mark(s, t)
    step, stepAt = s, t
    report("STEP " .. s .. " tick=" .. t)
end
local function observeFloor()
    local level = Game():GetLevel()
    local stage, kind = level:GetStage(), level:GetStageType()
    local key = stage .. ":" .. kind
    if not visitedRouteFloors[key] then
        visitedRouteFloors[key] = true
        report("ROUTE_FLOOR stage=" .. stage .. " type=" .. kind)
    end
    if campaign then
        if not visitedFloors[stage] then
            visitedFloors[stage] = true
            report("CAMPAIGN_FLOOR stage=" .. stage)
        end
    end
end
local function actor(slot, fn)
    assert(native.rooms_with_player(slot, function()
        local player = Isaac.GetPlayer(assert(native.rooms_heads()[tostring(slot)]))
        assert(not player:IsDead() and not player:IsCoopGhost(), "Route fixture actor is not alive")
        fn(player)
    end))
end
local beastLayerProbe = _IsaacLanTest.beastLayering and createBeastLayerProbe(native, actor, report)
local function protect(p)
    p:SetMinDamageCooldown(10000)
    p:AddEntityFlags(EntityFlag.FLAG_NO_DAMAGE_BLINK)
end
local function terminalMovement(t)
    local positions = native.rooms_positions()
    assert(
        positions["0"].index == positions["1"].index
            and positions["0"].dimension == positions["1"].dimension,
        "Terminal Boss entry did not gather both players"
    )
    local ready = not native.presentation_active()
    for slot = 0, 1 do
        actor(slot, function(p)
            ready = ready
                and p.ControlsEnabled
                and p:AreControlsEnabled()
                and p:IsExtraAnimationFinished()
        end)
    end
    if not ready then
        terminalWalkStart = nil
        return
    end
    terminalWalkStart = terminalWalkStart or t
    for slot = 0, 1 do
        actor(slot, function(p)
            protect(p)
            local sample = terminalWalk[slot]
            if not sample then
                sample = { origin = p.Position, previous = p.Position, motion = 0, distance = 0 }
                terminalWalk[slot] = sample
            end
            local delta = p.Position:Distance(sample.previous)
            if delta > 0.01 and delta < 20 then
                sample.motion = sample.motion + 1
            end
            sample.previous = p.Position
            sample.distance = math.max(sample.distance, p.Position:Distance(sample.origin))
            if t - terminalWalkStart > 100 then
                assert(
                    sample.motion > 20 and sample.distance > 10,
                    "Terminal Boss actor cannot move"
                )
                report(
                    "TERMINAL_MOVEMENT slot="
                        .. slot
                        .. " distance="
                        .. sample.distance
                        .. " walking_ticks="
                        .. sample.motion
                )
            end
        end)
    end
    if t - terminalWalkStart > 100 then
        terminalWalking, terminalVerified = false, true
    end
end
local BOSS_ENTRY_SETTLE_TICKS, BOSS_ENTRY_TIMEOUT_TICKS = 30, 1200
local bossEntrySlot = 1
local bossEntryTarget, bossEntryAt
local function move(index, t, dimension, slot)
    slot = slot or 1
    assert(native.rooms_move(slot, index, dimension or 0, -1))
    actor(slot, function(p)
        protect(p)
        p.Position, p.Velocity = Vector(160, 220), Vector.Zero
        report("ROOM index=" .. index .. " type=" .. Game():GetRoom():GetType())
    end)
    contact, seenBoss, exitContact = nil, false, nil
    floorAt = t
end
local function findRoom(predicate)
    local list = Game():GetLevel():GetRooms()
    for i = 0, list.Size - 1 do
        local d = list:Get(i)
        if d.Data and predicate(d) then
            return d.SafeGridIndex
        end
    end
end
local function hasSpawn(data, entityType)
    if not data then
        return false
    end
    for i = 0, data.SpawnCount - 1 do
        local spawn = data.Spawns:Get(i)
        for j = 0, spawn.EntryCount - 1 do
            if spawn.Entries:Get(j).Type == entityType then
                return true
            end
        end
    end
    return false
end
local function boss(t, target)
    local index = target
        or findRoom(function(d)
            return d.Data.Type == RoomType.ROOM_BOSS
                and d.SafeGridIndex >= 0
                and (not (victoryLapTest or victoryNoTest) or hasSpawn(d.Data, terminal.lamb))
        end)
    assert(index, "Missing native Boss room")
    local level = Game():GetLevel()
    bossEntrySlot = cases[caseIndex] == "mother"
            and level:GetStage() == 8
            and level:GetStageType() >= 4
            and 0
        or 1
    move(index, t, nil, bossEntrySlot)
    bossEntryTarget, bossEntryAt = index, t
    report("BOSS_ENTRY slot=" .. bossEntrySlot)
    mark("boss-enter", t)
end
local function pick(variant, subtype)
    local found
    actor(1, function(p)
        for _, e in ipairs(Isaac.GetRoomEntities()) do
            if e.Type == 5 and e.Variant == variant and (not subtype or e.SubType == subtype) then
                found = true
                local pickup = e:ToPickup()
                pickup.Wait = 0
                contact = EntityPtr(pickup)
                p.Position, p.Velocity = pickup.Position, Vector.Zero
                report("NATIVE_PICKUP variant=" .. variant .. " subtype=" .. e.SubType)
                break
            end
        end
    end)
    return found
end
local function useChest(nextStep, t)
    if not pick(PickupVariant.PICKUP_BIGCHEST) then
        return
    end
    mark(nextStep, t)
    -- Native pickup cooldown restarts while ANY player touches a newly
    -- spawned chest. Clear both actors before the guest walks towards it.
    for slot = 0, 1 do
        actor(slot, function(p)
            p.Position = contact.Ref.Position + Vector(slot == 0 and -80 or 60, 0)
            p.Velocity = Vector.Zero
        end)
    end
end
local function approachingChest()
    return step == "ending-chest" or step == "chest-floor"
end
local function exitPosition(kind)
    local result
    actor(1, function()
        local room = Game():GetRoom()
        for i = 0, room:GetGridSize() - 1 do
            local g = room:GetGridEntity(i)
            if g and g:GetType() == kind then
                result = g.Position
                break
            end
        end
    end)
    return result
end
local function useExit(kind, t)
    local pos = exitPosition(kind)
    if not pos then
        return false
    end
    contact = nil
    actor(1, function(p)
        exitDirection = Vector(1, 0)
        for _, e in ipairs(Isaac.GetRoomEntities()) do
            if
                e.Type == EntityType.ENTITY_EFFECT
                and e.Variant == EffectVariant.HEAVEN_LIGHT_DOOR
            then
                local away = pos - e.Position
                if away:LengthSquared() > 0 then
                    exitDirection = away:Normalized()
                end
                break
            end
        end
        p.Position, p.Velocity = pos, Vector.Zero
    end)
    exitContact = pos
    previousStage, previousType = Game():GetLevel():GetStage(), Game():GetLevel():GetStageType()
    mark("floor-wait", t)
    report(
        "NATIVE_EXIT kind="
            .. kind
            .. " from="
            .. previousStage
            .. ":"
            .. previousType
            .. " approach_x="
            .. exitDirection.X
            .. " approach_y="
            .. exitDirection.Y
    )
    return true
end
local function useEffect(variant, t)
    local found
    actor(1, function(p)
        for _, e in ipairs(Isaac.GetRoomEntities()) do
            if e.Type == EntityType.ENTITY_EFFECT and e.Variant == variant then
                contact = EntityPtr(e)
                p.Position, p.Velocity = e.Position, Vector(1, 0)
                found = true
                break
            end
        end
    end)
    if not found then
        return false
    end
    previousStage, previousType = Game():GetLevel():GetStage(), Game():GetLevel():GetStageType()
    mark("floor-wait", t)
    report("NATIVE_EXIT effect=" .. variant .. " from=" .. previousStage .. ":" .. previousType)
    return true
end
local function specialEntrance(index, t)
    local d = Game():GetLevel():GetRoomByIdx(index, 0)
    assert(d and d.Data, "Native route entrance was not generated: " .. index)
    move(index, t)
    mark("entrance", t)
end
local function terminalBoss(e)
    local name = cases[caseIndex]
    return e.Type == terminal[name]
        and (name ~= "blue-baby" or e.Variant == 1)
        and (name ~= "ascent" or e.Variant == 0)
end
local function observeBoss(e)
    local name = cases[caseIndex]
    if e.Type == terminal[name] and not terminalBoss(e) then
        return
    end
    if e.Type == terminal[name] and not bosses[e.Type] then
        report("TERMINAL_BOSS type=" .. e.Type .. " variant=" .. e.Variant)
    end
    bosses[e.Type] = true
end
local function fight(t)
    local clear = false
    local boundedTears = campaign
        or victoryLapTest
        or victoryNoTest
        or cases[caseIndex] == "lamb"
        or cases[caseIndex] == "ascent" and not homeOnly
    actor(1, function(p)
        protect(p)
        local entities = Isaac.GetRoomEntities()
        if dogmaWarning and not dogmaAngelSeen then
            for _, e in ipairs(entities) do
                if e.Type == 950 and e.Variant == 2 then
                    dogmaAngelSeen = true
                    -- Million-damage phase-one tears must not end phase two
                    -- before its native warning and beam can be observed.
                    for _, tear in ipairs(entities) do
                        if tear.Type == EntityType.ENTITY_TEAR then
                            tear:Remove()
                        end
                    end
                    report("DOGMA_WAIT_FOR_WARNING tick=" .. t)
                    break
                end
            end
        end
        for _, e in ipairs(entities) do
            if dogmaWarning and e.Type == 1000 and e.Variant == 172 then
                if e.SubType == 1 then
                    local x, y = e.TargetPosition.X, e.TargetPosition.Y
                    if e:Exists() and x * x + y * y > 1 and e.Visible then
                        warningFrames, warningAt = warningFrames + 1, warningAt or t
                        if warningFrames == 1 then
                            report("DOGMA_WARNING tick=" .. t .. " x=" .. x .. " y=" .. y)
                        end
                    end
                elseif e.SubType == 2 and e:Exists() and e.Visible then
                    attackFrames = attackFrames + 1
                    if attackFrames == 1 then
                        report("DOGMA_ATTACK tick=" .. t)
                    end
                end
            end
            if
                e:ToNPC()
                and (e:IsBoss() or e:IsActiveEnemy(false) or e.Type == 950 or e.Type == 951)
            then
                seenBoss = true
                observeBoss(e)
                if
                    not homeOnly
                    and not terminalVerified
                    and (terminalBoss(e) or cases[caseIndex] == "mega-satan" and e.Type == 274)
                then
                    if not terminalWalking then
                        terminalWalkAt = t
                    end
                    terminalWalking = true
                end
                local key = e.Type .. ":" .. e.Variant .. ":" .. e.InitSeed
                if not appeared[key] then
                    report(
                        "BOSS_FIRST type="
                            .. e.Type
                            .. " variant="
                            .. e.Variant
                            .. " hp="
                            .. e.HitPoints
                            .. " max="
                            .. e.MaxHitPoints
                            .. " state="
                            .. e:ToNPC().State
                            .. " animation="
                            .. e:GetSprite():GetAnimation()
                            .. " frame="
                            .. e.FrameCount
                            .. " boss="
                            .. tostring(e:IsBoss())
                    )
                end
                appeared[key] = appeared[key] or t
                if t % 300 == 0 then
                    report(
                        "BOSS_LIVE type="
                            .. e.Type
                            .. " variant="
                            .. e.Variant
                            .. " hp="
                            .. e.HitPoints
                            .. " dead="
                            .. tostring(e:IsDead())
                            .. " state="
                            .. e:ToNPC().State
                            .. " state_frame="
                            .. e:ToNPC().StateFrame
                            .. " animation="
                            .. e:GetSprite():GetAnimation()
                            .. " frame="
                            .. e:GetSprite():GetFrame()
                    )
                end
                local warmup = e.Type == 950 and 200
                    or beastLayerProbe and e.Type == EntityType.ENTITY_BEAST and 360
                    or 30
                if
                    not terminalWalking
                    and (not dogmaWarning or e.Type ~= 950 or not dogmaAngelSeen or warningAt and t - warningAt > 150 and attackFrames > 0)
                    and t % 10 == 0
                    and t - appeared[key] >= warmup
                    and not e:IsDead()
                    and (boundedTears or e.Type == 918 or e.HitPoints > 0)
                then
                    if boundedTears or e.Type == 918 or e.Type == 950 or e.Type == 951 then
                        -- These bosses have non-damageable companion/intro
                        -- entities. Native tear collision must choose targets;
                        -- direct TakeDamage can bypass their phase protection.
                        local tear = p:FireTear(
                            e.Position + Vector(-40, 0),
                            Vector(8, 0),
                            false,
                            true,
                            false
                        )
                        -- Keep attacking living native targets, including
                        -- linked segments with non-positive displayed HP.
                        -- Use bounded collision damage for encounters with
                        -- linked phases so they finish their native transitions.
                        tear.CollisionDamage = (boundedTears or e.Type == 918) and 100 or 1000000
                    else
                        e:TakeDamage(1000000, DamageFlag.DAMAGE_IGNORE_ARMOR, EntityRef(p), 0)
                    end
                end
            end
        end
        clear = Game():GetRoom():IsClear()
    end)
    if terminalWalking then
        terminalMovement(t)
        assert(t - terminalWalkAt < 1200, "Terminal Boss movement check stalled")
    end
    return clear and seenBoss
end
local function prepare(stage, kind, t)
    if stage ~= 1 or kind >= 4 then
        Game():SetStateFlag(GameStateFlag.STATE_SECRET_PATH, kind >= 4)
        Game():GetLevel():SetStage(stage, kind)
        Game():StartStageTransition(true, 0, Isaac.GetPlayer(assert(native.rooms_heads()["1"])))
    end
    mark("source-wait", t)
    report("SOURCE_FIXTURE stage=" .. stage .. " type=" .. kind)
end
local chestContacts = 0
local function chestCallback(_, pickup, collider)
    if host and collider:ToPlayer() and chestContacts < 12 then
        chestContacts = chestContacts + 1
        local p = collider:ToPlayer()
        report(
            "CHEST_CONTACT state="
                .. pickup.State
                .. " wait="
                .. pickup.Wait
                .. " controller="
                .. p.ControllerIndex
                .. " animation="
                .. p:GetSprite():GetAnimation()
                .. " extra_done="
                .. tostring(p:IsExtraAnimationFinished())
                .. " can_pickup="
                .. tostring(p:CanPickupItem())
                .. " parent="
                .. tostring(p.Parent and p.Parent.InitSeed)
                .. " target="
                .. tostring(pickup.Target and pickup.Target.InitSeed)
        )
    end
end
Isaac.AddCallback(
    owner,
    ModCallbacks.MC_PRE_PICKUP_COLLISION,
    chestCallback,
    PickupVariant.PICKUP_BIGCHEST
)
local function winCallback(_, gameOver)
    if finished then
        return
    end
    assert(not gameOver, "Ending route ended in a defeat")
    assert(not victoryLapTest, "Host Yes ended the run instead of starting a Victory Lap")
    if victoryNoTest then
        assert(Game():GetVictoryLap() == 0, "Host No started a Victory Lap")
        report("VICTORY_NO_PASS host_decision=true lap=0 native_win=true")
    end
    assert(wins == caseIndex - 1, "Duplicate native win callback")
    assert(bosses[terminal[cases[caseIndex]]], "Win callback without the expected terminal Boss")
    if cases[caseIndex] == "mother" then
        for stage = 1, 6 do
            assert(
                visitedRouteFloors[stage .. ":4"] or visitedRouteFloors[stage .. ":5"],
                "Mother route missed alternate floor " .. stage
            )
        end
        report("ALT_ROUTE_PASS downpour=1,2 mines=3,4 mausoleum=5,6")
    end
    if campaign then
        for _, stage in ipairs({ 1, 2, 3, 4, 5, 6, 7, 8, 10, 11 }) do
            assert(visitedFloors[stage], "Campaign missed generated floor " .. stage)
        end
        assert(
            floorEvents >= 9 or host or lockstep,
            "Replica campaign did not receive all floor transitions"
        )
        report("CAMPAIGN_PASS first_floor=1 terminal=lamb native_win=true")
    end
    if dogmaWarning then
        assert(warningFrames > 5, "Dogma pre-attack warning was not observed")
        assert(attackFrames > 0, "Dogma actual beam attack was not observed")
        report("DOGMA_WARNING_PASS warnings=" .. warningFrames .. " attacks=" .. attackFrames)
    end
    if crawlspaceTest then
        assert(crawlspaceReturns == 2, "Native Ascent crawlspace returns were not checked")
    end
    if homeOnly then
        assert(
            host and homeVisuals.sleep > 10 or not host and homeVisuals.sleep == 0,
            "Home dream was missing on the host or replayed late on the guest"
        )
        local frames = 0
        for _ in pairs(dreamFrames) do
            frames = frames + 1
        end
        assert(not host or frames > 10, "Native Home dream sprite did not animate")
        assert(homeVisuals.television > 10, "Native TV animation was not displayed")
        assert(homeMovement, "Guest did not move after the native Home boss transition")
        assert(
            not debug10 or debug10BeastWalking,
            "Debug damage never reached the native Beast arena"
        )
        assert(homeWakeMovement, "Guest did not move after waking at Home")
        report(
            "HOME_VISUALS sleep=" .. homeVisuals.sleep .. " television=" .. homeVisuals.television
        )
    end
    wins, lastExit = wins + 1, renders
    lastExitMs = native.api_info().nowMs
    if host and debug10Enabled then
        Isaac.ExecuteCommand("debug 10")
        debug10Enabled = false
        report("DEBUG10_DISABLED")
    end
    report("NATIVE_WIN callback=MC_POST_GAME_END game_over=false")
end
Isaac.AddCallback(owner, ModCallbacks.MC_POST_GAME_END, winCallback)
local function exitCallback()
    if finished then
        return
    end
    lastExit = renders
    lastExitMs = native.api_info().nowMs
    report("NATIVE_EXIT_CALLBACK wins=" .. wins)
end
Isaac.AddCallback(owner, ModCallbacks.MC_PRE_GAME_EXIT, exitCallback)
function _IsaacLanFrame()
    renders = renders + 1
    if EID and EID.Config then
        EID.Config.DisableStartOfRunWarnings = true
    end
    local s = frame()
    if homeOnly and s.prepared then
        local visual = native.item_presentation_state()
        assert(
            host or visual.dreamActive == 0 or visual.dreamHome ~= 1,
            "Guest started a delayed Home dream"
        )
        if host and visual.sceneState == 1 and (visual.sceneID == 2 or visual.sceneID == 3) then
            local sprite = native.home_scene_sprite(Isaac.GetPlayer(0):GetSprite())
            if sprite and sprite:GetFilename() ~= "" then
                homeVisuals.television = homeVisuals.television + 1
            end
        end
        if visual.dreamActive == 1 and visual.dreamHome == 1 then
            local sample = Isaac.GetPlayer(0):GetSprite()
            local background = assert(native.home_dream_sprite(sample, 0))
            local dream = assert(native.home_dream_sprite(sample, 1))
            -- Native scene cleanup clears its sprites before switching the
            -- manager back to gameplay. Do not count that final empty frame.
            if background:GetFilename() ~= "" and dream:GetFilename() ~= "" then
                homeVisuals.sleep = homeVisuals.sleep + 1
                dreamFrames[dream:GetFrame()] = true
                if homeVisuals.sleep == 1 then
                    report(
                        "NATIVE_HOME_DREAM background="
                            .. background:GetFilename()
                            .. " dream="
                            .. dream:GetFilename()
                    )
                end
            end
        end
    end
    local now = native.api_info().nowMs
    if finished then
        native.test_gamepad(0)
        return s
    end
    assert(s.phase ~= 4 and s.phase ~= 9, s.error)
    assert(
        lastExit == 0 or wins == caseIndex or now - lastExitMs < 10000,
        "Session exited without the native win callback on this peer"
    )
    -- Observe the real prompt rather than guessing its default selection.
    local promptActive, promptSelection, promptResult, promptOnline, promptReady =
        native.victory_lap_prompt()
    if victoryLapTest and native.api_info().ready == 1 and Game():GetVictoryLap() > 0 then
        assert(Game():GetLevel():GetStage() == 1, "Victory Lap did not restart on the first floor")
        assert(native.rooms_connected() == 3, "Victory Lap lost a participant")
        if host or floorEvents > 0 then
            finished = true
            native.test_gamepad(0)
            report("VICTORY_LAP_PASS host_decision=true lap=" .. Game():GetVictoryLap())
            return s
        end
    end
    if victoryLapTest and promptActive then
        promptFrames = promptFrames + 1
        -- Guest inputs must not decide. Keep the modal open long enough for
        -- recorded views, then let the host select Yes and confirm physically.
        if promptFrames == 120 then
            assert(Game():GetVictoryLap() == 0, "Guest input decided the Victory Lap")
            report("VICTORY_LAP_GUEST_INPUT_IGNORED")
            report(
                "VICTORY_PROMPT selected="
                    .. promptSelection
                    .. " result="
                    .. promptResult
                    .. " online="
                    .. tostring(promptOnline)
                    .. " ready="
                    .. tostring(promptReady)
            )
            assert(not host or not promptOnline, "Host prompt retained native Steam voting")
        end
        assert(
            promptResult ~= 0 or promptFrames < 200 or promptReady,
            "Native Victory Lap prompt never became interactive"
        )
        local buttons = host
                and (promptFrames >= 200 and renders % 30 < 5 and (promptSelection == 1 and 4096 or 4) or 0)
            or (promptFrames < 100 and renders % 30 < 5 and 4096 or 0)
        native.test_gamepad(buttons, 0, 0, buttons == 4 and -32767 or 0)
        return s
    end
    if promptActive and host and cases[caseIndex] == "lamb" then
        promptFrames = promptFrames + 1
        if promptFrames % 120 == 0 then
            report(
                "VICTORY_NO_PROMPT selected="
                    .. promptSelection
                    .. " result="
                    .. promptResult
                    .. " online="
                    .. tostring(promptOnline)
                    .. " ready="
                    .. tostring(promptReady)
            )
        end
        local buttons = promptReady and renders % 30 < 5 and (promptSelection == 0 and 4096 or 4)
            or 0
        native.test_gamepad(buttons, 0, 0, buttons == 4 and -32767 or 0)
        return s
    end
    local confirm = (wins == caseIndex and s.scene == 3)
        or (s.scene == 3 and cases[caseIndex] == "ascent")
        or (
            s.scene == 2
            and wins < caseIndex
            and host
            and cases[caseIndex] == "lamb"
            and step == "ending-chest"
        )
    native.test_gamepad(confirm and renders % 30 < 5 and 4096 or 0)
    if wins == caseIndex then
        if
            now - lastExitMs > 3000
            and s.phase == native.net_phases().lobby
            and not s.prepared
            and s.scene == 1
        then
            assert(s.players == 2 and s.connected == 3, "Ending lost the LAN room")
            local progress = native.net_progress()
            local diffs = {}
            for i = 2, 1 + _IsaacLanTestProgress.achievementCount do
                if progress:byte(i) ~= localProgress:byte(i) then
                    diffs[#diffs + 1] = (i - 2)
                        .. ":"
                        .. localProgress:byte(i)
                        .. ">"
                        .. progress:byte(i)
                end
            end
            report(
                "PROGRESS_DIFF flags="
                    .. table.concat(diffs, ",")
                    .. " private="
                    .. _IsaacLanTestProgress.privateCounter(localProgress)
                    .. ">"
                    .. _IsaacLanTestProgress.privateCounter(progress)
            )
            -- Native menu loading derives unlocks from earned Boss counters
            -- (for example Eden and the Void gate). Retain every prior flag;
            -- do not mistake new earned flags for a replaced save.
            for i = 2, 1 + _IsaacLanTestProgress.achievementCount do
                assert(
                    localProgress:byte(i) == 0 or progress:byte(i) == 1,
                    "Ending discarded a prior local achievement: " .. (i - 2)
                )
            end
            -- These host-only prerequisites cannot be earned by a seeded
            -- normal Isaac route: Death Certificate, Dead God, online daily.
            for _, id in ipairs({ 636, 637, _IsaacLanTestProgress.privateAchievement }) do
                assert(
                    progress:byte(id + 2) == localProgress:byte(id + 2),
                    "Ending inherited host-only prior achievement: " .. id
                )
            end
            assert(
                _IsaacLanTestProgress.privateCounter(progress)
                    == _IsaacLanTestProgress.privateCounter(localProgress),
                "Ending replaced this peer's private counter"
            )
            report("LOCAL_PROGRESS_RESTORED")
            report("PASS native ending and session cleanup snapshots=" .. snapshots)
            if caseIndex == #cases then
                if not finished then
                    if beastLayerProbe then
                        beastLayerProbe.finish(true)
                    end
                    finished = true
                    Isaac.DebugString("LAN_NETWORK PASS all selected native ending routes")
                end
            else
                caseIndex = caseIndex + 1
                campaign, visitedFloors = campaignRoute(), {}
                visitedRouteFloors = {}
                chestContacts = 0
                chestMove = -1
                lastChestInput = -1
                chosen, started = false, false
                step, stepAt, lastFloor, contact, shoot = "init", 0, nil, nil, -1
                lastExit = 0
                snapshots, floorEvents, observed, bosses = 0, 0, {}, {}
                appeared = {}
                terminalWalking, terminalVerified, terminalWalkStart, terminalWalkAt =
                    false, false, nil, nil
                terminalWalk = {}
                terminalDoor, terminalDoorChecked = nil, false
                scratchReported = {}
            end
        end
        return s
    end
    if not linked and s.scene == 1 and renders >= (host and 300 or 360) then
        linked = true
        localProgress = native.net_progress()
        _IsaacLanCommand(host and "host" or "join", host and port or "127.0.0.1:" .. port)
        Isaac.DebugString("LAN_NETWORK MENU_READY")
        report(
            "LOCAL_UNLOCK_BASELINE private="
                .. localProgress:byte(2 + _IsaacLanTestProgress.privateAchievement)
        )
    end
    if s.phase == 2 and not chosen then
        lockstep = s.lockstep
        chosen = true
        _IsaacLanCommand("choose", homeOnly and not host and "7:1" or "0:1")
    end
    if
        host
        and not started
        and s.phase == 2
        and s.players == 2
        and s.ready0 == 1
        and s.ready1 == 1
    then
        started = true
        _IsaacLanCommand("start", "YV039KQF:0:0:" .. (homeOnly and "7" or "0") .. ":0:0")
    end
    return s
end
local function bossDoor(room, target)
    local level = Game():GetLevel()
    for slot = 0, 7 do
        local door = room:GetDoor(slot)
        if door and door:IsOpen() and door.TargetRoomIndex >= 0 then
            local desc = level:GetRoomByIdx(door.TargetRoomIndex, -1)
            local canonical = desc and desc.Data and desc.SafeGridIndex
            if canonical and (not target or canonical == target) then
                return canonical
            end
        end
    end
end
local function checkTerminalDoor(t, stage, name)
    local position = native.rooms_positions()["1"]
    if step == "terminal-door-out" then
        assert(t - stepAt < 450, "Neighbor never opened the terminal Boss return door")
        if not terminalDoor.left then
            if position.index == terminalDoor.neighbor then
                terminalDoor.left = t
            else
                assert(t - stepAt < 45, "Cannot leave a cleared terminal Boss room")
            end
            return true
        end
        assert(position.index == terminalDoor.neighbor, "Cleared Boss pulled the guest back")
        assert(
            native.rooms_positions()["0"].index == terminalDoor.arena,
            "Unexpected host room after leaving Boss"
        )
        local canReturn
        actor(1, function(p)
            protect(p)
            local room = Game():GetRoom()
            if room:IsClear() then
                canReturn = bossDoor(room, terminalDoor.arena)
            elseif t % 10 == 0 then
                for _, e in ipairs(Isaac.GetRoomEntities()) do
                    if e:IsActiveEnemy(false) and not e:IsDead() then
                        e:TakeDamage(1000000, DamageFlag.DAMAGE_IGNORE_ARMOR, EntityRef(p), 0)
                    end
                end
            end
        end)
        if canReturn and t - terminalDoor.left > 70 then
            assert(native.rooms_move(1, terminalDoor.arena, position.dimension, -1))
            mark("terminal-door-back", t)
        end
        return true
    end
    if step == "terminal-door-back" then
        if position.index ~= terminalDoor.arena then
            assert(t - stepAt < 45, "Cannot reenter a cleared terminal Boss room")
            return true
        end
        assert(
            native.rooms_positions()["0"].index == terminalDoor.arena,
            "Team did not return to Boss"
        )
        if terminalDoor.maze ~= 0 then
            Game():GetLevel():AddCurse(terminalDoor.maze, false)
        end
        terminalDoorChecked = true
        mark("boss-loot", t)
        report(
            "TERMINAL_DOOR_PASS arena="
                .. terminalDoor.arena
                .. " neighbor="
                .. terminalDoor.neighbor
        )
        return true
    end
    local canReturn = stage == 11 and (name == "lamb" or name == "blue-baby")
        or stage == 12 and name == "delirium"
    if
        step == "boss-loot"
        and canReturn
        and not terminalDoorChecked
        and not (victoryLapTest or victoryNoTest)
        and t - stepAt > 100
    then
        local target
        actor(1, function()
            local room = Game():GetRoom()
            assert(room:IsClear(), "Terminal room lost its clear state")
            target = bossDoor(room)
        end)
        assert(target, "Cleared terminal Boss door did not open")
        -- This check follows a specific pair of native doors. Maze routing
        -- has its own fixture, and can deliberately pick another room here.
        local level = Game():GetLevel()
        local maze = level:GetCurses() & LevelCurse.CURSE_OF_MAZE
        if maze ~= 0 then
            level:RemoveCurses(maze)
            report("TERMINAL_DOOR_MAZE_SUSPENDED")
        end
        terminalDoor = { arena = position.index, neighbor = target, maze = maze }
        assert(native.rooms_move(1, target, position.dimension, -1))
        mark("terminal-door-out", t)
        return true
    end
    return false
end
local function advance(t)
    if not native.rooms_ready() then
        return
    end
    local level, name = Game():GetLevel(), cases[caseIndex]
    local stage, kind = level:GetStage(), level:GetStageType()
    observeFloor()
    if checkTerminalDoor(t, stage, name) then
        return
    end
    if step == "boss-enter" and bossEntryTarget then
        if t - stepAt <= BOSS_ENTRY_SETTLE_TICKS then
            return
        end
        local actual = assert(native.rooms_positions()[tostring(bossEntrySlot)])
        if actual.index ~= bossEntryTarget or actual.dimension ~= 0 then
            assert(t - bossEntryAt < BOSS_ENTRY_TIMEOUT_TICKS, "Boss entry kept redirecting")
            report(
                "BOSS_ENTRY_REDIRECT requested="
                    .. bossEntryTarget
                    .. " actual="
                    .. actual.index
                    .. " dimension="
                    .. actual.dimension
            )
            -- Curse of the Maze may redirect the queued native entry. Retry
            -- the generated room before combat or waiting for its loot.
            move(bossEntryTarget, t, nil, bossEntrySlot)
            mark("boss-enter", t)
            return
        end
        -- Mother subsequently enters a separate arena through the native
        -- hole. Only confirm the initial room, before that transition.
        bossEntryTarget = nil
    end
    if homeOnly and debug10 and not debug10BeastWalking and level:GetCurrentRoomIndex() == -10 then
        local beast
        actor(1, function()
            for _, e in ipairs(Isaac.GetRoomEntities()) do
                if e.Type == 951 then
                    beast = true
                end
            end
        end)
        if beast then
            assert(
                native.rooms_positions()["0"].index == -10,
                "Debug Dogma left the host outside Beast"
            )
            -- Keep debug damage enabled throughout Dogma's native death and
            -- scene change. Pause it only in the resulting Beast arena to
            -- measure actual controls before the next boss can die.
            Isaac.ExecuteCommand("debug 10")
            debug10Enabled, debug10BeastWalking = false, true
            homeWalking, homeMovement, homeOrigin = true, false, nil
            homeDistance, homeWalkReadyAt = 0, nil
            mark("dogma-walk", t)
            report("NATIVE_DEBUG10_BEAST_ARENA both_peers=-10 damage_paused_for_movement=true")
        end
    end
    if step == "init" and t > 30 then
        for slot = 0, 1 do
            actor(slot, protect)
        end
        if name == "mega-satan" then
            actor(1, function(p)
                p:AddCollectible(238)
                p:AddCollectible(239)
            end)
            report("PREREQUISITE_FIXTURE key_pieces=238,239")
        elseif name == "mother" then
            actor(1, function(p)
                p:AddCollectible(626)
                p:AddCollectible(627)
            end)
            report("PREREQUISITE_FIXTURE knife_pieces=626,627")
        end
        if campaign then
            assert(stage == 1 and kind < 4, "Campaign did not start on the first normal floor")
            mark("source-wait", t)
            report("CAMPAIGN_START first_floor=1 boss_entry=fixture transitions=native")
        else
            prepare(
                (victoryLapTest or victoryNoTest) and 11
                    or name == "ascent" and (homeOnly and 13 or crawlspaceTest and 6 or 1)
                    or name == "mother" and 1
                    or name == "delirium" and 8
                    or 6,
                name == "mother" and StageType.STAGETYPE_REPENTANCE or 0,
                t
            )
        end
    elseif step == "source-wait" and t - stepAt > 140 then
        if homeOnly then
            mark("floor-arrived", t)
        else
            boss(t)
        end
    elseif step == "floor-wait" then
        if stage ~= previousStage or kind ~= previousType then
            contact, exitContact, exitDirection = nil, nil, nil
            mark("floor-arrived", t)
            report("ARRIVED stage=" .. stage .. " type=" .. kind)
            lastFloor = stage .. ":" .. kind
        elseif exitContact then
            local positions = native.rooms_positions()
            if
                positions["0"]
                and positions["1"]
                and positions["0"].index == positions["1"].index
                and positions["0"].dimension == positions["1"].dimension
            then
                -- In the shared room the other actor may be standing on the
                -- closed trapdoor. Leave space for its native opening animation.
                actor(0, function(p)
                    local room = Game():GetRoom()
                    p.Position = room:GetClampedPosition(exitContact + Vector(0, 96), 32)
                    p.Velocity = Vector.Zero
                end)
            end
            actor(1, function(p)
                -- Walk into the native exit after its opening animation.
                -- A stationary overlap can miss its first collision.
                -- Approach away from the adjacent Cathedral light so the
                -- fixture cannot select that route while backing off.
                local away = (t - stepAt) % 90 < 20
                p.Position = exitContact
                    + exitDirection * (away and EXIT_APPROACH_DISTANCE or EXIT_CONTACT_OFFSET)
                p.Velocity = exitDirection * (away and -1 or 1)
                if (t - stepAt) % 120 == 0 then
                    local room = Game():GetRoom()
                    local grid = room:GetGridEntity(room:GetGridIndex(exitContact))
                    report(
                        "EXIT_CONTACT kind="
                            .. (grid and grid:GetType() or -1)
                            .. " state="
                            .. (grid and grid.State or -1)
                            .. " animation="
                            .. (grid and grid:GetSprite():GetAnimation() or "none")
                            .. " frame="
                            .. (grid and grid:GetSprite():GetFrame() or -1)
                            .. " x="
                            .. p.Position.X
                            .. " y="
                            .. p.Position.Y
                    )
                end
            end)
        end
    elseif step == "floor-arrived" and t - stepAt > 130 then
        if name == "mega-satan" and stage == 11 then
            move(level:GetStartingRoomIndex(), t)
            mark("mega-door", t)
        elseif name == "ascent" and stage == 13 then
            bedroom = findRoom(function(d)
                return d.Data.Type == 1 and d.Data.Variant == 3
            end)
            living = findRoom(function(d)
                return d.Data.Type == 1 and d.Data.Variant == 4
            end)
            assert(bedroom and living, "Missing native Home rooms")
            move(bedroom, t)
            mark("home-bed", t)
        elseif name == "ascent" and Game():GetStateFlag(GameStateFlag.STATE_BACKWARDS_PATH) then
            local first = findRoom(function(d)
                return d.Data.Type == 1
                    and d.Data.Variant ~= 10000
                    and d.SafeGridIndex ~= level:GetCurrentRoomIndex()
            end)
            assert(first, "Missing Ascent first room")
            move(first, t)
            mark("ascent-first", t)
        elseif stage == 12 then
            local delirium = findRoom(function(d)
                if d.Data.Type == RoomType.ROOM_BOSS then
                    report(
                        "VOID_BOSS index="
                            .. d.SafeGridIndex
                            .. " variant="
                            .. d.Data.Variant
                            .. " shape="
                            .. d.Data.Shape
                            .. " distance="
                            .. d.DeliriumDistance
                            .. " name="
                            .. d.Data.Name
                    )
                end
                return hasSpawn(d.Data, EntityType.ENTITY_DELIRIUM)
                    or hasSpawn(d.OverrideData, EntityType.ENTITY_DELIRIUM)
            end)
            assert(delirium, "Missing native Delirium room")
            boss(t, delirium)
        else
            boss(t)
        end
    elseif step == "boss-enter" and t - stepAt > 130 then
        actor(bossEntrySlot, function(p)
            -- Native entry can leave the actor against a closed door with
            -- residual velocity. Keep scripted combat inside when it opens.
            p.Position, p.Velocity = Game():GetRoom():GetCenterPos(), Vector.Zero
        end)
        mark("boss-fight", t)
    elseif step == "boss-enter" and name == "mega-satan" and stage == 11 and t - stepAt > 40 then
        actor(1, function(p)
            if t - stepAt == 41 then
                report(
                    "NATIVE_MEGA_ENTRY variant="
                        .. p.Variant
                        .. " x="
                        .. p.Position.X
                        .. " y="
                        .. p.Position.Y
                )
            end
            -- Native room entry places the player below y=540. Walking north
            -- of that line starts the background's Mega Satan introduction.
            p.Position, p.Velocity = Vector(320, 440), Vector(0, -1)
        end)
    elseif
        step == "boss-enter"
        and name == "mother"
        and stage == 8
        and kind >= 4
        and t - stepAt > 40
    then
        actor(bossEntrySlot, function(p)
            -- Corpse II's Boss room contains the native hole into the arena.
            -- Contact it after Room::Init has placed the entering player.
            p.Position, p.Velocity = Game():GetRoom():GetCenterPos(), Vector(1, 0)
        end)
    elseif step == "boss-fight" then
        if fight(t) and t - stepAt > 120 then
            mark("boss-loot", t)
            report("NATIVE_BOSS_CLEAR stage=" .. stage .. " type=" .. kind)
        end
    elseif step == "boss-loot" and t - stepAt > 100 then
        if stage == 6 and kind < 4 then
            photo = (name == "blue-baby" or name == "ascent") and 327 or 328
            local owned
            actor(1, function(p)
                owned = p:HasCollectible(photo)
            end)
            -- Native collision may collect the photo during the loot delay,
            -- removing its pedestal before this scan starts.
            if owned or pick(PickupVariant.PICKUP_COLLECTIBLE, photo) then
                mark("photo", t)
            end
        elseif name == "mother" and stage == 6 and kind >= 4 then
            if Game():GetStateFlag(GameStateFlag.STATE_MAUSOLEUM_HEART_KILLED) then
                -- The heart room has no trapdoor. Return through the flesh
                -- door to Mom's room, whose native exit now leads to Corpse.
                local mom = findRoom(function(d)
                    return d.Data.Type == RoomType.ROOM_BOSS and d.SafeGridIndex >= 0
                end)
                assert(mom, "Missing native Mausoleum Mom room")
                move(mom, t)
                mark("entrance", t)
                report("NATIVE_MAUSOLEUM_HEART_RETURN")
            else
                mark("mother-door", t)
            end
        elseif stage == 11 or stage == 12 or name == "mother" and stage == 8 and kind >= 4 then
            useChest("ending-chest", t)
        elseif name == "delirium" and stage == 8 then
            specialEntrance(GridRooms.ROOM_BLUE_WOOM_IDX, t)
        elseif name == "delirium" and stage == 9 then
            specialEntrance(-9, t)
        elseif stage == 10 then
            useChest("chest-floor", t)
        elseif name == "mother" and (stage == 2 or stage == 4) then
            specialEntrance(GridRooms.ROOM_SECRET_EXIT_IDX, t)
        elseif stage == 8 and name == "blue-baby" then
            useEffect(EffectVariant.HEAVEN_LIGHT_DOOR, t)
        else
            useExit(GridEntityType.GRID_TRAPDOOR, t)
        end
    elseif step == "photo" then
        local has
        actor(1, function(p)
            has = p:HasCollectible(photo)
        end)
        if has and t - stepAt > 100 then
            report("NATIVE_PHOTO owned=" .. photo)
            if name == "ascent" then
                actor(1, function(p)
                    p:UseCard(Card.CARD_FOOL)
                end)
                mark("strange-door", t)
            else
                useExit(GridEntityType.GRID_TRAPDOOR, t)
            end
        end
    elseif step == "entrance" and t - stepAt > 100 then
        useExit(GridEntityType.GRID_TRAPDOOR, t)
    elseif step == "chest-floor" then
        if stage == 11 then
            mark("floor-arrived", t)
            contact = nil
            report("NATIVE_PHOTO_CHEST destination=" .. stage .. ":" .. kind)
        end
    elseif step == "mega-door" or step == "strange-door" or step == "mother-door" then
        local destination
        actor(1, function(p)
            protect(p)
            local room = Game():GetRoom()
            for slot = 0, 7 do
                local door = room:GetDoor(slot)
                if door then
                    local wanted = step == "mega-door" and door.TargetRoomIndex == -7
                        or step == "strange-door" and door.TargetRoomIndex == -10
                        or step == "mother-door" and door.TargetRoomType == RoomType.ROOM_BOSS
                    if wanted then
                        door:TryUnlock(p, false)
                        if step == "mother-door" then
                            shoot = ({ [0] = 4, [1] = 6, [2] = 5, [3] = 7 })[slot % 4]
                            p.Position = door.Position
                                + ({
                                        [0] = Vector(1, 0),
                                        [1] = Vector(0, 1),
                                        [2] = Vector(-1, 0),
                                        [3] = Vector(0, -1),
                                    })[slot % 4]
                                    * 60
                        else
                            p.Position = door.Position
                        end
                        if door:IsOpen() then
                            destination = door.TargetRoomIndex
                        end
                    end
                end
            end
        end)
        if destination then
            local old = step
            shoot = -1
            move(destination, t)
            mark(old == "strange-door" and "entrance" or "boss-enter", t)
            report("NATIVE_ROUTE_DOOR opened=" .. destination)
        end
    elseif
        step == "ascent-first"
        and crawlspaceTest
        and crawlspaceReturns < 2
        and t - stepAt > 110
        and findRoom(function(d)
            return d.Data.Type == RoomType.ROOM_TREASURE
        end)
        and findRoom(function(d)
            return d.Data.Type == RoomType.ROOM_BOSS
        end)
    then
        crawlspaceSource = assert(
            findRoom(function(d)
                return d.Data.Type == RoomType.ROOM_TREASURE
            end),
            "Missing native Ascent item room"
        )
        crawlspaceBoss = assert(
            findRoom(function(d)
                return d.Data.Type == RoomType.ROOM_BOSS
            end),
            "Missing native Ascent Boss room"
        )
        assert(crawlspaceSource ~= crawlspaceBoss)
        move(crawlspaceBoss, t, 0, 0)
        move(crawlspaceSource, t)
        mark("crawlspace-ready", t)
    elseif step == "crawlspace-ready" and t - stepAt > 110 then
        actor(1, function(p)
            assert(level:GetCurrentRoomIndex() == crawlspaceSource)
            local room = Game():GetRoom()
            crawlspaceEntrance = room:FindFreePickupSpawnPosition(Vector(160, 220), 0, true)
            local index = room:GetGridIndex(crawlspaceEntrance)
            room:RemoveGridEntity(index, 0, false)
            assert(room:SpawnGridEntity(index, GridEntityType.GRID_STAIRS, 0, 1234, 0))
            crawlspaceEntrance = room:GetGridPosition(index)
            p.Position = crawlspaceEntrance + Vector(60, 0)
        end)
        mark("crawlspace-enter", t)
    elseif step == "crawlspace-enter" then
        if native.rooms_positions()["1"].index == -4 then
            actor(1, function()
                assert(
                    level.DungeonReturnRoomIndex == crawlspaceSource,
                    "Crawlspace lost its item-room origin"
                )
                local room = Game():GetRoom()
                local kinds = {}
                crawlspaceExit, crawlspaceDirection, crawlspaceAction = nil, Vector(-1, 0), 0
                local ladder
                for i = 0, room:GetGridSize() - 1 do
                    local g = room:GetGridEntity(i)
                    if g then
                        kinds[#kinds + 1] = g:GetType() .. ":" .. g:GetVariant()
                        if g:GetType() == GridEntityType.GRID_STAIRS then
                            crawlspaceExit = g.Position
                        elseif
                            g:GetType() == GridEntityType.GRID_DECORATION
                            and g:GetVariant() == 10
                            and (not ladder or g.Position.Y < ladder.Y)
                        then
                            ladder = g.Position
                        end
                    end
                end
                if not crawlspaceExit and ladder then
                    crawlspaceExit, crawlspaceDirection, crawlspaceAction = ladder, Vector(0, -1), 1
                end
                for slot = 0, 7 do
                    local door = room:GetDoor(slot)
                    if door and door.TargetRoomIndex == crawlspaceSource then
                        crawlspaceExit = door.Position
                        crawlspaceDirection = ({
                            Vector(-1, 0),
                            Vector(0, -1),
                            Vector(1, 0),
                            Vector(0, 1),
                        })[door.Direction + 1]
                        crawlspaceAction = door.Direction
                    end
                end
                report(
                    "CRAWLSPACE_ENTER origin="
                        .. crawlspaceSource
                        .. " grids="
                        .. table.concat(kinds, ",")
                )
                -- The dungeon's decoration-10 ladder exits through its top.
                -- Climb the actual ladder; there is no horizontal room door.
                assert(crawlspaceExit, "Missing native dungeon ladder or exit")
            end)
            mark("crawlspace-return", t)
        else
            actor(1, function(p)
                local away = (t - stepAt) % 60 < 20
                p.Position = crawlspaceEntrance + Vector(away and 60 or 4, 0)
                p.Velocity = Vector(away and -1 or 1, 0)
            end)
        end
    elseif step == "crawlspace-return" then
        assert(native.rooms_positions()["0"].index == crawlspaceBoss)
        if native.rooms_positions()["1"].index ~= -4 then
            assert(
                native.rooms_positions()["1"].index == crawlspaceSource,
                "Guest returned to the host Boss room"
            )
            crawlspaceReturns = crawlspaceReturns + 1
            shoot = -1
            report(
                "ASCENT_RETURN count="
                    .. crawlspaceReturns
                    .. " guest="
                    .. crawlspaceSource
                    .. " host="
                    .. crawlspaceBoss
            )
            mark(crawlspaceReturns == 2 and "ascent-first" or "crawlspace-ready", t)
        elseif t - stepAt > 110 then
            actor(1, function(p)
                assert(
                    level.DungeonReturnRoomIndex == crawlspaceSource,
                    "Host scope overwrote the return origin"
                )
                local away = (t - stepAt) % 60 < 20
                p.Position = crawlspaceExit + crawlspaceDirection * (away and -60 or 4)
                p.Velocity = crawlspaceDirection * (away and -1 or 1)
            end)
            shoot = crawlspaceAction
        end
    elseif step == "ascent-first" and t - stepAt > 110 then
        local exit = findRoom(function(d)
            return d.Data.Type == 1 and d.Data.Variant == 10000
        end)
        assert(exit, "Missing native upward exit")
        move(exit, t)
        mark("ascent-exit", t)
    elseif step == "ascent-exit" and t - stepAt > 110 then
        if not useEffect(EffectVariant.HEAVEN_LIGHT_DOOR, t) then
            if not useExit(GridEntityType.GRID_TRAPDOOR, t) then
                useExit(GridEntityType.GRID_STAIRS, t)
            end
        end
    elseif step == "home-bed" and t - stepAt > 110 then
        if pick(PickupVariant.PICKUP_BED) then
            mark("home-sleep", t)
        end
    elseif step == "home-sleep" and kind == 1 then
        contact = nil
        mark("home-night", t)
        report("NATIVE_HOME_NIGHT")
    elseif step == "home-night" and t - stepAt > 180 then
        if homeOnly then
            homeWalking, homeWalkReadyAt = true, nil
            mark("home-walk", t)
        else
            move(living, t)
            mark("dogma-tv", t)
        end
    elseif step == "dogma-tv" then
        if host and debug10 and not debug10Enabled then
            Isaac.ExecuteCommand("debug 10")
            debug10Enabled = true
            report("DEBUG10_ENABLED")
        end
        actor(0, protect)
        local found
        actor(1, function(p)
            protect(p)
            for _, e in ipairs(Isaac.GetRoomEntities()) do
                if e.Type == 950 then
                    found = true
                elseif e.Type == 960 and e.Variant == 4 then
                    p.Position = e.Position + Vector(0, 36)
                    p.Velocity = Vector.Zero
                end
            end
        end)
        if found and t - stepAt > 20 then
            actor(0, function()
                local arena = Game():GetLevel():GetRoomByIdx(living, 0)
                assert(
                    arena.Data and Game():GetRoom():GetRoomShape() == arena.Data.Shape,
                    "Host did not arrive in the native Dogma arena"
                )
                assert(
                    Game():GetLevel():GetCurrentRoomIndex() == living,
                    "Host remained outside the Dogma arena"
                )
            end)
            report("NATIVE_DOGMA_ARENA both_peers=" .. living)
            if homeOnly then
                actor(1, function(p)
                    homeOrigin, homeDistance = p.Position, 0
                end)
                homeWalking = true
                mark("dogma-walk", t)
            else
                mark("beast-fight", t)
            end
        end
    elseif step == "dogma-walk" or step == "home-walk" then
        actor(0, protect)
        actor(1, function(p)
            protect(p)
            local ready = p.ControlsEnabled
                and p:AreControlsEnabled()
                and p:IsExtraAnimationFinished()
            if not ready then
                homeWalkReadyAt = nil
                if (t - stepAt) % 150 == 1 then
                    report(
                        "DOGMA_CONTROLS enabled="
                            .. tostring(p.ControlsEnabled)
                            .. " allowed="
                            .. tostring(p:AreControlsEnabled())
                            .. " extra_finished="
                            .. tostring(p:IsExtraAnimationFinished())
                            .. " cooldown="
                            .. p.ControlsCooldown
                            .. " animation="
                            .. p:GetSprite():GetAnimation()
                    )
                end
                assert(t - stepAt < 900, "Native Home controls remain locked at " .. step)
                return
            end
            if not homeWalkReadyAt then
                homeWalkReadyAt, homeOrigin, homeDistance = t, p.Position, 0
                homeWalkPrevious, homeWalkMotion = p.Position, 0
            end
            homeDistance = math.max(homeDistance, (p.Position - homeOrigin):Length())
            local delta = (p.Position - homeWalkPrevious):Length()
            if delta > 0.01 and delta < 20 then
                homeWalkMotion = homeWalkMotion + 1
            end
            homeWalkPrevious = p.Position
            if t - homeWalkReadyAt > 100 then
                assert(
                    homeDistance > 10 and homeWalkMotion > 20,
                    "Guest input cannot move in the Dogma arena"
                )
                report(
                    (
                        step == "home-walk" and "NATIVE_HOME_WAKE_MOVEMENT distance="
                        or debug10BeastWalking and "NATIVE_BEAST_AFTER_DEBUG10_MOVEMENT distance="
                        or "NATIVE_DOGMA_MOVEMENT distance="
                    )
                        .. homeDistance
                        .. " walking_ticks="
                        .. homeWalkMotion
                )
                homeWalking, homeWalkReadyAt = false, nil
                if step == "home-walk" then
                    homeWakeMovement = true
                else
                    homeMovement = true
                    if debug10BeastWalking then
                        Isaac.ExecuteCommand("debug 10")
                        debug10Enabled = true
                        report("DEBUG10_RESUMED")
                    end
                    mark("beast-fight", t)
                end
            end
        end)
        if homeWakeMovement and step == "home-walk" then
            move(living, t)
            mark("dogma-tv", t)
        end
        if homeMovement then
            actor(0, function(p)
                assert(
                    p.ControlsEnabled and p:AreControlsEnabled(),
                    "Host Dogma controls remain disabled"
                )
            end)
        end
    elseif step == "beast-fight" then
        fight(t)
    end
    -- Dad's Note replaces the Mausoleum boss when the Strange Door selected
    -- the route. Use the generated pickup, never manufacture the route flags.
    if
        name == "ascent"
        and stage == 6
        and kind >= 4
        and step == "boss-enter"
        and t - stepAt > 110
    then
        if pick(PickupVariant.PICKUP_COLLECTIBLE, 668) then
            mark("note", t)
        end
    elseif
        step == "note"
        and Game():GetStateFlag(GameStateFlag.STATE_BACKWARDS_PATH)
        and t - stepAt > 150
    then
        previousStage, previousType = -1, -1
        contact = nil
        mark("floor-arrived", t)
        report("NATIVE_DADS_NOTE_ASCENT")
    end
    chestMove = -1
    if contact then
        local e = contact.Ref
        if not e or not e:Exists() or e:IsDead() then
            contact = nil
        else
            actor(1, function(p)
                if approachingChest() and t % 120 == 0 then
                    local pickup, sprite = e:ToPickup(), e:GetSprite()
                    report(
                        "CHEST_STATE state="
                            .. pickup.State
                            .. " touched="
                            .. tostring(pickup.Touched)
                            .. " animation="
                            .. sprite:GetAnimation()
                            .. " frame="
                            .. sprite:GetFrame()
                            .. " playing="
                            .. tostring(sprite:IsPlaying(sprite:GetAnimation()))
                            .. " wait="
                            .. pickup.Wait
                            .. " collision="
                            .. pickup.EntityCollisionClass
                            .. " seed="
                            .. pickup.InitSeed
                            .. " player_collision="
                            .. p.EntityCollisionClass
                            .. " player_controller="
                            .. p.ControllerIndex
                            .. " cooldown="
                            .. p.ControlsCooldown
                            .. " controls="
                            .. tostring(p.ControlsEnabled)
                            .. " effective_controls="
                            .. tostring(p:AreControlsEnabled())
                            .. " extra_done="
                            .. tostring(p:IsExtraAnimationFinished())
                            .. " player_x="
                            .. p.Position.X
                            .. " player_y="
                            .. p.Position.Y
                            .. " player_animation="
                            .. p:GetSprite():GetAnimation()
                            .. " presentation="
                            .. tostring(native.presentation_active())
                    )
                    for _, other in ipairs(Isaac.GetRoomEntities()) do
                        if other.Type == 5 and other.Variant == 340 then
                            report(
                                "CHEST_ENTITY seed="
                                    .. other.InitSeed
                                    .. " state="
                                    .. other:ToPickup().State
                                    .. " wait="
                                    .. other:ToPickup().Wait
                                    .. " collision="
                                    .. other.EntityCollisionClass
                                    .. " x="
                                    .. other.Position.X
                                    .. " y="
                                    .. other.Position.Y
                            )
                        end
                    end
                end
                if
                    approachingChest()
                    or step == "floor-wait" and e.Type == EntityType.ENTITY_EFFECT
                then
                    -- Approach chests and lights through normal guest input.
                    -- Repeated positioning can miss their native collision
                    -- or interfere with an entrance animation already begun.
                    if not p:IsExtraAnimationFinished() then
                        return
                    end
                    if t - stepAt < 20 or t % 90 < 20 then
                        p.Position, p.Velocity = e.Position + Vector(60, 0), Vector.Zero
                    else
                        chestMove = 0
                    end
                else
                    p.Position, p.Velocity = e.Position + Vector(4, 0), Vector(1, 0)
                end
            end)
        end
    end
    actor(1, function()
        for _, e in ipairs(Isaac.GetRoomEntities()) do
            local npc = e:ToNPC()
            if npc and npc.V2.X ~= npc.V2.X and not scratchReported[e.Type] then
                scratchReported[e.Type] = true
                report(
                    "NPC_SCRATCH type="
                        .. e.Type
                        .. " variant="
                        .. e.Variant
                        .. " v2x_bits="
                        .. string.format("%08x", string.unpack(">I4", string.pack(">f", npc.V2.X)))
                )
            end
        end
    end)
    assert(
        t - stepAt
            < (
                step == "beast-fight"
                    and ((dogmaWarning or name == "ascent" and not homeOnly) and 10000 or 3500)
                or 1500
            ),
        "Route stalled at " .. step .. " stage=" .. stage .. ":" .. kind
    )
end
local gate = native.net_gate
native.net_gate = function(capture, before, collect, restore, present, beginFloor)
    return gate(
        function()
            local beastMove = beastLayerProbe and beastLayerProbe.direction(host and 0 or 1) or -1
            if
                beastMove >= 0
                or terminalWalking
                or not host and (shoot >= 0 or homeWalking or chestMove >= 0)
            then
                local values = {}
                local triggered = not host
                        and chestMove >= 0
                        and lastChestInput ~= chestMove
                        and (1 << chestMove)
                    or 0
                lastChestInput = chestMove
                local direction = ({ 0, 2, 1, 3 })[math.floor(native.api_info().tick / 12) % 4 + 1]
                for action = 0, testInput.actionCount - 1 do
                    values[action] = (
                        beastMove >= 0 and action == beastMove
                        or (homeWalking or terminalWalking) and action == direction
                        or not homeWalking and not terminalWalking and chestMove >= 0 and action == chestMove
                        or not homeWalking
                            and not terminalWalking
                            and chestMove < 0
                            and action == shoot
                    )
                            and testInput.maxValue
                        or 0
                end
                return testInput.encode({ values = values, triggered = triggered })
            end
            lastChestInput = -1
            return capture()
        end,
        function(t, n, bytes)
            before(t, n, bytes)
            advance(t)
        end,
        function(slot, t)
            local bytes, stable = collect(slot, t)
            if not bytes then
                return bytes, stable
            end
            if homeOnly and slot == 0 then
                checkHomeVisual(_IsaacLanState.decode(bytes, stable)[16])
            end
            return string.pack(">s4", bytes) .. _IsaacLanState.encode({
                caseIndex,
                step,
                shoot,
                homeWalking,
                terminalWalking,
                debug10BeastWalking,
                crawlspaceReturns,
                chestMove,
                beastLayerProbe and beastLayerProbe.capture() or false,
            }),
                stable
        end,
        function(bytes, t, ack, betweenUpdates, stable)
            local body, pos = string.unpack(">s4", bytes)
            local meta = _IsaacLanState.decode(bytes:sub(pos))
            local ok = restore(body, t, ack, betweenUpdates, stable)
            if ok == false then
                return false
            end
            if crawlspaceTest then
                assert(native.api_with_local_view(function()
                    assert(
                        returnContext.capture() == _IsaacLanState.decode(body, stable)[11][7],
                        "Replica crawlspace return context differs"
                    )
                end))
            end
            if beastLayerProbe then
                beastLayerProbe.restore(meta[9])
            end
            assert(meta[1] == caseIndex, "Ending case changed without a native win")
            terminalWalking = meta[5]
            crawlspaceReturns = meta[7]
            chestMove = meta[8]
            if meta[6] and not debug10BeastWalking then
                debug10BeastWalking = true
                homeOrigin, homeDistance, homeMovement = nil, 0, false
            end
            snapshots = snapshots + 1
            observeFloor()
            if homeOnly then
                checkHomeVisual(_IsaacLanState.decode(body, stable)[16])
            end
            observed[meta[2]] = (observed[meta[2]] or 0) + 1
            shoot = meta[3]
            homeWalking = meta[4]
            if homeOnly and meta[2] == "home-walk" then
                local p = Isaac.GetPlayer(assert(native.rooms_heads()["1"]))
                replicaWakeOrigin = replicaWakeOrigin or p.Position
                replicaWakeDistance =
                    math.max(replicaWakeDistance, (p.Position - replicaWakeOrigin):Length())
                if replicaWakePrevious then
                    local delta = (p.Position - replicaWakePrevious):Length()
                    if p:IsExtraAnimationFinished() and delta > 0.01 and delta < 40 then
                        replicaWakeMotion = replicaWakeMotion + 1
                    end
                end
                replicaWakePrevious = p.Position
            elseif homeOnly and meta[2] == "dogma-tv" and not homeWakeMovement then
                local p = Isaac.GetPlayer(assert(native.rooms_heads()["1"]))
                assert(
                    p.ControlsEnabled and p:AreControlsEnabled(),
                    "Replica remains locked after waking"
                )
                assert(
                    replicaWakeDistance > 10 and replicaWakeMotion > 5,
                    "Replica did not display walking after waking"
                )
                homeWakeMovement = true
                report(
                    "NATIVE_HOME_WAKE_MOVEMENT replica_distance="
                        .. replicaWakeDistance
                        .. " walking_snapshots="
                        .. replicaWakeMotion
                )
            end
            if homeOnly and (meta[2] == "dogma-walk" or meta[2] == "beast-fight") then
                local p = Isaac.GetPlayer(assert(native.rooms_heads()["1"]))
                homeOrigin = homeOrigin or p.Position
                homeDistance = math.max(homeDistance, (p.Position - homeOrigin):Length())
                if meta[2] == "beast-fight" and not homeMovement then
                    assert(
                        p.ControlsEnabled and p:AreControlsEnabled(),
                        "Replica Dogma controls remain disabled"
                    )
                    assert(homeDistance > 10, "Replica did not display Dogma arena movement")
                    homeMovement = true
                end
            end
            assert(native.api_with_local_view(function()
                local warnings, replicasByID = {}, {}
                if dogmaWarning then
                    for _, v in ipairs(_IsaacLanState.decode(body, stable)[11][3]) do
                        if v[2] == 1000 and v[3] == 172 and (v[4] == 1 or v[4] == 2) then
                            warnings[v[1]] = v
                        end
                    end
                end
                for _, e in ipairs(Isaac.GetRoomEntities()) do
                    if e:Exists() then
                        local identifier = e:GetData().__isaac_lan_replica
                        if identifier then
                            replicasByID[identifier] = e
                        end
                        if e:ToNPC() then
                            observeBoss(e)
                        end
                    end
                end
                -- Native Remove marks an entity before EntityList sweeps it.
                -- Check every current snapshot entity, excluding retired ones.
                for identifier, v in pairs(warnings) do
                    local e = assert(replicasByID[identifier], "Replica Dogma effect missing")
                    local fields = _IsaacLanModules["sync/fields"].entity
                    local common = v[fields.common]
                        or native.state_decode(v[fields.nativeFields])[1]
                    assert(e.Visible == common[4], "Replica Dogma effect visibility differs")
                    if v[4] == 1 then
                        local expected = v[24]
                        assert(
                            string.pack(">ff", e.TargetPosition.X, e.TargetPosition.Y) == expected,
                            "Replica Dogma warning direction differs"
                        )
                        local x, y = string.unpack(">ff", expected)
                        if x * x + y * y > 1 and e.Visible then
                            warningFrames = warningFrames + 1
                            if warningFrames == 1 then
                                report(
                                    "DOGMA_WARNING_REPLICA tick=" .. t .. " x=" .. x .. " y=" .. y
                                )
                            end
                        end
                    elseif e.Visible then
                        attackFrames = attackFrames + 1
                        if attackFrames == 1 then
                            report("DOGMA_ATTACK_REPLICA tick=" .. t)
                        end
                    end
                end
            end))
            return ok
        end,
        present,
        function(...)
            floorEvents = floorEvents + 1
            return beginFloor(...)
        end
    )
end

-- Explicit test-only lifecycle consumed by both suite coordinators.
return {
    done = function()
        return finished
    end,
}
