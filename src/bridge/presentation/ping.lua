-- Follow native heart HUD anchors, whose order is local-view dependent.
return function(native, Phase, replace)
    local white = KColor(1, 1, 1, 1)
    local function measured(value)
        return value and value >= 0 and value .. " ms" or "—"
    end
    return function(status, font, text)
        if not status.prepared or status.phase ~= Phase.running then
            return
        end
        -- The native map action follows the local keyboard or gamepad on either peer.
        local details = Input.IsActionPressed(ButtonAction.ACTION_MAP, 0)
        local huds = native.presentation_player_huds()
        local width, height = Isaac.GetScreenWidth(), Isaac.GetScreenHeight()
        for slot = 1, (status.players or 1) - 1 do
            local hud = huds[tostring(slot)]
            if hud and ((status.connected or 0) & (1 << slot)) ~= 0 then
                local network, sync = status["network" .. slot], status["sync" .. slot]
                local label = measured(network)
                if details then
                    label = "Ping " .. label .. " / " .. text("同步") .. " " .. measured(sync)
                end
                local textWidth = font:GetStringWidthUTF8(label) * 0.6
                local x = math.floor(math.max(1, math.min(width - textWidth - 1, hud.x + 12)))
                local y = math.floor(math.max(1, math.min(height - 9, hud.y - 13)))
                if not replace or not replace(slot + 1, x, y, 0.6, network, sync) then
                    font:DrawStringScaledUTF8(label, x, y, 0.6, 0.6, white, 0, false)
                end
            end
        end
    end
end
