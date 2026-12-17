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
