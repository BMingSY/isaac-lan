-- Native charged weapon and raw shooting input; charge UI is rendered locally.
local native = assert(_IsaacLan)
local host, port = _IsaacLanTest and _IsaacLanTest.host, _IsaacLanTest and _IsaacLanTest.port
if not _IsaacLanTest then
    local f = assert(io.open("./lan-test-role.txt", "r"))
    host = f:read("*l") == "host"
    f:close()
    f = assert(io.open("./lan-test-menu-port.txt", "r"))
    port = f:read("*l")
    f:close()
end
local function report(text)
    Isaac.DebugString("LAN_NETWORK " .. text)
end
local frame = _IsaacLanFrame
local itemBars = _IsaacLanTest and _IsaacLanTest.itemChargeBars
local originalBars = Options.ChargeBars
local items = {
    CollectibleType.COLLECTIBLE_MAW_OF_THE_VOID,
    CollectibleType.COLLECTIBLE_REVELATION,
    CollectibleType.COLLECTIBLE_MONTEZUMAS_REVENGE,
}
local itemProgress, itemReady, itemReset, reenabled = {}, {}, {}, {}
local function checkBars(t, slot)
    local player = Isaac.GetPlayer(slot)
    local sprites = assert(native.actor_sprites(slot, player:GetSprite()))
    local lines = {}
    for index, item in ipairs(items) do
        -- Two weapon sprites precede the item-specific sprites.
        local sprite = sprites[5 + index]
        local name, progress = sprite:GetAnimation(), sprite:GetFrame()
        lines[index] = name .. "/" .. progress
        local charged = name == "Charged" or name == "StartCharged"
        if t > 110 and t < 220 and name == "Charging" and progress > 0 then
            itemProgress[item] = true
        elseif t < 220 and charged then
            itemReady[item] = true
        elseif t > 240 and t < 255 and name == "Disappear" then
            itemReset[item] = true
        elseif t > 310 and t < 335 then
            assert(not charged and name ~= "Charging", "Local charge bar setting was ignored")
        elseif t > 370 and t < 410 and charged then
            assert(
                Game():GetLevel():GetCurrentRoomIndex() ~= Game():GetLevel():GetStartingRoomIndex()
            )
            reenabled[item] = true
        end
    end
    if t % 10 == 0 then
        report("ITEM_BARS tick=" .. t .. " " .. table.concat(lines, " "))
    end
end
local renders, linked, chosen, finished, charged = 0, false, false, false, 0
function _IsaacLanFrame()
    renders = renders + 1
    if not linked and renders >= (host and 300 or 360) then
        linked = true
        _IsaacLanCommand(host and "host" or "join", host and port or "127.0.0.1:" .. port)
        report("MENU_READY")
    end
    local s = frame()
    if s.phase == 2 and not chosen then
        _IsaacLanCommand("choose", "0:1")
        chosen = true
    end
    if host and s.phase == 2 and s.players == 2 and s.ready0 == 1 and s.ready1 == 1 then
        _IsaacLanCommand("start", "LBCD0G4M:0:0:0:0:0")
    end
    local tick = s.verified
    local holding = tick >= 100 and tick < 220 or itemBars and tick >= 280 and tick < 410
    native.test_gamepad(not host and holding and 8192 or 0)
    if itemBars and s.prepared and tick >= 80 and not finished then
        Options.ChargeBars = tick < 275 or (not host and tick >= 340)
    end
    if s.phase == 4 or s.phase == 9 then
        report("FAILED " .. s.error)
    end
    if tick >= (itemBars and 460 or 320) and not finished then
        if not host then
            assert(charged > 10, "Native charge state was not exercised")
            if itemBars then
                for _, item in ipairs(items) do
                    assert(itemProgress[item], "Missing item charging progress " .. item)
                    assert(itemReady[item], "Missing charged item " .. item)
                    assert(itemReset[item], "Charge UI stuck after release " .. item)
                    assert(
                        reenabled[item],
                        "No charge after changing rooms and enabling UI " .. item
                    )
                end
            end
        end
        finished = true
        report("PASS guest native charged weapon")
    end
    return s
end
local function weapons(bytes)
    -- Two flags, two integer fields and the Night Light angle precede weapons.
    local result, cursor = {}, string.packsize(">BBI4I4f") + 1
    for i = 1, 5 do
        local exists
        exists, cursor = string.unpack(">B", bytes, cursor)
        if exists == 1 then
            local kind, delay, maximum, charge, chargeLimit, modifiers
            kind, delay, maximum, charge, chargeLimit, modifiers, cursor =
                string.unpack(">I4ffffI4", bytes, cursor)
            result[i] = { kind, delay, maximum, charge }
        end
    end
    return result
