-- The authority keeps every entity. Only stock, non-colliding particles
-- with no incoming gameplay reference may lose their drawing on a busy peer.
return function(fields)
    local E, A, S = fields.entity, fields.actor, fields.sprite
    local denseRoom, minimumBlood, lowBudget, normalBudget = 64, 24, 4, 12
    local fullBloodBytes = 1024
    local tearFile, fetusFile = "gfx/002.000_Tear.anm2", "gfx/002.050_fetus tear.anm2"
    -- Sprite format 2 and core/animation_pose.h. Match only a stopped,
    -- event-free base animation with a single layer and no nulls or overlay.
    local posePrefix = string.pack(">BB", 2, 1)
    local stoppedLayer = string.pack(">BI4I4I2I2", 0, 0, 0, 1, 0)
    local noAttachments = string.pack(">I2B", 0, 0)
    local frameStart = #posePrefix + 1
    local flagsStart = frameStart + string.packsize(">f")
    local nullsStart = flagsStart + #stoppedLayer + string.packsize(">i4")
    local function stoppedPose(bytes, frame)
        if
            type(bytes) ~= "string"
            or math.type(frame) ~= "integer"
            or frame < 0
            or bytes:sub(1, #posePrefix) ~= posePrefix
            or bytes:sub(flagsStart, flagsStart + #stoppedLayer - 1) ~= stoppedLayer
            or bytes:sub(nullsStart, nullsStart + #noAttachments - 1) ~= noAttachments
        then
            return
        end
        local actual = string.unpack(">f", bytes, frameStart)
        if actual > frame and actual < frame + 1 then
            -- Keep the displayed frame and the independent layer cursor,
            -- including the full texture, blend and color state after it.
            return posePrefix .. string.pack(">f", frame) .. bytes:sub(flagsStart)
        end
    end
    local shadowLayout, heightScale = ">ffff", 64.0
    local function reduceTear(row, actors)
        local sprite = row[E.sprite]
        if
            not sprite
            or row[E.compatibility]
            or row[E.tether]
            or row[E.subtype] ~= 0
            or not (
                sprite[S.path] == tearFile and row[E.combat] == fields.combat.projectile
                or sprite[S.path] == fetusFile and sprite[S.animation]:match("^Rotate%d+$")
            )
        then
            return
        end
        for _, actor in ipairs(actors) do
            if actor[A.entity][E.id] == row[E.spawner] then
                local native = stoppedPose(sprite[S.native], sprite[S.frame])
                if native then
                    sprite = table.move(sprite, 1, #sprite, 1, {})
                    sprite[S.native] = native
                    row[E.sprite] = sprite
                end
                local shadow = row[E.shadow]
                if type(shadow) == "string" and #shadow == string.packsize(shadowLayout) then
                    local size, x, y, height = string.unpack(shadowLayout, shadow)
                    local rounded = math.floor(height * heightScale + 0.5) / heightScale
                    if rounded ~= height then
                        row[E.shadow] = string.pack(shadowLayout, size, x, y, rounded)
                    end
                end
                return
            end
        end
    end
    local particleFile = "gfx/1000.005_Blood Particle.anm2"
    local explosionFile = "gfx/1000.002_Blood Explosion.anm2"
    local bloodAnimations =
        { Particle = true, BloodGib01 = true, BloodGib02 = true, BloodGib03 = true }
    local function impact(variants, variant, sprite)
        local path = sprite[S.path]
        return sprite[S.animation] == "Poof"
            and (
                variant == variants.BULLET_POOF and path == "gfx/1000.011_Bullet Poof.anm2"
                or variant == variants.TEAR_POOF_A and path == "gfx/1000.012_Tear PoofA.anm2"
                or variant == variants.TEAR_POOF_B and path == "gfx/1000.013_Tear PoofB.anm2"
            )
    end
    return function(types, variants, noCollision, classes)
        local peers = {}
        local function eligible(entity, row)
            if row[E.type] ~= types.ENTITY_EFFECT then
                return false
            end
            local variant, sub, sprite = row[E.variant], row[E.subtype], row[E.sprite]
            if
                not sprite
                or sub == nil
                or classes.mask(variants, variant, sub) == 0
                or not (
                    variant == variants.BLOOD_PARTICLE
                        and sprite[S.path] == particleFile
                        and bloodAnimations[sprite[S.animation]]
                    or variant == variants.BLOOD_EXPLOSION and sprite[S.path] == explosionFile and sprite[S.animation] == "Poof"
                    or impact(variants, variant, sprite)
                )
            then
                return false
            end
            return entity.EntityCollisionClass == noCollision and entity.CollisionDamage == 0
        end
        local function project(
            rows,
            actors,
            candidates,
            slot,
            epoch,
            location,
            tick,
            detailBudget,
            required,
            limited
        )
            if not candidates then
                peers[slot] = nil
                return rows
            end
            local old = peers[slot]
            local prior = old
                    and old.epoch == epoch
                    and old.index == location.index
                    and old.dimension == location.dimension
                    and old.tick <= tick
                    and old.seen
                or {}
            local seen, queue, selected, count = {}, {}, 0, 0
            local function remember()
                peers[slot] = {
                    epoch = epoch,
                    index = location.index,
                    dimension = location.dimension,
                    tick = tick,
                    seen = seen,
                }
            end
            local function complete()
                for id in pairs(candidates) do
                    seen[id] = true
                end
                remember()
                return rows
            end
            -- Even a small room can burst into dozens of particles. Keep
            -- isolated effects on a quiet screen, and never drop links or a
            -- particle already admitted for this recipient.
            local crowded = #rows >= denseRoom
            local pressured = detailBudget == 0 and #rows >= minimumBlood
            if #rows < denseRoom and not pressured and not next(prior) then
                return complete()
            end
            -- Explicit Mod claims override every tier. Ordinary impacts keep
            -- full fidelity outside congested, dense rooms. Do not resurrect
            -- a previously omitted one just because the bandwidth changed.
            local pinned = {}
            for id, r in pairs(candidates) do
                local mask = classes.mask(variants, r[E.variant], r[E.subtype])
                local fullImpact = (mask & classes.impacts) ~= 0 and not (limited and crowded)
                -- Unrestricted impacts must not push an otherwise sparse
                -- blood group over its own density threshold.
                if not fullImpact then
                    count = count + 1
                end
                if (required & mask) ~= 0 or (fullImpact and prior[id] ~= false) then
                    pinned[id] = true
                end
            end
            local function retain(id)
                if candidates[id] and not seen[id] then
                    seen[id] = true
                    queue[#queue + 1] = candidates[id]
                    if not pinned[id] then
                        selected = selected + 1
                    end
                end
            end
            local function links(r)
                retain(r[E.parent])
                retain(r[E.spawner])
                retain(r[E.child])
                retain(r[E.target])
                retain(r[E.minecart])
                retain(r[E.held])
            end
            local function opaque(r)
                local payload = r[E.compatibility]
                -- Numeric display values carry no entity references.
                return (payload and type(payload) ~= "number") or r[E.tether]
            end
            -- Compatibility payloads can contain their own attachment IDs.
            for _, actor in ipairs(actors) do
                local r = actor[A.entity]
                if opaque(r) then
                    return complete()
                end
                links(r)
            end
            for _, r in ipairs(rows) do
                if opaque(r) then
                    return complete()
                end
                local id = r[E.id]
                if not candidates[id] then
                    links(r)
                else
                    local parent, spawner = r[E.parent] or 0, r[E.spawner] or 0
                    if
                        pinned[id]
                        or prior[id]
                        or parent ~= 0 and not candidates[parent]
                        or spawner ~= 0 and not candidates[spawner]
                    then
                        retain(id)
                    end
                end
            end
            local budget = #rows
            if pressured and (#rows >= denseRoom or count >= minimumBlood) then
                budget = 0
            elseif #rows >= denseRoom and count >= minimumBlood then
                budget = (detailBudget or 0) >= fullBloodBytes and normalBudget or lowBudget
            end
            local cursor = 1
            local function keepDependencies()
                while cursor <= #queue do
                    links(queue[cursor])
                    cursor = cursor + 1
                end
            end
            keepDependencies()
            local result = {}
            for _, r in ipairs(rows) do
                local id = r[E.id]
                if candidates[id] and seen[id] == nil then
                    if selected < budget and prior[id] ~= false then
                        retain(id)
                        keepDependencies()
                    else
                        seen[id] = false
                    end
                end
            end
            for _, r in ipairs(rows) do
                if seen[r[E.id]] ~= false then
                    result[#result + 1] = r
                end
            end
            remember()
            return #result == #rows and rows or result
        end
        return {
            reduceTear = reduceTear,
            eligible = eligible,
            project = project,
            reset = function()
                peers = {}
            end,
        }
    end
end
