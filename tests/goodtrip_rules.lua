local root = arg[1] or "."
local enums = dofile(root .. "/tests/fixtures/game_enums.lua")
local runtime = assert(loadfile(root .. "/tests/fixtures/api_runtime.lua"))()(root)
local host, guest = runtime.peer(0), runtime.peer(1)
local native = host.env._IsaacLan
local actor = runtime.actors[2]
local rooms, curses, stage, doors, entities = {}, 0, 1, {}, {}
local function resetRooms()
    rooms = {
        [84] = {
            GridIndex = 84,
            SafeGridIndex = 84,
            ListIndex = 0,
            Clear = true,
            VisitedCount = 1,
            Data = { Type = 1, Name = "Start", Shape = 1 },
        },
        [71] = {
            GridIndex = 71,
            SafeGridIndex = 71,
            ListIndex = 1,
            Clear = true,
            VisitedCount = 1,
            Data = { Type = 1, Name = "Normal", Shape = 1 },
        },
        [72] = {
            GridIndex = 72,
            SafeGridIndex = 72,
            ListIndex = 2,
            Clear = true,
            VisitedCount = 1,
            Data = { Type = 1, Name = "Normal", Shape = 1 },
        },
    }
    curses, stage, doors, entities = 0, 1, {}, {}
    actor.damage, actor.hp, actor.dead, actor.flat, actor.flying = 0, 6, false, false, false
    actor.collectible, actor.ghost = nil, false
    host.positions["1"].index, guest.positions["1"].index = 84, 84
    host.queuedMove = nil
end
function actor:IsDead()
    return self.dead
end
function actor:IsCoopGhost()
    return self.ghost
end
function actor:GetHearts()
    return self.hp
end
function actor:GetSoulHearts()
    return 0
end
function actor:GetBlackHearts()
    return 0
end
function actor:GetMaxHearts()
    return 6
end
function actor:IsFlying()
    return self.flying
end
function actor:HasTrinket(id)
    return self.flat and id == 151
end
function actor:HasCollectible(id)
    return self.collectible == id
end
function actor:TakeDamage(amount)
    self.damage = self.damage + amount
    self.hp = self.hp - amount
    if self.hp <= 0 then
        self.dead = true
    end
end
host.env.EntityRef = function(player)
    return player
end
host.env.LevelCurse = { CURSE_OF_THE_LOST = 1, CURSE_OF_MAZE = 2 }
host.env.DamageFlag = { DAMAGE_CURSED_DOOR = 1, DAMAGE_NO_PENALTIES = 2 }
local level = {}
function level:GetRoomByIdx(index)
    return rooms[index]
end
function level:GetCurrentRoomDesc()
    return rooms[host.positions[tostring(host.scope or 0)].index]
end
function level:GetStage()
    return stage
end
function level:GetCurses()
    return curses
end
function level:RemoveCurses()
    error("GoodTrip changed global curses")
end
local room = {}
function room:GetDoor(slot)
    return doors[slot]
end
host.env.Game = function()
    return {
        GetLevel = function()
            return level
        end,
        GetRoom = function()
            return room
        end,
        IsGreedMode = function()
            return false
        end,
    }
end
host.env.Isaac.GetRoomEntities = function()
    return entities
end
for name, values in pairs(enums) do
    host.env[name] = values
end
local authority =
    assert(loadfile(root .. "/src/bridge/compat/mods/goodtrip/authority.lua", "t", host.env))()