end
local gate = native.net_gate
native.net_gate = function(capture, before, collect, restore, present, beginFloor)
    return gate(capture, function(t, n, b)
        before(t, n, b)
        if t == 30 then
            Options.ChargeBars = true
            local p = Isaac.GetPlayer(1)
            p:AddCollectible(CollectibleType.COLLECTIBLE_BRIMSTONE)
            if itemBars then
                for _, item in ipairs(items) do
                    p:AddCollectible(item, 0, false)
                end
            end
            assert(
                p.ControllerIndex == 2 and p:HasCollectible(CollectibleType.COLLECTIBLE_BRIMSTONE),
                "Brimstone fixture did not equip the guest actor: controller="
                    .. p.ControllerIndex
                    .. " ghost="
                    .. tostring(p:IsCoopGhost())
                    .. " owned="
                    .. p:GetCollectibleNum(CollectibleType.COLLECTIBLE_BRIMSTONE, true)
            )
            if not itemBars then
                p:SetMinDamageCooldown(10000)
            end
            p.Position = Vector(400, 240)
            Isaac.GetPlayer(0).Position = Vector(180, 240)
        end
        if itemBars and t == 260 then
            -- Leave the authority looking at the starting room for the second hold.
            local rooms = Game():GetLevel():GetRooms()
            local destination
            for i = 0, rooms.Size - 1 do
                local d = rooms:Get(i)
                if d.Data and d.Data.Type == RoomType.ROOM_TREASURE then
                    destination = d.SafeGridIndex
                    break
                end
            end
            assert(native.rooms_teleport(1, assert(destination), 0))
        end
        if t == 100 then
            report("CHARGE_INPUT_BEGIN")
        end
    end, function(slot, t)
        local bytes, stable = collect(slot, t)
        if t == 60 then
            local value = _IsaacLanState.decode(bytes, stable)
            for _, actor in ipairs(value[9]) do
                if actor[2] == 2 then
                    local equipped = false
                    for _, item in ipairs(actor[4][2]) do
                        if item[1] == CollectibleType.COLLECTIBLE_BRIMSTONE then
                            equipped = item[2] > 0
                        end
                    end
                    assert(equipped, "Authoritative guest inventory lost Brimstone")
                end
            end
        end
        return bytes, stable
    end, function(bytes, t, ack, betweenUpdates, stable)
        if restore(bytes, t, ack, betweenUpdates, stable) == false then
            return false
        end
        if not itemBars then
            Options.ChargeBars = true
        end
        local v = _IsaacLanState.decode(bytes, stable)
        for _, actor in ipairs(v[9]) do
            if actor[2] == 2 and actor[6] then
                if itemBars and t >= 80 then
                    checkBars(t, actor[1])
                end
                local expected = weapons(actor[6])
                local actual =
                    weapons(assert(native.actor_pose(Isaac.GetPlayer(actor[1]):GetSprite())))
                if t >= 100 and t < 220 then
                    local sprites =
                        native.actor_sprites(actor[1], Isaac.GetPlayer(actor[1]):GetSprite())
                    assert(
                        sprites[4]:GetFilename() == "gfx/chargebar.anm2",
                        "Native charge-bar sprite is missing"
                    )
                    for slot, weapon in pairs(expected) do
                        assert(actual[slot], "Replica charged weapon is missing")
                        assert(actual[slot][1] == weapon[1], "Replica weapon type differs")
                        assert(
                            math.abs(actual[slot][4] - weapon[4]) < 0.0001,
                            "Native weapon charge was not replicated"
                        )
                        if weapon[4] > 0 then
                            charged = charged + 1
                        end
                    end
                end
                if t % 30 == 0 then
                    local w = expected[2] or { 0, 0, 0, 0 }
                    report(
                        "CHARGE tick="
                            .. t
                            .. " type="
                            .. w[1]
                            .. " delay="
                            .. w[2]
                            .. " max="
                            .. w[3]
                            .. " charge="
                            .. w[4]
                    )
                end
            end
        end
        return true
    end, present, beginFloor)
end

-- Explicit test-only lifecycle consumed by both suite coordinators.
return {
    cleanup = function()
        Options.ChargeBars = originalBars
        native.test_gamepad(0)
    end,
    done = function()
        return finished
    end,
}
