-- Closed-loop combat. Only the bot's delayed buttons enter the simulation.
-- Aiming at a target does not count as hitting it: the projectile must land.
return function(root)
    local arena = dofile(root .. "/tests/offline/bot_arena.lua")(root)
    local fps, firePeriod, invulnerability = 60, 18, 72
    local speed, inherit, shotRadius = 300, 0.6, 5
    local fireMask = 240
    local fire = { [16] = { -1, 0 }, [32] = { 1, 0 }, [64] = { 0, -1 }, [128] = { 0, 1 } }
    local function shot(origin, vx, vy, lifetime)
        return {
            x = origin.x,
            y = origin.y,
            vx = vx,
            vy = vy,
            radius = shotRadius,
            remaining = lifetime,
        }
    end
    -- Relative sweep over the last frame, including crossings between samples.
    local function hit(ax, ay, a, bx, by, b)
        local x, y = ax - bx, ay - by
        local dx, dy = a.x - b.x - x, a.y - b.y - y
        local t = math.min(1, math.max(0, -(x * dx + y * dy) / math.max(1e-9, dx * dx + dy * dy)))
        return (x + t * dx) ^ 2 + (y + t * dy) ^ 2 <= (a.radius + b.radius) ^ 2
    end
    local function fly(shots, x, y, target)
        local hits = 0
        for i = #shots, 1, -1 do
            local s = shots[i]
            local sx, sy = s.x, s.y
            s.x, s.y = s.x + s.vx / fps, s.y + s.vy / fps
            s.remaining = s.remaining - 1
            if target.attackable ~= false and hit(sx, sy, s, x, y, target) then
                hits = hits + 1
                table.remove(shots, i)
            elseif s.remaining <= 0 or s.x < 60 or s.x > 580 or s.y < 140 or s.y > 420 then
                table.remove(shots, i)
            end
        end
        return hits
    end
    local function shoot(p, direction)
        -- Ordinary tears at unit shot speed. Opposing movement cannot slow
        -- the forward component but lateral motion carries into the shot.
        local dx, dy = direction[1], direction[2]
        local along = math.min(0, p.vx * dx + p.vy * dy)
        local vx = dx * speed + (p.vx - along * dx) * inherit
        local vy = dy * speed + (p.vy - along * dy) * inherit
        return shot(p, vx, vy, math.ceil(p.range / speed * fps))
    end
    local function aim(origin, target, velocity, angle)
        local radians = math.atan(target.y - origin.y, target.x - origin.x) + angle
        return math.cos(radians) * velocity, math.sin(radians) * velocity
    end
    local boss = dofile(root .. "/tests/offline/boss_combat.lua")(fps, aim, shot)
    return function(kind, latency, seed, stationary, timing)
        local world = arena(latency, stationary, timing)
        local p = world.player
        local health = p.health
        p.tearSpeed, p.damage = speed, 1
        local enemy = {
            x = 370,
            y = 280,
            vx = 0,
            vy = 0,
            radius = 15,
            health = 5,
            id = "target",
            attackable = true,
            contact = true,
            threat = 1,
            chaseSpeed = 0,
        }
        local tears, shots = {}, {}
        local nextShot, nextHit, attacks, landed = 1, 1, 0, 0
        local firstHit, limit = 0, 12 * fps
        local dashPeriod, dashFrames, dashSpeed = 86, 37, 410
        local volleyPeriod, spread = 32, 0.37
        local stepBoss, cycles, contacts = nil, 0, 0
        if kind == "strafe" then
            enemy.vy = (seed % 2 == 0 and 1 or -1) * (86 + seed % 5 * 12)
            enemy.y = 190 + seed * 23 % 180
        elseif kind == "dash" then
            enemy.threat = 2
            enemy.chaseSpeed = p.speed * 0.6
        elseif kind ~= "barrage" then
            stepBoss = boss(kind, seed, world, enemy, shots)
        end
        local function capture()
            local hazards = enemy.contact and { enemy } or {}
            for _, s in ipairs(shots) do
                hazards[#hazards + 1] = s
            end
            world.snapshot({ enemy }, hazards)
        end
        capture()
        for frame = 1, limit do
            local px, py, buttons = world.step()
            assert(world.bot.state == "running", world.bot.reason)
            local ex, ey = enemy.x, enemy.y
            if kind == "strafe" then
                if (ey <= 160 and enemy.vy < 0) or (ey >= 400 and enemy.vy > 0) then
                    enemy.vy = -enemy.vy
                end
            elseif kind == "dash" then
                local phase = (frame + seed * 7) % dashPeriod
                if phase == 0 then
                    enemy.vx, enemy.vy = aim(enemy, p, dashSpeed, 0)
                    enemy.chaseSpeed = p.speed * 1.5
                elseif phase == dashFrames then
                    enemy.vx, enemy.vy = 0, 0
                end
            elseif stepBoss then
                if stepBoss(frame) then
                    cycles = cycles + 1
                end
            elseif (frame + seed * 7) % volleyPeriod == 0 then
                for i = -1, 1 do
                    local vx, vy = aim(enemy, p, 345 + i * 35, i * spread)
                    shots[#shots + 1] = shot(enemy, vx, vy, 2 * fps)
                end
            end
            world.physical(enemy, enemy.vx, enemy.vy, 1 / fps)
            local incoming = fly(shots, px, py, p)
            local contact = enemy.contact and hit(ex, ey, enemy, px, py, p)
            if frame >= nextHit and (incoming > 0 or contact) then
                p.health = p.health - 1
                nextHit = frame + invulnerability
                if contact then
                    contacts = contacts + 1
                end
            end
            local hits = fly(tears, ex, ey, enemy)
            if hits > 0 and firstHit == 0 then
                firstHit = frame
            end
            landed = landed + hits
            enemy.health = enemy.health - hits
            if p.health == 0 or enemy.health <= 0 or frame == limit then
                local cleared = enemy.health <= 0 and p.health > 0
                local result = {
                    { "frames", frame },
                    { "damage", health - p.health },
                    { "shots", attacks },
                    { "hits", landed },
                    { "first_hit", firstHit },
                    { "blocked_frames", world.blocked },
                    { "switches", world.switches },
                    { "cleared", cleared },
                    { "died", p.health == 0 },
                }
                if stepBoss then
                    result[#result + 1] = { "boss_attacks", cycles }
                    result[#result + 1] = { "contact_damage", contacts }
                end
                if timing then
                    result[#result + 1] =
                        { "decision_us", math.floor(world.decisionTime * 1e6 + 0.5) }
                end
                return result
            end
            local direction = fire[buttons & fireMask]
            if direction and frame >= nextShot then
                tears[#tears + 1] = shoot(p, direction)
                attacks = attacks + 1
                nextShot = frame + firePeriod
            end
            capture()
        end
    end
end
