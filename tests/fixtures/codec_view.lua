-- Synthetic wire-shaped data isolates codec CPU cost from native gameplay.
return function(root)
    local types = dofile(root .. "/tests/fixtures/game_enums.lua").EntityType
    local codec = dofile(root .. "/src/bridge/sync/codec.lua")
    local fields = dofile(root .. "/src/bridge/sync/fields.lua")
    local E, S = fields.entity, fields.sprite
    local function sprite(index)
        return {
            "gfx/tears/tear.anm2",
            "RegularTear",
            index % 8,
            "",
            0,
            false,
            false,
            0.0,
            { 1.0, 1.0 },
            { 0.0, 0.0 },
            false, -- Sprite.color is included in Sprite.native.
            string.rep("\0", 48),
        }
    end
    local function entity(index)
        local value = {
            index,
            types.ENTITY_TEAR,
            0,
            0,
            1234 + index,
            { 10.5 + index, 20.25 },
            { 0.125, -0.125 },
            { 1.0, 1.0, 3.5, true, false, 0.0, 1, 5, 1.0, 4.0, 0.0 },
            { -0.1, 0.0, -30.0, 0.0, 1.0, 0 },
            sprite(index),
            0,
            0,
            0,
            0,
            { 0.0, 0.0 },
            { 1.0, 1.0 },
            { 1.0, 1.0, 1.0, 1.0, 0.0, 0.0, 0.0 },
            42,
            0,
            false,
            false,
            string.rep("\0", 16),
            false,
            false,
            0,
        }
        value[E.nativeFields], value[E.held], value[E.tether], value[E.combat] =
            false, 0, false, fields.combat.none
        return value
    end
    local function packFields(value)
        value[E.nativeFields] = codec.encode({
            value[E.common],
            value[E.typed],
            value[E.offset],
            value[E.scale],
            value[E.color],
        })
        for _, field in ipairs({ E.common, E.typed, E.offset, E.scale, E.color }) do
            value[field] = false
        end
        return value
    end

    local function inventory(itemCount)
        local items = {}
        for i = 1, itemCount do
            items[i] = { i, 1 }
        end
        local I = fields.inventory
        return {
            [I.type] = 0,
            [I.items] = items,
            [I.active] = { { 0, 0 }, { 0, 0 }, { 0, 0 }, { 0, 0 } },
            [I.hearts] = { 0, 6, 0, 6, 0, 0, 0, 0, 0 },
            [I.resources] = { 0, 0, 0, 0, 0, false, false },
            [I.trinkets] = { 0, 0 },
            [I.cards] = { 0, 0 },
            [I.pills] = { 0, 0 },
            [I.ghost] = false,
            [I.curse] = 0,
            [I.pockets] = false,
            [I.subplayer] = false,
            [I.activeData] = false,
            [I.order] = false,
            [I.smeltedTrinkets] = false,
        }
    end
    local function actor(slot, itemCount)
        local player = entity(10001 + slot)
        player[E.type], player[E.frame] = types.ENTITY_PLAYER, false
        player[E.position] = { 10.5 + slot * 10, 20.25 }
        player[E.typed] =
            { 3.5, 10, 0, 1.0, 1.0, 0.0, false, -23.0, 260.0, 0.0, 1.0, 0, true, 0, 1.0 }
        player[E.sprite][S.path], player[E.sprite][S.animation] =
            "gfx/001.000_player.anm2", "WalkDown"
        return { slot, slot + 1, player, inventory(itemCount), {}, false, false, false, {}, false }
    end
    local function room(entities)
        return {
            true,
            42,
            entities,
            {},
            "music",
            "layout",
            false,
            { 0.0, 0.0 },
            "rails",
            false,
            false,
            false,
        }
    end
    local function view(itemCount, entities)
        return {
            tick = 42,
            frame = 84,
            stage = 1,
            stageType = 0,
            connected = 3,
            locations = { { 0, 0, 84, 10.5, 20.25 }, { 1, 0, 84, 20.5, 20.25 } },
            map = {},
            actors = { actor(0, itemCount or 1) },
            slot = 1,
            room = room(entities or {}),
            sound = {},
            progress = "progress",
            epoch = 1,
            presentation = "",
            items = {},
            curses = 0,
            greed = {},
            deals = { 0.0, 0.0 },
            pills = string.rep("\0", 75),
            glitched = "",
        }
    end
    return {
        view = view,
        entity = entity,
        packFields = packFields,
        actor = actor,
        inventory = inventory,
        room = room,
    }
end
