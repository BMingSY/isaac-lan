return function(native, game, types, rooms, variants)
    local dismantleLifetime = 2
    local contacts = {}
    local function expire(frame)
        for seed, contact in pairs(contacts) do
            if frame < contact.frame or frame > contact.frame + 1 then
                contacts[seed] = nil
            end
        end
    end
    return {
        reset = function()
            contacts = {}
        end,
        collide = function(pickup, collider)
            if
                pickup.Variant ~= variants.PICKUP_COLLECTIBLE
                or pickup.SubType <= 0
                or pickup.Wait > 0
                or pickup.Timeout >= 0
                or pickup.Price ~= 0
            then
                return
            end
            local player = collider:ToPlayer()
            if not player or player:GetPlayerType() ~= types.PLAYER_CAIN_B then
                return
            end
            local info = native.api_info()
            local run = game()
            local room = run:GetRoom()
            if info.authority == 1 and info.ready == 1 and room:GetType() == rooms.ROOM_BOSS then
                local frame = run:GetFrameCount()
                expire(frame)
                contacts[pickup.InitSeed] = { frame = frame, room = room:GetDecorationSeed() }
            end
        end,
        update = function(pickup)
            if
                pickup.Variant ~= variants.PICKUP_COLLECTIBLE
                or not contacts[pickup.InitSeed]
                or pickup.SubType <= 0
                or pickup.Wait <= 0
                or pickup.Timeout < 0
                or pickup.Timeout > dismantleLifetime
            then
                return
            end
            local run = game()
            expire(run:GetFrameCount())
            local contact = contacts[pickup.InitSeed]
            if contact and contact.room == run:GetRoom():GetDecorationSeed() then
                -- The refill preserves the pickup seed and drops its Lua data.
                -- Cain's two-frame timeout still belongs to the dismantled item.
                pickup.Timeout = -1
                contacts[pickup.InitSeed] = nil
            end
        end,
    }
end
