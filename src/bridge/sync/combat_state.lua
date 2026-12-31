-- Authority facts used for speculative contact. Replica collision classes are
-- disabled, and a Mod may change a tear independently of its owner's stats.
return function(fields, variants, tearFlags, entityFlags, shots)
    local C = fields.combat
    return function(entity, kind, object)
        if shots and kind == shots.kind then
            -- Replica grid collisions are disabled. Only announce the stock
            -- constant-speed bounce, never combined modifiers or floor hops.
            return shots.bounce
                    and object
                    and object.ProjectileFlags == shots.bounce
                    and entity.Variant == shots.normal
                    and entity.SubType == 0
                    -- Native BOUNCE switches to its own wall response on the
                    -- first update and disables ordinary grid collision.
                    and (entity.GridCollisionClass == shots.free or entity.GridCollisionClass == shots.grid)
                    and C.wallBounce
                or C.none
        end
        if entity:ToNPC() then
            return entity:IsVulnerableEnemy()
                    and not entity:HasEntityFlags(entityFlags.FLAG_NO_FLASH_ON_DAMAGE)
                    and not entity:HasEntityFlags(entityFlags.FLAG_FRIENDLY)
                    and C.target
                or C.none
        end
        local tear = entity:ToTear()
        if
            tear
            and tear.TearFlags == tearFlags.TEAR_NORMAL
            and tear.WaitFrames <= 0
            and (entity.Variant == variants.BLUE or entity.Variant == variants.BLOOD)
        then
            return C.projectile
        end
        return C.none
    end
end
