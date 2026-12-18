-- A gameplay probe at the completed simulation boundary. Exclude addresses,
-- camera, cosmetics, physical controllers, render time and local HUD state.
return function(game, player, entities)
    local level = game:GetLevel()
    local chunks = {
        string.pack(
            ">i4i4i4i4i4",
            level:GetStage(),
            level:GetStageType(),
            level:GetCurrentRoomIndex(),
            game:GetRoom():GetFrameCount(),
            game:GetNumPlayers()
        ),
    }
    local function motion(e)
        local p, v = e.Position, e.Velocity
        return string.pack(">ffff", p.X, p.Y, v.X, v.Y)
    end
    for i = 0, game:GetNumPlayers() - 1 do
        local p = player(i)
        chunks[#chunks + 1] = motion(p)
            .. string.pack(
                ">i4i4i4i4i4i4i4i4",
                p:GetPlayerType(),
                p:GetHearts(),
                p:GetSoulHearts(),
                p:GetNumCoins(),
                p:GetNumKeys(),
                p:GetNumBombs(),
                p:GetCollectibleCount(),
                p:GetActiveItem()
            )
    end
    local actors = {}
    for _, e in ipairs(entities()) do
        if e.Type ~= EntityType.ENTITY_EFFECT and e.Type ~= EntityType.ENTITY_PLAYER then
            actors[#actors + 1] = string.pack(
                ">i4i4i4I4f",
                e.Type,
                e.Variant,
                e.SubType,
                e.InitSeed & 0xffffffff,
                e.HitPoints
            ) .. motion(e)
        end
    end
    table.sort(actors)
    return table.concat(chunks) .. table.concat(actors)
end
