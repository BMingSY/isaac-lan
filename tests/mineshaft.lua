local root = assert(arg[1])
local enter = dofile(root .. "/src/bridge/compat/routes/mineshaft.lua")
local current = { SafeGridIndex = 74, ListIndex = 30 }
local shaft = { Data = {}, ListIndex = 30 }
local escaping, residents = false, {}
local function pointerHash(entity)
    return entity.id
end
local level = {
    GetStateFlag = function(_, flag)
        assert(flag == 22)
        return escaping
    end,
    GetCurrentRoomDesc = function()
        return current
    end,
    GetRoomByIdx = function(_, index, dimension)
        assert(index >= 0 and dimension == 1)
        return shaft
    end,
}
local room = {
    GetTopLeftPos = function()
        return "corner"
    end,
    GetDoorSlotPosition = function(_, slot)
        assert(slot == 2)
        return "door"
    end,
}
local game = {
    GetLevel = function()
        return level
    end,
    GetRoom = function()
        return room
    end,
}
local function start(door)
    local position
    enter(game, door, function()
        return residents
    end, function(kind, variant, subtype, at, speed)
        assert(kind == 867 and variant == 0 and subtype == 0 and speed == 0)
        position = at
        residents[#residents + 1] = {
            Type = kind,
            id = #residents + 1,
            Exists = function()
                return true
            end,
            IsDead = function()
                return false
            end,
        }
    end, 867, 22, { Zero = 0 }, pointerHash)
    return position
end
assert(not start(2), "A peaceful mineshaft acquired a pursuer")
escaping = true
assert(start(2) == "door" and not start(2), "Room entry duplicated the resident Shadow")
local resident = residents[1]
local duplicate = {
    id = 2,
    Type = resident.Type,
    Exists = resident.Exists,
    IsDead = resident.IsDead,
    Remove = function(self)
        self.Exists = function()
            return false
        end
    end,
}
residents[2], residents[3] = resident, duplicate
assert(
    not start(2) and resident:Exists() and not duplicate:Exists(),
    "Reentry retained a second Shadow"
)
residents[1].IsDead = function()
    return true
end
assert(start(-1) == "corner")
residents = {}
current.ListIndex = 31
assert(not start(-1), "Fool carried the chase into the ordinary room at the same index")
current.SafeGridIndex, current.ListIndex = -4, 30
assert(not start(-1), "A special-room alias inherited the shaft's pursuer")
print("PASS mine chase split, resident, ordinary room and special room boundaries")
