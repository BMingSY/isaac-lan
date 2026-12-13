-- Repentance expires the absorbed pickup before the next co-op reward can
-- appear. Repentance+ advances the reward itself and has no advance binding.
return function(native, abyss)
    local absorptionTimeout = 4
    local pending
    local function boss()
        local info = native.api_info()
        if info.authority ~= 1 or info.ready ~= 1 then
            return
        end
        local room = Game():GetRoom()
        if room:GetType() == RoomType.ROOM_BOSS then
            return room:GetDecorationSeed()
        end
    end
    local function pickups()
        return Isaac.FindByType(EntityType.ENTITY_PICKUP, PickupVariant.PICKUP_COLLECTIBLE)
    end
    return {
        reset = function()
            pending = nil
        end,
        beforeUse = function(item)
            if not native.pickup_advance_coop_reward or item ~= abyss then
                return
            end
            pending = nil
            local room = boss()
            if not room then
                return
            end
            pending = { room = room, frame = Game():GetFrameCount(), items = {} }
            for _, entity in ipairs(pickups()) do
                local p = entity:ToPickup()
                if p.SubType > 0 and p.Timeout < 0 and p.Price == 0 then
                    pending.items[p.InitSeed] = p.SubType
                end
            end
        end,
        afterUse = function(item)
            if not pending or item ~= abyss then
                return
            end
            local used = pending
            pending = nil
            if boss() ~= used.room or Game():GetFrameCount() ~= used.frame then
                return
            end
            for _, entity in ipairs(pickups()) do
                local p = entity:ToPickup()
                if
                    p:Exists()
                    and p.Timeout == absorptionTimeout
                    and p.Price == 0
                    and used.items[p.InitSeed] == p.SubType
                    and native.pickup_advance_coop_reward(p:GetSprite())
                then
                    local nextItem =
                        Game()
                            :GetItemPool()
                            :GetCollectible(ItemPoolType.POOL_BOSS, true, p:GetDropRNG():Next())
                    p:Morph(p.Type, p.Variant, nextItem, true, true, true)
                    p.Timeout = -1
                end
            end
        end,
    }
end
