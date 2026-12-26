-- Assist free-flying homing tears only when native targeting is idle.
-- Steer the next step without moving the projectile or assigning a Target.
local RANGE = 200
local CONE_TAN = math.tan(math.rad(30))
local TURN = math.rad(3)
local TURN_TAN, TURN_SIN, TURN_COS = math.tan(TURN), math.sin(TURN), math.cos(TURN)
local TEAR_LINE = 3

local function hasEnemies(view)
    if view.hasEnemies == nil then
        view.hasEnemies = false
        for _, entity in ipairs(view.entities) do
            if entity:IsActiveEnemy(false) then
                view.hasEnemies = true
                break
            end
        end
    end
    return view.hasEnemies
end

return function(deps)
    local flags = deps.flags
    return function(tear, attacker, view)
        if
            not tear:HasTearFlags(flags.TEAR_HOMING)
            or tear.Target
            or tear.WaitFrames > 0
            or tear:HasTearFlags(flags.TEAR_LUDOVICO)
            or tear:HasTearFlags(flags.TEAR_BOOMERANG)
            or tear:HasTearFlags(flags.TEAR_ORBIT)
            or tear:HasTearFlags(flags.TEAR_ORBIT_ADVANCED)
            or tear:HasTearFlags(flags.TEAR_SPIRAL)
            or tear:HasTearFlags(flags.TEAR_BIG_SPIRAL)
            or tear:HasTearFlags(flags.TEAR_TRACTOR_BEAM)
            or tear:HasTearFlags(flags.TEAR_OCCULT)
            or tear:HasTearFlags(flags.TEAR_WAIT)
            or hasEnemies(view)
        then
            return
        end
        local v, origin = tear.Velocity, tear.Position
        local speed2 = v.X * v.X + v.Y * v.Y
        if speed2 == 0 then
            return
        end
        local target, distance, dot, cross
        for _, actor in ipairs(view.targets) do
            if actor.slot ~= attacker.slot and deps.alive(actor.player) then
                local p = actor.player.Position
                local x, y = p.X - origin.X, p.Y - origin.Y
                local d, forward, side = x * x + y * y, v.X * x + v.Y * y, v.X * y - v.Y * x
                local nearer = not target
                    or d < distance
                    or d == distance and deps.precedes(actor, target)
                if
                    nearer
                    and forward > 0
                    and d <= RANGE * RANGE
                    and math.abs(side) <= forward * CONE_TAN
                    and (
                        tear:HasTearFlags(flags.TEAR_SPECTRAL)
                        or deps.room():CheckLine(origin, p, TEAR_LINE, 0, false, false)
                    )
                then
                    target, distance, dot, cross = actor, d, forward, side
                end
            end
        end
        if not target or cross == 0 then
            return
        end
        if math.abs(cross) <= dot * TURN_TAN then
            local scale = math.sqrt(speed2 / distance)
            local p = target.player.Position
            tear.Velocity = deps.vector((p.X - origin.X) * scale, (p.Y - origin.Y) * scale)
        else
            local sin = cross > 0 and TURN_SIN or -TURN_SIN
            tear.Velocity = deps.vector(v.X * TURN_COS - v.Y * sin, v.Y * TURN_COS + v.X * sin)
        end
    end
end