authority.install(host.api)
local lan = guest.api:Attach({}, authority.id)
resetRooms()
host.bridge.commit()
guest.bridge.commit()
local function execute(options)
    options = options or {}
    host.tick = host.tick + 100
    guest.tick = host.tick
    host.now, guest.now = host.now + 100, guest.now + 100
    guest.bridge.commit()
    host.bridge.actions.poll()
    guest.bridge.actions.poll()
    authority.observe()
    local result
    local request = lan:Action("travel")
        :Request({ index = options.index or 71, dimension = options.dimension or 0 }, {
            onResult = function(value)
                result = value
            end,
        })
    assert(request.status == "pending")
    local packet = guest.sent[#guest.sent].bytes
    if options.duplicate then
        host.inbox[#host.inbox + 1] = { sender = 1, bytes = packet }
    end
    host.bridge.actions.step()
    local legs = 0
    for _ = 1, 5 do
        if host.queuedMove then
            local move = host.queuedMove
            host.queuedMove = nil
            host.positions[tostring(move.owner)] =
                { index = move.index, dimension = move.dimension }
            legs = legs + 1
        end
        host.bridge.commit()
        guest.bridge.actions.poll()
        if result then
            break
        end
    end
    assert(result, "GoodTrip result missing")
    return result, legs
end
rooms[84].Data.Type = 10
local result = execute({ duplicate = true })
assert(
    result.status == "applied" and actor.damage == 1 and host.positions["1"].index == 71,
    "Curse cost or duplicate handling wrong"
)
local cases = {
    {
        code = "player_dead",
        change = function()
            actor.ghost = true
        end,
    },
    {
        code = "source_not_clear",
        change = function()
            rooms[84].Clear = false
        end,
    },
    {
        code = "map_hidden",
        change = function()
            curses = 1
        end,
    },
    {
        code = "destination_unavailable",
        change = function()
            rooms[71].VisitedCount = 0
        end,
    },
    {
        code = "source_locked",
        change = function()
            rooms[84].Data.Type = 6
        end,
    },
    {
        code = "chase_active",
        change = function()
            entities = { { Type = 867 } }
        end,
    },
    {
        code = "mom_locked",
        change = function()
            rooms[84].Data.Name = "Mom"
        end,
    },
    {
        code = "challenge_health",
        change = function()
            rooms[71].Data.Type = 11
            stage = 2
        end,
    },
    {
        code = "challenge_health",
        change = function()
            rooms[71].Data.Type = 11
            actor.hp = 4
        end,
    },
    {
        code = "secret_path_unknown",
        change = function()
            rooms[84].Data.Type = 7
        end,
    },
    { code = "dimension_mismatch", dimension = 1, change = function() end },
}
for _, case in ipairs(cases) do
    resetRooms()
    case.change()
    result = execute({ dimension = case.dimension })
    assert(
        result.status == "rejected"
            and result.code == case.code
            and actor.damage == 0
            and not host.queuedMove,
        "Rule failed: " .. case.code
    )
end
resetRooms()
rooms[71].Data.Type = 10
actor.flying = true
result = execute()
assert(result.status == "applied" and actor.damage == 0, "Flight charged curse entrance")
resetRooms()
rooms[84].Data.Type = 10
actor.flat = true
result = execute()
assert(result.status == "applied" and actor.damage == 0, "Flat File charged curse damage")
for _, id in ipairs({ 276, 663, 260 }) do
    resetRooms()
    rooms[84].Data.Type = 10
    actor.collectible = id
    result = execute()
    assert(
        result.status == "applied" and actor.damage == (id == 260 and 1 or 0),
        "GoodTrip curse protection matched the wrong collectible ID"
    )
end
resetRooms()
rooms[84].Data.Type = 10
curses = 2
result = execute()
assert(
    result.status == "applied" and curses == 2 and actor.damage == 1,
    "Maze did not retain curse or destination"
)
resetRooms()
rooms[84].Data.Type = 10
actor.hp = 1
result = execute()
assert(
    result.status == "cancelled"
        and result.code == "player_dead"
        and actor.damage == 1
        and host.positions["1"].index == 84,
    "Death did not cancel pending migration"
)
-- Secret-room exits acknowledge the intermediate native room before the destination.
resetRooms()
rooms[84].Data.Type = 7
rooms[71].Data.Type = 10
rooms[71].VisitedCount = 0
local door = { Desc = { Variant = 8 }, TargetRoomIndex = 71, TargetRoomType = 10 }
function door:IsOpen()
    return true
end
doors[0] = door
result, legs = execute({ index = 72 })
assert(
    result.status == "applied"
        and legs == 2
        and actor.damage == 1
        and host.positions["1"].index == 72,
    "Secret route or completion wrong"
)
-- Give the second simulation its own actor and game state. A delayed guest
-- must pay the same curse-room price once, despite a duplicated request.
resetRooms()
host.lockstep, guest.lockstep = true, true
host.epoch, guest.epoch = host.epoch + 1, host.epoch + 1
authority.observe()
local replica = host.bridge.copy(actor)
guest.actors = { runtime.actors[1], replica }
guest.env.Game, guest.env.EntityRef = host.env.Game, host.env.EntityRef
guest.env.Isaac.GetRoomEntities = host.env.Isaac.GetRoomEntities
guest.env.LevelCurse, guest.env.DamageFlag = host.env.LevelCurse, host.env.DamageFlag
for name, values in pairs(enums) do
    guest.env[name] = values
end
lan:Close()
local mirror =
    assert(loadfile(root .. "/src/bridge/compat/mods/goodtrip/authority.lua", "t", guest.env))()
mirror.install(guest.api)
host.bridge.reset("new_run")
guest.bridge.reset("new_run")
host.bridge.commit()
guest.bridge.commit()
local action = mirror.integration:Action("travel")
assert(not action:IsAvailable(), "Action advertised before both handlers were ready")
for _ = 1, 3 do
    host.bridge.actions.poll()
    guest.bridge.actions.poll()
end
assert(action:IsAvailable())
rooms[84].Data.Type = 10
local frameActions = dofile(root .. "/src/bridge/runtime/frame_actions.lua")
local chat = {
    step = function() end,
    busy = function()
        return false
    end,
    schedule = function() end,
}
local packet, results = nil, 0
local function step()
    local current = packet
    packet = nil
    for _, peer in ipairs({ host, guest }) do
        peer.tick = peer.tick + 1
        frameActions(peer.bridge.info(), current, peer.bridge.actions, chat, function(bytes)
            assert(peer == host and not packet)
            packet = bytes
            return true
        end)
        peer.bridge.commit()
    end
end
local travelRequest = action:Request({ index = 71, dimension = 0 }, {
    onResult = function(value)
        assert(value.status == "applied")
        results = results + 1
    end,
})
assert(travelRequest.status == "pending")
host.inbox[#host.inbox + 1] = { sender = 1, bytes = guest.sent[#guest.sent].bytes }
step()
assert(packet and not host.queuedMove and not guest.queuedMove, "Moved before the confirmed frame")
step()
for _, peer in ipairs({ host, guest }) do
    assert(peer.queuedMove.index == 71 and peer.queuedMove.owner == 1)
    assert(peer.actors[2].damage == 1 and peer.actors[2].hp == 5)
end
guest.now = guest.now + 4000
step()
assert(host.queuedMove and guest.queuedMove, "Wall clock cancelled a shared move")
for _, peer in ipairs({ host, guest }) do
    peer.positions["0"].index, peer.positions["1"].index = 71, 71
end
step()
step()
assert(results == 1 and not packet and not host.queuedMove and not guest.queuedMove)
assert(actor.damage == 1 and replica.damage == 1)
assert(guest.api:SetActionEnabled(mirror.id, "travel", false))
for _ = 1, 3 do
    step()
end
assert(not authority.integration:Action("travel"):IsAvailable() and not action:IsAvailable())
print("PASS GoodTrip conditions, curse cost, death, maze, secret route and paired lockstep")
