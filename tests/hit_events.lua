local root = assert(arg[1])
local make = dofile(root .. "/src/bridge/presentation/event_ledger.lua")
local decode = dofile(root .. "/src/bridge/sync/combat_events.lua")
local contact = dofile(root .. "/src/bridge/core/contacts.lua")
local function event(serial, source, target, accepted, duration)
    return {
        serial = serial,
        source = source,
        target = target,
        accepted = accepted,
        duration = duration or 0.1,
    }
end
local ledger = make()
assert(ledger.predict(12, 21, 1, 0.1))
assert(not ledger.predict(12, 21, 1.01, 0.1))
assert(ledger.sample(1.01)[21])
assert(ledger.confirm(event(3, 12, 21, true), 1.08, 0))
assert(ledger.sample(1.09)[21])
assert(not ledger.sample(1.11)[21], "Confirmation restarted the prediction clock")
assert(not ledger.confirm(event(3, 12, 21, true), 1.2, 0))
assert(not ledger.confirm(event(2, 12, 21, true), 1.2, 0))
assert(ledger.counts.confirmed == 1 and ledger.counts.played == 0)
assert(ledger.predict(13, 22, 2, 0.1))
ledger.confirm(event(4, 13, 22, false, 0), 2.02, 0)
local visible, hidden = ledger.sample(2.03)
assert(not visible[22] and not hidden[13])
assert(ledger.predict(14, 23, 3, 0.1))
visible, hidden = ledger.sample(3.36)
assert(not visible[23] and not hidden[14] and ledger.counts.expired == 1)
ledger.confirm(event(5, 14, 23, true), 3.5, 0)
assert(not ledger.sample(3.5)[23], "Late confirmation replayed a timed-out prediction")
-- Late confirmation of an already completed prediction must not replay.
assert(ledger.predict(15, 24, 4, 0.1))
ledger.confirm(event(6, 15, 24, true), 4.2, 0)
assert(not ledger.sample(4.2)[24])
-- Unpredicted authoritative hits play only their remaining duration.
ledger.confirm(event(7, 100, 25, true), 5, 0.04)
assert(ledger.sample(5.05)[25] and not ledger.sample(5.07)[25])
ledger.confirm(event(8, 100, 25, true), 6, 0.2)
assert(not ledger.sample(6)[25])
-- Accepted native contact is not evidence that the engine played a flash.
ledger.confirm(event(9, 101, 26, true, 0), 6.1, 0)
assert(not ledger.sample(6.1)[26], "Contact without native feedback invented a flash")
assert(ledger.predict(16, 27, 6.2, 0.1))
ledger.confirm(event(10, 16, 27, true, 0), 6.21, 0)
assert(not ledger.sample(6.21)[27], "Zero-duration confirmation retained a predicted flash")
-- Room changes drop visuals but keep the sequence high watermark. Epoch reset
-- can accept a new session's sequence; neither reset leaks a hidden projectile.
ledger.clear(false)
assert(not ledger.confirm(event(7, 100, 25, true), 7, 0))
ledger.observe(20)
assert(
    not ledger.confirm(event(19, 100, 25, true), 7, 0),
    "Reentered room replayed an observed event"
)
ledger.clear(true)
assert(ledger.confirm(event(1, 100, 25, true), 7, 0))
for i = 2, 600 do
    ledger.confirm(event(i, 200 + i, 25, true), 8 + i, 0)
    ledger.sample(8 + i)
