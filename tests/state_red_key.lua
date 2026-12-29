-- The original game chooses legal walls. Use those same walls after unloading
-- and re-entering each room in the opposite player order.
local native, config, input = _IsaacLan, _IsaacLanTest, _IsaacLanTestInput
local host, frame, gate, phases = config.host, _IsaacLanFrame, native.net_gate, native.net_phases()
local key, shard = CollectibleType.COLLECTIBLE_RED_KEY, Card.CARD_CRACKED_KEY
local origin, candidates, walls = nil, {}, {}
local renders, tick, held = 0, 0, 0
local linked, chosen, done = false, false, false
local start, duration = 220, 360
local samples, observed = {}, {}

local function report(text)
    Isaac.DebugString("LAN_NETWORK SIDE red-key " .. text)
end

local function actor(slot, fn)
    assert(native.rooms_with_player(slot, function()
        fn(Isaac.GetPlayer(assert(native.rooms_heads()[tostring(slot)])), Game():GetRoom())
    end))
end

local function move(slot, index)
    if native.rooms_positions()[tostring(slot)].index ~= index then
        assert(native.rooms_move(slot, index, 0, -1))
    end
end

local function outline(room)
    local slots = {}
    for _, e in ipairs(Isaac.GetRoomEntities()) do
        if
            e:Exists()
            and e.Type == EntityType.ENTITY_EFFECT
            and e.Variant == EffectVariant.DOOR_OUTLINE
        then
            assert(e.Visible and e.Color.A > 0, "Invisible red door")
            for slot = DoorSlot.LEFT0, DoorSlot.DOWN0 do
                if e.Position:Distance(room:GetDoorSlotPosition(slot)) < 30 then
                    assert(not slots[slot] and not room:GetDoor(slot), "Duplicate red door")
                    slots[slot] = true
                end
            end
        end
    end
    for slot = DoorSlot.LEFT0, DoorSlot.DOWN0 do
        if slots[slot] then
            return slot
        end
    end
end

local function prepare(p, room)
    for _, e in ipairs(Isaac.GetRoomEntities()) do
        if e:ToNPC() or e:ToProjectile() or e:ToPickup() then
            e:Remove()
        end
    end
    room:SetClear(true)
    p.Position, p.Velocity = room:GetCenterPos(), Vector.Zero
    p:SetMinDamageCooldown(2000)
end

