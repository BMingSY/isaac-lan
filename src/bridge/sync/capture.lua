return function(fields)
    local Map, Location = fields.map, fields.location
    local Actor = fields.actor
    -- One immutable capture generation per (floor epoch, tick). Peer-specific
    -- room/visual/event projections share common data and encoded fragments.
    return function(deps)
        local native, encode, worldSchema = deps.native, deps.encode, deps.schema
        local entity, inventory, sprite = deps.entity, deps.inventory, deps.sprite
        local poop, craftingBag = deps.poop, deps.craftingBag
        local captureTick, captureEpoch, captureActors, captureVisuals = nil, nil, {}, {}
        local inventoryCatalog, projectedRooms = {}, {}
        local captureEncoded, locations, shared = {}, nil, nil
        local captureStarted = 0
        local previousActors, previousEncoded, previousMap = {}, {}, {}
        local currentMap, currentGrids = {}, {}
        local roomState = deps.roomFactory()
        local function reset()
            if deps.combatVisuals then
                deps.combatVisuals.reset()
            end
            captureTick, captureEpoch = nil, nil
            captureActors, captureVisuals, captureEncoded = {}, {}, {}
            previousActors, previousEncoded, previousMap, currentMap = {}, {}, {}, {}
            currentGrids = {}
            inventoryCatalog, projectedRooms = {}, {}
            locations, shared = nil, nil
            roomState = deps.roomFactory()
        end
        local function actorsForRoom(game, view)
            local key = view.dimension .. ":" .. view.index
            if projectedRooms[key] then
                return projectedRooms[key]
            end
            local actors = {}
            for index = 0, game:GetNumPlayers() - 1 do
                local p
                local base = captureActors[index]
                if not base then
                    p = deps.player(index)
                    base = {
                        [Actor.index] = index,
                        [Actor.controller] = native.player_owner(p),
                        [Actor.inventory] = inventory(
                            p,
                            inventoryCatalog,
                            previousActors[index] and previousActors[index][Actor.inventory]
                        ),
                        [Actor.visuals] = {},
                        [Actor.pose] = false,
                        [Actor.poop] = poop.capture(p),
                        [Actor.craftingBag] = craftingBag.capture(p),
                        [Actor.temporaryEffects] = deps.temporaryEffects.capture(p),
                        [Actor.babySkin] = p:GetBabySkin(),
                    }
                    captureActors[index] = base
                    local items = base[Actor.inventory][fields.inventory.items]
                    if items then
                        captureEncoded[items] = previousEncoded[items] or false
                    end
                end
                local position = locations[tostring(base[Actor.controller] - 1)]
                if
                    position
                    and position.index == view.index
                    and position.dimension == view.dimension
                then
                    local full = captureVisuals[index]
                    if not full then
                        p = p or deps.player(index)
                        local actorEntity
                        -- Held entities and minecarts use room-local indices.
                        -- Resolve them in the actor's room, including remote views.
                        assert(native.rooms_with_player(base[Actor.controller] - 1, function()
                            actorEntity = entity(p)
                        end))
                        local visuals = {}
                        for _, s in
                            ipairs(
                                assert(
                                    native.actor_sprites(index, p:GetSprite()),
                                    "Native actor visual layout mismatch"
                                )
                            )
                        do
                            visuals[#visuals + 1] = sprite(s)
                        end
                        full = {
                            [Actor.index] = index,
                            [Actor.controller] = base[Actor.controller],
                            [Actor.entity] = actorEntity,
                            [Actor.inventory] = base[Actor.inventory],
                            [Actor.visuals] = visuals,
                            [Actor.pose] = assert(native.actor_pose(p:GetSprite())),
                            [Actor.poop] = base[Actor.poop],
                            [Actor.craftingBag] = base[Actor.craftingBag],
                            [Actor.temporaryEffects] = base[Actor.temporaryEffects],
                            [Actor.babySkin] = base[Actor.babySkin],
                        }
                        captureVisuals[index] = full
                    end
                    actors[#actors + 1] = full
                else
                    -- A visible actor already has a complete entity tuple. Only
                    -- collect its nonvisual tuple if another room needs it.
                    base[Actor.entity] = base[Actor.entity]
                        or entity(p or deps.player(index), false)
                    actors[#actors + 1] = base
                end
                local shared = actors[#actors]
                if captureEncoded[shared] == nil then
                    captureEncoded[shared] = false
                end
            end
            -- Only this capture generation owns and freezes these lists.
            projectedRooms[key], captureEncoded[actors] = actors, false
            return actors
        end
        local function capture(slot, tick, layered, detailBudget, compactVisuals)
            local game = deps.game()
            local level = game:GetLevel()
            local epoch = native.net_floor_epoch()
            if captureTick ~= tick or captureEpoch ~= epoch then
                previousActors = captureEpoch == epoch and captureActors or {}
                previousMap = captureEpoch == epoch and currentMap or {}
                previousEncoded = {}
                -- Carry only reusable stable fragments, not the prior room's
                -- entity graph and all its encoded bytes.
                for _, actor in pairs(previousActors) do
                    local items = actor[Actor.inventory][fields.inventory.items]
                    if items then
                        previousEncoded[items] = captureEncoded[items]
                    end
                end
                for _, record in pairs(previousMap) do
                    previousEncoded[record] = captureEncoded[record]
                end
                if captureEpoch == epoch then
                    for grids in pairs(currentGrids) do
                        previousEncoded[grids] = captureEncoded[grids]
                    end
                end
                currentMap, currentGrids = {}, {}
                captureTick, captureEpoch = tick, epoch
                captureStarted = deps.clock and deps.clock() or 0
                captureActors, captureVisuals, captureEncoded = {}, {}, {}
                inventoryCatalog, projectedRooms = {}, {}
                locations, shared = nil, nil
            end
            locations = locations or native.rooms_positions()
            local view = assert(locations[tostring(slot)])
            local actors = actorsForRoom(game, view)
            if not shared then
                local loc = {}
                local heads = native.rooms_heads()
                for player = 0, native.max_players - 1 do
                    local at = locations[tostring(player)]
                    if at then
                        local position = deps.player(heads[tostring(player)]).Position
                        loc[#loc + 1] = {
                            [Location.slot] = player,
                            [Location.dimension] = at.dimension,
                            [Location.index] = at.index,
                            [Location.x] = position.X,
                            [Location.y] = position.Y,
                        }
                    end
                end
                deps.reconcileShared(level, actors)
                local map, included = {}, {}
                local function addRoom(d, index, dimension)
                    local key = dimension .. ":" .. index
                    if included[key] then
                        return
                    end
                    included[key] = true
                    local value = {
                        [Map.index] = index,
                        [Map.display] = d.DisplayFlags,
                        [Map.visited] = d.VisitedCount,
                        [Map.clear] = d.Clear,
                        [Map.clearCount] = d.ClearCount,
                        [Map.flags] = d.Flags,
                        [Map.dimension] = dimension,
                        [Map.pickups] = native.map_pickups(index, dimension),
                        [Map.layout] = native.room_layout(index, dimension),
                    }
                    local prior = previousMap[key]
                    local same = prior ~= nil
                    if prior then
                        for field, entry in ipairs(value) do
                            if prior[field] ~= entry then
                                same = false
                                break
                            end
                        end
                    end
                    if same then
                        value = prior
                    end
                    currentMap[key] = value
                    captureEncoded[value] = previousEncoded[value] or false
                    map[#map + 1] = value
                end
                local rooms = level:GetRooms()
                for i = 0, rooms.Size - 1 do
                    local d = rooms:Get(i)
                    for dimension = 0, 2 do
                        local match = level:GetRoomByIdx(d.SafeGridIndex, dimension)
                        if match and match.Data and match.ListIndex == d.ListIndex then
                            addRoom(d, d.SafeGridIndex, dimension)
                            break
                        end
                    end
                end
                -- Off-map descriptors are absent from Level:GetRooms(). Remote
                -- actor inventory still needs their native room metadata.
                for _, at in pairs(locations) do
                    if at.index < 0 then
                        local d = level:GetRoomByIdx(at.index, at.dimension)
                        assert(d and d.Data, "Missing occupied special-room descriptor")
                        addRoom(d, at.index, at.dimension)
                    end
                end
                shared = {
                    frame = game:GetFrameCount(),
                    captured = captureStarted,
                    stage = level:GetStage(),
                    stageType = level:GetStageType(),
                    connected = native.rooms_connected(),
                    locations = loc,
                    map = map,
                    progress = native.net_progress(),
                    epoch = epoch,
                    curses = deps.curses.capture(level),
                    greed = deps.greed.capture(),
                    deals = deps.deals.capture(),
                    pills = deps.pills.capture(),
                    glitched = deps.glitched.capture(),
                    modStates = deps.modStates and deps.modStates() or false,
                    challenge = deps.challenge and deps.challenge() or false,
                }
                -- Memoize only immutable tuples; per-peer event queues still drain
                -- separately, even when both peers are looking at the same room.
                captureEncoded[shared.locations] = false
                captureEncoded[shared.map] = false
            end
            local room, particles = roomState(slot, tick, epoch, view)
            local grids = room[fields.room.grids]
            if grids then
                currentGrids[grids] = true
                captureEncoded[grids] = captureEncoded[grids] or previousEncoded[grids] or false
            end
            if captureEncoded[room] == nil then
                captureEncoded[room] = false
            end
            local value = {}
            for name, field in pairs(shared) do
                value[name] = field
            end
            value.tick, value.actors, value.slot, value.room = tick, actors, slot, room
            if deps.projectMap then
                value.map = deps.projectMap(shared.map, slot)
            end
            value.sound = deps.audio.capture(slot, view)
            value.presentation = native.presentation_events(slot)
            value.items = deps.items.capture(slot)
            value.combat = native.combat_events and assert(native.combat_events(slot)) or nil
            if layered then
                local realtime, stable, detail =
                    deps.layers.split(value, captureEncoded, projectedRooms, detailBudget)
                if deps.combatVisuals then
                    realtime.room[fields.room.entities] = deps.combatVisuals.project(
                        realtime.room[fields.room.entities],
                        actors,
                        particles,
                        slot,
                        epoch,
                        view,
                        tick,
                        detailBudget,
                        particles and deps.requiredEffects(slot) or 0,
                        compactVisuals
                    )
                end
                local reduceTear = detailBudget == 0
                    and deps.combatVisuals
                    and deps.combatVisuals.reduceTear
                local bytes = deps.combatFrame.encode(
                    realtime,
                    worldSchema,
                    encode,
                    captureEncoded,
                    reduceTear,
                    compactVisuals
                )
                return bytes, encode(stable, captureEncoded), detail
            end
            return encode(worldSchema.pack(value), captureEncoded)
        end
        local function motion(slot, tick)
            local epoch = native.net_floor_epoch()
            local sharedTick = epoch == captureEpoch and tick == captureTick
            local key = tostring(slot)
            local location = (sharedTick and locations or native.rooms_positions())[key]
            if not location then
                return
            end
            local actor, room
            if sharedTick and projectedRooms[location.dimension .. ":" .. location.index] then
                actor = captureVisuals[native.rooms_heads()[key]]
                room = roomState(slot, tick, epoch, location)
            end
            return deps.motionSample.capture(
                slot,
                location,
                epoch,
                sharedTick and captureStarted or deps.clock(),
                actor,
                room,
                tick
            )
        end
        return { capture = capture, motion = motion, reset = reset }
    end
end
