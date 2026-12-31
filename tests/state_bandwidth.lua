-- Keep the workload tied to verified simulation ticks, including under a bandwidth cap.
local scenario = assert(_IsaacLanTest.bandwidth)
local projectileCount = scenario.projectileCount
local sampleMs = 500
local cooldown = 120
local walkTicks, aimTicks = 12, 20
local warmupRenders = _IsaacLanTest.host and 300 or 360
local settleTicks = 65
local native, cfg, input = assert(_IsaacLan), assert(_IsaacLanTest), assert(_IsaacLanTestInput)
local host, port, count = cfg.host, cfg.port, cfg.players
local frame, gate = _IsaacLanFrame, native.net_gate
local phases, commands = native.net_phases(), native.net_commands()
local renders, linked, chosen, started, done, selected = 0, false, false, false, false, false
local current, tick, lastTick, lastTime, lastReport = 0, 0, -1, nil, nil
local changes, maxGap, skipped = 0, 0, 0
local stages = scenario.stages
local ending, exited, t0 = stages[#stages].finish, false, nil
local walk = {
    ButtonAction.ACTION_LEFT,
    ButtonAction.ACTION_UP,
    ButtonAction.ACTION_RIGHT,
    ButtonAction.ACTION_DOWN,
}
local fire = {
    ButtonAction.ACTION_SHOOTRIGHT,
    ButtonAction.ACTION_SHOOTDOWN,
    ButtonAction.ACTION_SHOOTLEFT,
    ButtonAction.ACTION_SHOOTUP,
}
local function report(msg)
    Isaac.DebugString("LAN_NETWORK " .. msg)
end
local function phase(t)
    for i, p in ipairs(stages) do
        if t < p.finish then
            return i, p.kind
        end
    end
    return #stages + 1, "end"
end
local function actions(t)
    local _, kind = phase(t)
    if kind == "action" or kind == "stress" then
        local off = cfg.peerIndex
        return walk[(math.floor(t / walkTicks) + off * 2) % #walk + 1],
            fire[(math.floor(t / aimTicks) + off) % #fire + 1]
    end
end
-- The regular bandwidth test substitutes the serialized controls. For
-- prediction measurements the native preview must see the same transitions.
local drivePad = scenario.physicalInput and not host
local padButtons = {
    [ButtonAction.ACTION_LEFT] = 0x0004,
    [ButtonAction.ACTION_UP] = 0x0001,
    [ButtonAction.ACTION_RIGHT] = 0x0008,
    [ButtonAction.ACTION_DOWN] = 0x0002,
    [ButtonAction.ACTION_SHOOTRIGHT] = 0x2000,
    [ButtonAction.ACTION_SHOOTDOWN] = 0x1000,
    [ButtonAction.ACTION_SHOOTLEFT] = 0x4000,
    [ButtonAction.ACTION_SHOOTUP] = 0x8000,
}
local lastButtons, padVerified
local function updatePad()
    local dir, aim = actions(tick)
    local buttons = dir and (padButtons[dir] | padButtons[aim]) or 0
    if buttons ~= lastButtons then
        report(("BW_PAD tick=%d ms=%d buttons=%d"):format(tick, native.api_info().nowMs, buttons))
        native.test_gamepad(buttons)
        lastButtons = buttons
    end
end
local followers = {
    CollectibleType.COLLECTIBLE_BROTHER_BOBBY,
    CollectibleType.COLLECTIBLE_SISTER_MAGGY,
    CollectibleType.COLLECTIBLE_LITTLE_STEVEN,
}
local function addFollowers(player)
    for _, item in ipairs(followers) do
        player:AddCollectible(item, 0, false)
    end
end
-- Keep the normal pressure run unchanged. The loaded run exercises larger
-- inventories and native shooting familiars in the same room as the party.
local passives = {
    CollectibleType.COLLECTIBLE_SAD_ONION,
    CollectibleType.COLLECTIBLE_PENTAGRAM,
    CollectibleType.COLLECTIBLE_STEVEN,
    CollectibleType.COLLECTIBLE_WIRE_COAT_HANGER,
}
local copies, loadTick, verifiedLoad = 8, 30, false
local function verifyLoad()
    local heads = native.rooms_heads()
    for slot = 0, count - 1 do
        local player = Isaac.GetPlayer(heads[tostring(slot)])
        for _, item in ipairs(passives) do
            assert(player:GetCollectibleNum(item) == copies, "Benchmark inventory differs")
        end
    end
    assert(#Isaac.FindByType(EntityType.ENTITY_FAMILIAR) >= count * #followers)
    verifiedLoad = true
    report("BW_LOAD verified")
end
local initialRoom
local function sample(s)
    local t = s.verified
    if t < 0 then
        return
    end
    tick = t
    if scenario.loaded and not verifiedLoad and t >= loadTick + settleTicks then
        verifyLoad()
    end
    local room = Game():GetLevel():GetCurrentRoomIndex()
    initialRoom = initialRoom or room
    assert(scenario.split or t >= ending or room == initialRoom, "Player left the benchmark room")
    local now = native.api_info().nowMs
    t0 = t0 or now
    if lastTick ~= t then
        if scenario.measure or scenario.split then
            report(
                ("BW_STATE tick=%d ms=%d begin_us=%d end_us=%d decoded_us=%d"):format(
                    t,
                    now,
                    s.viewBeginUs or 0,
                    s.viewEndUs or 0,
                    s.viewDecodedUs or 0
                )
            )
        end
        if lastTime then
            maxGap = math.max(maxGap, now - lastTime)
        end
        skipped = skipped + math.max(0, t - lastTick - 1)
        changes = changes + 1
        lastTime, lastTick = now, t
    end
    local i, kind = phase(t)
    if not lastReport or now - lastReport >= sampleMs or i ~= current then
        local shots = #Isaac.FindByType(EntityType.ENTITY_PROJECTILE)
        local tears = #Isaac.FindByType(EntityType.ENTITY_TEAR)
        maxGap = math.max(maxGap, now - lastTime)
        report(
            ("BW phase=%d kind=%s ms=%d tick=%d updates=%d skips=%d gap=%d ping=%d shots=%d tears=%d room=%d familiars=%d"):format(
                i,
                kind,
                now - t0,
                t,
                changes,
                skipped,
                maxGap,
                s["ping" .. (host and 1 or s.slot)] or -1,
                shots,
                tears,
                room,
                scenario.split and #Isaac.FindByType(EntityType.ENTITY_FAMILIAR) or 0
            )
        )
        current, lastReport, maxGap = i, now, 0
    end
end
local owner = { Name = "Sync mode transfer test" }
Isaac.AddCallback(owner, ModCallbacks.MC_PRE_GAME_EXIT, function(_, save)
    if started then
        assert(not host or save, "No host save")
        exited = true
    end
end)
function _IsaacLanFrame()
    renders = renders + 1
    if not linked and renders >= warmupRenders then
        linked = true
        _IsaacLanCommand(host and "host" or "join", host and port or "127.0.0.1:" .. port)
        report("MENU_READY")
    end
    local s = frame()
    if s.phase == phases.failed then
        report("FAILED " .. s.error)
    end
    if s.phase == phases.lobby and s.players == count and not chosen then
        assert(s.lockstep == scenario.lockstep, "Wrong negotiated mode")
        chosen = true
        _IsaacLanCommand("choose", "0:1")
    end
    if host and not selected and s.phase == phases.lobby and s.players == count then
        local ready = true
        for i = 0, count - 1 do
            ready = ready and s["ready" .. i] == 1
        end
        if ready then
            selected = true
            _IsaacLanCommand("start", "YV039KQF:0" .. string.rep(":0", math.max(4, count)))
        end
    end
    if not exited and s.phase == phases.running and s.prepared and s.verified >= 0 then
        assert(s.lockstep == scenario.lockstep)
        if not started then
            started = true
            report("BW_READY " .. s.slot)
        end
        sample(s)
        if drivePad then
            updatePad()
        end
        if host and tick >= ending + settleTicks and not done then
            assert(native.net_command(commands.saveExit))
            done = true
        end
    end
    if exited and not s.prepared and s.scene == 1 and started then
        assert(tick >= ending, "Incomplete gameplay")
        if host then
            local n, _, bots, mode = native.net_saved_info()
            assert(n == count and bots == 0 and mode, "Shared save missing")
        end
        report("PASS bandwidth")
        started = false
    end
    return s
end
-- An input arriving a tick late can drift a player through an open doorway.
-- A split party would make the client observe a different projectile workload.
local doors = {}
local function controlDoors(t)
    if t == 0 then
        local room = Game():GetRoom()
        for slot = 0, DoorSlot.NUM_DOOR_SLOTS - 1 do
            local door = room:GetDoor(slot)
            if door then
                doors[slot] = { locked = door:IsLocked(), opened = door:IsOpen() }
                door:Close(true)
                door:SetLocked(true)
            end
        end
    elseif t == ending then
        local room = Game():GetRoom()
        for slot, prior in pairs(doors) do
            local door = assert(room:GetDoor(slot))
            door:SetLocked(prior.locked)
            if prior.opened then
                door:Open()
            end
        end
    end
end
-- Update the same set of hostile projectiles. Player invulnerability prevents an
-- early game over from turning a stress window into a low-rate ending screen.
local shots = {}
local function pressure(t, shots)
    for i = 1, projectileCount do
        local ref = shots[i] and shots[i].Ref
        if not ref or not ref:Exists() then
            ref =
                Isaac.Spawn(EntityType.ENTITY_PROJECTILE, 0, 0, Vector(320, 280), Vector.Zero, nil)
            shots[i] = EntityPtr(ref)
        end
        local shot = ref:ToProjectile()
        shot.EntityCollisionClass = EntityCollisionClass.ENTCOLL_NONE
        shot.GridCollisionClass = EntityGridCollisionClass.GRIDCOLL_NONE
        shot.Height, shot.FallingSpeed, shot.FallingAccel = -20, 0, 0
        local angle = math.rad((i * 137 + t * (1 + i % 4)) % 360)
        local r = 36 + (i * 13 + t * 3) % 94
        shot.Position = Vector(320 + math.cos(angle) * r * 1.5, 280 + math.sin(angle) * r)
        shot.Velocity = Vector.FromAngle((t * 5 + i * 47) % 360) * 2
    end
end
-- Put half the team in another real room. Each room owns its projectile
-- references. Only the host creates the workload; guests measure applied views.
local splitTick, remoteShots, populated = 30, {}, false
local function splitParty(t)
    local remote = count // 2
    if t == splitTick then
        local level = Game():GetLevel()
        local list, destination = level:GetRooms()
        for i = 0, list.Size - 1 do
            local room = list:Get(i)
            if
                room.Data
                and room.Data.Type == RoomType.ROOM_DEFAULT
                and room.SafeGridIndex ~= level:GetCurrentRoomIndex()
            then
                destination = room.SafeGridIndex
                break
            end
        end
        for slot = remote, count - 1 do
            assert(native.rooms_move(slot, assert(destination), 0, -1))
        end
    end
    if t <= splitTick then
        return
    end
    -- Room moves are queued. Creating both workloads before the move commits
    -- would put all the initial projectiles in the starting room.
    if not populated then
        local positions = native.rooms_positions()
        local origin, other = positions["0"].index, positions[tostring(remote)].index
        for slot = 0, count - 1 do
            if
                origin == other
                or positions[tostring(slot)].index ~= (slot < remote and origin or other)
            then
                assert(t < splitTick + settleTicks, "Team did not finish splitting")
                return
            end
        end
    end
    local function populate(slot, projectiles)
        assert(native.rooms_with_player(slot, function()
            local game = Game()
            for index = 0, game:GetNumPlayers() - 1 do
                local player = Isaac.GetPlayer(index)
                assert(not player:IsDead() and not player:IsCoopGhost())
                player:SetMinDamageCooldown(cooldown)
                if not populated then
                    addFollowers(player)
                end
            end
            if t < ending then
                pressure(t, projectiles)
            elseif t == ending then
                for _, ptr in ipairs(projectiles) do
                    if ptr.Ref then
                        ptr.Ref:Remove()
                    end
                end
            end
        end))
    end
    populate(0, shots)
    populate(remote, remoteShots)
    populated = true
end
native.net_gate = function(capture, before, collect, restore, present, beginFloor, ...)
    local samples = 0
    local lastDisplay = -1
    local function controls()
        if drivePad then
            local bytes = capture()
            if not padVerified then
                local dir, aim = actions(tick)
                if dir then
                    local values = input.decode(bytes).values
                    if values[dir] > 0 and values[aim] > 0 then
                        report("BW_PAD verified")
                        padVerified = true
                    end
                end
            end
            return bytes
        end
        local t = scenario.lockstep and samples or tick
        samples = samples + 1
        local dir, aim = actions(t)
        if not dir then
            return input.neutral
        end
        return input.buttons((scenario.split and 0 or (1 << dir)) | (1 << aim))
    end
    return gate(
        controls,
        function(t, n, bytes)
            before(t, n, bytes)
            if not (host or scenario.lockstep) then
                return
            end
            if scenario.split then
                splitParty(t)
                return
            end
            controlDoors(t)
            local heads = native.rooms_heads()
            for slot = 0, count - 1 do
                local player = Isaac.GetPlayer(heads[tostring(slot)])
                assert(not player:IsDead() and not player:IsCoopGhost())
                player:SetMinDamageCooldown(cooldown)
                if scenario.loaded and t == loadTick then
                    for _, item in ipairs(passives) do
                        for _ = 1, copies do
                            player:AddCollectible(item, 0, false)
                        end
                    end
                    addFollowers(player)
                end
            end
            local _, kind = phase(t)
            if kind == "stress" then
                pressure(t, shots)
            elseif #shots > 0 then
                for _, ptr in ipairs(shots) do
                    if ptr.Ref then
                        ptr.Ref:Remove()
                    end
                end
                shots = {}
            end
        end,
        collect,
        restore,
        function(...)
            local applied, count = present(...)
            if scenario.measure and not host then
                -- An applied world and a more recent motion sample can both
                -- reach the same render. Count only what this frame used.
                local tickShown = applied or _IsaacLanState.lastTick
                if tickShown and tickShown > lastDisplay then
                    lastDisplay = tickShown
                    report(
                        ("BW_DISPLAY tick=%d ms=%d motion=%d shots=%d"):format(
                            tickShown,
                            native.api_info().nowMs,
                            applied and 1 or 0,
                            count or 0
                        )
                    )
                end
            end
        end,
        beginFloor,
        ...
    )
end