local function survey(t)
    if t == 20 then
        local level = Game():GetLevel()
        level:RemoveCurses(level:GetCurses())
        origin = native.rooms_positions()["0"].index
        local rooms = level:GetRooms()
        for i = 0, rooms.Size - 1 do
            local d = rooms:Get(i)
            if
                d.Data
                and d.SafeGridIndex ~= origin
                and d.Data.Type == RoomType.ROOM_DEFAULT
                and d.Data.Shape == RoomShape.ROOMSHAPE_1x1
            then
                candidates[#candidates + 1] = d.SafeGridIndex
            end
        end
        actor(1, function(p)
            if p:GetActiveItem() ~= 0 then
                p:RemoveCollectible(p:GetActiveItem())
            end
            p:AddCard(shard)
        end)
    elseif t >= 40 and t < 190 and t % 15 == 10 and #walls < 2 then
        actor(1, function(p, room)
            prepare(p, room)
            local slot = outline(room)
            if slot then
                walls[#walls + 1] = { index = Game():GetLevel():GetCurrentRoomIndex(), slot = slot }
            end
        end)
        if #walls < 2 then
            move(1, assert(table.remove(candidates, 1), "Need two legal red doors"))
        end
    elseif t == 190 then
        assert(#walls == 2 and walls[1].index ~= walls[2].index, "No native reference walls")
        -- Visit the starting room last so the first test also unloads it.
        if walls[1].index == origin then
            walls[1], walls[2] = walls[2], walls[1]
        end
        move(1, origin)
    end
end

local function drive(t)
    if t < start then
        return survey(t)
    end
    local n, step = (t - start) // duration + 1, (t - start) % duration
    local wall = walls[n]
    if not wall then
        return
    end
    if step == 0 then
        move(0, wall.index)
    elseif step == 12 then
        actor(0, function(p, room)
            prepare(p, room)
            assert(not outline(room), "Another room's key revealed a door")
        end)
        if n == 2 then
            actor(1, function(p)
                p:AddCollectible(key, 4, true)
            end)
        end
    elseif step == 40 or step == 140 or step == 230 then
        move(1, wall.index)
    elseif step == 90 or step == 195 then
        move(1, n == 1 and origin or walls[1].index)
    elseif step == 110 then
        actor(0, function(_, room)
            assert(not outline(room), "The last holder left a stale outline")
        end)
    elseif step == 115 and n == 2 then
        actor(1, function(p)
            p:SetActiveCharge(0)
        end)
    elseif step == 180 then
        actor(0, function(p)
            p:AddCard(shard)
        end)
    elseif step == 210 then
        actor(0, function(p, room)
            assert(outline(room) == wall.slot, "The remaining holder lost the outline")
            p:SetCard(0, 0)
        end)
    elseif step == 220 and n == 2 then
        actor(1, function(p)
            p:SetActiveCharge(4)
        end)
    elseif step == 255 then
        actor(1, function(p, room)
            assert(outline(room) == wall.slot, "Lost original preview slot")
            local pos = room:GetDoorSlotPosition(wall.slot)
            p.Position, p.Velocity =
                pos + (room:GetCenterPos() - pos):Normalized() * 20, Vector.Zero
        end)
    end
end

local function inspect(t)
    if t < start or t >= start + 2 * duration then
        return
    end
    local n, step = (t - start) // duration + 1, (t - start) % duration
    local phase = step >= 55 and step < 85 and "arrival"
        or step >= 155 and step < 175 and "return"
        or step >= 260 and step < 285 and "ready"
        or step >= 325 and step < 350 and "opened"
    if not phase then
        return
    end
    actor(1, function(p, room)
        local slot = outline(room)
        if phase == "opened" then
            local door = assert(room:GetDoor(observed[n]), "Missing red door after use")
            assert(
                slot ~= observed[n]
                    and door.TargetRoomIndex >= 0
                    and Game():GetLevel():GetRoomByIdx(door.TargetRoomIndex, 0).Data,
                "A preview must turn into a real door to a room on this floor"
            )
            if n == 1 then
                assert(p:GetCard(0) == 0, "Cracked Key was not consumed")
            else
                assert(
                    p:GetActiveItem() == key and p:GetActiveCharge() == 0,
                    "Red Key did not discharge"
                )
            end
        else
            assert(slot, "Missing preview on " .. phase .. " for key " .. n)
            observed[n] = observed[n] or slot
            assert(slot == observed[n], "Red door moved on reentry")
            if n == 1 then
                assert(p:GetCard(0) == shard)
            else
                assert(
                    p:GetActiveItem() == key
                        and p:GetActiveCharge() == (phase == "return" and 0 or 4)
                )
            end
        end
        local name = n .. "-" .. phase
        samples[name] = (samples[name] or 0) + 1
        if samples[name] == 1 then
            report(name .. " slot=" .. observed[n])
        end
    end)
end

function _IsaacLanFrame()
    renders = renders + 1
    if not linked and renders >= (host and 300 or 360) then
        linked = true
        _IsaacLanCommand(
            host and "host" or "join",
            host and config.port or "127.0.0.1:" .. config.port
        )
        Isaac.DebugString("LAN_NETWORK MENU_READY")
    end
    local status = frame()
    assert(status.phase ~= phases.failed and status.phase ~= phases.recovering, status.error)
    if status.phase == phases.lobby and not chosen then
        chosen = true
        _IsaacLanCommand("choose", "0:1")
    end
    if
        host
        and status.phase == phases.lobby
        and status.players == 2
        and status.ready0 == 1
        and status.ready1 == 1
    then
        _IsaacLanCommand("start", "YV039KQF:0:0:0:0:0")
    end
    tick = status.verified
    if status.prepared and tick >= start + 2 * duration and not done then
        for n = 1, 2 do
            for _, phase in ipairs({ "arrival", "return", "ready", "opened" }) do
                assert(
                    (samples[n .. "-" .. phase] or 0) >= 3,
                    "Missing repeated observations of key " .. n .. " on " .. phase
                )
            end
        end
        done = true
        report("PASS")
    end
    return status
end

native.net_gate = function(capture, before, collect, restore, present, beginFloor)
    local function controls()
        local step = (tick - start) % duration
        local keyAction = tick < start + duration and ButtonAction.ACTION_PILLCARD
            or ButtonAction.ACTION_ITEM
        local mask = not host and tick >= start and step >= 290 and step < 296 and (1 << keyAction)
            or 0
        local pressed = mask & ~held
        held = mask
        return input.buttons(mask, pressed)
    end
    return gate(
        controls,
        function(t, n, bytes)
            before(t, n, bytes)
            drive(t)
            -- The state host and both lockstep peers run the simulation.
            inspect(t)
        end,
        collect,
        function(bytes, t, ...)
            local applied = restore(bytes, t, ...)
            if applied ~= false then
                inspect(t)
            end
            return applied
        end,
        present,
        beginFloor
    )
end
return {
    done = function()
        return done
    end,
}
