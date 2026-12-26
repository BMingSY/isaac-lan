local root = assert(arg[1])
local new = dofile(root .. "/tests/support/friendly_fire.lua")
local function check(value, message)
    assert(value, message)
end
local function shoot(w, damage, count, source, target)
    w:shot(damage, source, target, count)
    w:step()
end
local function duel(interval, damage, count)
    local w = new(root)
    w.host.MaxFireDelay, w.host.Damage = interval - 1, damage
    local first
    for tick = 1, 600 do
        if (tick - 1) % interval == 0 then
            w:shot(damage, nil, nil, count)
            first = first or tick
        end
        w:step()
        if w.guest.dead then
            return (tick - first) / 30, w
        end
    end
    error("duel never finished")
end
local ordinary = duel(11, 3.5)
local built = duel(6, 10)
local strong = duel(3, 10)
check(ordinary >= 4 and ordinary <= 5, "ordinary duel outside 4-5 seconds: " .. ordinary)
check(built >= 2.5 and built <= 3.5, "5 tears/10 damage duel outside target: " .. built)
check(strong >= 2 and strong < built, "strong build lost growth or killed instantly")
local rapid = duel(3, 1)
local heavy = duel(30, 10)
check(math.abs(rapid - heavy) <= 0.6, "equal-DPS rapid/heavy attacks diverged")
local scatter = duel(11, 3.5, 6)
check(scatter < ordinary and scatter >= 2, "multishot lost growth or bypassed diminishing returns")
print(
    string.format(
        "PvP seconds: ordinary=%.3f built=%.3f strong=%.3f rapid=%.3f heavy=%.3f scatter=%.3f",
        ordinary,
        built,
        strong,
        rapid,
        heavy,
        scatter
    )
)

-- A delayed split must cost the same output as emitting the complete spread
-- at once. Verify that neither vanished nor surviving parents are double-priced.
local function splitDuel(late, missed)
    local w, parent = new(root)
    for tick = 0, 300 do
        if tick % 11 == 0 then
            parent = w:shot(3.5)
            if missed then
                parent.Position.X = 300
            end
        end
        if tick % 11 == late then
            for _ = 1, 5 do
                local child = w:shot(3.5)
                child.SpawnerEntity = parent
            end
        end
        w:step()
        if w.guest.dead then
            return tick / 30
        end
    end
    error("split shot never finished")
end
local split = splitDuel(1)
check(splitDuel(0) == scatter, "same-frame children changed volley pricing")
check(math.abs(split - scatter) <= 1 / 30, "late split bypassed volley pricing")
check(splitDuel(1, true) >= split, "missing the parent shot increased damage")

local function knifeDuel(flying)
    local w = new(root)
    local blade = w.entity(8, 100, 3.5)
    blade.SpawnerEntity, blade.flying = w.host, flying
    w.entities = { blade }
    for tick = 0, 180 do
        w:step()
        if w.guest.dead then
            return tick / 30
        end
    end
    error("persistent blade never finished")
end
local thrown, held = knifeDuel(true), knifeDuel(false)
check(thrown >= 2 and thrown < held, "a lingering flying knife kept the full passing-hit rate")
print(("PvP seconds: split=%.3f thrown=%.3f held=%.3f"):format(split, thrown, held))

