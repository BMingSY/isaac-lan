-- Fail a field write and a door allocation on the replica only. No network
-- packet is lost. Each failed room must be replaced by a newer full view.
local native, host, port = _IsaacLan, _IsaacLanTest.host, _IsaacLanTest.port
local frame, gate = _IsaacLanFrame, native.net_gate
local write, door = native.entity_fields_apply, native.door_slot
local fields = _IsaacLanModules["sync/fields"]
local world = _IsaacLanModules["sync/world_schema"]
local E, G, R, D = fields.entity, fields.grid, fields.room, fields.door
local phase = native.net_phases()
local renders, failures, recoveries, attempts = 0, 0, 0, 0
local linked, chosen, done = false, false, false
local rejected, other, start
local armEntity, removeDoor, skipped, checked
local function report(text)
    Isaac.DebugString("LAN_NETWORK SIDE room-recovery " .. text)
end
local function fixture(tick)
    if tick == 30 then
        local level = Game():GetLevel()
        start = level:GetStartingRoomIndex()
        local rooms = level:GetRooms()
        for i = 0, rooms.Size - 1 do
            local d = rooms:Get(i)
            if d.Data and d.Data.Type == RoomType.ROOM_DEFAULT and d.SafeGridIndex ~= start then
                other = d.SafeGridIndex
                break
            end
        end
        assert(other)
        assert(native.rooms_with_player(1, function()
            local p = Isaac.GetPlayer(assert(native.rooms_heads()["1"]))
            p:SetMinDamageCooldown(10000)
            for _, id in ipairs({
                CollectibleType.COLLECTIBLE_BROTHER_BOBBY,
                CollectibleType.COLLECTIBLE_SISTER_MAGGY,
                CollectibleType.COLLECTIBLE_HALO_OF_FLIES,
                CollectibleType.COLLECTIBLE_SAD_ONION,
                CollectibleType.COLLECTIBLE_PENTAGRAM,
            }) do
                p:AddCollectible(id)
            end
        end))
    elseif tick == 70 then
        assert(native.rooms_teleport(1, other, 0))
    elseif tick == 180 then
        assert(native.rooms_teleport(1, start, 0))
    end
end
if not host then
    native.entity_fields_apply = function(sprite, plan, value)
        if armEntity and type(value) == "table" and value[E.type] == EntityType.ENTITY_FAMILIAR then
            armEntity = false
            error("Entity is no longer active", 0)
        end
        return write(sprite, plan, value)
    end
    native.door_slot = function(slot, index, sprite)
        if slot == -1 then
            local ok = door(slot)
            if removeDoor then
                skipped, removeDoor = removeDoor, nil
                assert(native.grid_remove(skipped))
                report("REMOVE door=" .. skipped)
            end
            return ok
        end
        if sprite then
            return door(slot, index, sprite)
        end
        if index == skipped and attempts < 2 then
            attempts = attempts + 1
            report("REFUSE door=" .. index .. " attempt=" .. attempts)
            return false
        end
        return door(slot, index)
    end
end
native.net_gate = function(capture, before, collect, restore, present, stage)
    return gate(
        capture,
        function(tick, ...)
            before(tick, ...)
            if host then
                fixture(tick)
            end
        end,
        collect,
        function(bytes, tick, ack, half, stable)
            if tick >= 90 and failures == 0 then
                armEntity = true
            end
            local view
            if tick >= 210 and failures == 1 and not rejected then
                if half then
                    return false
                end
                view = world.unpack(_IsaacLanState.decode(bytes, stable), tick)
                for _, grid in ipairs(view.room[R.grids]) do
                    if grid[G.door] then
                        removeDoor = grid[G.index]
                        break
                    end
                end
                assert(removeDoor, "Missing return door")
            end
            local restored, invalidated = restore(bytes, tick, ack, half, stable)
            if invalidated then
                assert(not restored and not rejected and _IsaacLanState.lastTick == nil)
                failures, rejected = failures + 1, tick
                report("REJECT tick=" .. tick)
            elseif restored and rejected then
                assert(not half and tick > rejected and _IsaacLanState.lastTick == tick)
                assert(native.rooms_with_player(1, function()
                    local p = Isaac.GetPlayer(assert(native.rooms_heads()["1"]))
                    assert(p:GetCollectibleNum(CollectibleType.COLLECTIBLE_BROTHER_BOBBY) == 1)
                    if skipped then
                        view = world.unpack(_IsaacLanState.decode(bytes, stable), tick)
                        local room = Game():GetRoom()
                        for _, grid in ipairs(view.room[R.grids]) do
                            local actual = assert(room:GetGridEntity(grid[G.index]))
                            assert(
                                actual:GetType() == grid[G.type]
                                    and actual.CollisionClass == grid[G.collision]
                            )
                            if grid[G.door] then
                                local d = assert(room:GetDoor(grid[G.door][D.slot]))
                                assert(d.TargetRoomIndex == grid[G.door][D.target])
                            end
                        end
                        checked = true
                    end
                end))
                recoveries, rejected = recoveries + 1, nil
                report("RECOVER tick=" .. tick)
            end
            return restored, invalidated
        end,
        present,
        stage
    )
end
function _IsaacLanFrame()
    renders = renders + 1
    if not linked and renders >= (host and 300 or 360) then
        linked = true
        _IsaacLanCommand(host and "host" or "join", host and port or "127.0.0.1:" .. port)
        Isaac.DebugString("LAN_NETWORK MENU_READY")
    end
    local s = frame()
    assert(s.phase ~= phase.failed and s.phase ~= phase.waiting, s.error)
    native.test_gamepad(0)
    if s.phase == phase.lobby and not chosen then
        chosen = true
        _IsaacLanCommand("choose", "0:1")
    end
    if host and s.phase == phase.lobby and s.players == 2 and s.ready0 == 1 and s.ready1 == 1 then
        _IsaacLanCommand("start", "YV039KQF:0:0:0:0:0")
    end
    if s.verified >= 300 and not done then
        assert(s.connected == 3, "Room repair disconnected the original seat")
        assert(
            host or (failures == 2 and recoveries == 2 and attempts == 2 and checked),
            ("Room recovery missing failures=%d recovered=%d attempts=%d"):format(
                failures,
                recoveries,
                attempts
            )
        )
        done = true
        report("PASS")
    end
    return s
end
return {
    done = function()
        return done
    end,
    cleanup = function()
        native.net_gate, native.entity_fields_apply, native.door_slot = gate, write, door
    end,
}
