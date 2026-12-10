return function(native, types, variants, newSprite, game, toScreen, options, vector, modes)
    local full, offset = 100, vector(12, -35)
    return {
        matches = function(entity)
            return entity.Type == types.ENTITY_FAMILIAR and entity.Variant == variants.INCUBUS
        end,
        capture = function(familiar)
            local charge = assert(native.incubus_charge(familiar:GetSprite()))
            return charge > 0 and charge or false
        end,
        apply = function(familiar, charge)
            -- Idle familiars and saved views without a charge display carry false.
            if charge == false then
                charge = 0
            end
            assert(math.type(charge) == "integer" and charge >= 0 and charge <= full)
            local data = familiar:GetData()
            if not options.ChargeBars then
                data.isaacLanIncubusBar = nil
                return
            end
            local bar = data.isaacLanIncubusBar
            if not bar then
                if charge == 0 then
                    return
                end
                bar = { sprite = newSprite() }
                bar.sprite:Load("gfx/chargebar.anm2", true)
                data.isaacLanIncubusBar = bar
            end
            bar.charge = charge
        end,
        render = function(familiar, renderOffset)
            local data = familiar:GetData()
            local bar = data.isaacLanIncubusBar
            if not bar or not options.ChargeBars or not familiar.Visible then
                return
            end
            local run = game()
            local room = run:GetRoom()
            if room:GetRenderMode() == modes.RENDER_WATER_REFLECT then
                return
            end
            local sprite, charge = bar.sprite, bar.charge
            if charge == 0 then
                if sprite:IsFinished("Disappear") then
                    data.isaacLanIncubusBar = nil
                    return
                end
                sprite:Play("Disappear", false)
            elseif charge < full then
                sprite:SetFrame("Charging", charge)
            elseif sprite:IsFinished("StartCharged") or sprite:IsPlaying("Charged") then
                sprite:Play("Charged", false)
            else
                sprite:Play("StartCharged", false)
            end
            local frame = run:GetFrameCount()
            if frame ~= bar.frame and not run:IsPaused() and (charge == 0 or charge == full) then
                sprite:Update()
            end
            bar.frame = frame
            local position = toScreen(familiar.Position + familiar.PositionOffset)
            sprite:Render(
                position
                    + renderOffset
                    - room:GetRenderScrollOffset()
                    - run.ScreenShakeOffset
                    + offset
            )
        end,
    }
end
