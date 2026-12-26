-- Synthetic attacks. Only visible bodies enter observation, never the
-- phase timing, future movement or projectiles that have not spawned yet.
return function(fps, aim, shot)
    local chargePeriod, chargeFrames, chargeSpeed = 96, 48, 605
    local slamPeriod, airborneFrames, ringSize, ringSpeed = 112, 42, 10, 215
    local seedStride = 7
    local ringRotation, seedRotation = 0.5, 0.13
    return function(kind, seed, world, enemy, shots)
        local player = world.player
        world.boss = true
        enemy.threat, enemy.boss = 2, true
        enemy.health, enemy.radius = 9, 29
        enemy.chaseSpeed = player.speed * 0.6
        if kind == "boss-charge" then
            local start = chargePeriod - seed * seedStride % (chargePeriod - chargeFrames)
            return function(frame)
                local phase = (frame - start) % chargePeriod
                if phase == 0 then
                    enemy.vx, enemy.vy = aim(enemy, player, chargeSpeed, 0)
                    enemy.chaseSpeed = math.min(chargeSpeed, player.speed * 1.5)
                    return true
                elseif phase == chargeFrames or world.atWall(enemy) then
                    enemy.vx, enemy.vy = 0, 0
                end
            end
        end
        assert(kind == "boss-slam")
        local start = slamPeriod - seed * seedStride % (slamPeriod - airborneFrames)
        local cycle = 0
        return function(frame)
            if frame < start then
                return
            end
            local phase = (frame - start) % slamPeriod
            if phase == 0 then
                -- A visible, harmless shadow at the locked landing point.
                enemy.x, enemy.y = player.x, player.y
                enemy.attackable, enemy.contact = false, false
            elseif phase == airborneFrames then
                enemy.attackable, enemy.contact = true, true
                cycle = cycle + 1
                for i = 1, ringSize do
                    local angle = (i + cycle * ringRotation + seed * seedRotation)
                        * 2
                        * math.pi
                        / ringSize
                    shots[#shots + 1] = shot(
                        enemy,
                        math.cos(angle) * ringSpeed,
                        math.sin(angle) * ringSpeed,
                        2 * fps
                    )
                end
                return true
            end
        end
    end
end
