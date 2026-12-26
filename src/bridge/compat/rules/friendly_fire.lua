-- Simulated PvP contacts. Native damage owns defenses and death; emission
-- pricing and scoped cooldowns preserve rapid hits without delayed damage debt.
return function(deps)
    local native, enums, policy = deps.native, deps.enums, deps.policy
    local flag
    for _, option in ipairs(native.net_room_options()) do
        if option.key == "friendlyFire" then
            flag = option.flag
        end
    end
    assert(flag, "Missing friendly fire rule")
    local run, epoch, owners, actors, credits, previous = nil, nil, {}, {}, {}, {}
    local lastTick, pending, settling = nil, {}, nil
    local items
    local function identity(entity)
        return tostring(deps.hash(entity)) .. ":" .. tostring(entity.InitSeed)
    end
    local attacks = deps.attacks({ policy = policy, identity = identity })
    local function invoke(player, amount, flags, source)
        local outer = settling
        settling = { player = identity(player), source = identity(source) }
        local ok, result = pcall(player.TakeDamage, player, amount, flags, deps.ref(source), 0)
        settling = outer
        if not ok then
            error(result, 0)
        end
        return result
    end
    local health = deps.health({ policy = policy, damage = invoke })
    local FLIGHT_BONUS_LIMIT = 1 -- Half a heart per opponent per throw.
    local function reset()
        run, epoch, owners, actors, credits, previous = nil, nil, {}, {}, {}, {}
        lastTick, pending, settling = nil, {}, nil
        attacks.reset()
        health.reset()
        items.reset()
    end
    local function current()
        local info = native.api_info()
        if info.active ~= 1 or (info.authority ~= 1 and info.lockstep ~= 1) or info.ready ~= 1 then
            reset()
            return
        end
        if run ~= info.runId or epoch ~= info.worldEpoch then
            reset()
            run, epoch = info.runId, info.worldEpoch
        end
        return info
    end
    local function enabled(info)
        return (info.roomOptions & flag) ~= 0
    end
    local function prepare()
        local info = current()
        if not info then
            return
        end
        owners, actors = {}, {}
        local activeCredits = {}
        local positions = native.rooms_positions()
        -- Use the confirmed simulation roster, including temporary stand-ins.
        -- The network party intentionally omits them for voting and rewards.
        local simulated = native.rooms_connected()
        for _, actor in ipairs(native.api_actors()) do
            local player = deps.player(actor.index)
            local slot, id = actor.owner - 1, identity(player)
            local room = positions[tostring(slot)]
            if room and (simulated & (1 << slot)) ~= 0 then
                local actor = {
                    player = player,
                    id = id,
                    slot = slot,
                    index = actor.index,
                    room = tostring(room.dimension) .. ":" .. tostring(room.index),
                }
                actors[#actors + 1] = actor
                owners[deps.hash(player)] = actor
                activeCredits[id] = credits[id]
            end
        end
        credits = activeCredits
        attacks.retain(actors)
        health.retain(actors)
        items.retain(actors)
        return info
    end
    local function owner(entity, visited)
        if not entity then
            return
        end
        local id = deps.hash(entity)
        if owners[id] ~= nil then
            return owners[id]
        end
        visited = visited or {}
        if visited[id] then
            return
        end
        visited[id] = true
        local familiar = entity:ToFamiliar()
        return owner(familiar and familiar.Player, visited)
            or owner(entity.SpawnerEntity, visited)
            or owner(entity.Parent, visited)
    end
    local function alive(player)
        return player:Exists() and not player:IsDead() and not player:IsCoopGhost()
    end
    -- Native pointer hashes and table traversal order differ between peers.
    local function precedes(a, b)
        if a.slot ~= b.slot then
            return a.slot < b.slot
        end
        return a.index < b.index
    end
    local guide = deps.homing({
        flags = enums.tear,
        alive = alive,
        precedes = precedes,
        room = deps.room,
        vector = deps.vector,
    })
    local function protected(actor, tick)
        if not alive(actor.player) then
            return true, true
        end
        return health.protected(actor, tick)
    end
    local function damage(entity, amount, flags, source)
        local info = current()
        if not info then
            return
        end
        local victim, attacker = owners[deps.hash(entity)], owner(source.Entity)
        local itemSource = items.nativeSource(source.Entity)
        if itemSource then
            attacker = items.actor(itemSource.owner)
        end
        if not victim then
            return
        end
        if
            settling
            and settling.player == victim.id
            and not settling.notified
            and source.Entity
            and settling.source == identity(source.Entity)
        then
            settling.notified = true
            -- Native modifiers run before this callback. Cap their final
            -- amount, then forward without applying Wafer/floor modifiers twice.
            local limit = health.limit(victim)
            if amount > limit then
                invoke(entity, limit, flags | enums.damage.DAMAGE_NO_MODIFIERS, source.Entity)
                return false
            end
            return
        end
        if
            itemSource
            and (not attacker or attacker.room ~= itemSource.room or victim.room ~= itemSource.room)
        then
            return false
        end
        if
            ((flags & enums.damage.DAMAGE_EXPLOSION) ~= 0 or itemSource)
            and attacker
            and victim.slot ~= attacker.slot
        then
            if attacker.room ~= victim.room or not enabled(info) or deps.paused(info) then
                return false
            end
            local tick = deps.frame()
            if protected(victim, tick) or not policy.positive(amount) then
                return false
            end
            -- Bombs retain native player units, flags, mitigation and immunity.
            -- Their enemy CollisionDamage must never enter the tear conversion.
            local group = itemSource and itemSource.group
                or attacks.source(source.Entity, attacker, victim.room, tick, "explosion").group
            local spent = group.spent[victim.id] or 0
            local limit = math.min(health.limit(victim), group.limit or math.huge)
            local count = math.min(math.floor(amount), limit - spent)
            if count > 0 then
                group.spent[victim.id] = spent + count
                health.apply(
                    victim,
                    count,
                    flags | enums.damage.DAMAGE_NO_MODIFIERS,
                    source.Entity,
                    tick
                )
            end
            return false
        end
        -- External hurt or a defense callback takes ownership of native immunity.
        health.external(victim.id)
        credits[victim.id], pending[victim.id] = nil, nil
    end
    local function hit(actor, entry, tick)
        local id = actor.id
        local blocked, discard = protected(actor, tick)
        if blocked then
            if discard then
                credits[id] = nil
            end
            return false
        end
        local value = entry.damage
        if not policy.positive(value) then
            return false
        end
        local credit = credits[id]
        if
            not credit
            or credit.room ~= actor.room
            or tick - credit.at > policy.accumulationGap
            or tick < credit.at
        then
            credit = { amount = 0, room = actor.room }
        end
        local group, limit = entry.group, health.limit(actor)
        local spent = group.spent[id] or 0
        local groupLimit = math.min(limit, entry.limit or limit)
        local scaled = value * entry.scale
        if group.flightAt == tick and entry.interval > policy.continuousInterval then
            -- A quick crossing still benefits from the firing cycle. A blade
            -- lingering at the apex cannot collect the bonus on every tick.
            local used = group.flight[id] or 0
            local extra = math.min(
                FLIGHT_BONUS_LIMIT - used,
                value * math.max(0, group.flightScale - entry.scale)
            )
            group.flight[id] = used + extra
            scaled = scaled + extra
        end
        value = math.min(scaled, math.max(0, groupLimit - spent))
        group.spent[id] = spent + value
        credit.amount, credit.at = credit.amount + value, tick
        credits[id] = credit
        pending[id] = { source = entry.entity, limit = limit }
        return true
    end
    items = deps.items({
        policy = policy,
        enums = enums,
        alive = alive,
        hit = hit,
        identity = identity,
        owner = owner,
        precedes = precedes,
    })
    local function flush(actor, tick)
        local request, credit = pending[actor.id], credits[actor.id]
        pending[actor.id] = nil
        if not request or not credit then
            return
        end
        local amount = math.floor(credit.amount + policy.roundingEpsilon)
        if amount == 0 then
            return
        end
        local capped = math.min(amount, request.limit)
        if protected(actor, tick) or not health.apply(actor, capped, 0, request.source, tick) then
            credits[actor.id] = nil
        else
            -- Overflow from a burst cap is discarded; accepted fractional
            -- damage survives ordinary hurt and the short PvP burst protection.
            credit.amount = math.max(0, credit.amount - amount)
        end
    end
    local function segment(a, b, position, radius)
        return deps.contact(
            a.X - position.X,
            a.Y - position.Y,
            b.X - position.X,
            b.Y - position.Y,
            radius
        )
    end
    -- Player velocity is per render frame, laser velocity per simulation update.
    -- A warp or a retargeted emitter must not paint a hit across the room.
    local PLAYER_FRAMES_PER_UPDATE = 2
    local POSITION_EPSILON = 0.001
    local function plausibleStep(last, entity, frames)
        local dx, dy = entity.Position.X - last.x, entity.Position.Y - last.y
        local velocity = entity.Velocity
        local motion = frames * (dx * velocity.X + dy * velocity.Y)
        return dx * dx + dy * dy <= motion + POSITION_EPSILON * (math.abs(dx) + math.abs(dy))
    end
    local function ringContact(laser, actor, radius, old, state)
        local player = actor.player
        local dx, dy = state.x - player.Position.X, state.y - player.Position.Y
        local inner, outer = math.max(0, laser.Radius - radius), laser.Radius + radius
        local distance = dx * dx + dy * dy
        if distance >= inner * inner and distance <= outer * outer then
            -- Do not count leaving this contact again on the following tick.
            return 0
        end
        state.ring = state.ring or {}
        state.ring[actor.id] = state.centers[actor.id]
        state.radius, state.size = laser.Radius, laser.Size
        local last = old and old.ring and old.ring[actor.id]
        if
            not last
            or not plausibleStep(old, laser, 1)
            or not plausibleStep(last, player, PLAYER_FRAMES_PER_UPDATE)
        then
            return
        end
        local ax, ay = old.x - last.x, old.y - last.y
        local width = old.size + last.size
        local oldInner, oldOuter = math.max(0, old.radius - width), old.radius + width
        -- Interpolating between two points in the shrinking or expanding
        -- hollow keeps the whole segment inside the corresponding hollow.
        if distance < inner * inner and ax * ax + ay * ay < oldInner * oldInner then
            return
        end
        if oldOuter == outer then
            return deps.contact(ax, ay, dx, dy, outer)
        end
        if oldOuter > 0 and outer > 0 then
            -- Dividing relative positions by their linearly varying outer
            -- radius traces the same chord as normalizing both endpoints.
            -- Transform the chord fraction back into simulation time.
            local scale = outer / oldOuter
            local hit = deps.contact(ax * scale, ay * scale, dx, dy, outer)
            if hit then
                return hit / (hit + (1 - hit) * scale)
            end
        end
    end
    local function laserContact(laser, actor, old, state)
        local player = actor.player
        local radius = player.Size + laser.Size
        if laser:IsCircleLaser() then
            return ringContact(laser, actor, radius, old, state)
        end
        local samples = laser:GetSamples()
        if #samples >= 2 then
            for i = 1, #samples - 1 do
                local contact = segment(samples:Get(i - 1), samples:Get(i), player.Position, radius)
                if contact then
                    return contact
                end
            end
        else
            return segment(laser.Position, laser:GetEndPoint(), player.Position, radius)
        end
    end
    local function contacts(entry, view, tick, room, nextPrevious)
        local entity = entry.entity
        local kind = entity.Type
        local tear = kind == enums.entity.ENTITY_TEAR and entity:ToTear()
        local laser = kind == enums.entity.ENTITY_LASER and entity:ToLaser()
        local knife = kind == enums.entity.ENTITY_KNIFE and entity:ToKnife()
        if not (tear or laser or knife) or entity:IsDead() or entity.CollisionDamage <= 0 then
            return
        end
        local attacker = entry.actor
        local key = entry.id
        local old = previous[key]
        if old and (old.room ~= room or old.owner ~= attacker.id or old.at ~= tick - 1) then
            old = nil
        end
        -- Continuum re-enters at the opposite boundary. Only test the new
        -- local segment, never the chord between the two room edges.
        if
            old
            and tear
            and tear:HasTearFlags(enums.tear.TEAR_CONTINUUM)
            and not plausibleStep(old, entity, 1)
        then
            old = nil
        end
        local position = entity.Position
        local start = old
            or { x = position.X - entity.Velocity.X, y = position.Y - entity.Velocity.Y }
        local state = {
            x = position.X,
            y = position.Y,
            room = room,
            owner = attacker.id,
            centers = view.centers,
            at = tick,
            touches = {},
        }
        nextPrevious[key] = state
        local candidates = {}
        for _, actor in ipairs(view.targets) do
            if actor.slot ~= attacker.slot and alive(actor.player) then
                local player = actor.player
                local contact, separated
                if laser then
                    contact = laserContact(laser, actor, old, state)
                else
                    local center = view.centers[actor.id]
                    local last = old and old.centers[actor.id]
                    local dx, dy = position.X - center.x, position.Y - center.y
                    local radius = entity.Size + center.size
                    local x, y = center.x, center.y
                    if last and center.plausible == nil then
                        center.plausible = plausibleStep(last, player, PLAYER_FRAMES_PER_UPDATE)
                    end
                    if last and center.plausible then
                        x, y = last.x, last.y
                    elseif not old then
                        x, y = center.startX, center.startY
                    end
                    contact = deps.contact(start.x - x, start.y - y, dx, dy, radius)
                    separated = tear and dx * dx + dy * dy > radius * radius
                end
                if contact then
                    candidates[#candidates + 1] = {
                        actor = actor,
                        distance = contact,
                        separated = separated,
                    }
                end
            end
        end
        table.sort(candidates, function(a, b)
            if a.distance == b.distance then
                return precedes(a.actor, b.actor)
            end
            return a.distance < b.distance
        end)
        for _, candidate in ipairs(candidates) do
            local actor = candidate.actor
            local last = old and old.touches[actor.id]
            -- A piercing tear that already exited may cross back next tick.
            if not candidate.separated then
                state.touches[actor.id] = last or tick
            end
            local continuous = knife or laser and not laser.OneHit
            if not last or continuous and tick - last >= policy.continuousInterval then
                if continuous then
                    state.touches[actor.id] = tick
                end
                if tear and tear:HasTearFlags(enums.tear.TEAR_EXPLOSIVE) then
                    if not protected(actor, tick) then
                        -- Let the native explosion deal its native player damage.
                        tear:Die()
                        return
                    end
                elseif
                    hit(actor, entry, tick)
                    and tear
                    and not tear:HasTearFlags(enums.tear.TEAR_PIERCING)
                then
                    tear:Die()
                    return
                end
            end
        end
        if tear then
            guide(tear, attacker, view)
        end
    end
    local function step()
        local info = prepare()
        if not info then
            return
        end
        if deps.paused(info) then
            return
        end
        if not enabled(info) then
            credits, previous = {}, {}
            attacks.reset()
            health.reset()
            items.disabled()
            lastTick, pending = nil, {}
            return
        end
        local tick, rooms, order, nextPrevious = deps.frame(), {}, {}, {}
        if tick == lastTick then
            return
        elseif lastTick and tick < lastTick then
            reset()
            prepare()
        end
        lastTick = tick
        for _, actor in ipairs(actors) do
            local _, discard = protected(actor, tick)
            if discard or credits[actor.id] and credits[actor.id].room ~= actor.room then
                credits[actor.id] = nil
            end
            local room = rooms[actor.room]
            if not room then
                room = { slot = actor.slot, targets = {} }
                rooms[actor.room] = room
                order[#order + 1] = actor.room
            end
            room.targets[#room.targets + 1] = actor
        end
        for _, key in ipairs(order) do
            local room = rooms[key]
            native.rooms_with_player(room.slot, function()
                local entries = {}
                local entities = deps.entities()
                room.entities, room.centers = entities, {}
                for _, actor in ipairs(room.targets) do
                    local p = actor.player
                    local pos, velocity = p.Position, p.Velocity
                    room.centers[actor.id] = {
                        x = pos.X,
                        y = pos.Y,
                        size = p.Size,
                        startX = pos.X - velocity.X * PLAYER_FRAMES_PER_UPDATE,
                        startY = pos.Y - velocity.Y * PLAYER_FRAMES_PER_UPDATE,
                    }
                end
                for _, entity in ipairs(entities) do
                    local kind, attacker = entity.Type, owner(entity)
                    local tear = kind == enums.entity.ENTITY_TEAR and entity:ToTear()
                    local laser = kind == enums.entity.ENTITY_LASER and entity:ToLaser()
                    local knife = kind == enums.entity.ENTITY_KNIFE and entity:ToKnife()
                    if
                        attacker
                        and attacker.room == key
                        and (tear or laser and laser.Timeout > 0 or knife)
                        and not entity:IsDead()
                        and policy.positive(entity.CollisionDamage)
                    then
                        entries[#entries + 1] = {
                            entity = entity,
                            actor = attacker,
                            damage = entity.CollisionDamage,
                            mode = (knife or laser and not laser.OneHit) and "continuous" or "shot",
                            -- A thrown knife only crosses its target briefly.
                            -- Keep the throw cadence for the passing-hit bonus.
                            interval = knife
                                    and knife:IsFlying()
                                    and math.max(
                                        policy.continuousInterval,
                                        attacker.player.MaxFireDelay + 1
                                    )
                                or policy.continuousInterval,
                        }
                    end
                end
                attacks.observe(entries, key, tick)
                for _, entry in ipairs(entries) do
                    contacts(entry, room, tick, key, nextPrevious)
                end
                items.step(key, tick, entities)
                for _, actor in ipairs(room.targets) do
                    flush(actor, tick)
                end
            end)
        end
        previous = nextPrevious
    end
    return {
        prepare = prepare,
        step = step,
        damage = damage,
        reset = reset,
        beforeUseItem = function(item, player)
            local info = prepare()
            local source = owners[deps.hash(player)]
            if info and not deps.paused(info) and source and alive(player) then
                items.beforeUse(source, item, deps.frame(), deps.entities())
            end
        end,
        useItem = function(item, player)
            local info = prepare()
            local source = owners[deps.hash(player)]
            if info and not deps.paused(info) and source and alive(player) then
                items.use(source, item, deps.frame(), deps.entities(), enabled(info))
            end
        end,
    }
end