local w = new(root)
shoot(w, 3.5)
check(w.guest.hearts == 6, "fractional damage applied before half-heart threshold")
w:step(10)
shoot(w, 3.5)
check(w.guest.hearts == 6, "fractional damage rounded up")
w:step(10)
shoot(w, 3.5)
check(w.guest.hearts == 5, "three basic hits did not accumulate")
w:step(10)
shoot(w, 3.5)
w:step(10)
shoot(w, 3.5)
check(w.guest.hearts == 4, "accepted remainder was discarded or native hurt swallowed rapid hits")
local eventCount = #w.events
w.rules.step()
w.rules.step()
check(#w.events == eventCount, "duplicate simulation tick dealt damage twice")

w = new(root)
shoot(w, 1000)
check(w.guest.hearts == 3, "burst did not stop at half maximum health")
shoot(w, 1000, nil, w.third)
check(w.guest.hearts == 3, "another attacker bypassed shared burst protection")
w:step(9)
shoot(w, 1000)
check(w.guest.dead, "burst protection prevented a later lethal hit")

w = new(root)
shoot(w, 1000, 10)
check(
    w.guest.hearts == 3 and #w.events == 1,
    "one volley settled multiple hits or bypassed burst cap"
)
w:step(11)
shoot(w, 0.1)
check(w.guest.hearts == 3, "capped damage became delayed debt")

w = new(root)
local parent = w:shot(1000)
w:step(12)
local child = w:shot(1000)
child.SpawnerEntity = parent
w:step()
check(w.guest.hearts == 3, "a derived projectile received a fresh burst budget")
shoot(w, 1000)
check(w.guest.dead, "a new volley inherited an exhausted burst budget")

w = new(root)
w.guest.cooldown = 60
shoot(w, 1000)
check(w.guest.hearts == 6 and w.guest.cooldown == 58, "external immunity was shortened")
w:step(29)
shoot(w, 0.1)
check(w.guest.hearts == 6, "blocked contacts accumulated through native protection")

w = new(root)
w.guest.mantle = true
shoot(w, 1000)
check(w.guest.hearts == 6 and not w.guest.mantle, "native shield was bypassed")
shoot(w, 1000)
check(w.guest.hearts == 6, "mantle protection was mistaken for ordinary PvP cooldown")
w:step(30)
shoot(w, 0.1)
check(w.guest.hearts == 6, "shielded damage left debt")

w = new(root)
shoot(w, 8)
check(w.guest.hearts == 5, "native hit setup failed")
w.guest.shadows = true
w:step(1)
shoot(w, 1000)
check(
    w.guest.hearts == 5 and w.guest.cooldown > 0,
    "item invincibility was bypassed or cooldown lost"
)
w.guest.shadows = false
w:step(30)
shoot(w, 0.1)
check(w.guest.hearts == 5, "item invincibility banked damage")

w = new(root)
w.guest.wafer = true
shoot(w, 1000)
check(w.guest.hearts == 5, "native mitigation was bypassed")

w = new(root)
w.guest.veto = true
shoot(w, 1000)
check(w.guest.hearts == 6, "another damage callback veto was ignored")
w.guest.veto = false
shoot(w, 0.1)
check(w.guest.hearts == 6, "vetoed damage was retained")

w = new(root)
shoot(w, 8)
local cooldown = w.guest.cooldown
w.guest.throw = true
w:shot(8)
local ok = pcall(function()
    w:step()
end)
check(not ok and w.guest.cooldown == cooldown - 2, "native error leaked suspended protection")

for _, transition in ipairs({
    "room",
    "floor",
    "body",
    "disconnect",
    "disabled",
    "backwards",
    "reset",
    "gap",
}) do
    w = new(root)
    shoot(w, 3.5)
    shoot(w, 3.5)
    check(w.guest.hearts == 6, "cleanup setup unexpectedly hurt")
    if transition == "room" then
        w.guest.room = "0:2"
        w:step()
        w.guest.room = "0:1"
    elseif transition == "floor" then
        w.info.worldEpoch = 2
    elseif transition == "body" then
        w.guest.InitSeed = w.guest.InitSeed + 1
    elseif transition == "disconnect" then
        w.info.connected = 5
        w:step()
        w.info.connected = 7
    elseif transition == "disabled" then
        w.info.roomOptions = 0
        w:step()
        w.info.roomOptions = 1
    elseif transition == "backwards" then
        w.tick = -1
    elseif transition == "reset" then
        w.rules.reset()
    elseif transition == "gap" then
        w:step(31)
    end
    shoot(w, 3.5)
    check(w.guest.hearts == 6, transition .. " retained damage credits")
end

w = new(root)
w.info.paused = true
shoot(w, 1000)
check(w.guest.hearts == 6, "paused simulation dealt damage")
w.info.paused, w.info.authority = false, 0
w:step()
check(w.guest.hearts == 6, "replica settled damage")

w = new(root)
w.info.authority, w.info.lockstep = 0, 1
shoot(w, 1000)
check(w.guest.hearts < 6, "lockstep guest skipped friendly fire")

w = new(root)
shoot(w, 1000, nil, w.host, w.twin)
check(w.host.hearts == 6 and w.twin.hearts == 6, "owned bodies hurt each other")
w.guest.room = "0:2"
shoot(w, 1000)
check(w.guest.hearts == 6, "damage crossed room boundary")
w.guest.room = "0:1"
shoot(w, 1000, nil, w.guest, w.host)
check(w.host.hearts == 3, "guest attack was ignored")

for _, lockstep in ipairs({ 0, 1 }) do
    w = new(root)
    w.info.authority, w.info.lockstep = 1 - lockstep, lockstep
    local leftBehind = w:shot(1000)
    leftBehind.Position.X = 150
    w:step()
    w.host.room, w.twin.room = "0:2", "0:2"
    leftBehind.Position.X = 100
    w:step()
    check(w.guest.hearts == 6 and not leftBehind.dead, "the departed owner still hit a player")
    local leftoverBomb = w.entity(4, 100, 100)
    leftoverBomb.SpawnerEntity = w.host
    w:damage(w.guest, 2, 4, leftoverBomb)
    check(w.guest.hearts == 6, "the departed owner's bomb still hit a player")
    w.host.room, w.twin.room = "0:1", "0:1"
    leftBehind.Position.X = 50
    w:step()
    check(w.guest.hearts == 6, "returning to the room replayed an old trajectory")
    shoot(w, 8)
    check(w.guest.hearts == 5, "returning attacker could no longer hurt a player")
end

w = new(root)
local fast = w:shot(1000)
fast.Position.X, fast.Velocity.X = 150, 100
w:step()
check(w.guest.hearts == 3, "swept contact missed a fast projectile")

w = new(root)
w.twin.Position.X = w.guest.Position.X
shoot(w, 1000, nil, w.third)
check(
    w.twin.hearts == 3 and w.guest.hearts == 6,
    "simultaneous contacts did not prefer the lower owner slot"
)

w = new(root)
local piercing = w:shot(3.5)
piercing.flags = w.tearFlags.TEAR_PIERCING
w:step(20)
check(w.guest.hearts == 6, "one piercing contact accumulated repeated damage")

local function pierceReturn(stop)
    local fight = new(root)
    local shot = fight:shot(8)
    shot.flags = fight.tearFlags.TEAR_PIERCING
    shot.Position.X, shot.Velocity.X = stop, stop - 60
    fight:step()
    check(fight.guest.hearts == 5, "first piercing pass missed")
    shot.Position.X, shot.Velocity.X = 60, 60 - stop
    fight:step()
    return fight.guest.hearts
end
check(pierceReturn(100) == 5, "leaving a piercing contact counted twice")
check(pierceReturn(106) == 5, "touching at the turn counted twice")
check(pierceReturn(140) == 4, "next-tick return after a full pass missed")

local function crossing(y, step)
    local fight = new(root)
    local shot = fight:shot(8)
    shot.Position.X, shot.Position.Y = 90, y
    fight:step()
    fight.guest.Position.Y, fight.guest.Velocity.Y = step, step / 2
    shot.Position.X, shot.Position.Y, shot.Velocity.X, shot.Velocity.Y = 110, y + step, 20, step
    fight:step()
    return fight.guest.hearts
end
check(crossing(5, -6) == 5, "parallel movement lost a grazing hit")
check(crossing(7, 6) == 6, "parallel movement invented a grazing hit")

w = new(root)
local wrap = w:shot(8)
wrap.flags = w.tearFlags.TEAR_PIERCING | w.tearFlags.TEAR_CONTINUUM
wrap.Position.X, wrap.Velocity.X = 620, 16
w:step()
wrap.Position.X = 60
w:step()
check(w.guest.hearts == 6 and w.third.hearts == 6, "a wrapping shot swept the whole room")
wrap.Position.X = 100
w:step()
check(w.guest.hearts == 5, "a wrapping shot could not hit after re-entry")

local function guide(setup)
    local fight = new(root)
    local shot = fight:shot(8)
    shot.Position.X, shot.Velocity.X = 20, 10
    shot.flags = fight.tearFlags.TEAR_HOMING
    fight.guest.Position.Y = 20
    fight.third.room = "1:1"
    if setup then
        setup(fight, shot)
    end
    fight:step()
    return shot.Velocity, fight, shot
end
local guided, combat, homing = guide()
check(
    guided.Y > 0 and guided.Y < 0.6 and math.abs(guided.X ^ 2 + guided.Y ^ 2 - 100) < 1e-6,
    "homing missed, snapped to its target or changed speed"
)
for _ = 1, 12 do
    if homing.dead then
        break
    end
    homing.Position.X = homing.Position.X + homing.Velocity.X
    homing.Position.Y = homing.Position.Y + homing.Velocity.Y
    combat:step()
end
check(homing.dead and combat.guest.hearts == 5, "homing did not use ordinary contact damage")
local function straight(reason, setup)
    local v = guide(setup)
    check(v.X == 10 and v.Y == 0, reason)
end
straight("friendly fire off", function(fight)
    fight.info.roomOptions = 0
end)
straight("replica steered", function(fight)
    fight.info.authority = 0
end)
straight("homing while paused", function(fight)
    fight.info.paused = true
end)
straight("steered before release", function(_, shot)
    shot.WaitFrames = 4
end)
straight("ordinary tear steered", function(_, shot)
    shot.flags = 0
end)
straight("stole a native target", function(fight, shot)
    shot.Target = fight.entity(10, 120)
end)
straight("diverted from combat", function(fight)
    local enemy = fight.entity(10, 120)
    enemy.enemy = true
    table.insert(fight.entities, enemy)
end)
straight("homed through a wall", function(fight)
    fight.guest.Position.blocked = true
end)
straight("homed behind", function(fight)
    fight.guest.Position.X = 0
end)
straight("homed out of cone", function(fight)
    fight.guest.Position.Y = 60
end)
straight("homed out of range", function(fight)
    fight.guest.Position.X = 260
end)
straight("homed across dimensions or at a twin", function(fight)
    fight.guest.room = "1:1"
    fight.twin.Position = { X = 90, Y = -10 }
end)
straight("homed at a ghost", function(fight)
    fight.guest.ghost = true
end)
for _, flag in ipairs({
    "TEAR_ORBIT",
    "TEAR_ORBIT_ADVANCED",
    "TEAR_SPIRAL",
    "TEAR_BIG_SPIRAL",
    "TEAR_TRACTOR_BEAM",
    "TEAR_OCCULT",
    "TEAR_BOOMERANG",
    "TEAR_LUDOVICO",
    "TEAR_WAIT",
}) do
    straight("took over " .. flag, function(fight, shot)
        shot.flags = shot.flags | fight.tearFlags[flag]
    end)
end
local tied = guide(function(fight, shot)
    fight.info.authority, fight.info.lockstep = 0, 1
    fight.third.room = fight.guest.room
    fight.third.Position = { X = 100, Y = -20 }
    fight.guest.Position.blocked = true
    shot.flags = shot.flags | fight.tearFlags.TEAR_SPECTRAL
end)
check(tied.Y > 0, "spectral homing lost slot order or stopped at cover in lockstep")

w = new(root)
local delayed = w:shot(8)
delayed.Position.X = 150
w:step()
local splitMiss = w:shot(3.5)
splitMiss.Position.X, splitMiss.SpawnerEntity = 150, delayed
w:step(59)
delayed.Position.X = 100
w:step()
check(w.guest.hearts == 5, "a delayed hit lost its emission multiplier")

w = new(root)
shoot(w, 1000)
w:step(11)
shoot(w, 8)
shoot(w, 8)
check(w.guest.hearts == 1, "restoring an older PvP cooldown created external immunity")

w = new(root)
w.host.Damage = 0.7
w:laser(0.7)
w:step(15)
check(w.guest.hearts == 6, "continuous contact ticked every simulation update")
w:step(15)
check(w.guest.hearts < 6, "continuous low-damage laser did not accumulate")

-- A short beam can supplement the player's regular tears. The beam may
-- disappear immediately or linger after its last damaging tick.
local function mixedDuel(duration, follower, linger)
    local fight, beam = new(root)
    local source = fight.host
    if follower then
        source = fight.entity(3, 0)
        source.Player = fight.host
    end
    for tick = 0, 600 do
        if tick % 30 == 0 then
            if beam then
                beam.dead = true
            end
            beam = fight:laser(3.5, source)
        end
        if tick % 30 == duration then
            if linger then
                beam.Timeout = 0
            else
                beam.dead = true
            end
        end
        if tick % 11 == 0 then
            fight:shot(3.5)
        end
        fight:step()
        if fight.guest.dead then
            return tick / 30
        end
    end
    error("combined attack never finished")
end
local sustained = mixedDuel()
local brief = mixedDuel(6)
check(sustained >= 2 and sustained < brief, "parallel sustained output escaped scaling")
check(brief < ordinary, "a vanished beam kept suppressing subsequent shots")
check(mixedDuel(6, true) == brief, "a vanished familiar beam kept suppressing shots")
check(mixedDuel(6, true, true) == brief, "an expired familiar beam still counted as active")
check(mixedDuel(0, false, true) == ordinary, "an inactive beam changed tear damage")

w = new(root)
local short = w:laser(3.5, w.host, w.twin)
local inflight = w:shot(8)
inflight.Position.X = 50
w:step()
short.Timeout = 0
inflight.Position.X = 100
w:step()
check(w.guest.hearts == 6, "missing or expiring the beam repriced a tear already in flight")
w:step(9)
shoot(w, 8)
check(w.guest.hearts == 5, "the next tear still counted the expired beam")

w = new(root)
local ring = w:laser(3.5)
ring.circle, ring.Radius = true, 100
w:step(30)
check(w.guest.hearts < 6, "laser ring edge missed")
w = new(root)
ring = w:laser(3.5)
ring.circle, ring.Radius = true, 140
w:step(30)
check(w.guest.hearts == 6, "empty ring center hurt")

local function sweepRing(from, to, change)
    local duel = new(root)
    local beam = duel:laser(8)
    beam.circle, beam.OneHit, beam.Radius = true, true, 50
    beam.Position.X = from
    duel:step()
    check(#duel.events == 0, "ring test started in contact")
    beam.Velocity.X = to - from
    if change then
        change(duel, beam)
    end
    beam.Position.X = to
    duel:step()
    return duel.guest.hearts
end
check(sweepRing(40, 60) == 5, "a ring crossed the player into the hollow center")
check(sweepRing(60, 40) == 5, "a ring crossed the player from the hollow center")
check(sweepRing(40, 160) == 5, "a ring crossing twice should cause one hit")
check(sweepRing(60, 140) == 6, "movement within a hollow ring caused damage")
check(sweepRing(10, 40) == 6, "a ring missed the player but caused damage")
check(sweepRing(40, 60, function(_, beam)
    beam.Velocity.X = 0
end) == 6, "a relocated beam swept through the player")
check(sweepRing(40, 40, function(duel)
    duel.guest.Position.X, duel.guest.Velocity.X = 80, -10
end) == 5, "a player moving through the ring escaped damage")
check(sweepRing(40, 40, function(duel)
    duel.guest.Position.X = 80
end) == 6, "a teleport through a ring caused damage")
check(sweepRing(40, 60, function(duel)
    duel.guest.InitSeed = duel.guest.InitSeed + 1
end) == 6, "new body inherited a sweep")
check(sweepRing(40, 60, function(duel)
    duel.guest.room = "0:2"
    duel:step()
    duel.guest.room = "0:1"
end) == 6, "returning player inherited a sweep")
check(sweepRing(40, 60, function(duel, beam)
    beam.Timeout = 0
    duel:step()
    beam.Timeout = 10
end) == 6, "inactive ring inherited a sweep")

check(sweepRing(40, 40, function(_, beam)
    beam.Radius = 70
end) == 5, "expanding ring passed through a stationary player")
check(sweepRing(60, 60, function(_, beam)
    beam.Radius = 30
end) == 5, "contracting ring passed through a stationary player")
check(sweepRing(60, 80, function(_, beam)
    beam.Radius = 30
end) == 6, "a player stayed inside a shrinking hollow but took damage")
check(sweepRing(0, 100, function(_, beam)
    beam.Radius, beam.Position.Y, beam.Velocity.Y = 82, 100, 100
end) == 5, "moving ring grazed a player while expanding")
check(sweepRing(0, 100, function(_, beam)
    beam.Radius, beam.Position.Y, beam.Velocity.Y = 82, 130, 130
end) == 6, "new ring radius was applied to an earlier position")
check(sweepRing(40, 60, function(_, beam)
    beam.Radius, beam.Velocity.X = 70, 0
end) == 6, "resizing a teleported ring inherited a sweep")
check(sweepRing(40, 20, function(_, beam)
    beam.Size = 13
end) == 6, "a widening ring retroactively hit a player outside its edge")
check(sweepRing(60, 80, function(duel)
    duel.guest.Size = 13
end) == 6, "a growing player stayed in the hollow but took damage")

w = new(root)
local knife = w.entity(8, 100, 10)
knife.SpawnerEntity = w.host
w.entities = { knife }
w:step(180)
check(w.guest.dead, "persistent knife exhausted its lifetime damage budget")

w = new(root)
knife = w.entity(8, 100, 10)
knife.SpawnerEntity = w.host
w.entities = { knife }
w:step(8)
check(w.guest.hearts == 6, "brief knife contact rounded fractional damage up")
knife.Position.X = 150
w:step(10)
knife.Position.X = 100
w:step(8)
check(w.guest.hearts == 5, "repeated knife contacts lost their fractional damage")

w = new(root)
knife = w.entity(8, 100, 3.5)
knife.SpawnerEntity, knife.flying = w.host, true
w.entities = { knife }
w:step(5)
check(w.guest.hearts == 5, "a thrown knife was priced as an uninterrupted beam")
knife.Position.X = 150
w:step(9)
knife.Position.X = 100
w:step(5)
check(w.guest.hearts == 5, "returning blade regained a second passing bonus")
knife.flying, knife.Position.X = false, 150
w:step(31)
knife.flying, knife.Position.X = true, 100
w:step(5)
check(w.guest.hearts == 4, "a new throw did not regain its passing bonus")

w = new(root)
local familiar = w.entity(3, 0)
familiar.Player = w.host
for _ = 1, 3 do
    shoot(w, 3.5, nil, familiar)
    w:step(29)
end
check(w.guest.hearts < 6, "familiar projectile lost owner")

local function familiarDuel(emit)
    local fight = new(root)
    local follower = fight.entity(3, 0)
    follower.Player = fight.host
    for tick = 0, 300 do
        emit(fight, follower, tick)
        fight:step()
        if fight.guest.dead then
            return tick
        end
    end
    error("familiar duel never finished")
end

local function jointFire(extra)
    return familiarDuel(function(fight, follower, tick)
        if tick % 11 == 0 then
            fight:shot(3.5)
        end
        if tick % 30 == 0 or extra and tick == 1 then
            fight:shot(3.5, follower)
        end
    end)
end
check(
    jointFire(true) <= jointFire(false) + 30,
    "a brief familiar burst kept suppressing both streams"
)

local function familiarVolley(link)
    return familiarDuel(function(fight, follower, tick)
        if tick % 6 ~= 0 then
            return
        end
        local first, second = fight:shot(8, follower), fight:shot(8, follower)
        if link == "parent" then
            first.Parent, first.SpawnerEntity = follower, nil
            second.Parent, second.SpawnerEntity = follower, nil
        elseif link == "split" or link == "reversed" then
            second.SpawnerEntity = first
            if link == "reversed" then
                fight.entities = { second, first }
            end
        end
    end)
end
local pair = familiarVolley()
check(pair >= 60, "a rapid familiar bypassed output scaling")
check(familiarVolley("parent") == pair, "parent-only familiar tears used the player's damage stat")
check(familiarVolley("split") == pair, "a familiar split lost its original emitter")
check(familiarVolley("reversed") == pair, "a child seen first changed familiar volley damage")

local function familiarBeam(derived)
    return familiarDuel(function(fight, follower, tick)
        if tick == 0 then
            local tear = fight:shot(3.5, follower)
            local beam = fight:laser(3.5, follower)
            if derived then
                beam.SpawnerEntity = tear
            end
        end
    end)
end
check(familiarBeam(true) == familiarBeam(false), "a derived beam exhausted a single tear's budget")

w = new(root)
w.guest.maxHearts, w.guest.hearts, w.guest.souls = 0, 0, 6
shoot(w, 1000)
check(w.guest.souls == 3, "soul-heart capacity was ignored")
w:step(11)
shoot(w, 1000)
check(w.guest.dead, "soul-heart burst limit shrank with current health")

w = new(root)
for _, lockstep in ipairs({ 0, 1 }) do
    for _, guestSource in ipairs({ false, true }) do
        local party = new(root)
        party.info.authority, party.info.lockstep, party.info.roomOptions =
            1 - lockstep, lockstep, 0
        local charge = party.entity(4, 0, 100)
        charge.SpawnerEntity = guestSource and party.guest or party.host
        local target = guestSource and party.host or party.guest
        for _, absent in ipairs({ true, false }) do
            party.info.connected, party.assisted = absent and 5 or 7, absent and 2 or 0
            party:step()
            party:damage(target, 2, 4, charge)
            check(target.hearts == 6, "Stand-in lost teammate explosion protection")
        end
    end
end
local bomb = w.entity(4, 0, 100)
bomb.SpawnerEntity = w.host
w.info.roomOptions = 0
w:damage(w.guest, 2, 4, bomb)
check(w.guest.hearts == 6, "disabled friendly explosion dealt damage")
w:damage(w.host, 2, 4, bomb)
check(w.host.hearts == 4, "self explosion was canceled or scaled")
w:damage(w.guest, 2, 4, nil)
check(w.guest.hearts == 4, "environmental explosion was canceled or scaled")
w = new(root)
bomb = w.entity(4, 0, 100)
bomb.SpawnerEntity = w.host
w:damage(w.guest, 2, 4, bomb)
check(
    w.guest.hearts == 4 and #w.events == 1 and (w.events[1].flags & 4) ~= 0,
    "friendly explosion lost native units or applied twice"
)
w:damage(w.guest, 2, 4, bomb)
check(w.guest.hearts == 4, "chain explosion bypassed burst protection")
w:step(11)
w:damage(w.guest, 2, 4, bomb)
check(w.guest.hearts == 3, "same explosion exceeded its shared volley budget")

for _, kind in ipairs({ "player", "familiar" }) do
    w = new(root)
    local emitter = w.host
    if kind == "familiar" then
        emitter = w.entity(3, 0)
        emitter.Player = w.host
    end
    w.third.hearts, w.third.maxHearts = 2, 2
    w:damage(w.guest, 2, 4, emitter)
    w:damage(w.third, 1, 4, emitter)
    w:damage(w.third, 1, 4, emitter)
    check(w.guest.hearts == 4 and w.third.hearts == 1, kind .. " lost per-target blast caps")
    w:step(11)
    w:damage(w.guest, 2, 4, emitter)
    check(w.guest.hearts == 2, kind .. " reused an earlier direct explosion's cap")
    w:step(11)
    shoot(w, 1000, nil, emitter)
    check(w.guest.dead, kind .. " shot inherited the emitter's explosion")
end

w = new(root)
w.guest.wafer, w.host.wafer = true, true
bomb = w.entity(4, 0, 100)
bomb.SpawnerEntity = w.host
w:damage(w.host, 4, 4, bomb)
w:damage(w.guest, 4, 4, bomb)
check(w.guest.hearts == 4 and w.host.hearts == 4, "forwarded explosion applied mitigation twice")

w = new(root)
w.guest.damageMultiplier = 2
shoot(w, 1000)
check(w.guest.hearts == 3, "native floor modifier bypassed the burst cap")

w = new(root)
w.guest.damageMultiplier = 2
bomb = w.entity(4, 0, 100)
bomb.SpawnerEntity = w.host
w:damage(w.guest, 1, 4, bomb)
check(w.guest.hearts == 4, "forwarded explosion applied floor damage twice")

print(
    "friendly fire balance, burst, native defenses, cleanup, rooms, geometry and ownership checks passed"
)
