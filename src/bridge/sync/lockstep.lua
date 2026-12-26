-- A gameplay probe at the completed simulation boundary. Exclude addresses,
-- camera, cosmetics, physical controllers, render time and local HUD state.
local lastActiveSlot, lastPocketSlot = 3, 1
local function inventory(p, passive, catalog)
    local parts = {}
    for slot = 0, lastActiveSlot do
        parts[#parts + 1] = string.pack(
            ">I4i4i4",
            p:GetActiveItem(slot) & 0xffffffff,
            p:GetActiveCharge(slot),
            p:GetBatteryCharge(slot)
        )
    end
    for slot = 0, lastPocketSlot do
        parts[#parts + 1] = string.pack(
            ">I4I4I4",
            p:GetTrinket(slot) & 0xffffffff,
            p:GetCard(slot) & 0xffffffff,
            p:GetPill(slot) & 0xffffffff
        )
    end
    for _, item in ipairs(passive(p, catalog)) do
        parts[#parts + 1] = string.pack(">I4i4", item.id & 0xffffffff, item.count)
    end
    return table.concat(parts)
end
local function roomDigest(game, player, entities, native, passive, catalog, details)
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
        local items = inventory(p, passive, catalog)
        if native.player_owner then
            local code = 0
            for byte = 1, #items do
                code = (code * 31 + items:byte(byte)) & 0xffffffff
            end
            details[#details + 1] = string.format("p%d.%d=%08x", native.player_owner(p), i, code)
        end
        chunks[#chunks + 1] = motion(p)
            .. string.pack(
                ">i4i4i4i4i4i4i4s4",
                p:GetPlayerType(),
                p:GetHearts(),
                p:GetSoulHearts(),
                p:GetNumCoins(),
                p:GetNumKeys(),
                p:GetNumBombs(),
                p:GetCollectibleCount(),
                items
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

return function(game, player, entities, native, passive)
    local details, catalog = {}, {}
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
                        details[#details + 1] = string.format("room=%d/%d", at.dimension, at.index)
                        room = roomDigest(game, player, entities, native, passive, catalog, details)
                    end),
                    "Missing occupied room for lockstep digest"
                )
                visited[key] = true
            end
            chunks[#chunks + 1] = string.pack(">I1", slot) .. key .. string.pack(">s4", room)
        end
    end
    return table.concat(chunks), table.concat(details, " ")
end
