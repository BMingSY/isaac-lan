-- Two ordinary co-op players. The fixture only joins and enables LANBot.
-- All navigation, combat, inventory changes and floor transitions are native.
local native, host, port = assert(_IsaacLan), _IsaacLanTest.host, _IsaacLanTest.port
local bridge = assert(_IsaacLanModules["api/public"])
local frame, gate, input = _IsaacLanFrame, native.net_gate, native.input_bot
local owner = { Name = "LANBot normal run observer" }
local phase = native.net_phases()
local scene = { menu = 1, game = 2, ending = 3 }
local ticksPerSecond, stallMs, limitMs = 30, 90000, 1200000
local launchDelay, statusPeriod, sampleSeconds = host and 300 or 360, 180, 5
local moveMask, fireMask = 0x0f, 0xf0
local gamepadConfirm, gamepadBack = 0x1000, 0x2000
local settleMs, exitTimeoutMs, pulsePeriod, pulseFrames = 3000, 30000, 30, 5
local renders, linked, chosen, active, done = 0, false, false, false, false
local moves, firing, ticks, rooms, cleared = 0, 0, 0, 0, 0
local stage, start, progress, outcome = 1
local slowMs, pauses, lastPause = 30000, 0, nil
local seed = assert(_IsaacLanTest.lanbotSeed)
local characters = assert(_IsaacLanTest.lanbotCharacters)
local function character(id)
    return assert(PlayerType["PLAYER_" .. characters[id]:upper()])
end
local floorStart, floorRooms, floorCleared, splitStart, longestSplit = nil, 0, 0, nil, 0
local function reportFloor(now)
    if floorStart then
        Isaac.DebugString(
            ("LAN_NETWORK LANBOT_RUN FLOOR stage=%d ms=%d rooms=%d cleared=%d"):format(
                stage,
                now - floorStart,
                rooms - floorRooms,
                cleared - floorCleared
            )
        )
    end
end
local terminal, endedAt, saveRequested
local shots, hits, health, lastRoom = { 0, 0 }, { 0, 0 }, {}, {}
local visited = {}
local maxStall, splitTicks, deaths = 0, 0, 0
local lastDead, coins, keys, bombs = {}, {}, {}, {}
local drops = { COINS = 0, KEYS = 0, BOMBS = 0 }
local function report(line)
    Isaac.DebugString("LAN_NETWORK LANBOT_RUN " .. line)
end
local function observeBalance(name, previous, value, id, key, room)
    if previous[id] and value < previous[id] then
        drops[name] = drops[name] + 1
        report(
            ("%s slot=%d room=%s tick=%d from=%d to=%d shop=%s"):format(
                name,
                id - 1,
                key,
                ticks,
                previous[id],
                value,
                tostring(room:GetType() == RoomType.ROOM_SHOP)
            )
        )
    end
    previous[id] = value
end
local function finish()
    if not done then
        assert(active, "Attempt ended before LANBot started")
        done = true
        report(("PASS attempt observed move_inputs=%d shoot_inputs=%d"):format(moves, firing))
    end
end
local function result(reason, ending)
    if outcome then
        return
    end
    outcome = reason
    if host then
        reportFloor(native.api_info().nowMs)
        report(
            ("SUMMARY seed=%s longest_split_s=%.2f host=%s guest=%s key_drops=%d bomb_drops=%d stalls_30s=%d"):format(
                seed,
                longestSplit / ticksPerSecond,
                characters[1],
                characters[2],
                drops.KEYS,
                drops.BOMBS,
                pauses
            )
        )
        report(
            ("RESULT outcome=%s cleared=%s stage=%d rooms=%d cleared_rooms=%d shots0=%d shots1=%d hits0=%d hits1=%d simulation_s=%.2f native_ending=%s max_stall_s=%.2f split_s=%.2f deaths=%d coin_drops=%d"):format(
                reason,
                tostring(reason == "win"),
                stage,
                rooms,
                cleared,
                shots[1],
                shots[2],
                hits[1],
                hits[2],
                ticks / ticksPerSecond,
                tostring(ending),
                maxStall / 1000,
                splitTicks / ticksPerSecond,
                deaths,
                drops.COINS
            )
        )
    end
