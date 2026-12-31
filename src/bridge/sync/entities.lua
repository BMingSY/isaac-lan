return function(fields)
    local Entity = fields.entity
    -- Reconcile all identities before linking entities; allocation order is not identity.
    local COLLECTIBLE_SPAWN_PLACEHOLDER = 1
    local factoryAttempts = 2
    return function(types, pickups)
        return function(values, env)
            local function unavailable(stage, v)
                local message = ("Replica %s id=%s type=%s:%s:%s"):format(
                    stage,
                    v[Entity.id],
                    v[Entity.type],
                    v[Entity.variant],
                    v[Entity.subtype]
                )
                return (env.unavailable or error)(message)
            end
            local function optionalTear(v)
                if v[Entity.type] ~= types.ENTITY_TEAR then
                    return false
                end
                -- Only player-owned tears may disappear under allocation pressure.
                -- Hostile projectiles and entities with native links remain required.
                if (v[Entity.child] or 0) ~= 0 or (v[Entity.minecart] or 0) ~= 0 then
                    return false
                end
                local parent = env.ref(v[Entity.parent])
                local spawner = env.ref(v[Entity.spawner])
                return (parent and parent.Type == types.ENTITY_PLAYER)
                    or (spawner and spawner.Type == types.ENTITY_PLAYER)
            end
            local currentObjects, retained = {}, {}
            local removed = false
            -- Native entity pools are bounded. Free obsolete allocations before
            -- spawning replacements, or the factory can overwrite a retained one.
            for _, v in ipairs(values) do
                local e = env.ref(v[Entity.id])
                if
                    e
                    and e:Exists()
                    and e.Type == v[Entity.type]
                    and e.Variant == v[Entity.variant]
                    and e.SubType == v[Entity.subtype]
                then
                    currentObjects[env.key(e)] = true
                    retained[v[Entity.id]] = e
                end
            end
            for _, e in ipairs(env.entities()) do
                if
                    not currentObjects[env.key(e)]
                    and e:Exists()
                    and e.Type ~= types.ENTITY_PLAYER
                    and not (env.localEffect and env.localEffect(e))
                then
                    env.discard(e)
                    removed = true
                end
            end
            if removed then
                retained = nil
                env.reclaim()
            end
            local spawned = false
            for _, v in ipairs(values) do
                local cached = retained and retained[v[Entity.id]]
                local e = cached or env.ref(v[Entity.id])
                if e then
                    -- Applying one entity can retire another cached allocation.
                    -- Price setters and native constructors are allowed to do
                    -- this, so validate cached references immediately before
                    -- reuse instead of passing an inactive Sprite to the field
                    -- adapter on the next row.
                    local active = e:Exists()
                    if
                        not active
                        or e.Type ~= v[Entity.type]
                        or e.Variant ~= v[Entity.variant]
                        or e.SubType ~= v[Entity.subtype]
                    then
                        if active then
                            env.discard(e)
                        end
                        e, cached = nil, nil
                    end
                end
                local registered = e ~= nil
                if not e then
                    -- Factory calls can retire retained allocations in bounded
                    -- native pools. Never reuse borrowed refs across that boundary.
                    retained, spawned = nil, true
                    -- Spawn subtype zero rolls a new collectible, even for an empty pedestal.
                    local collectible = v[Entity.type] == types.ENTITY_PICKUP
                        and v[Entity.variant] == pickups.PICKUP_COLLECTIBLE
                    local subtype = collectible
                            and v[Entity.subtype] == 0
                            and COLLECTIBLE_SPAWN_PLACEHOLDER
                        or v[Entity.subtype]
                    -- A synchronous Mod callback can retire the factory
                    -- result or the replacement pedestal before we own it.
                    for _ = 1, factoryAttempts do
                        e = env.spawn(v, env.ref(v[Entity.spawner]), subtype)
                        if e and e:Exists() then
                            if e.Type ~= v[Entity.type] then
                                -- A Mod redirected this spawn. Do not mutate
                                -- or repeat the live substitute in this view.
                                e = nil
                                break
                            end
                            if
                                collectible
                                and e.Variant == v[Entity.variant]
                                and e.SubType ~= v[Entity.subtype]
                                and env.restorePedestal
                            then
                                env.restorePedestal(e, v[Entity.subtype])
                            end
                            if e:Exists() then
                                break
                            end
                        end
                        e = nil
                        if optionalTear(v) then
                            break
                        end
                    end
                end
                if e then
                    local data = e:GetData()
                    if type(data) == "table" then
                        rawset(data, "__isaac_lan_replica", v[Entity.id])
                    end
                    env.apply(e, v, registered)
                    if not cached then
                        currentObjects[env.key(e)] = true
                    end
                elseif not optionalTear(v) then
                    unavailable("spawn failed", v)
                end
            end
            if spawned then
                for _, e in ipairs(env.entities()) do
                    if
                        not currentObjects[env.key(e)]
                        and e:Exists()
                        and e.Type ~= types.ENTITY_PLAYER
                    then
                        -- Remove implicit native segments before applying links.
                        -- Membership uses allocations, independently of Mod GetData.
                        if not (env.localEffect and env.localEffect(e)) then
                            env.discard(e)
                        end
                    end
                end
            end
            local missingTears = 0
            -- The allocation/cleanup phase is complete. Resolve shared targets
            -- once for this linking pass; nothing survives into the next view.
            local linked, keys = {}, {}
            local function ref(identifier)
                if not identifier or identifier == 0 then
                    return nil
                end
                if linked[identifier] == nil then
                    -- A later field setter can retire an earlier allocation
                    -- even on the no-spawn path. Never seed this cache with
                    -- the references collected before applying the fields.
                    local e = retained and retained[identifier] or env.ref(identifier)
                    linked[identifier] = e and e:Exists() and e or false
                end
                return linked[identifier] or nil
            end
            local function link(e, name, identifier)
                local target = ref(identifier)
                local current = e[name]
                if current and target then
                    keys[identifier] = keys[identifier] or env.key(target)
                    if env.key(current) == keys[identifier] then
                        return
                    end
                end
                if current or target then
                    e[name] = target
                end
            end
            -- Native NPC spawns can allocate their own segments. Removing those extra
            -- entities unlinks their parent, so install authoritative links afterward.
            for _, v in ipairs(values) do
                local e = ref(v[Entity.id])
                if e then
                    -- false denotes a locally owned follower link. Zero still clears a link.
                    local unchanged = env.linksEmpty
                        and v[Entity.type] == types.ENTITY_PROJECTILE
                        and v[Entity.parent] == 0
                        and v[Entity.child] == 0
                        and v[Entity.spawner] == 0
                        and v[Entity.minecart] == 0
                        and v[Entity.target] == 0
                        and not e.Target
                        and env.linksEmpty(e:GetSprite())
                    if not unchanged then
                        if v[Entity.parent] ~= false then
                            link(e, "Parent", v[Entity.parent])
                        end
                        link(e, "SpawnerEntity", v[Entity.spawner])
                        if v[Entity.child] ~= false then
                            link(e, "Child", v[Entity.child])
                        end
                        link(e, "Target", v[Entity.target])
                    end
                    if env.link then
                        env.link(e, v, ref, unchanged)
                    end
                else
                    -- Native initialization can create poofs in the effect pool
                    -- and retire an older effect while this view is installed.
                    -- The next view recreates it if it remains authoritative.
                    if v[Entity.type] ~= types.ENTITY_EFFECT and not optionalTear(v) then
                        unavailable("identity missing", v)
                    end
                    if v[Entity.type] == types.ENTITY_TEAR then
                        missingTears = missingTears + 1
                    end
                end
            end
            return missingTears
        end
    end
end
