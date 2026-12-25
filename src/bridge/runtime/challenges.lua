-- One run-scoped coordinator; individual routes/effects stay in compat/.
return function(deps)
    local native, definitions = deps.native, deps.native.net_challenges()
    local pendingLayout, lastRun = true, nil
    local routes, effects, external = deps.routes, deps.effects or {}, deps.external or {}
    local lastExternal
    local function component(id)
        return effects[id] or external[id]
    end
    local function reset()
        for _, effect in pairs(effects) do
            if effect.reset then
                effect.reset()
            end
        end
        if lastExternal then
            lastExternal.reset()
        end
        lastRun, lastExternal = nil, nil
    end
    local function current()
        local info = native.api_info()
        -- A warm rejoin keeps the simulator gated while the transport reconnects.
        -- Suspend callbacks until it resumes. Game exit and new runs still reset.
        if info.active ~= 1 and info.lockstep == 1 and info.runId == lastRun then
            return
        end
        if info.active ~= 1 or not info.challenge or info.challenge == 0 then
            if lastRun then
                reset()
            end
            return
        end
        if lastRun ~= info.runId then
            reset()
            definitions = native.net_challenges()
            lastRun, pendingLayout, lastExternal = info.runId, true, external[info.challenge]
        end
        local definition = assert(definitions[tostring(info.challenge)], "Unknown LAN challenge")
        assert(definition.version == info.challengeVersion, "LAN challenge version mismatch")
        return definition, info
    end
    local function simulates(info)
        return info.authority == 1 or info.lockstep == 1
    end
    local function authority()
        local definition, info = current()
        if definition and simulates(info) and info.ready == 1 then
            return definition, info
        end
    end
    local function view()
        local definition, info = current()
        local effect = definition and component(definition.id)
        if effect and effect.initialize and info.ready == 1 and not simulates(info) then
            effect.initialize(info)
        end
    end
    local function pickup(p)
        local definition = authority()
        if definition and routes[definition.route] then
            routes[definition.route].pickup(p)
        end
    end
    local function collide(p, collider)
        local definition, info = current()
        if not definition then
            return
        end
        local route = routes[definition.route]
        if not route or not route.handles(p) then
            return
        end
        local player = collider:ToPlayer()
        if not player then
            return
        end
        if not simulates(info) or info.ready ~= 1 then
            return true
        end
        local slot = native.player_owner(player) - 1
        if slot < 0 or slot >= info.players or (info.connected & (1 << slot)) == 0 then
            return true
        end
        return route.collide(p, player)
    end
    local function level()
        pendingLayout = true
    end
    local function step()
        local definition, info = authority()
        if not definition then
            return
        end
        local effect = component(definition.id)
        if effect and effect.step then
            effect.step(info)
        end
        if not pendingLayout then
            return
        end
        pendingLayout = false
        if effect and effect.level then
            effect.level(info, deps.game():GetLevel())
        end
        -- Deferred until the native floor is usable, before this authority
        -- step releases player input. A callback never recursively loads a floor.
        local map = deps.maps and deps.maps[definition.id]
        if map and map.onLayoutReady then
            map.onLayoutReady(info, deps.game():GetLevel())
        end
    end
    local function canEnter(slot, fromDimension, fromRoom, dimension, room, teleport)
        local definition, info = authority()
        if not definition then
            return true
        end
        local map = deps.maps and deps.maps[definition.id]
        map = map or external[definition.id]
        if not map or not map.canEnter then
            return true
        end
        return map.canEnter({
            slot = slot,
            fromDimension = fromDimension,
            fromRoom = fromRoom,
            dimension = dimension,
            room = room,
            teleport = teleport,
            info = info,
        }) == true
    end
    local function clearAward()
        local definition, info = authority()
        if definition then
            local route, effect = routes[definition.route], component(definition.id)
            if route and route.clearAward then
                route.clearAward()
            end
            if effect and effect.clearAward then
                effect.clearAward(info)
            end
        end
    end
    local function collect(owner, ...)
        local definition, info = authority()
        local effect = definition and component(definition.id)
        if
            effect
            and effect.collect
            and owner >= 0
            and owner < info.players
            and (info.connected & (1 << owner)) ~= 0
        then
            return effect.collect(owner, ...)
        end
        return nil
    end
    local function effect()
        local definition = current()
        return definition and component(definition.id)
    end
    local function snapshot()
        local definition = authority()
        local value = definition and component(definition.id)
        return value
                and value.snapshot
                and { value.key or definition.id, definition.version, value.snapshot() }
            or false
    end
    local function apply(value)
        local definition = current()
        local active = definition and component(definition.id)
        if not active or not active.apply then
            assert(value == false, "Unexpected challenge view")
            return
        end
        assert(
            type(value) == "table"
                and #value == 3
                and value[1] == (active.key or definition.id)
                and value[2] == definition.version,
            "Challenge view identity mismatch"
        )
        active.apply(value[3])
    end
    return {
        reset = reset,
        gameStarted = function()
            local active = effect()
            if active and active.gameStarted then
                active.gameStarted()
            end
        end,
        view = view,
        collect = collect,
        clearAward = clearAward,
        preNpcUpdate = function(npc)
            local definition = authority()
            local route = definition and routes[definition.route]
            if route and route.preNpcUpdate then
                return route.preNpcUpdate(npc)
            end
        end,
        pickup = pickup,
        collide = collide,
        level = level,
        step = step,
        canEnter = canEnter,
        snapshot = snapshot,
        apply = apply,
        viewState = function()
            local active = effect()
            return active and active.view and active.view()
        end,
        projectMap = function(map, slot)
            local active = effect()
            return active and active.projectMap and active.projectMap(map, slot) or map
        end,
        allow = function(event)
            local active = effect()
            return not active or not active.allow or active.allow(event)
        end,
        mapView = function(begin, slot, record)
            local active = effect()
            if active and active.mapView then
                active.mapView(begin, slot, record)
            end
        end,
    }
end