end
local function command(args)
    local output, response = Isaac.ConsoleOutput, ""
    Isaac.ConsoleOutput = function(text)
        response = response .. text
    end
    local ok, err = pcall(_IsaacLanBotCommand, args)
    Isaac.ConsoleOutput = output
    assert(ok, err)
    if args == "status" then
        report(response:gsub("\n", ""))
    end
    if
        response:find("error=", 1, true)
        or args == "status" and not response:find("LANBOT running", 1, true)
    then
        assert(host, response)
        result("bot_error", false)
    end
end
native.input_bot = function(enabled, buttons)
    if enabled == 1 then
        moves = moves + ((buttons & moveMask) ~= 0 and 1 or 0)
        firing = firing + ((buttons & fireMask) ~= 0 and 1 or 0)
    end
    return input(enabled, buttons)
end
Isaac.AddCallback(owner, ModCallbacks.MC_POST_GAME_END, function(_, gameOver)
    if active and not terminal then
        terminal = gameOver and "death" or "win"
        endedAt = native.api_info().nowMs
        result(terminal, true)
    end
end)
Isaac.AddCallback(owner, ModCallbacks.MC_POST_FIRE_TEAR, function(_, tear)
    if host and active and not outcome then
        local p = tear.SpawnerEntity and tear.SpawnerEntity:ToPlayer()
        if p and shots[p.ControllerIndex] then
            shots[p.ControllerIndex] = shots[p.ControllerIndex] + 1
        end
    end
end)
local function observe()
    if not native.rooms_ready() or outcome then
        return
    end
    local game, now = Game(), native.api_info().nowMs
    if game:IsPaused() then
        progress = now
        return
    end
    local level = game:GetLevel()
    if not floorStart or stage ~= level:GetStage() then
        reportFloor(now)
        floorStart, floorRooms, floorCleared = now, rooms, cleared
        stage = level:GetStage()
    end
    if not start then
        assert(stage == 1 and game.Difficulty == 0 and not game:IsGreedMode())
        local actual = game:GetSeeds():GetStartSeedString():gsub(" ", "")
        assert(actual == seed, "Unexpected native LANBOT run seed " .. actual)
        report("SEED " .. actual)
        start, progress = now, now
    end
    ticks = ticks + 1
    maxStall = math.max(maxStall, now - progress)
    if now - progress >= slowMs and lastPause ~= progress then
        lastPause, pauses = progress, pauses + 1
        report(("NO_PROGRESS stage=%d tick=%d"):format(stage, ticks))
    end
    local firstRoom
    local positions, heads = native.rooms_positions(), native.rooms_heads()
    for slot = 0, 1 do
        assert(native.rooms_with_player(slot, function()
            local seat, id = tostring(slot), slot + 1
            local player = Isaac.GetPlayer(assert(heads[seat]))
            if ticks == 1 then
                assert(player:GetPlayerType() == character(id))
            end
            local hp = player:GetHearts() + player:GetSoulHearts()
            if health[id] and hp < health[id] then
                hits[id] = hits[id] + 1
            end
            health[id] = hp
            local room, pos = game:GetRoom(), positions[seat]
            local descriptor = pos.index >= 0 and level:GetRoomByIdx(pos.index, pos.dimension)
            local index = descriptor and descriptor.Data and descriptor.SafeGridIndex or pos.index
            local key = stage .. ":" .. pos.dimension .. ":" .. index
            if firstRoom and firstRoom ~= key then
                splitTicks = splitTicks + 1
                splitStart = splitStart or ticks
                longestSplit = math.max(longestSplit, ticks - splitStart + 1)
            elseif firstRoom then
                splitStart = nil
            end
            firstRoom = key
            local dead = player:IsDead() or player:IsCoopGhost()
            if dead and not lastDead[id] then
                deaths = deaths + 1
                report(
                    ("DEATH slot=%d room=%s tick=%d ghost=%s"):format(
                        slot,
                        key,
                        ticks,
                        tostring(player:IsCoopGhost())
                    )
                )
            end
            lastDead[id] = dead
            observeBalance("COINS", coins, player:GetNumCoins(), id, key, room)
            observeBalance("KEYS", keys, player:GetNumKeys(), id, key, room)
            observeBalance("BOMBS", bombs, player:GetNumBombs(), id, key, room)
            local seen = visited[key]
            if not seen then
                seen = { combat = not room:IsClear() }
                visited[key] = seen
                rooms, progress = rooms + 1, now
            end
            if lastRoom[id] ~= key then
                lastRoom[id] = key
                report(
                    ("ENTER slot=%d room=%s type=%d hp=%d items=%d"):format(
                        slot,
                        key,
                        room:GetType(),
                        hp,
                        player:GetCollectibleCount()
                    )
                )
            end
            if room:IsClear() then
                if seen.combat and not seen.cleared then
                    seen.cleared = true
                    cleared, progress = cleared + 1, now
                    report("CLEAR room=" .. key .. " total=" .. cleared)
                end
            else
                seen.combat = true
                if ticks % ticksPerSecond == 0 then
                    local remaining = 0
                    for _, entity in ipairs(Isaac.GetRoomEntities()) do
                        if entity:IsActiveEnemy(false) and not entity:IsDead() then
                            remaining = remaining + math.max(0, entity.HitPoints)
                        end
                    end
                    if remaining > 0 and remaining < (seen.lowest or math.huge) then
                        seen.lowest, progress = remaining, now
                    end
                end
            end
            if ticks % (ticksPerSecond * sampleSeconds) == 0 then
                report(
                    ("STATE slot=%d room=%s hp=%d x=%.1f y=%.1f clear=%s shots=%d"):format(
                        slot,
                        key,
                        hp,
                        player.Position.X,
                        player.Position.Y,
                        tostring(room:IsClear()),
                        shots[id]
                    )
                )
            end
        end))
    end
    if now - progress >= stallMs then
        result("stalled", false)
    end
