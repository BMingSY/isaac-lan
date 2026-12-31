-- A bounded, independent presentation sample. Never serializes gameplay events,
-- allocates entity IDs or creates/discards replicas.
return function(fields)
    local E, R = fields.entity, fields.room
    local header, shot = ">I4Bi4I4I4BI4I4ffffI2BB", ">I4I4i2i2i2i2"
    local headerBytes, shotBytes = string.packsize(header), string.packsize(shot)
    local limit, positionScale, velocityScale = 8, 16, 256
    local worldRate, halfStep = 30, 0.5 / velocityScale
    local maxFeedback = 4 * shotBytes
    local lookahead, distanceWeight = 4, 0.125
    local maxTicks, maxMillis = 12, 350
    local walkTicks, walkMillis = 18, 600
    local stepTicks, stepMillis = 4, 150
    local function fixed(value, scale)
        local scaled = math.floor(value * scale + 0.5)
        if scaled >= -32768 and scaled <= 32767 then
            return scaled
        end
    end
    local function knownId(entity)
        local data = entity:GetData()
        local id = type(data) == "table" and rawget(data, "__isaac_lan_entity")
        if math.type(id) == "integer" and id > 0 and id <= 0xffffffff then
            return id
        end
    end
    return function(deps)
        local native, projectile, vector = deps.native, deps.projectile, deps.vector
        local function capture(slot, location, epoch, captured, actor, room, tick)
            -- A room being entered may not yet have a usable dimension or
            -- simulation frame. Never fail a session packing a display hint.
            if location.dimension < 0 or location.dimension > 0xff then
                return
            end
            local id, seed, x, y, vx, vy, frame, health
            local scores, rows = {}, {}
            local function consider(key, birth, px, py, dx, dy)
                if not key then
                    return
                end
                -- Compare closest approach over a short horizon. A nearby
                -- receding shot still matters, but need not crowd out a fast
                -- crossing shot. Player velocity uses the half-update rate.
                local a, b = px - x, py - y
                local u, v = dx - vx * 2, dy - vy * 2
                local speed = u * u + v * v
                local t = speed > 0 and math.max(0, math.min(lookahead, -(a * u + b * v) / speed))
                    or 0
                local score = (a + u * t) ^ 2 + (b + v * t) ^ 2 + distanceWeight * (a * a + b * b)
                if scores[limit] and score >= scores[limit] then
                    return
                end
                local sx, sy = fixed(px, positionScale), fixed(py, positionScale)
                local svx, svy = fixed(dx, velocityScale), fixed(dy, velocityScale)
                if not (sx and sy and svx and svy) then
                    return
                end
                local at = math.min(limit, #scores + 1)
                while at > 1 and scores[at - 1] > score do
                    scores[at], rows[at] = scores[at - 1], rows[at - 1]
                    at = at - 1
                end
                scores[at] = score
                rows[at] = string.pack(shot, key, birth & 0xffffffff, sx, sy, svx, svy)
            end
            if actor and room then
                local e = actor[fields.actor.entity]
                health = deps.motionHealth(actor[fields.actor.inventory])
                id, seed = e[E.id], e[E.seed]
                local p, v = e[E.position], e[E.velocity]
                x, y, vx, vy, frame = p[1], p[2], v[1], v[2], room[R.frame]
                for _, row in ipairs(room[R.entities]) do
                    if row[E.type] == projectile and not row[E.compatibility] then
                        p, v = row[E.position], row[E.velocity]
                        consider(row[E.id], row[E.seed], p[1], p[2], v[1], v[2])
                    end
                end
            else
                -- No other recipient sampled this room. Read only positions
                -- of already registered objects without collecting the room.
                native.rooms_with_player(slot, function()
                    local head = native.rooms_heads()[tostring(slot)]
                    local player = head and deps.player(head)
                    if not player or native.player_owner(player) ~= slot + 1 then
                        return
                    end
                    id, seed = knownId(player), player.InitSeed
                    if not id then
                        return
                    end
                    health = deps.motionHealth(nil, player)
                    local p, v = player.Position, player.Velocity
                    x, y, vx, vy, frame = p.X, p.Y, v.X, v.Y, deps.frame()
                    for _, e in ipairs(deps.shots()) do
                        if e:Exists() then
                            p, v = e.Position, e.Velocity
                            consider(knownId(e), e.InitSeed, p.X, p.Y, v.X, v.Y)
                        end
                    end
                end)
            end
            if id and health and frame and frame >= 0 and frame <= 0xffffffff then
                -- Share a fixed budget. Confirmed one-shots can temporarily
                -- displace distant projectiles, never the player or the four
                -- most imminent threats. The world still carries all events.
                local sound = deps.audio and deps.audio.preview(slot, tick) or ""
                local items = deps.items and deps.items.preview(slot, tick, epoch) or ""
                if #sound + #items > maxFeedback then
                    sound, items = "", ""
                end
                local count = math.min(#rows, limit - math.ceil((#sound + #items) / shotBytes))
                return string.pack(
                    header,
                    epoch,
                    location.dimension,
                    location.index,
                    frame,
                    captured & 0xffffffff,
                    slot,
                    id,
                    seed & 0xffffffff,
                    x,
                    y,
                    vx,
                    vy,
                    health,
                    #sound,
                    #items
                ) .. sound .. items .. table.concat(rows, "", 1, count)
            end
        end
        local function apply(data, tick, ack, context, motion, ref, now, paired, heldTicks)
            if
                not context
                or tick <= context.latest
                or tick - context.tick > walkTicks
                or #data < headerBytes
                or #data > headerBytes + limit * shotBytes
            then
                return
            end
            local epoch, dimension, index, frame, source, slot, id, seed, x, y, vx, vy, health, sound, items, cursor =
                string.unpack(header, data)
            local remaining = #data - headerBytes - sound - items
            if sound + items > maxFeedback or remaining < 0 or remaining % shotBytes ~= 0 then
                return
            end
            local self = motion[id]
            if
                epoch ~= context.epoch
                or slot ~= context.slot
                or dimension .. ":" .. index ~= context.room
                or frame < context.frame
                or frame - context.frame > tick - context.tick
                or not self
                or not self.actor
                or self.controller ~= slot + 1
                or self.seed ~= seed
                or not ref(id)
                or not (
                    math.abs(x) < math.huge
                    and math.abs(y) < math.huge
                    and math.abs(vx) < math.huge
                    and math.abs(vy) < math.huge
                )
            then
                return
            end
            -- Map onto the clock learned from complete views. Out-of-order
            -- samples must not reset that clock or advance the world tick.
            local elapsed = (source - context.captured) & 0xffffffff
            local at = math.min(now, context.at + elapsed / 1000)
            local age = (now - at) * 1000
            if
                elapsed > walkMillis
                or age > maxMillis
                or (context.walkTime and elapsed < context.walkTime)
            then
                return
            end
            local walking = not self.doorway and self.prediction
            local continuation = tick - context.tick > maxTicks or elapsed > maxMillis
            if continuation then
                -- Only bridge a lost view along an already confirmed walk.
                -- A fresh pose never renews the lifetime of the full view.
                local steps = tick - context.latest
                if
                    not walking
                    or walking ~= context.walker
                    or steps > stepTicks
                    or frame - context.walkFrame ~= steps
                    or elapsed <= context.walkTime
                    or elapsed - context.walkTime > stepMillis
                    or age > stepMillis
                then
                    return
                end
            end
            context.latest = tick
            context.walker, context.walkFrame, context.walkTime = walking, frame, elapsed
            local updated = 0
            if walking then
                self.prediction:confirm(
                    vector(x, y),
                    ack,
                    vector(vx * 60, vy * 60),
                    tick,
                    health,
                    paired,
                    heldTicks
                )
                if continuation then
                    return tick, 0, age
                end
            end
            if sound > 0 and deps.audio then
                native.rooms_with_player(slot, function()
                    deps.audio.playPreview(data:sub(cursor, cursor + sound - 1), tick)
                end)
            end
            cursor = cursor + sound
            if items > 0 and deps.items then
                deps.items.playPreview(data:sub(cursor, cursor + items - 1), context, tick)
            end
            cursor = cursor + items
            while cursor <= #data do
                local key, birth, px, py, dx, dy
                key, birth, px, py, dx, dy, cursor = string.unpack(shot, data, cursor)
                local m = motion[key]
                if
                    m
                    and m.seed == birth
                    and m.track
                    and m.track.projectile
                    and m.track.tick < tick
                    and ref(key)
                then
                    local p = vector(px / positionScale, py / positionScale)
                    local vx, vy = dx / velocityScale, dy / velocityScale
                    -- Keep the previous higher-precision velocity if both
                    -- components fit this sample's rounding interval. The
                    -- tracker still checks the actual displacement. Mixing
                    -- encodings must not invent acceleration before a bounce.
                    local ux, uy = m.track.vx / worldRate, m.track.vy / worldRate
                    if math.abs(vx - ux) <= halfStep and math.abs(vy - uy) <= halfStep then
                        vx, vy = ux, uy
                    end
                    local v = vector(vx, vy)
                    m.track = deps.track(
                        m.track,
                        p,
                        v,
                        now,
                        tick,
                        worldRate,
                        false,
                        true,
                        at,
                        m.track.radius
                    )
                    updated = updated + 1
                end
            end
            if walking or updated > 0 then
                return tick, updated, age
            end
        end
        return { capture = capture, apply = apply }
    end
end
