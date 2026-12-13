local root = assert(arg[1])
local enums = dofile(root .. "/tests/fixtures/game_enums.lua")
RoomType, EntityType, PickupVariant = enums.RoomType, enums.EntityType, enums.PickupVariant
ItemPoolType = { POOL_BOSS = 2 }
local create = dofile(root .. "/src/bridge/compat/items/abyss.lua")
local item, frame, room, kind = 706, 122, 19, RoomType.ROOM_BOSS
local info = { authority = 1, ready = 1 }
local p, remaining, advances, rolls, morphs
local native = {
    api_info = function()
        return info
    end,
    pickup_advance_coop_reward = function(sprite)
        assert(sprite == p.sprite)
        advances = advances + 1
        return remaining
    end,
}
local run = {
    GetRoom = function()
        return {
            GetType = function()
                return kind
            end,
            GetDecorationSeed = function()
                return room
            end,
        }
    end,
    GetFrameCount = function()
        return frame
    end,
    GetItemPool = function()
        return {
            GetCollectible = function(_, pool, decrease, seed)
                assert(pool == 2 and decrease and seed == 12345)
                rolls = rolls + 1
                return 193 -- The next draw can repeat the original ID.
            end,
        }
    end,
}
Game = function()
    return run
end
Isaac = {
    FindByType = function(t, v)
        assert(t == 5 and v == 100)
        return { p }
    end,
}
for _, case in ipairs({
    "refill",
    "last",
    "paid",
    "timed",
    "removed",
    "other",
    "no-use",
    "changed",
    "replica",
    "offline",
    "treasure",
    "frame",
    "room",
    "reset",
    "plus",
}) do
    p = {
        Type = 5,
        Variant = 100,
        SubType = 193,
        InitSeed = 47,
        sprite = {},
        Timeout = case == "timed" and 10 or -1,
        Price = case == "paid" and 15 or 0,
        Exists = function()
            return case ~= "removed"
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
        Morph = function(_, t, v, id, price, seed, ignore)
            assert(t == 5 and v == 100 and id == 193 and price and seed and ignore)
            morphs = morphs + 1
        end,
    }
    remaining, advances, rolls, morphs = case ~= "last", 0, 0, 0
    info.authority = case == "replica" and 0 or 1
    info.ready = case == "offline" and 0 or 1
    kind = case == "treasure" and RoomType.ROOM_TREASURE or RoomType.ROOM_BOSS
    local abyss = create(case == "plus" and {} or native, item)
    abyss.beforeUse(case == "other" and 1 or item)
    p.Timeout = case == "no-use" and 3 or 4
    if case == "changed" then
        p.SubType = 194
    end
    if case == "frame" then
        frame = frame + 1
    end
    if case == "room" then
        room = room + 1
    end
    if case == "reset" then
        abyss.reset()
    end
    abyss.afterUse(item)
    abyss.afterUse(item)
    local expected = case == "refill" and 1 or 0
    assert(advances == (case == "last" and 1 or expected), case)
    assert(rolls == expected and morphs == expected, case)
    assert((p.Timeout == -1) == (expected == 1), case)
end
print("PASS Abyss reward consumption, scope and cleanup")