end
native.net_gate = function(capture, before, collect, restore, present, beginFloor)
    return gate(capture, function(...)
        before(...)
        if host then
            observe()
        end
    end, collect, restore, present, beginFloor)
end
function _IsaacLanFrame()
    renders = renders + 1
    if not linked and renders >= launchDelay then
        linked = true
        _IsaacLanCommand(host and "host" or "join", host and port or "127.0.0.1:" .. port)
        Isaac.DebugString("LAN_NETWORK MENU_READY")
    end
    local s = frame()
    assert(s.phase ~= phase.failed and s.phase ~= phase.waiting, s.error)
    if s.phase == phase.lobby and not chosen then
        chosen = true
        _IsaacLanCommand("choose", character(host and 1 or 2) .. ":1")
    end
    if
        host
        and not active
        and s.phase == phase.lobby
        and s.players == 2
        and s.ready0 == 1
        and s.ready1 == 1
    then
        _IsaacLanCommand("start", ("%s:0:%d:%d"):format(seed, character(1), character(2)))
    end
    local info = native.api_info()
    if host and start and not outcome and info.nowMs - start >= limitMs then
        result("timeout", false)
    end
    -- Retain the ending callbacks until the native session has actually
    -- returned. A lethal hit can coincide with the observation deadline.
    if host and outcome and not terminal and not saveRequested and s.phase == phase.running then
        assert(native.net_command(native.net_commands().saveExit))
        saveRequested = true
    end
    -- Wait for the native outcome, including any resurrection. Leave the
    -- actual game-over screen with Back, never confirm a new run.
    local button = 0
    if endedAt and s.scene ~= scene.menu then
        local elapsed = info.nowMs - endedAt
        assert(elapsed < exitTimeoutMs, "Native ending did not return to menu")
        if renders % pulsePeriod < pulseFrames then
            if terminal == "death" and elapsed >= settleMs then
                button = gamepadBack
            elseif terminal == "win" and s.scene == scene.ending then
                button = gamepadConfirm
            end
        end
    end
    native.test_gamepad(button)
    if s.scene == scene.game and not outcome and info.ready == 1 and bridge.ready() then
        if not active then
            active = true
            command("mode run")
            command("on")
        end
        if renders % statusPeriod == 0 then
            command("status")
        end
    elseif
        active
        and s.scene == scene.menu
        and (s.phase == phase.idle or s.phase == phase.lobby)
        and not s.prepared
    then
        assert(not host or outcome, "Host left without recording an outcome")
        finish()
    end
    return s
end
return {
    done = function()
        return done
    end,
    cleanup = function()
        native.net_gate, native.input_bot = gate, input
        native.test_gamepad(0)
        command("off")
    end,
}
