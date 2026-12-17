local root = assert(arg[1])
local digest = dofile(root .. "/src/bridge/sync/lockstep.lua")
EntityType = { ENTITY_PLAYER = 1, ENTITY_EFFECT = 1000 }
local function zero()
    return 0
end
local function actor(kind, seed)
    return {
        Type = kind,
        Variant = 0,
        SubType = 0,
        InitSeed = seed,
        HitPoints = 2,
        Position = { X = 10, Y = 12 },
        Velocity = { X = -1, Y = 1 },
    }
end
local current = 84
local game = {
    GetLevel = function(self)
        return self
    end,
    GetRoom = function(self)
        return self
    end,
    GetStage = zero,
    GetStageType = zero,
    GetCurrentRoomIndex = function()
        return current
    end,
    GetFrameCount = zero,
    GetNumPlayers = function()
        return 1
    end,
}
local player = actor(EntityType.ENTITY_PLAYER, 0)
player.GetPlayerType, player.GetHearts, player.GetSoulHearts = zero, zero, zero
player.GetNumCoins, player.GetNumKeys, player.GetNumBombs = zero, zero, zero
player.GetCollectibleCount, player.GetActiveItem = zero, zero
local enemy, tear, effect = actor(10, 42), actor(2, 0xffffffff), actor(EntityType.ENTITY_EFFECT, 3)
local function probe(...)
    local entities = { ... }
    return digest(game, function()
        return player
    end, function()
        return entities
    end)
end
local baseline = probe(player, tear, enemy)
assert(probe(enemy, effect, tear) == baseline)
assert(probe(enemy, tear, tear) ~= baseline)
tear.InitSeed = 4
assert(probe(enemy, tear) ~= baseline)
tear.InitSeed = 0xffffffff
enemy.Velocity.X = 0
assert(probe(enemy, tear) ~= baseline)
enemy.Velocity.X = -1
player.Position.X = 9
assert(probe(enemy, tear) ~= baseline)
player.Position.X = 10
current = 85
assert(probe(enemy, tear) ~= baseline)

-- Independent combat streams. Consumption by a different kind or in the
-- previous frame must not change the first laser in the next frame.
local factory = dofile(root .. "/src/bridge/sync/lockstep_seeds.lua")
local types = { ENTITY_LASER = 7, ENTITY_PROJECTILE = 9, ENTITY_PICKUP = 5 }
local owner, event, priority = {}, 12, 100
local function peer()
    local spawn
    local callbacks = {
        AddPriorityCallback = function(mod, id, order, fn)
            assert(mod == owner and id == event and order == priority and not spawn)
            spawn = fn
        end,
        RemoveCallback = function(mod, id, fn)
            assert(mod == owner and id == event and fn == spawn)
            spawn = nil
        end,
    }
    local function rng()
        local value
        return {
            SetSeed = function(_, seed, shift)
                assert(seed > 0 and seed <= 0xffffffff and shift >= 0 and shift < 81)
                value = seed
            end,
            Next = function()
                value = value + 1
                return value
            end,
        }
    end
    local controller = factory(owner, callbacks, event, priority, types, rng)
    return controller,
        function(kind)
            if spawn then
                local result = spawn(owner, kind, 3, 4)
                if result then
                    assert(result[1] == kind and result[2] == 3 and result[3] == 4)
                    return result[4]
                end
            end
        end
end
local a, drawA = peer()
local b, drawB = peer()
local laser, shot = types.ENTITY_LASER, types.ENTITY_PROJECTILE
assert(drawA(laser) == nil)
a.start(789)
b.start(789)
assert(drawA(types.ENTITY_PICKUP) == nil)
local first = drawA(laser)
assert(first and first ~= drawA(laser))
assert(first ~= drawB(shot))
assert(first == drawB(laser))
a.step(30)
b.step(30)
local second = drawA(laser)
assert(second ~= first and second == drawB(laser))
a.start(789)
assert(drawA(laser) == first)
a.start(790)
assert(drawA(laser) ~= first)
a.clear()
a.clear()
assert(drawA(laser) == nil)
