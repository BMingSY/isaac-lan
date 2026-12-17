-- Motion belongs to the transfer view only. Capture, gameplay, saves and the
-- client's applied entity tuples continue to use ordinary position and velocity.
return function(fields, types)
    local entityField, E = fields.room.entities, fields.entity
    local signature, header = "IRF\2", ">I4I4"
    local denseRows, minimumShots, maximumRows, maximumBytes = 64, 8, 4096, 2 * 1024 * 1024
    local headerBytes = #signature + string.packsize(header)
    -- IRF2 motion prefix shared with core/record_motion.h. One tagged string
    -- replaces both vector arrays; a false velocity marks the packed pair.
    local motion, positionScale, velocityScale = ">i4i4i4i4", 64.0, 1024.0
    local motionBytes = string.packsize(motion)
    local function shot(row)
        local kind = row[E.type]
        return kind == types.ENTITY_TEAR or kind == types.ENTITY_PROJECTILE
    end
    local function fixed(n, scale)
        local value = n * scale
        if value >= -0x80000000 and value <= 0x7fffffff then
            return math.floor(value + 0.5)
        end
    end
    local function project(row, tick, reduceTear, actors)
        local p, v = row[E.position], row[E.velocity]
        local x, y = fixed(p[1], positionScale), fixed(p[2], positionScale)
        local vx, vy = fixed(v[1], velocityScale), fixed(v[2], velocityScale)
        if not (x and y and vx and vy) then
            return row
        end
        local result = table.move(row, 1, #row, 1, {})
        result[E.position], result[E.velocity] = string.pack(motion, x, y, vx, vy), false
        -- A normally advancing tear now has a constant birth tick. If the
        -- native age stops or jumps, its changed origin still restores exactly.
        local age = row[E.frame]
        if math.type(age) == "integer" then
            result[E.frame] = tick - age
        end
        if reduceTear and row[E.type] == types.ENTITY_TEAR then
            reduceTear(result, actors)
        end
        return result
    end
    local function restore(row, tick)
        local bytes = row[E.position]
        if type(bytes) ~= "string" then
            assert(
                not shot(row) or (type(bytes) == "table" and type(row[E.velocity]) == "table"),
                "Missing motion vectors"
            )
            return
        end
        assert(
            shot(row) and row[E.velocity] == false and #bytes == motionBytes,
            "Invalid motion record"
        )
        local x, y, vx, vy = string.unpack(motion, bytes)
        row[E.position] = { x / positionScale, y / positionScale }
        row[E.velocity] = { vx / velocityScale, vy / velocityScale }
        if math.type(row[E.frame]) == "integer" then
            row[E.frame] = tick - row[E.frame]
        end
    end
    local function eligible(rows)
        if #rows >= denseRows then
            return #rows <= maximumRows
        end
        if #rows >= minimumShots then
            local count = 0
            for _, row in ipairs(rows) do
                if shot(row) then
                    count = count + 1
                    if count >= minimumShots then
                        return true
                    end
                end
            end
        end
        return false
    end
    local function encodeRows(rows, view, codec, memo, reduceTear)
        -- layers.split marks shared room lists in this capture's memo. Keep
        -- projected bytes separate from the full-precision diagnostic tuples.
        local shared = memo and memo[rows] ~= nil
        local key, tick = reduceTear or project, view.tick
        if shared then
            local known = memo[key] and memo[key][rows]
            if known and known.tick == tick then
                return known.bytes
            end
        end
        local projected = {}
        for i, row in ipairs(rows) do
            projected[i] = shot(row) and project(row, tick, reduceTear, view.actors) or row
        end
        local data = codec(projected, memo)
        if shared then
            memo[key] = memo[key] or {}
            memo[key][rows] = { tick = tick, bytes = data }
        end
        return data
    end
    local function encode(view, schema, codec, memo, reduceTear)
        local rows = view.room[entityField]
        if not eligible(rows) then
            return codec(schema.pack(view), memo)
        end
        local headRoom = table.move(view.room, 1, #view.room, 1, {})
        headRoom[entityField] = false
        local head = setmetatable({ room = headRoom }, { __index = view })
        local prefix = codec(schema.pack(head), memo)
        local data = encodeRows(rows, view, codec, memo, reduceTear)
        if #prefix + #data + headerBytes > maximumBytes then
            return codec(schema.pack(view), memo)
        end
        return signature .. string.pack(header, view.tick, #prefix) .. prefix .. data
    end
    local function decode(bytes, schema, codec)
        if bytes:sub(1, #signature) ~= signature then
            return codec(bytes)
        end
        local tick, size, start = string.unpack(header, bytes, #signature + 1)
        assert(
            #bytes <= maximumBytes and size > 0 and start + size <= #bytes,
            "Invalid combat frame"
        )
        local packed = codec(bytes:sub(start, start + size - 1))
        local view = schema.unpack(packed, tick)
        assert(view.room[entityField] == false, "Duplicate combat records")
        local rows = codec(bytes:sub(start + size))
        assert(type(rows) == "table" and eligible(rows), "Invalid combat rows")
        for _, row in ipairs(rows) do
            restore(row, tick)
        end
        view.room[entityField] = rows
        return packed
    end
    return { encode = encode, decode = decode }
end
