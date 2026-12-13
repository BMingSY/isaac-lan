local root = assert(arg[1])
local enums = dofile(root .. "/tests/fixtures/game_enums.lua")
local create = dofile(root .. "/src/bridge/compat/rules/boss_rewards.lua")
local function fixture(plus)
    local f = {
        ready = 1,
        authority = 1,
        frame = 150,
        room = 11,
        kind = 5,
        rolls = 0,
        players = 2,
        pickups = {},
    }
    local pool = {
        GetCollectible = function(_, kind, consume, seed)
            assert(kind == 2 and consume and seed == 12345)
            f.rolls = f.rolls + 1
            return 193 -- The next roll can match the original item.
        end,
    }
    local game = {
        GetRoom = function()
            return {
                GetType = function()
                    return f.kind
                end,
                GetDecorationSeed = function()
                    return f.room
                end,
            }
        end,
        GetFrameCount = function()
            return f.frame
        end,
        GetItemPool = function()
            return pool
        end,
    }
    local native = {
        api_info = function()
            return f
        end,
        pickup_coop_reward_index = function(sprite)
            return sprite.index
        end,
        pickup_advance_coop_reward = function(sprite, expected)
            if sprite.index ~= expected or sprite.index >= f.players - 1 then
                return false
            end
            sprite.index = sprite.index + 1
            return true
        end,
    }
    f.rules = create({
        native = plus and {} or native,
        game = function()
            return game
        end,
        find = function(t, v)
            assert(t == 5 and v == 100)
            return f.pickups
        end,
        pickup = enums.EntityType.ENTITY_PICKUP,
        collectible = enums.PickupVariant.PICKUP_COLLECTIBLE,
        boss = enums.RoomType.ROOM_BOSS,
        pool = enums.ItemPoolType.POOL_BOSS,
    })
    function f.add()
        local p = {
            Type = 5,
            Variant = 100,
            SubType = 193,
            Index = #f.pickups + 1,
            InitSeed = 47,
            Price = 0,
            Wait = 0,
            Timeout = -1,
            sprite = { index = 0 },
            morphs = 0,
            Exists = function(self)
                return not self.removed
            end,
            ToPickup = function(self)
                return self
            end,
            GetSprite = function(self)
                return self.sprite
            end,
            GetDropRNG = function()
                return {
                    Next = function()
                        return 12345
                    end,
                }
            end,
            Morph = function(self, t, v, id, price, seed, ignore)
                assert(t == 5 and v == 100 and id == 193 and price and seed and ignore)
                self.morphs = self.morphs + 1
            end,
        }
        table.insert(f.pickups, p)
        return p
    end
    return f, f.add()
end

local f, p = fixture()
f.players = 3
for expected = 1, 3 do
    f.rules.beforeUse()
    f.rules.beforeUse()
    p.Timeout = 3
    f.rules.update(p)
    f.rules.update(p)
    assert(p.Timeout == (expected == 3 and 3 or -1))
    assert(p.morphs == math.min(expected, 2) and f.rolls == p.morphs and p.sprite.index == p.morphs)
    f.frame = f.frame + 1
end

local player = {
    ToPlayer = function()
        return {}
    end,
}
do
    -- A heart-priced deal must not become eligible when its price is cleared
    -- during the same update, even alongside a free reward with the same seed.
    local state, deal = fixture()
    local free = state.add()
    local oneHeart = -1
    deal.Price = oneHeart
    state.rules.beforeUse()
    state.rules.collide(deal, player)
    deal.Price, deal.Timeout, free.Timeout = 0, 3, 3
    state.rules.update(deal)
    state.rules.update(free)
    assert(deal.Timeout == 3 and deal.sprite.index == 0 and deal.morphs == 0)
    assert(free.Timeout == -1 and free.sprite.index == 1 and state.rolls == 1)
end

for _, id in ipairs({ 193, 541 }) do
    local state, first = fixture()
    state.rules.collide(first, player)
    state.frame = state.frame + 1
    -- A native refill discards Lua data and advances the co-op index.
    local nextReward = state.add()
    nextReward.Index, nextReward.SubType = first.Index, id
    nextReward.sprite.index, nextReward.Wait, nextReward.Timeout = 1, 19, 1
    state.rules.update(nextReward)
    assert(nextReward.Timeout == -1 and nextReward.sprite.index == 1 and state.rolls == 0)
    nextReward.Timeout = 1
    state.rules.update(nextReward)
    assert(nextReward.Timeout == 1, "Repeated callback protected an unrelated timer")
end

for _, case in ipairs({
    "unrelated",
    "priced",
    "timed",
    "charged",
    "removed",
    "empty",
    "changed",
    "other-seed",
    "replica",
    "offline",
    "treasure",
    "later",
    "rewind",
    "other-room",
    "reset",
    "plus",
    "rerolled",
    "long-timer",
    "stale-index",
    "last",
    "other-pedestal",
    "no-contact",
    "no-refill",
    "not-waiting",
    "uncounted",
}) do
    local state, target = fixture(case == "plus")
    state.players = 4
    if case == "priced" then
        target.Price = 15
    elseif case == "timed" then
        target.Timeout = 4
    elseif case == "replica" then
        state.authority = 0
    elseif case == "offline" then
        state.ready = 0
    elseif case == "treasure" then
        state.kind = 4
    elseif case == "uncounted" then
        target.sprite.index = nil
    elseif case == "last" then
        target.sprite.index = 3
    end
    if case == "no-contact" then
        state.rules.collide(target, { ToPlayer = function() end })
    elseif case ~= "unrelated" then
        state.rules.beforeUse()
    end
    if case == "other-pedestal" then
        target = state.add()
    end
    target.Timeout = 3
    if case == "charged" then
        target.Price = 15
    elseif case == "removed" then
        target.removed = true
    elseif case == "empty" then
        target.SubType = 0
    elseif case == "changed" then
        target.SubType = 194
    elseif case == "other-seed" then
        target.InitSeed = 48
    elseif case == "later" then
        state.frame = state.frame + 2
    elseif case == "rewind" then
        state.frame = state.frame - 1
    elseif case == "other-room" then
        state.room = state.room + 1
    elseif case == "reset" then
        state.rules.reset()
    elseif case == "rerolled" then
        target.Timeout = -1
    elseif case == "long-timer" then
        target.Timeout = 6
    elseif case == "stale-index" then
        target.sprite.index = 1
    elseif case == "no-refill" then
        target.Timeout, target.Wait = 1, 19
    elseif case == "not-waiting" then
        target.Timeout, target.sprite.index = 1, 1
    end
    local timer = target.Timeout
    state.rules.update(target)
    assert(target.Timeout == timer and target.morphs == 0 and state.rolls == 0, case)
end
print("PASS co-op Boss pedestal consumption, refills and isolation")
