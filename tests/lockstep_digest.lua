local root = assert(arg[1])
local readDigest = dofile(root .. "/src/bridge/sync/lockstep.lua")
local owned = {}
local function digest(game, player, entities, native)
    return readDigest(game, player, entities, native, function()
        return owned
    end)
end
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
        Exists = function(self)
            return not self.removed
        end,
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
player.GetActiveCharge, player.GetBatteryCharge, player.GetTrinket, player.GetCard, player.GetPill =
    zero, zero, zero, zero, zero
local enemy, tear, effect = actor(10, 42), actor(2, 0xffffffff), actor(EntityType.ENTITY_EFFECT, 3)
local sameRoom = {
    max_players = 2,
    rooms_positions = function()
        return { ["0"] = { dimension = 0, index = current } }
    end,
    rooms_with_player = function(_, callback)
        callback()
        return true
    end,
}
local function probe(...)
    local entities = { ... }
    return digest(game, function()
        return player
    end, function()
        return entities
    end, sameRoom)
end
local baseline = probe(player, tear, enemy)
sameRoom.player_owner = function()
    return 1
end
local traced, trace = probe(player, tear, enemy)
assert(traced == baseline and trace:match("^room=0/84 p1%.0=%x+%[%]$"))
player.GetNumCoins = function()
    return 9
end
local changed, coins = probe(enemy, tear)
assert(changed ~= baseline and coins:find("coins=9", 1, true))
player.GetNumCoins = zero
owned = { { id = 2, count = 1 } }
local passive, itemTrace = probe(enemy, tear)
assert(itemTrace:find("passive.2=1", 1, true))
owned[1].id = 3
assert(probe(enemy, tear) ~= passive)
for i = 1, 300 do
    owned[i] = { id = i, count = 1 }
end
local full, clipped = probe(enemy, tear)
assert(clipped:find("truncated", 1, true) and not clipped:find("passive.300=", 1, true))
owned[300].count = 2
assert(probe(enemy, tear) ~= full, "Diagnostic limit truncated the digest")
owned = {}
for name, field in pairs({
    GetActiveItem = "active",
    GetActiveCharge = "charge",
    GetBatteryCharge = "battery",
    GetTrinket = "trinket",
    GetCard = "card",
    GetPill = "pill",
}) do
    player[name] = function(_, slot)
        return slot == 1 and 2 or 0
    end
    local value, details = probe(enemy, tear)
    assert(value ~= baseline and details:find(field .. ".1=2", 1, true), name)
    player[name] = zero
end
assert(probe(enemy, effect, tear) == baseline)
assert(probe(enemy, tear, tear) ~= baseline)
-- Room lists can retain a removed actor until the local intro finishes.
local departing = actor(10, 43)
departing.HitPoints = 0
assert(probe(enemy, tear, departing) ~= baseline)
departing.removed = true
assert(probe(enemy, tear, departing) == baseline)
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

-- A generated collectible can expose the same 32-bit ID as a positive
-- pedestal subtype and a negative active item, depending on the API.
local pedestal = actor(5, 13)
local active = 0
player.GetActiveItem = function()
    return active
end
pedestal.SubType = 0xffffffff
local generated = probe(pedestal)
pedestal.SubType = -1
assert(probe(pedestal) == generated)
pedestal.SubType = 0xfffffffe
assert(probe(pedestal) ~= generated)
active = -2
local held = probe(pedestal)
active = 0xfffffffe
local normalized, details = probe(pedestal)
assert(normalized == held and details:find("active.0=4294967294", 1, true))
active = 0
assert(probe(pedestal) ~= held)

-- The camera, table order and duplicate seats must not choose the room to hash.
local home = { dimension = 0, index = 84 }
local away = { dimension = 1, index = 84 }
local positions = { ["7"] = away, ["0"] = home, ["3"] = home }
local rooms = { [home] = { tear }, [away] = { enemy } }
local selected, visits
local native = {
    max_players = 8,
    rooms_positions = function()
        return positions
    end,
    rooms_with_player = function(slot, callback)
        visits[#visits + 1] = slot
        selected = positions[tostring(slot)]
        current = selected.index
        callback()
        return true
    end,
}
local function split()
    visits = {}
    return digest(game, function()
        return player
    end, function()
        return rooms[selected]
    end, native)
end
local both = split()
assert(#visits == 2 and visits[1] == 0 and visits[2] == 7)
positions = { ["0"] = home, ["3"] = home, ["7"] = away }
current = 99
assert(split() == both)
enemy.HitPoints = 1
assert(split() ~= both)
enemy.HitPoints = 2
away.dimension = 2
assert(split() ~= both)
away.dimension = 1
positions["3"] = away
assert(split() ~= both)
positions["7"] = home
positions["3"] = home
assert(split() ~= both and #visits == 1)
native.rooms_with_player = function()
    return false
end
assert(not pcall(split))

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

-- Challenge draws share a run seed, but each consumer owns its cursor. Joining
-- midway must reproduce a frame without replaying the previous frame's draws.
local stream = dofile(root .. "/src/bridge/sync/lockstep_random.lua")
local function generator()
    local value
    return {
        SetSeed = function(_, seed)
            assert(seed > 0 and seed <= 0xffffffff)
            value = seed
        end,
        RandomInt = function(_, bound)
            local result = value % bound
            value = value + 1
            return result
        end,
    }
end
local function seed()
    return 0
end
local loot, battle = stream(generator, seed), stream(generator, seed)
local info = { tick = 0, runId = 1, worldEpoch = 0 }
local opening = loot(info)(100)
assert(loot(info)(100) ~= opening and battle(info)(100) == opening)
assert(battle(info)(1) == 1 and battle(info)(-7, -7) == -7)
info.tick = 17
local nextDraw = battle(info)(100)
assert(nextDraw == stream(generator, seed)(info)(100) and nextDraw ~= opening)
info.worldEpoch = 1
assert(battle(info)(100) == nextDraw)
info.runId = 2
assert(battle(info)(100) == nextDraw)
