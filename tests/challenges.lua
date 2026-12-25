local root = assert(arg[1])
local routeFactory = dofile(root .. "/src/bridge/compat/routes/challenge_goal.lua")
local coordinator = dofile(root .. "/src/bridge/runtime/challenges.lua")
local stage, kind, clear, enemy = 11, 0, true, 273
local enemyVariant = 0
local finish, morphs, transitions, layouts = 0, 0, {}, 0
local chestEnding = 0
local grids, effects, pendingRemoval, gridRemovals = {}, {}, {}, 0
local enums = {
    entity = { ENTITY_PICKUP = 5, ENTITY_THE_LAMB = 273, ENTITY_EFFECT = 1000 },
    pickup = { PICKUP_BIGCHEST = 340, PICKUP_TROPHY = 370 },
    grid = { GRID_TRAPDOOR = 17, GRID_STAIRS = 18 },
    effect = { HEAVEN_LIGHT_DOOR = 39 },
    room = { ROOM_BOSS = 5 },
    stage = { STAGE3_2 = 6, STAGE4_1 = 7, STAGE4_2 = 8, STAGE4_3 = 9, STAGE5 = 10, STAGE6 = 11 },
    stageType = { STAGETYPE_ORIGINAL = 0, STAGETYPE_WOTL = 1 },
}
local data = {
    Type = 5,
    SpawnCount = 1,
    Spawns = {
        Get = function()
            return {
                EntryCount = 1,
                Entries = {
                    Get = function()
                        return { Type = enemy, Variant = enemyVariant }
                    end,
                },
            }
        end,
    },
}
local level = {
    GetStage = function()
        return stage
    end,
    GetStageType = function()
        return kind
    end,
    GetCurrentRoomDesc = function()
        return { Data = data }
    end,
    SetStage = function(_, nextStage, nextKind)
        stage, kind = nextStage, nextKind
    end,
}
local game = {
    GetLevel = function()
        return level
    end,
    GetRoom = function()
        return {
            IsClear = function()
                return clear
            end,
            GetGridSize = function()
                return 12
            end,
            GetGridEntity = function(_, index)
                return grids[index]
            end,
            RemoveGridEntity = function(_, index, trail, decoration)
                assert(trail == 0 and decoration == false and grids[index])
                gridRemovals = gridRemovals + 1
                pendingRemoval[index] = true
            end,
        }
    end,
    StartStageTransition = function(_, same, animation, player)
        assert(
            player and player.IsCoopGhost and player.IsDead,
            "Stage transition requires a player"
        )
        assert(same == true and animation == 0)
        transitions[#transitions + 1] = { stage, kind, same, animation, player }
    end,
}
local info = {
    active = 1,
    ready = 1,
    authority = 1,
    challenge = 1001,
    challengeVersion = 2,
    players = 4,
    connected = 15,
    runId = "first",
}
local ghost, dead = false, false
local player = {
    ControllerIndex = 1,
    IsCoopGhost = function()
        return ghost
    end,
    IsDead = function()
        return dead
    end,
}
local collider = {
    ToPlayer = function()
        return player
    end,
}
local function chest()
    return {
        Variant = 340,
        Wait = 0,
        Morph = function(self, entity, variant, subtype)
            assert(entity == 5 and variant == 370 and subtype == 0)
            self.Variant = variant
            morphs = morphs + 1
        end,
    }
end
local native = {
    max_players = 8,
    player_owner = function(p)
        return p.ControllerIndex
    end,
    net_challenges = function()
        return { ["1001"] = { version = 2, id = 1001, route = "lamb" } }
    end,
    api_info = function()
        return info
    end,
}
local route = routeFactory({
    game = function()
        return game
    end,
    player = function(index)
        assert(index == 0)
        return player
    end,
    enums = enums,
    finish = function()
        finish = finish + 1
        return true
    end,
    chestEnding = function()
        return chestEnding
    end,
    entities = function()
        return effects
    end,
}, "lamb")
local rule = coordinator({
    native = native,
    game = function()
        return game
    end,
    routes = { lamb = route },
    maps = {
        [1001] = {
            onLayoutReady = function()
                layouts = layouts + 1
            end,
            canEnter = function(ctx)
                return ctx.slot ~= 1 or ctx.room ~= 42
            end,
        },
    },
})
-- Ordinary games and clients cannot morph rewards or complete on their own.
for _, state in ipairs({ { 0, 1 }, { 1001, 0 } }) do
    info.challenge, info.authority = state[1], state[2]
    local p = chest()
    rule.pickup(p)
    rule.collide(p, collider)
    assert(p.Variant == 340 and finish == 0 and #transitions == 0)
end
info.challenge, info.authority = 1001, 1
for _, state in ipairs({ { 1, 1, 15 }, { 1, 0, 15 }, { 0, 1, 15 }, { 1, 1, 14 } }) do
    info.authority, info.ready, info.connected = table.unpack(state)
    assert(
        rule.collide({ Variant = 100, Wait = 0 }, collider) == nil,
        "Challenge altered an unrelated pickup"
    )
    if info.ready == 0 then
        assert(rule.collide({ Variant = 370, Wait = 0 }, collider) == true and finish == 0)
    end
end
info.authority, info.ready, info.connected = 1, 1, 15
-- Match the endpoint, native room identity and clear status together.
for _, state in ipairs({
    { 10, 0, true, 273 },
    { 11, 1, true, 273 },
    { 11, 0, false, 273 },
    {
        11,
        0,
        true,
        102,
    },
}) do
    stage, kind, clear, enemy = table.unpack(state)
    local p = chest()
    rule.pickup(p)
    assert(p.Variant == 340)
end
stage, kind, clear, enemy = 11, 0, true, 273
local trophy = chest()
rule.pickup(trophy)
rule.pickup(trophy)
assert(morphs == 1 and trophy.Variant == 370 and trophy.Wait == 30)
rule.collide(trophy, collider)
assert(finish == 0)
trophy.Wait = 0
for _, flag in ipairs({ "ghost", "dead", "offline" }) do
    ghost, dead = flag == "ghost", flag == "dead"
    info.connected = flag == "offline" and 14 or 15
    rule.collide(trophy, collider)
    assert(finish == 0)
end
ghost, dead, info.connected = false, false, 15
for slot = 0, 3 do
    player.ControllerIndex = slot + 1
    assert(rule.collide(trophy, collider) == true)
end
assert(finish == 4) -- The native terminal request makes repeated contacts idempotent.
-- A restored trophy needs no unsaved Lua marker; rollback to combat cannot win.
local restored = { Variant = 370, Wait = 0 }
rule = coordinator({ native = native, routes = { lamb = route } })
rule.collide(restored, collider)
assert(finish == 5)
clear = false
rule.collide(restored, collider)
assert(finish == 5)
clear = true
-- Native progression is preserved; terminal chests cannot replace the trophy.
for _, source in ipairs({ 6, 8, 9, 10, 11, 12, 13 }) do
    stage, kind, enemy = source, 0, 412
    local p = chest()
    assert(rule.collide(p, collider) == nil)
    assert(stage == source and p.Variant == 340 and #transitions == 0)
    chestEnding = 6
    assert(rule.collide(p, collider) == true)
    assert(stage == source and p.Variant == 340 and #transitions == 0 and finish == 5)
    chestEnding = -1
    assert(rule.collide(p, collider) == true, "Unavailable native decision must fail closed")
    chestEnding = 0
end
enemy = 273
-- No recursive native transition inside the new-level callback.
rule = coordinator({
    native = native,
    game = function()
        return game
    end,
    routes = { lamb = route },
    maps = {
        [1001] = {
            onLayoutReady = function()
                layouts = layouts + 1
            end,
            canEnter = function(ctx)
                return ctx.slot ~= 1 or ctx.room ~= 42
            end,
        },
    },
})
for _, source in ipairs({ 10, 11 }) do
    stage, kind = source, 1
    local count, previousLayouts = #transitions, layouts
    rule.level()
    assert(#transitions == count)
    info.ready = 0
    rule.step()
    assert(#transitions == count)
    info.ready = 1
    rule.step()
    rule.step()
    assert(stage == source and kind == 1 and #transitions == count)
    assert(layouts == previousLayouts + 1)
end
assert(not rule.canEnter(1, 0, 1, 0, 42, false) and not rule.canEnter(1, 0, 1, 0, 42, true))
assert(rule.canEnter(0, 0, 1, 0, 42, false) and rule.canEnter(1, 0, 1, 0, 43, false))
-- A new run resets layout work; ordinary runs do not apply challenge maps.
local previousLayouts = layouts
info.runId = "second"
rule.step()
assert(layouts == previousLayouts + 1 and #transitions == 0)
info.challenge = 0
rule.step()
assert(layouts == previousLayouts + 1)
info.challenge = 1001
rule.step()
assert(layouts == previousLayouts + 2)
info.challengeVersion = 1
assert(not pcall(rule.step))
info.challengeVersion = 2
info.challenge = 0
assert(rule.canEnter(1, 0, 1, 0, 42, false))
-- The trophy's native room callbacks remove alternate floor exits, including
-- portals appearing after INIT. Lua grid removal commits on the next update.
local function grid(kind, variant, data)
    return {
        GetType = function()
            return kind
        end,
        GetVariant = function()
            return variant
        end,
        VarData = data,
    }
end
local function effect(kind, variant)
    return {
        Type = kind,
        Variant = variant,
        Exists = function(self)
            return not self.removed
        end,
        Remove = function(self)
            assert(not self.removed)
            self.removed = true
        end,
    }
end
local function commitRemoval()
    for index in pairs(pendingRemoval) do
        grids[index] = nil
    end
    pendingRemoval = {}
end
grids = {
    [1] = grid(17, 1, 1), -- Native Void portal.
    [2] = grid(17, 0, 0), -- Ordinary floor trapdoor.
    [3] = grid(18, 0, 0), -- Stairs/crawlspace entry.
    [4] = grid(2, 0, 0), -- Rock.
    [5] = grid(16, 0, 0), -- Room door remains usable.
    [6] = grid(7, 0, 0), -- Pit.
}
effects = { effect(1000, 39), effect(1000, 161), effect(306, 0) }
stage, kind, clear, enemy = 11, 0, true, 273
local reward = chest()
for _, state in ipairs({ { 0, 1, 1 }, { 1001, 0, 1 }, { 1001, 1, 0 } }) do
    info.challenge, info.authority, info.ready = table.unpack(state)
    rule.pickup(reward)
    assert(gridRemovals == 0 and not effects[1].removed and reward.Variant == 340)
end
info.challenge, info.authority, info.ready = 1001, 1, 1
for _, state in ipairs({
    { 10, 0, true, 273 },
    { 11, 1, true, 273 },
    { 11, 0, false, 273 },
    { 11, 0, true, 102 },
}) do
    stage, kind, clear, enemy = table.unpack(state)
    rule.pickup(reward)
    assert(gridRemovals == 0 and not effects[1].removed and reward.Variant == 340)
end
stage, kind, clear, enemy = 11, 0, true, 273
rule.pickup({ Variant = 100 })
assert(gridRemovals == 0, "Unrelated pickups must not trigger endpoint cleanup")
local beforeMorphs, beforeFinish = morphs, finish
rule.pickup(reward)
assert(morphs == beforeMorphs + 1 and reward.Variant == 370 and reward.Wait == 30)
assert(gridRemovals == 3 and pendingRemoval[1] and pendingRemoval[2] and pendingRemoval[3])
assert(effects[1].removed and not effects[2].removed and not effects[3].removed)
commitRemoval()
rule.pickup(reward)
assert(gridRemovals == 3 and morphs == beforeMorphs + 1)
assert(grids[4] and grids[5] and grids[6] and #transitions == 0 and finish == beforeFinish)
-- A later portal and a restored trophy need no run-local completion marker.
grids[7], effects[4] = grid(17, 1, 1), effect(1000, 39)
rule = coordinator({ native = native, routes = { lamb = route } })
local restoredReward = { Variant = 370, Wait = 0 }
rule.pickup(restoredReward)
assert(pendingRemoval[7] and effects[4].removed)
commitRemoval()
rule.pickup(restoredReward)
assert(gridRemovals == 4 and finish == beforeFinish and #transitions == 0)
-- Room contexts are supplied by native pickup callbacks: an uncleared or
-- unrelated room keeps its exits even when another room has a trophy.
grids[8] = grid(17, 1, 1)
clear = false
rule.pickup(restoredReward)
assert(not pendingRemoval[8] and gridRemovals == 4)
clear, enemy = true, 102
rule.pickup(restoredReward)
assert(not pendingRemoval[8] and gridRemovals == 4)
enemy = 273
rule.pickup(restoredReward)
assert(pendingRemoval[8] and gridRemovals == 5)
-- A lockstep guest must run the same endpoint logic, including pickup contact.
info.authority, info.lockstep = 0, 1
local simulated, previousFinish = chest(), finish
rule.pickup(simulated)
assert(simulated.Variant == 370 and simulated.Wait == 30)
simulated.Wait = 0
assert(rule.collide(simulated, collider) == true and finish == previousFinish + 1)
info.authority, info.lockstep = 1, nil
print(
    "PASS challenge authority, Lamb trophy/exits, all collectors, rollback/reconnect, vanilla routes and map hooks"
)

-- Mom uses the same endpoint cleanup, but creates a trophy from the actual
-- clear award rather than waiting for a terminal chest.
enums.entity.ENTITY_MOM = 45
enums.stageType.STAGETYPE_REPENTANCE = 4
local oldRoom = game.GetRoom
function game:GetRoom()
    local room = oldRoom()
    room.GetCenterPos = function()
        return 1
    end
    room.FindFreePickupSpawnPosition = function(_, position)
        assert(position == 1)
        return 2
    end
    return room
end
effects, grids, pendingRemoval = {}, {}, {}
local spawned = 0
local goalDeps = {
    game = function()
        return game
    end,
    enums = enums,
    finish = function()
        finish = finish + 1
        return true
    end,
    chestEnding = function()
        return chestEnding
    end,
    entities = function()
        return effects
    end,
    zero = function()
        return 0
    end,
    spawn = function(t, v, subtype, position, velocity)
        assert(t == 5 and v == 370 and subtype == 0 and position == 2 and velocity == 0)
        spawned = spawned + 1
        local p = { Type = t, Variant = v, Wait = 0 }
        function p:ToPickup()
            return self
        end
        function p:Exists()
            return true
        end
        effects[#effects + 1] = p
        return p
    end,
}
local mom = routeFactory(goalDeps, "mom")
for _, wrong in ipairs({ { 5, 0, 45 }, { 6, 0, 273 }, { 8, 0, 45 } }) do
    stage, kind, enemy = table.unpack(wrong)
    mom.clearAward()
end
assert(spawned == 0)
stage, kind, enemy, clear = 6, 0, 45, false
mom.clearAward()
mom.clearAward()
assert(spawned == 1 and effects[1].Wait == 30)
local momTrophy = effects[1]
local finishedBefore = finish
mom.collide(momTrophy, player)
assert(finish == finishedBefore)
clear, momTrophy.Wait = true, 0
grids[1] = grid(17, 0, 0)
mom.pickup(momTrophy)
assert(pendingRemoval[1])
mom.collide(momTrophy, player)
assert(finish == finishedBefore + 1)
-- A restored trophy blocks another spawn, including the alternate Mom room.
stage, kind = 8, 4
mom.clearAward()
assert(spawned == 1)
print("PASS Mom clear reward, duplicate callbacks, goal identity, exits and trophy completion")

enums.entity.ENTITY_MOMS_HEART = 78
local heart = routeFactory(goalDeps, "heart")
for _, floorType in ipairs({ 0, 1, 2, 3 }) do
    effects, grids, pendingRemoval = {}, {}, {}
    local before = spawned
    for _, wrong in ipairs({ { 7, floorType, 78 }, { 8, 4, 78 }, { 8, floorType, 45 } }) do
        stage, kind, enemy = table.unpack(wrong)
        heart.clearAward()
    end
    assert(spawned == before)
    stage, kind, enemy, clear = 8, floorType, 78, false
    heart.clearAward()
    heart.clearAward()
    assert(spawned == before + 1 and effects[1].Wait == 30)
    local trophy = effects[1]
    local beforeFinish = finish
    trophy.Wait = 0
    heart.collide(trophy, player)
    assert(finish == beforeFinish)
    clear = true
    grids[1], grids[2] = grid(17, 0, 0), grid(17, 1, 1)
    heart.pickup(trophy)
    assert(pendingRemoval[1] and pendingRemoval[2])
    heart.collide(trophy, player)
    assert(finish == beforeFinish + 1)
    heart = routeFactory(goalDeps, "heart")
    heart.clearAward()
    assert(spawned == before + 1, "Restored Heart reward spawned twice")
end
print("PASS Heart/It Lives room identity, Womb variants, reward restore and exit cleanup")
enums.entity.ENTITY_ISAAC = 102
local blueBaby = routeFactory(goalDeps, "blue_baby")
effects, grids, pendingRemoval = {}, {}, {}
for _, wrong in ipairs({
    { 10, 1, 102, 0 },
    { 11, 0, 102, 1 },
    { 11, 1, 102, 0 },
    { 11, 1, 273, 0 },
}) do
    stage, kind, enemy, enemyVariant = table.unpack(wrong)
    local p = chest()
    blueBaby.pickup(p)
    assert(p.Variant == 340, "Challenge 45 accepted the wrong terminal boss")
end
stage, kind, enemy, enemyVariant, clear = 11, 1, 102, 1, false
local trophy = chest()
blueBaby.pickup(trophy)
assert(trophy.Variant == 340, "Challenge 45 completed before the boss was defeated")
clear = true
blueBaby.pickup(trophy)
assert(trophy.Variant == 370)
blueBaby.pickup(trophy)
local beforeBlue = finish
blueBaby.collide(trophy, player)
assert(finish == beforeBlue)
trophy.Wait = 0
blueBaby.collide(trophy, player)
assert(finish == beforeBlue + 1)
print("PASS Challenge 45 Chest/??? identity, reward restoration and trophy completion")

do
    local christmas = routeFactory(goalDeps, "christmas")
    local info = {
        active = 1,
        ready = 1,
        authority = 1,
        challenge = 1009,
        challengeVersion = 1,
        runId = "christmas",
    }
    local rule = coordinator({
        native = {
            api_info = function()
                return info
            end,
            net_challenges = function()
                return { ["1009"] = { id = 1009, version = 1, route = "christmas" } }
            end,
        },
        routes = { christmas = christmas },
    })
    local animation = "DeathTeleport"
    local recipient = { Type = 102, Variant = 0, SubType = 99, StateFrame = 0 }
    function recipient:GetSprite()
        return {
            IsFinished = function(_, name)
                return animation == name
            end,
        }
    end
    local before = finish
    stage, kind, enemy, enemyVariant, clear = 10, 1, 102, 0, true
    local reward = chest()
    rule.clearAward()
    rule.pickup(reward)
    assert(reward.Variant == 340 and christmas.collide(reward, player))
    assert(christmas.collide(trophy, player) and finish == before)
    assert(not rule.preNpcUpdate(recipient))
    recipient.StateFrame = -1
    assert(not rule.preNpcUpdate(recipient))
    animation = "Appear"
    for _, wrong in ipairs({ { 10, 0, 102, 0 }, { 11, 1, 102, 0 }, { 10, 1, 102, 1 } }) do
        stage, kind, enemy, enemyVariant = table.unpack(wrong)
        assert(not rule.preNpcUpdate(recipient))
    end
    stage, kind, enemy, enemyVariant = 10, 1, 102, 0
    recipient.SubType = 0
    assert(not rule.preNpcUpdate(recipient))
    recipient.SubType, info.authority = 99, 0
    assert(not rule.preNpcUpdate(recipient) and finish == before)
    info.lockstep = 1
    assert(rule.preNpcUpdate(recipient) and finish == before + 1)
    info.authority, info.lockstep, info.runId = 1, 0, "second"
    assert(rule.preNpcUpdate(recipient) and finish == before + 2)
    info.challenge = 0
    assert(not rule.preNpcUpdate(recipient) and finish == before + 2)
end
print("PASS Christmas gift delivery, wrong endpoints, replica and ordinary restart")

local crimeMode = dofile(root .. "/src/bridge/compat/challenges/crime_mode.lua")
assert(crimeMode({}) == nil)
do
    local received, payload = {}, "\0\1\255"
    local info = {
        active = 1,
        ready = 1,
        authority = 1,
        challenge = 1008,
        challengeVersion = 3,
        runId = "first",
    }
    local definition = { id = 1008, version = 3, route = "blue_baby" }
    local native = {
        api_info = function()
            return info
        end,
        net_challenges = function()
            return { ["1008"] = definition }
        end,
        crime_view = function(value)
            if value == nil then
                assert(info.authority == 1)
                return payload
            end
            assert(info.authority == 0)
            received[#received + 1] = value
            return true
        end,
    }
    local rule = coordinator({
        native = native,
        routes = { blue_baby = {} },
        effects = { [definition.id] = crimeMode(native) },
    })
    rule.step()
    local first = rule.snapshot()
    info.authority = 0
    rule.view()
    rule.apply(first)
    rule.apply(first)
    assert(#received == 2 and received[1] == payload and received[2] == payload)
    assert(not pcall(rule.apply, { 1008, 2, payload }))
    assert(not pcall(rule.apply, { 1008, 3, false }))
    info.challenge = 0
    assert(rule.snapshot() == false)
    rule.apply(false)
    assert(not pcall(rule.apply, first))
end
print("PASS crime view identity, repeated snapshots and ordinary restart")
