local root = assert(arg[1])
local enums = dofile(root .. "/tests/fixtures/game_enums.lua")
local info = { authority = 1, ready = 1 }
local frame, roomSeed, roomType, playerType = 120, 1001, 5, 23
local room = {
    GetType = function()
        return roomType
    end,
    GetDecorationSeed = function()
        return roomSeed
    end,
}
local run = {
    GetRoom = function()
        return room
    end,
    GetFrameCount = function()
        return frame
    end,
}
local player = {
    GetPlayerType = function()
        return playerType
    end,
}
local collider = {
    ToPlayer = function()
        return player
    end,
}
local cain = dofile(root .. "/src/bridge/compat/characters/tainted_cain.lua")({
    api_info = function()
        return info
    end,
}, function()
    return run
end, enums.PlayerType, enums.RoomType, enums.PickupVariant)
local function pedestal(seed, id)
    return { Variant = 100, SubType = id, Wait = 0, Timeout = -1, Price = 0, InitSeed = seed }
end
local function refill(seed, id)
    -- The engine retains only the seed across the morph and reuses the lifetime.
    local p = pedestal(seed, id)
    p.Wait, p.Timeout = 19, 1
    cain.update(p)
    return p.Timeout
end
for _, id in ipairs({ 176, 541 }) do
    cain.collide(pedestal(91, 176), collider)
    frame = frame + 1
    assert(refill(92, 541) == 1)
    assert(refill(91, id) == -1, "The teammate's native reward expired")
    assert(refill(91, id) == 1, "One dismantle protected a second refill")
end
for _, why in ipairs({
    "treasure",
    "price",
    "ordinary",
    "replica",
    "offline",
    "late",
    "room",
    "reset",
    "empty",
}) do
    local p = pedestal(10, 176)
    roomType = why == "treasure" and 4 or 5
    p.Price = why == "price" and 15 or 0
    playerType = why == "ordinary" and 2 or 23
    info.authority = why == "replica" and 0 or 1
    info.ready = why == "offline" and 0 or 1
    cain.collide(p, collider)
    frame = frame + (why == "late" and 2 or 1)
    if why == "room" then
        roomSeed = roomSeed + 1
    end
    if why == "reset" then
        cain.reset()
    end
    assert(refill(10, why == "empty" and 0 or 541) == 1, why)
    cain.reset()
end
print("PASS Tainted Cain co-op reward refill, repeated item IDs, floor and session boundaries")