end
local record = string.pack(">I4I4I4i4i4I4I4BB", 1, 20, 3, -1, 84, 12, 21, 1, 3)
local wire = string.pack(">I4", 1) .. record
local result = decode(wire)
assert(#result == 1 and result[1].target == 21 and result[1].duration == 0.1)
for _, bad in ipairs({
    "",
    wire:sub(1, -2),
    wire .. "x",
    string.pack(">I4", 513),
    string.pack(">I4", 2) .. record .. record,
}) do
    assert(not pcall(decode, bad))
end
assert(contact(-30, 0, 30, 0, 10) == 1 / 3)
assert(contact(-30, 12, 30, 12, 10) == nil)
assert(contact(0, 0, 0, 0, 10) == 0)
assert(contact(20, 0, 20, 0, 10) == nil)
assert(contact(-40, 0, -20, 0, 10) == nil)
print(
    "PASS hit identity, confirmation, rejection, expiry, scope cleanup, bounded wire and swept contact"
)

local corrected = make()
corrected.predict(1, 10, 0, 0.05)
corrected.confirm(event(1, 1, 10, true, 0.2), 0.08, 0)
assert(not corrected.sample(0.08)[10], "Changed damage duration replayed a completed flash")
corrected.predict(2, 10, 1, 0.1)
corrected.confirm(event(2, 2, 11, true), 1.02, 0)
visible, hidden = corrected.sample(1.03)
assert(
    not visible[10] and visible[11] and not hidden[2],
    "Wrong target prediction was not cancelled"
)

local fields = dofile(root .. "/src/bridge/sync/fields.lua")
local enums = dofile(root .. "/tests/fixtures/game_enums.lua")
local eligibility = dofile(root .. "/src/bridge/sync/combat_state.lua")(
    fields,
    enums.TearVariant,
    enums.TearFlags,
    enums.EntityFlag
)
local E, A, R, L, C = fields.entity, fields.actor, fields.room, fields.location, fields.combat
local function vector(x, y)
    return { X = x, Y = y }
end
local function entity(id, x, isTear)
    local e = {
        Position = vector(x, 0),
        Size = 5,
        Visible = true,
        CollisionDamage = 3.5,
        Variant = enums.TearVariant.BLUE,
        Height = -15,
        WaitFrames = 0,
        TearFlags = enums.TearFlags.TEAR_NORMAL,
        vulnerable = true,
    }
    function e:ToTear()
        return isTear and self
    end
    function e:ToNPC()
        return not isTear and self
    end
    function e:IsVulnerableEnemy()
        return self.vulnerable
    end
    function e:HasEntityFlags(mask)
        local flags = (self.noBlink and enums.EntityFlag.FLAG_NO_FLASH_ON_DAMAGE or 0)
            | (self.friendly and enums.EntityFlag.FLAG_FRIENDLY or 0)
        return flags & mask ~= 0
    end
    function e:IsDead()
        return false
    end
    function e:Exists()
        return true
    end
    function e:GetSprite()
        return id
    end
    return e
end
local projectile, near, far = entity(2, -30, true), entity(3, 0), entity(4, 20)
assert(eligibility(projectile) == C.projectile)
projectile.TearFlags = enums.TearFlags.TEAR_PIERCING
assert(eligibility(projectile) == C.none, "Per-projectile Mod flags were ignored")
projectile.TearFlags = enums.TearFlags.TEAR_NORMAL
projectile.WaitFrames = 2
assert(eligibility(projectile) == C.none)
projectile.WaitFrames = 0
near.vulnerable = false
assert(eligibility(near) == C.none)
near.vulnerable, near.noBlink = true, true
assert(eligibility(near) == C.none)
near.noBlink = false
assert(eligibility(near) == C.target)
near.friendly = true
assert(eligibility(near) == C.none, "Friendly flies accepted speculative player hits")
near.friendly = false
assert(eligibility(near) == C.target, "A hostile enemy lost ordinary hit feedback")
local objects, active, open = { [2] = projectile, [3] = near, [4] = far }, {}, true
local feedback = {}
local function ref(id)
    return objects[id]
end
local hits = dofile(root .. "/src/bridge/presentation/hits.lua")(fields)({
    ledger = make,
    vector = vector,
    decode = decode,
    contact = contact,
    candidates = dofile(root .. "/src/bridge/presentation/hit_candidates.lua"),
    native = {
        combat_present = function(id)
            if id then
                active[id] = true
            else
                active = {}
            end
            return true
        end,
    },
    metrics = {
        counter = function(name, count)
            feedback[name] = count
        end,
    },
    room = function()
        return {
            CheckLine = function()
                return open
            end,
        }
    end,
})
local value = {
    epoch = 1,
    slot = 1,
    combat = string.pack(">I4", 0),
    locations = { { [L.slot] = 1, [L.dimension] = 0, [L.index] = 84 } },
    actors = { { [A.controller] = 2, [A.entity] = { [E.id] = 1 } } },
    room = {
        [R.entities] = {
            { [E.id] = 2, [E.spawner] = 1, [E.position] = { -30, 0 }, [E.combat] = C.projectile },
            { [E.id] = 4, [E.combat] = C.target },
            { [E.id] = 3, [E.combat] = C.target },
        },
    },
}
hits.confirm(value, 18, 1, ref)
projectile.Position = vector(30, 0)
hits.present(nil, ref, 1.01, nil, nil, { pause = 0 })
assert(active[3] and not active[4] and not projectile.Visible, "Sweep did not choose first target")
hits.present(nil, ref, 1.3, nil, nil, { pause = 0 })
assert(projectile.Visible and next(active) == nil, "Interrupted delivery retained feedback")
local emptyCombat = value.combat
value.combat = string.pack(">I4I4I4I4i4i4I4I4BB", 1, 1, 18, 1, 0, 84, 2, 3, 1, 3)
hits.confirm(value, 18, 1.31, ref)
hits.present(nil, ref, 1.32, nil, nil, { pause = 0 })
assert(next(active) == nil and projectile.Visible, "Delayed confirmation replayed a contact")
value.combat = emptyCombat
-- No render ran while this tear crossed the room. The next snapshot must
-- establish a fresh sweep origin, including after any live effect expires.
local shot = value.room[R.entities][1]
shot[E.id], shot[E.position] = 5, { -30, 0 }
objects[5] = projectile
projectile.Position = vector(-30, 0)
hits.confirm(value, 19, 1.33, ref)
hits.present(nil, ref, 1.34, nil, nil, { pause = 0 })
shot[E.position], projectile.Position = { 50, 0 }, vector(50, 0)
hits.confirm(value, 28, 1.65, ref)
hits.present(nil, ref, 1.66, nil, nil, { pause = 0 })
assert(next(active) == nil and projectile.Visible, "Rendered a sweep across an unseen gap")
projectile.Position = vector(-30, 0)
hits.present(nil, ref, 1.67, nil, nil, { pause = 0 })
assert(not projectile.Visible and active[4], "Fresh sweep did not resume")
hits.suspend(ref)
objects[5] = nil
shot[E.id], shot[E.position] = 2, { -30, 0 }
assert(projectile.Visible and next(active) == nil, "Pause left speculative presentation behind")
projectile.Position = vector(-30, 0)
hits.confirm(value, 31, 2, ref)
projectile.Position, open = vector(30, 0), false
hits.present(nil, ref, 2.01, nil, nil, { pause = 0 })
assert(next(active) == nil and projectile.Visible, "Prediction passed through a blocking grid")
hits.suspend(ref)
open = true
projectile.Position = vector(-30, 0)
hits.confirm(value, 32, 3, ref)
projectile.Position = vector(30, 0)
hits.present(nil, ref, 3.01, nil, nil, { pause = 0 })
assert(not projectile.Visible)
value.locations[1][L.index] = 85
value.room[R.entities] = {}
hits.confirm(value, 33, 3.02, ref)
assert(projectile.Visible and next(active) == nil, "Room change leaked hidden projectiles")
-- Capture eligibility must reach presentation: ordinary tears pass through a
-- friendly fly without flashing it or hiding the tear, then hit a hostile NPC.
near.friendly = true
value.room[R.entities] = {
    {
        [E.id] = 2,
        [E.spawner] = 1,
        [E.position] = { -30, 0 },
        [E.combat] = eligibility(projectile),
    },
    { [E.id] = 3, [E.combat] = eligibility(near) },
}
for tick = 34, 35 do
    projectile.Position = vector(-30, 0)
    hits.confirm(value, tick, tick, ref)
    projectile.Position = vector(30, 0)
    hits.present(nil, ref, tick + 0.01, nil, nil, { pause = 0 })
    assert(next(active) == nil and projectile.Visible, "A friendly fly consumed a predicted hit")
    hits.suspend(ref)
end
value.room[R.entities][3] = { [E.id] = 4, [E.combat] = eligibility(far) }
projectile.Position = vector(-30, 0)
hits.confirm(value, 36, 36, ref)
projectile.Position = vector(30, 0)
hits.present(nil, ref, 36.01, nil, nil, { pause = 0 })
assert(not active[3] and active[4] and not projectile.Visible, "Friendly fly blocked a hostile hit")
hits.suspend(ref)

-- A moving target left the tear's path between prediction and authority.
-- Never infer the miss from an extrapolated position or a target alone.
near.friendly = false
local live = value.room[R.entities][1]
local moved = { [E.id] = 3, [E.combat] = C.target, [E.position] = { 0, 20 } }
value.room[R.entities] = { live, moved }
live[E.velocity] = { 10, 0 }
projectile.Position, projectile.Visible = vector(-30, 0), true
hits.confirm(value, 40, 40, ref)
projectile.Position = vector(15, 0)
hits.present(nil, ref, 40.01, nil, nil, { pause = 0 })
assert(not projectile.Visible and active[3])
local function updateShot(tick, x, y)
    live[E.position], moved[E.position] = { x, 0 }, { 0, y }
    projectile.Visible = true
    local now = 40 + (tick - 40) / 30
    hits.confirm(value, tick, now, ref)
    hits.present(nil, ref, now, nil, nil, { pause = 0 })
end
updateShot(41, -15, 20)
assert(not projectile.Visible, "Cancelled before passing the predicted contact")
updateShot(42, 5, 10)
assert(not projectile.Visible, "Cancelled while still grazing the target")
updateShot(43, 15, 20)
updateShot(43, 15, 20)
assert(not projectile.Visible, "Repeated view was taken as evidence of a miss")
updateShot(44, 25, 20)
assert(projectile.Visible and not active[3], "Missed shot remained hidden until timeout")
updateShot(45, 35, 20)
assert(feedback["hit.missed"] == 1 and feedback["hit.expired"] == 0)
hits.suspend(ref)

-- The knockback position can arrive one view ahead of the actual damage.
local confirmed, played = feedback["hit.confirmed"], feedback["hit.played"]
live[E.position], projectile.Position = { -30, 0 }, vector(-30, 0)
hits.confirm(value, 46, 40.2, ref)
projectile.Position = vector(15, 0)
hits.present(nil, ref, 40.21, nil, nil, { pause = 0 })
assert(not projectile.Visible and active[3])
updateShot(47, 15, 20)
value.combat = string.pack(">I4I4I4I4i4i4I4I4BB", 1, 2, 47, 1, 0, 85, 2, 3, 1, 3)
updateShot(48, 25, 20)
assert(feedback["hit.missed"] == 1 and feedback["hit.confirmed"] == confirmed + 1)
assert(feedback["hit.played"] == played, "Knockback replayed a confirmed hit")
hits.suspend(ref)
-- A fast volley pushes the target away from a locally predicted hit.
-- At 350 ms the authority tear is still approaching. Its contact arrives
-- a tick later. Never let it reappear beyond the target between those views.
local function predictContact(start, speed, verticalSpeed)
    hits.suspend(ref)
    hits.reset(true)
    value.combat = emptyCombat
    live[E.position], moved[E.position] = { -70, 0 }, { 0, 0 }
    live[E.velocity] = { speed, verticalSpeed or 0 }
    projectile.Position, projectile.Visible = vector(-70, 0), true
    hits.confirm(value, 60, start, ref)
    projectile.Position = vector(30, 0)
    hits.present(nil, ref, start + 0.01, nil, nil, { pause = 0 })
    assert(not projectile.Visible and active[3])
end
local function shotView(start, tick, x, y, vx, vy)
    live[E.position], moved[E.position] = { x, 0 }, { 0, y }
    live[E.velocity] = { vx, vy or 0 }
    projectile.Visible = true
    hits.confirm(value, tick, start + (tick - 60) / 30, ref)
end
local function approach(start, x, y, speed, lastTick, verticalSpeed)
    predictContact(start, speed, verticalSpeed)
    shotView(start, 66, x, y, speed, verticalSpeed)
    shotView(start, lastTick or 70, x, y, speed, verticalSpeed)
    hits.present(nil, ref, start + 0.37, nil, nil, { pause = 0 })
    assert(not active[3], "Waiting for a contact extended the hurt flash")
end
local expired = feedback["hit.expired"]
approach(41, -20, 6, 10)
assert(not projectile.Visible, "Tear reappeared just before authority contact")
value.combat = string.pack(">I4I4I4I4i4i4I4I4BB", 1, 3, 71, 1, 0, 85, 2, 3, 1, 3)
hits.confirm(value, 72, 41.4, ref)
hits.present(nil, ref, 41.41, nil, nil, { pause = 0 })
assert(feedback["hit.confirmed"] == confirmed + 2 and feedback["hit.expired"] == expired)
assert(not active[3] and feedback["hit.played"] == played, "Late hit replayed a flash")
approach(42, -20, 6, 10)
assert(not projectile.Visible)
projectile.Visible = true
hits.confirm(value, 71, 42.4, ref)
hits.present(nil, ref, 42.47, nil, nil, { pause = 0 })
assert(projectile.Visible, "A repeated approach postponed expiry indefinitely")
approach(43, -20, 11, 10)
assert(projectile.Visible, "A passing shot was held past its normal timeout")
approach(44, -20, 6, -10)
assert(projectile.Visible, "A retreating shot was held past its normal timeout")
approach(45, -60, 6, 10)
assert(projectile.Visible, "A distant shot was held past its normal timeout")
approach(46, -20, 6, 10, 68)
assert(projectile.Visible, "An old view extended projectile hiding")
-- A J835 volley knocked the enemy away before the hit record arrived.
-- The outgoing tear still overlaps the target, so its positive radial
-- velocity alone cannot establish a miss.
local beforeOverlap = feedback["hit.confirmed"]
near.Size, projectile.Size = 13, 7.11
approach(47, -2.07, 19.85, 9.7, nil, -2.64)
assert(not projectile.Visible, "A deflected tear reappeared while still touching the target")
value.combat = string.pack(">I4I4I4I4i4i4I4I4BB", 1, 4, 71, 1, 0, 85, 2, 3, 1, 3)
hits.confirm(value, 71, 47.39, ref)
hits.present(nil, ref, 47.40, nil, nil, { pause = 0 })
assert(feedback["hit.confirmed"] == beforeOverlap + 1)
assert(not active[3] and feedback["hit.played"] == played, "Overlap replayed a flash")
approach(48, -2.07, 21, 9.7, nil, -2.64)
assert(projectile.Visible, "A deflected tear clear of the target was held past timeout")
-- The tear touches the enemy, is deflected clear as the 350 ms
-- timeout elapses, then the next view carries the damage event.
local function deflection(start, overlapTick)
    predictContact(start, 10)
    shotView(start, 66, -34.10, 12, 10)
    shotView(start, overlapTick, -4.10, 18.95, 10)
    shotView(start, 70, 6.11, 24.46, 10.09, -2.54)
    hits.present(nil, ref, start + 0.361, nil, nil, { pause = 0 })
    assert(not active[3], "Deflection extended the hurt flash")
end
deflection(49, 69)
local beforeStrike = feedback["hit.expired"]
assert(not projectile.Visible, "Tear flashed back after impact, before the damage event")
value.combat = string.pack(">I4I4I4I4i4i4I4I4BB", 1, 5, 70, 1, 0, 85, 2, 3, 1, 3)
hits.confirm(value, 71, 49.39, ref)
hits.present(nil, ref, 49.40, nil, nil, { pause = 0 })
assert(feedback["hit.confirmed"] == beforeOverlap + 2 and feedback["hit.expired"] == beforeStrike)
assert(not active[3] and feedback["hit.played"] == played, "Delayed hit flashed twice")
deflection(50, 68)
assert(projectile.Visible, "A skipped contact view extended the timeout")
deflection(51, 69)
local beforeMiss = feedback["hit.missed"]
live[E.position], projectile.Visible = { 16.2, -2.54 }, true
hits.confirm(value, 71, 51.39, ref)
hits.present(nil, ref, 51.40, nil, nil, { pause = 0 })
assert(projectile.Visible and feedback["hit.missed"] == beforeMiss + 1)
hits.suspend(ref)
print("PASS actual projectile policy, nearest contact, blocked line, pause and room cleanup")
