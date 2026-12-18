-- A gameplay probe at the completed simulation boundary. Exclude addresses,
-- camera, cosmetics, physical controllers, render time and local HUD state.
local function roomDigest(game, player, entities)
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
    -- Generated items can be signed IDs or unsigned pedestal subtypes.
    -- Preserve the same 32 bits in both representations.
    for i = 0, game:GetNumPlayers() - 1 do
        local p = player(i)
        chunks[#chunks + 1] = motion(p)
            .. string.pack(
                ">i4i4i4i4i4i4i4I4",
                p:GetPlayerType(),
                p:GetHearts(),
                p:GetSoulHearts(),
                p:GetNumCoins(),
                p:GetNumKeys(),
                p:GetNumBombs(),
                p:GetCollectibleCount(),
                p:GetActiveItem() & 0xffffffff
            )
    end
    local actors = {}
    for _, e in ipairs(entities()) do
        -- A removed actor can linger in the room list until the local intro ends.
        if
            e:Exists()
            and e.Type ~= EntityType.ENTITY_EFFECT
            and e.Type ~= EntityType.ENTITY_PLAYER
        then
            actors[#actors + 1] = string.pack(
                ">i4i4I4I4f",
                e.Type,
                e.Variant,
                e.SubType & 0xffffffff,
                e.InitSeed & 0xffffffff,
                e.HitPoints
            ) .. motion(e)
        end
    end
    table.sort(actors)
    return table.concat(chunks) .. table.concat(actors)
end

return function(game, player, entities, native)
    -- Every peer visits occupied rooms in first-seat order, independent of
    -- its camera. Include the seat map even when two rooms look identical.
    local positions, visited, chunks = native.rooms_positions(), {}, {}
    for slot = 0, native.max_players - 1 do
        local at = positions[tostring(slot)]
        if at then
            local key = string.pack(">i4i4", at.dimension, at.index)
            local room = ""
            if not visited[key] then
                assert(
                    native.rooms_with_player(slot, function()
                        room = roomDigest(game, player, entities)
                    end),
                    "Missing occupied room for lockstep digest"
                )
                visited[key] = true
            end
            chunks[#chunks + 1] = string.pack(">I1", slot) .. key .. string.pack(">s4", room)
        end
    end
    return table.concat(chunks)
end
