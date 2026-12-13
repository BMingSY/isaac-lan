-- Repentance reuses a co-op pedestal. A removal timer or a Devil deal
-- price can survive the reward that owned it.
return function(deps)
    local native = deps.native
    local pending = {}
    local absorbedLifetime, replacedLifetime = 4, 2
    local devilSlot, ordinarySlot = -2, 0

    local function bossRoom()
        if not native.pickup_coop_reward_index then
            return -- Repentance+ handles refills natively.
        end
        local game = deps.game()
        local room = game:GetRoom()
        if room:GetType() == deps.boss then
            local info = native.api_info()
            if info.authority == 1 and info.ready == 1 then
                return room:GetDecorationSeed(), game:GetFrameCount()
            end
        end
    end

    local function remember(p, room, frame, deal)
        if p.SubType <= 0 or p.Timeout >= 0 or (p.Price ~= 0 and not deal) then
            return
        end
        local index = native.pickup_coop_reward_index(p:GetSprite())
        if index and (not deal or index == 0) then
            -- Morph can clear GetData() while keeping both the seed and item ID.
            pending[p.Index] = {
                room = room,
                frame = frame,
                seed = p.InitSeed,
                item = p.SubType,
                index = index,
                deal = deal,
            }
        end
    end

    local function beforeUse()
        local room, frame = bossRoom()
        if room then
            for _, entity in ipairs(deps.find(deps.pickup, deps.collectible)) do
                remember(entity:ToPickup(), room, frame)
            end
        end
    end

    local function collide(p, collider)
        if p.Variant ~= deps.collectible or p.Wait > 0 or not collider:ToPlayer() then
            return
        end
        local room, frame = bossRoom()
        if room then
            local deal = p.Price ~= 0 and p.ShopItemId == devilSlot and p.AutoUpdatePrice
            remember(p, room, frame, deal)
        end
    end

    local function update(p)
        if p.Variant ~= deps.collectible then
            return
        end
        local previous = pending[p.Index]
        if not previous then
            return
        end
        pending[p.Index] = nil
        if
            not p:Exists()
            or p.InitSeed ~= previous.seed
            or p.SubType <= 0
            or (not previous.deal and (p.Price ~= 0 or p.Timeout <= 0))
        then
            return
        end
        local room, frame = bossRoom()
        if room ~= previous.room or frame < previous.frame or frame > previous.frame + 1 then
            return
        end
        local sprite = p:GetSprite()
        -- Only the native refill proves the first purchase succeeded.
        -- Repentance+ gives the next player an ordinary, unpriced pedestal.
        if previous.deal or p.Timeout == replacedLifetime - 1 then
            if p.Wait <= 0 or native.pickup_coop_reward_index(sprite) ~= previous.index + 1 then
                return
            end
            if previous.deal and p.ShopItemId == devilSlot and p.AutoUpdatePrice then
                p.ShopItemId = ordinarySlot
                p.Price = 0
            end
            -- The pickup update has already decremented the timer once.
            if p.Price == 0 and p.Timeout == replacedLifetime - 1 then
                p.Timeout = -1
            end
        elseif
            p.Timeout == absorbedLifetime - 1
            and p.SubType == previous.item
            and native.pickup_advance_coop_reward(sprite, previous.index)
        then
            local pool = deps.game():GetItemPool()
            local item = pool:GetCollectible(deps.pool, true, p:GetDropRNG():Next())
            p:Morph(p.Type, p.Variant, item, true, true, true)
            p.Timeout = -1
        end
    end

    return {
        beforeUse = beforeUse,
        collide = collide,
        update = update,
        reset = function()
            pending = {}
        end,
    }
end
