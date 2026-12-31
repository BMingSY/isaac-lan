-- Motion belongs to the transfer view only. Capture, gameplay, saves and the
-- client's applied entity tuples continue to use ordinary position and velocity.
return function(fields, types, familiars)
    local entityField, E, S = fields.room.entities, fields.entity, fields.sprite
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
    -- Equal-width records keep a usable reference through attack/idle
    -- transitions. The length byte preserves embedded and trailing zeroes.
    local labelBytes = 16
    local function replaceLabel(row, label)
        local sprite = row[E.sprite]
        local copy = table.move(sprite, 1, #sprite, 1, {})
        copy[S.animation] = label
        row[E.sprite] = copy
    end
    local function ordinaryFollower(row)
        if row[E.subtype] ~= 0 or row[E.compatibility] or row[E.tether] or not row[E.sprite] then
            return false
        end
        if #row[E.sprite][S.animation] > labelBytes then
            return false
        end
        local variant, path = row[E.variant], row[E.sprite][fields.sprite.path]
        return variant == familiars.BROTHER_BOBBY and path == "gfx/003.001_Brother Bobby.anm2"
            or variant == familiars.SISTER_MAGGY and path == "gfx/003.007_Sister Maggy.anm2"
            or variant == familiars.LITTLE_STEVEN and path == "gfx/003.005_Little Steve.anm2"
    end
    -- Predict a common six-frame pose *encoding*, never the actual visual.
    -- Format 2, running base, no events, one layer (ID 0, two ticks per
    -- cursor). Check every byte we replace. Irregular poses remain literal.
    local cycle, poses = 6, {}
    for frame = 0, cycle - 1 do
        poses[frame] = string.pack(">BBfBI4I4I2I2i4", 2, 1, frame, 1, 0, 0, 1, 0, frame // 2)
    end
    local poseBytes = #poses[0]
    local function encodePhase(row, tick)
        local sprite = row[E.sprite]
        local bytes = sprite and sprite[S.native]
        local frame = sprite and sprite[S.frame]
        if
            type(bytes) == "string"
            and math.type(frame) == "integer"
            and poses[frame]
            and bytes:sub(1, poseBytes) == poses[frame]
        then
            local copy = table.move(sprite, 1, #sprite, 1, {})
            copy[S.frame] = string.char((frame - tick) % cycle)
            copy[S.native] = bytes:sub(poseBytes + 1)
            row[E.sprite] = copy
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
        if row[E.type] == types.ENTITY_FAMILIAR then
            local name = row[E.sprite][S.animation]
            replaceLabel(result, string.pack(">s1", name) .. string.rep("\0", labelBytes - #name))
            return result
        end
        -- Keep this lossless layout stable across the fragmentation boundary.
        -- Switching widths there would invalidate an entire projectile family
        -- exactly when a peer has just managed to fit one packet.
        if row[E.type] == types.ENTITY_PROJECTILE then
            encodePhase(result, tick)
        end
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
        local familiar = row[E.type] == types.ENTITY_FAMILIAR
        assert(
            (shot(row) or familiar) and row[E.velocity] == false and #bytes == motionBytes,
            "Invalid motion record"
        )
        local x, y, vx, vy = string.unpack(motion, bytes)
        row[E.position] = { x / positionScale, y / positionScale }
        row[E.velocity] = { vx / velocityScale, vy / velocityScale }
        if familiar then
            local label = row[E.sprite][S.animation]
            assert(
                #label == labelBytes + 1 and label:byte() <= labelBytes,
                "Invalid animation label"
            )
            row[E.sprite][S.animation] = label:sub(2, label:byte() + 1)
            return
        end
        if row[E.type] == types.ENTITY_PROJECTILE then
            local sprite = row[E.sprite]
            local native = sprite and sprite[S.native]
            if sprite and type(sprite[S.frame]) == "string" then
                local phase = sprite[S.frame]:byte()
                assert(
                    #sprite[S.frame] == 1 and poses[phase] and type(native) == "string",
                    "Invalid projectile phase"
                )
                local frame = (phase + tick) % cycle
                sprite[S.frame], sprite[S.native] = frame, poses[frame] .. native
            end
        end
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
    local function encodeRows(rows, view, codec, memo, reduceTear, compactVisuals)
        -- layers.split marks shared room lists in this capture's memo. Keep
        -- projected bytes separate from the full-precision diagnostic tuples.
        local shared = memo and memo[rows] ~= nil
        local key, tick = reduceTear or project, view.tick
        -- A constrained peer may share a projection with other constrained
        -- peers, but never replace a healthy peer's full precision vectors.
        local pool = compactVisuals and ordinaryFollower or project
        local known = shared and memo[pool] and memo[pool][rows]
        if known and known.tick == tick then
            -- A peer's tear detail budget cannot change hostile projectiles.
            -- Reuse the entire body of a tear-free room across both budgets.
            local bytes = known[key] or known.common
            if bytes then
                return bytes
            end
        else
            known = nil
        end
        local projected, hasTears = {}, false
        local common = known and known.projected
        for i, row in ipairs(rows) do
            if row[E.type] == types.ENTITY_TEAR then
                hasTears = true
                projected[i] = project(row, tick, reduceTear, view.actors)
            elseif common then
                projected[i] = common[i]
            elseif
                row[E.type] == types.ENTITY_PROJECTILE
                or (
                    compactVisuals
                    and familiars
                    and row[E.type] == types.ENTITY_FAMILIAR
                    and ordinaryFollower(row)
                )
            then
                projected[i] = project(row, tick)
            else
                projected[i] = row
            end
        end
        local data = codec(projected, memo)
        if shared then
            if not known then
                memo[pool] = memo[pool] or {}
                known = { tick = tick }
                memo[pool][rows] = known
            end
            if hasTears then
                -- Different tear budgets still share immutable projectile
                -- motion. Keep it only for this room in this capture.
                known.projected = projected
                known[key] = data
            else
                known.common = data
            end
        end
        return data
    end
    local function encode(view, schema, codec, memo, reduceTear, compactVisuals)
        local rows = view.room[entityField]
        if not eligible(rows) then
            return codec(schema.pack(view), memo)
        end
        local headRoom = table.move(view.room, 1, #view.room, 1, {})
        headRoom[entityField] = false
        local head = setmetatable({ room = headRoom }, { __index = view })
        local prefix = codec(schema.pack(head), memo)
        local data = encodeRows(rows, view, codec, memo, reduceTear, compactVisuals)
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
