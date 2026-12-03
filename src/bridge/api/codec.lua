-- A bounded value codec, separate from the array-only native world schema.
local codec = { MAX_BYTES = 2048 }
local actionLimits = { bytes = codec.MAX_BYTES, depth = 6, entries = 128, stringBytes = 512 }
function codec.encode(value, limits)
    limits = limits or actionLimits
    local chunks, seen, entries = {}, {}, 0
    local total = 0
    local function append(bytes)
        total = total + #bytes
        assert(total <= limits.bytes, "payload_size")
        chunks[#chunks + 1] = bytes
    end
    local function write(v, depth)
        assert(depth <= limits.depth, "payload_depth")
        local kind = type(v)
        if kind == "boolean" then
            append(v and "T" or "F")
        elseif kind == "number" then
            assert(v == v and math.abs(v) < math.huge, "payload_number")
            append(
                math.type(v) == "integer" and ("I" .. string.pack(">i8", v))
                    or ("N" .. string.pack(">d", v))
            )
        elseif kind == "string" then
            assert(#v <= limits.stringBytes, "payload_string")
            append("S" .. string.pack(">I2", #v) .. v)
        elseif kind == "table" then
            assert(not getmetatable(v) and not seen[v], "payload_table")
            seen[v] = true
            local keys, array = {}, true
            for k in pairs(v) do
                assert(entries + #keys < limits.entries, "payload_entries")
                keys[#keys + 1] = k
                array = array and type(k) == "number" and math.type(k) == "integer" and k >= 1
            end
            entries = entries + #keys
            assert(entries <= limits.entries, "payload_entries")
            if array then
                table.sort(keys)
                for i, k in ipairs(keys) do
                    assert(i == k, "payload_array")
                end
            else
                for _, k in ipairs(keys) do
                    assert(type(k) == "string" and #k <= 64, "payload_key")
                end
                table.sort(keys)
            end
            append((array and "A" or "R") .. string.pack(">I2", #keys))
            for _, k in ipairs(keys) do
                if not array then
                    write(k, depth + 1)
                end
                write(v[k], depth + 1)
            end
            seen[v] = nil
        else
            error("payload_type")
        end
    end
    write(value, 0)
    return table.concat(chunks)
end
function codec.decode(bytes, limits)
    limits = limits or actionLimits
    assert(type(bytes) == "string" and #bytes <= limits.bytes, "payload_size")
    local offset, entries = 1, 0
    local function read(depth)
        assert(depth <= limits.depth and offset <= #bytes, "payload_depth_or_truncated")
        local tag = bytes:sub(offset, offset)
        offset = offset + 1
        if tag == "T" then
            return true
        end
        if tag == "F" then
            return false
        end
        if tag == "I" then
            local value
            value, offset = string.unpack(">i8", bytes, offset)
            return value
        end
        if tag == "N" then
            local value
            value, offset = string.unpack(">d", bytes, offset)
            assert(value == value and math.abs(value) < math.huge, "payload_number")
            return math.tointeger(value) or value
        end
        local count
        count, offset = string.unpack(">I2", bytes, offset)
        if tag == "S" then
            assert(count <= limits.stringBytes and offset + count - 1 <= #bytes, "payload_string")
            local value = bytes:sub(offset, offset + count - 1)
            offset = offset + count
            return value
        end
        assert(tag == "A" or tag == "R", "payload_tag")
        entries = entries + count
        assert(entries <= limits.entries, "payload_entries")
        local result = {}
        for i = 1, count do
            local key = tag == "A" and i or read(depth + 1)
            assert(
                tag == "A" or (type(key) == "string" and #key <= 64 and result[key] == nil),
                "payload_key"
            )
            result[key] = read(depth + 1)
        end
        return result
    end
    local value = read(0)
    assert(offset == #bytes + 1, "payload_trailing")
    return value
end
return codec
