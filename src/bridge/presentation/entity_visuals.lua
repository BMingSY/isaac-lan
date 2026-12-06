-- Bounded, display-only progress between snapshots. Never call Entity/ Sprite.Update.
return function(fields)
    local E, S = fields.entity, fields.sprite
    local rate, maximumAge, correctionTime, groundHeight = 30, 0.1, 0.06, -5
    local locomotion = {
        Idle = true,
        Walk = true,
        WalkUp = true,
        WalkDown = true,
        WalkLeft = true,
        WalkRight = true,
        Fly = true,
        Float = true,
        Swim = true,
    }
    return function(native, trajectory, tearType, variants, normalFlags)
        local function height(value, now)
            local elapsed = math.min(maximumAge, math.max(0, now - value.at))
            return math.min(
                groundHeight,
                trajectory.altitude(value.height, value.falling, value.acceleration, elapsed * rate)
                    + value.correction
                        * math.exp(-math.max(0, now - value.received) / correctionTime)
            )
        end
        local function observe(prior, entity, value, now, captured)
            local sprite = value[E.sprite]
            local animation = sprite and sprite[S.animation]
            local animate = animation
                and (locomotion[animation] or animation:match("^RegularTear%d+$"))
            local tear = value[E.type] == tearType and entity:ToTear()
            local airborne = tear
                and (value[E.variant] == variants.BLUE or value[E.variant] == variants.BLOOD)
                and tear.TearFlags == normalFlags
                and tear.WaitFrames == 0
                and tear.Height < groundHeight
            if not animate and not airborne then
                return nil
            end
            -- Preserve the displayed trajectory before replacing its authority sample.
            local previousHeight = airborne and prior and prior.height and height(prior, now)
            local visual = prior or {}
            if animate then
                local path = sprite[S.path]
                local source
                if visual.animation ~= animation or visual.path ~= path then
                    source = entity:GetSprite()
                    visual.length = native.sprite_animation_length(source)
                end
                visual.animation, visual.path, visual.frame = animation, path, sprite[S.frame]
                -- A single-frame animation always presents frame zero.
                visual.speed = visual.length > 1 and (source or entity:GetSprite()).PlaybackSpeed
                    or 0
            else
                visual.animation = nil
            end
            visual.at, visual.received = captured or now, now
            visual.height, visual.presentedHeight = nil, nil
            if airborne then
                visual.height, visual.falling, visual.acceleration =
                    tear.Height, tear.FallingSpeed, tear.FallingAcceleration
                visual.correction = 0
                if previousHeight then
                    visual.correction = previousHeight - height(visual, now)
                end
            end
            return visual
        end
        return {
            observe = observe,
            present = function(visual, entity, now)
                if not visual then
                    return
                end
                if visual.animation and visual.length > 0 then
                    local sprite = entity:GetSprite()
                    if sprite:GetAnimation() == visual.animation then
                        local target = 0
                        if visual.length > 1 then
                            local age = math.min(maximumAge, math.max(0, now - visual.at))
                            -- Never cross an unconfirmed animation boundary or invent an event.
                            target = math.floor(
                                math.min(
                                    visual.length - 1,
                                    visual.frame + age * rate * visual.speed
                                )
                            )
                        end
                        if sprite:GetFrame() ~= target then
                            sprite:SetFrame(visual.animation, target)
                        end
                    end
                end
                if visual.height then
                    visual.presentedHeight = height(visual, now)
                    entity:ToTear().Height = visual.presentedHeight
                end
            end,
        }
    end
end
