-- The weapon prefix of actor_pose; the costume, layer and item charge tail stays opaque.
-- This is the existing wire contract, not a native memory layout.
local prefix = ">BBI4I4f"
local record = ">I4ffffI4"
local slots = 5
local function read(bytes)
    local weapons, cursor = {}, string.packsize(prefix) + 1
    for slot = 1, slots do
        local exists
        exists, cursor = string.unpack(">B", bytes, cursor)
        if exists ~= 0 then
            local kind, delay, maximum, charge, chargeLimit, modifiers
            kind, delay, maximum, charge, chargeLimit, modifiers, cursor =
                string.unpack(record, bytes, cursor)
            weapons[slot] = {
                kind = kind,
                delay = delay,
                maximum = maximum,
                charge = charge,
                chargeLimit = chargeLimit,
                modifiers = modifiers,
            }
        end
    end
    return weapons
end
local function display(bytes, weapons)
    local cursor = string.packsize(prefix) + 1
    local parts = { bytes:sub(1, cursor - 1) }
    for slot = 1, slots do
        local exists
        exists, cursor = string.unpack(">B", bytes, cursor)
        parts[#parts + 1] = string.pack(">B", exists)
        if exists ~= 0 then
            local kind, delay, maximum, charge, chargeLimit, modifiers, nextCursor =
                string.unpack(record, bytes, cursor)
            local value = weapons[slot]
            if value and value.kind == kind then
                charge = value.charge
            end
            -- Cooldowns are authoritative. Only Render's charge-bar value is replaced.
            parts[#parts + 1] =
                string.pack(record, kind, delay, maximum, charge, chargeLimit, modifiers)
            cursor = nextCursor
        end
    end
    parts[#parts + 1] = bytes:sub(cursor)
    return table.concat(parts)
end
return { read = read, display = display, slotCount = slots, primarySlot = 2 }
