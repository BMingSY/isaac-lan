local root = assert(arg[1])
local reconcile =
    dofile(root .. "/src/bridge/sync/grids.lua")(dofile(root .. "/src/bridge/sync/fields.lua"))
local grids, events = {}, {}
local function grid(kind)
    return {
        GetType = function()
            return kind
        end,
    }
end
local env = {
    get = function(index)
        return grids[index]
    end,
    size = function()
        return 10
    end,
    remove = function(index)
        events[#events + 1] = "remove:" .. index
        grids[index] = nil
    end,
    spawn = function(value)
        assert(not grids[value[1]], "Replacement attempted before native removal")
        events[#events + 1] = "spawn:" .. value[1]
        grids[value[1]] = grid(value[2])
    end,
    apply = function(actual, value)
        actual.state = value[3]
    end,
}
grids[1], grids[2], grids[3] = grid(2), grid(2), grid(16)
local retained = grids[3]
reconcile({ { 1, 7, 4 }, { 3, 16, 1 } }, env)
assert(table.concat(events, ",") == "remove:1,spawn:1,remove:2")
assert(grids[1]:GetType() == 7 and grids[1].state == 4 and grids[2] == nil)
assert(grids[3] == retained, "Door allocation was replaced despite matching type")
events = {}
local replacement = grids[1]
reconcile({ { 1, 7, 5 }, { 3, 16, 2 } }, env)
assert(#events == 0 and grids[1] == replacement and grids[1].state == 5)
reconcile({}, env)
assert(next(grids) == nil)
env.spawn = function() end
assert(not pcall(reconcile, { { 1, 2, 0 } }, env), "Missing grid spawn silently accepted")
-- The first spawn is blocked by a local cell. Reclaim it before retrying.
local attempts = 0
grids[4] = grid(2)
env.spawn = function(value)
    attempts = attempts + 1
    if not grids[4] then
        grids[value[1]] = grid(value[2])
    end
end
reconcile({ { 1, 2, 7 } }, env)
assert(grids[1].state == 7 and attempts == 2)
-- A Mod can both replace a grid and reject its recreation. Never write
-- authoritative fields onto that replacement. Limit the repair work.
local replacementGrid = grid(7)
attempts = 0
env.spawn = function(value)
    attempts = attempts + 1
    grids[value[1]] = replacementGrid
end
local ok, reason = pcall(reconcile, { { 2, 3, 9 } }, env)
assert(not ok and reason:find("index=2 type=3:9") and attempts == 2)
assert(not replacementGrid.state)
assert(not pcall(reconcile, { { 10, 2, 0 } }, env) and attempts == 2)
print("PASS grid replacement, retained door ownership, idempotency and removal")
