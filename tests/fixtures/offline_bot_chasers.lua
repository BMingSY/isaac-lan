-- Independent burst-and-rest pursuit world. This is a stress model, not a
-- reimplementation of native Spider AI. Snapshots and controls are delayed;
-- collision, walls, damage and enemy steering belong to the world.
return function(root)
    local arena = dofile(root .. "/tests/offline/bot_arena.lua")(root)
    local nav = dofile(root .. "/src/bridge/lanbot/navigation.lua")
    local fixture = {}
    local frame, player, enemies, world, hits, firstHit, deadAt, seed
    local function distance(a, b)
        return math.sqrt((a.x - b.x) ^ 2 + (a.y - b.y) ^ 2)
    end
    function fixture.reset(latency, worldSeed, stationary)
        frame, hits, firstHit, deadAt, seed = 0, 0, -1, -1, worldSeed
        world = arena(latency, stationary)
        player = world.player
        enemies = {}
        for row = -1, 1 do
            for col = -1, 1 do
                enemies[#enemies + 1] = {
                    id = "chaser:" .. (#enemies + 1),
                    x = 320 + col * 40,
                    y = 280 + row * 40,
                    vx = 0,
                    vy = 0,
                    radius = 10,
                    attackable = true,
                    contact = true,
                    chaseSpeed = player.speed * 0.6,
                    peak = 0,
                    threat = 1,
                }
            end
        end
        world.snapshot(enemies, enemies)
        return fixture.read()
    end
    function fixture.step(count)
        assert(count >= 0 and count <= 10800)
        for _ = 1, count do
            if deadAt >= 0 then
                break
            end
            frame = frame + 1
            local x, y = world.step()
            for i, e in ipairs(enemies) do
                local period, phase = 84, (frame + i * 7 + seed * 11) % 84
                if frame > 60 then
                    if phase == 0 then
                        local d = math.max(1, distance(player, e))
                        local speed = 210 + ((seed + i) % 4) * 30
                        e.vx, e.vy = (player.x - e.x) / d * speed, (player.y - e.y) / d * speed
                        e.peak = math.max(e.peak, speed)
                    elseif phase >= 26 then
                        e.vx, e.vy = e.vx * 0.82, e.vy * 0.82
                    end
                end
                local ex, ey = e.x, e.y
                world.physical(e, e.vx, e.vy, 1 / 60)
                local min =
                    nav.segmentDistance(0, 0, x - ex, y - ey, player.x - e.x, player.y - e.y)
                if min < player.radius + e.radius and frame >= (player.cooldown or 0) then
                    hits, player.health, player.cooldown = hits + 1, player.health - 1, frame + 72
                    if firstHit < 0 then
                        firstHit = frame / 60
                    end
                    if player.health == 0 then
                        deadAt = frame / 60
                    end
                end
                e.chaseSpeed = math.max(player.speed * 0.6, e.peak)
            end
            world.snapshot(enemies, enemies)
        end
        return fixture.read()
    end
    function fixture.read()
        return {
            frame / 60,
            firstHit,
            hits,
            deadAt,
            player.health,
            world.switches,
            world.blocked,
            player.x,
            player.y,
            world.bot.state,
            world.bot.task,
        }
    end
    return fixture
end
