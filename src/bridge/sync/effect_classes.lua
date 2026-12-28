-- Bits name the engine effects eligible for a per-peer drawing budget.
local bloodParticle, bloodGib, bloodExplosion = 1, 2, 4
local bulletPoof, tearPoofA, tearPoofB = 8, 16, 32
local impacts = bulletPoof | tearPoofA | tearPoofB
local classes = { all = bloodParticle | bloodGib | bloodExplosion | impacts, impacts = impacts }
function classes.mask(variants, variant, subtype)
    if variant == variants.BLOOD_PARTICLE then
        if subtype == nil then
            return bloodParticle | bloodGib
        end
        return subtype == 0 and bloodParticle or subtype == 99 and bloodGib or 0
    elseif variant == variants.BLOOD_EXPLOSION and (subtype == nil or subtype == 2) then
        return bloodExplosion
    elseif subtype == nil or subtype == 0 then
        if variant == variants.BULLET_POOF then
            return bulletPoof
        elseif variant == variants.TEAR_POOF_A then
            return tearPoofA
        elseif variant == variants.TEAR_POOF_B then
            return tearPoofB
        end
    end
    return 0
end
return classes
