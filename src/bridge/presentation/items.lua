-- Keep trigger de-duplication separate from the complete authority-owned pose.
-- Native overlays have multiple image layers, not just a Show(id) event.
return function(native, sample, captureSprite, applySprite)
    -- One complete owner-scoped event. Never select a suffix of a batch:
    -- the native renderer advances a cumulative serial on successful replay.
    local eventHeader = ">BI4I4I4BBB"
    local idBytes = string.packsize(eventHeader .. "I4I4")
    local overlay, item, previewTicks = 1, 2, 3
    local function trigger(bytes, slot, tick, epoch)
        if #bytes ~= idBytes and #bytes ~= idBytes + 1 then
            return
        end
        local count, _, issued, floor, owner, _, kind = string.unpack(eventHeader, bytes)
        if
            count == 1
            and owner == slot
            and floor == epoch
            and issued <= tick
            and tick - issued <= previewTicks
            and (kind == overlay and #bytes == idBytes + 1 or kind == item and #bytes == idBytes)
        then
            return issued, kind
        end
    end
    return {
        preview = function(slot, tick, epoch)
            local bytes = native.item_presentation_events(slot)
            if trigger(bytes, slot, tick, epoch) then
                return bytes
            end
        end,
        playPreview = function(bytes, context, tick)
            local issued, kind = trigger(bytes, context.slot, tick, context.epoch)
            if issued and issued > context.tick then
                assert(native.item_presentation_events(bytes))
                if kind == overlay then
                    context.overlay = issued
                end
            end
        end,
        capture = function(slot)
            local sprite = sample()
            local mega = native.item_presentation_sprite(slot, sprite, 1)
            local book = native.item_presentation_sprite(slot, sprite, 0)
            local scene = native.home_scene_sprite(sprite)
            return {
                native.item_presentation_events(slot),
                mega and captureSprite(mega) or false,
                book and captureSprite(book) or false,
                native.item_presentation_pose(slot),
                native.home_scene_pose(),
                scene and captureSprite(scene) or false,
            }
        end,
        apply = function(slot, value, keepOverlay)
            assert(native.item_presentation_events(value[1]))
            if not keepOverlay then
                assert(native.item_presentation_pose(slot, value[4]))
            end
            assert(native.home_scene_pose(value[5]))
            for part = 0, 1 do
                local visual = value[part == 0 and 3 or 2]
                if visual and not keepOverlay then
                    applySprite(
                        assert(native.item_presentation_sprite(slot, sample(), part)),
                        visual
                    )
                end
            end
            if value[6] then
                applySprite(assert(native.home_scene_sprite(sample())), value[6])
            end
        end,
    }
end
