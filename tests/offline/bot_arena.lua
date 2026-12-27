-- Shared virtual room for combat fixtures. Snapshots arrive at 30 Hz and
-- inputs at 60 Hz with independent delays in each direction.
return function(root)
    local modules = {}
    for _, name in ipairs({
        "navigation",
        "hazards",
        "pvp",
        "combat",
        "items",
        "resources",
        "greed",
        "planner",
    }) do
        modules["lanbot/" .. name] = dofile(root .. "/src/bridge/lanbot/" .. name .. ".lua")
    end
    local create = dofile(root .. "/src/bridge/lanbot.lua")
    local function distance(a, b)
        return math.sqrt((a.x - b.x) ^ 2 + (a.y - b.y) ^ 2)
    end
    local function copy(e)
        local result = {}
        for key, value in pairs(e) do
            result[key] = value
        end
        return result
    end
    local left, right, top, bottom = 72, 568, 152, 408
    local function atWall(e)
        return e.x <= left or e.x >= right or e.y <= top or e.y >= bottom
    end
    local function physical(e, dx, dy, dt)
        -- Native walking slides along solid boundaries. Grid queries are not
        -- delegated to the navigation module under test.
        e.x = math.max(left, math.min(right, e.x + dx * dt))
        e.y = math.max(top, math.min(bottom, e.y + dy * dt))
    end
    return function(latency, stationary, timing)
        local frame, mask, previous = 0, 0, 0
        local moveMask = 15
        local snapshots, controls = {}, { [0] = 0 }
        local lag = math.ceil(latency * 60 / 1000)
        local walk = {}
        for row = 0, 8 do
            for col = 0, 14 do
                walk[row * 15 + col + 1] = row > 0 and row < 8 and col > 0 and col < 14
            end
        end
        local player = {
            id = "isaac",
            x = 140,
            y = 280,
            vx = 0,
            vy = 0,
            radius = 12,
            speed = 264.705882,
            range = 260,
            health = 6,
            protectRed = true,
            keys = 0,
            items = 0,
        }
        local world = {
            player = player,
            switches = 0,
            blocked = 0,
            physical = physical,
            atWall = atWall,
            decisionTime = 0,
        }
        local function copies(values)
            local result = {}
            for i, e in ipairs(values) do
                result[i] = copy(e)
            end
            return result
        end
        function world.snapshot(enemies, dangers)
            if frame % 2 == 0 then
                local threats = copies(dangers)
                snapshots[frame] = {
                    actor = copy(player),
                    dangers = threats,
                    enemies = enemies == dangers and threats or copies(enemies),
                    tick = frame // 2,
                }
            end
            snapshots[frame - lag - 6], controls[frame - lag - 2] = nil, nil
        end
        local bot = create({
            info = function()
                return {
                    active = 1,
                    runId = "stress",
                    authority = lag == 0 and 1 or 0,
                    nowMs = frame * 1000 / 60,
                }
            end,
            clock = function()
                return 0
            end,
            log = function(message)
                error(message)
            end,
            input = function(_, value)
                mask = stationary and 0 or value
            end,
            observe = function()
                if player.health == 0 then
                    return nil, "dead"
                end
                local key = math.max(0, frame - 1 - lag)
                key = key - key % 2
                local s = snapshots[key]
                local dangers = copies(s.dangers)
                return {
                    actor = copy(s.actor),
                    enemies = s.enemies == s.dangers and dangers or copies(s.enemies),
                    dangers = dangers,
                    frame = frame,
                    world = "stress:1",
                    room = "0:84",
                    simulationTick = s.tick,
                    age = (frame % 2) / 60,
                    pingMs = latency * 2,
                    controlDelay = modules["lanbot/navigation"].controlDelay(latency * 2),
                    map = {
                        x = 40,
                        y = 120,
                        step = 40,
                        width = 15,
                        height = 9,
                        walk = walk,
                        speed = player.speed * 0.7,
                    },
                    clear = false,
                    boss = world.boss,
                    partyReady = false,
                    pickups = {},
                    doors = {},
                    buttons = {},
                    shotLine = function()
                        return true
                    end,
                }
            end,
        }, modules)
        bot.command("mode hold")
        bot.command("on")
        world.bot = bot
        function world.step()
            frame = frame + 1
            local start = timing and os.clock()
            bot.step(frame)
            if timing then
                world.decisionTime = world.decisionTime + os.clock() - start
            end
            local held = mask & moveMask
            if held ~= previous then
                world.switches = world.switches + 1
                previous = held
            end
            controls[frame] = mask
            local input = controls[math.max(0, frame - lag)] or 0
            local dx = ((input & 2) ~= 0 and 1 or 0) - ((input & 1) ~= 0 and 1 or 0)
            local dy = ((input & 8) ~= 0 and 1 or 0) - ((input & 4) ~= 0 and 1 or 0)
            local scale = dx ~= 0 and dy ~= 0 and 1 / math.sqrt(2) or 1
            local retain = math.sqrt(0.775)
            player.vx = player.vx * retain + dx * scale * player.speed * (1 - retain)
            player.vy = player.vy * retain + dy * scale * player.speed * (1 - retain)
            local x, y = player.x, player.y
            physical(player, player.vx, player.vy, 1 / 60)
            if input & moveMask ~= 0 and distance(player, { x = x, y = y }) < 0.1 then
                world.blocked = world.blocked + 1
            end
            return x, y, input
        end
        return world
    end
end
