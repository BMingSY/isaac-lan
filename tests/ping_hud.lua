local root = assert(arg[1])
local draws, reads = {}, 0
local width, height = 480, 270
KColor = function(r, g, b, a)
    return { r, g, b, a }
end
Isaac = {
    GetScreenWidth = function()
        return width
    end,
    GetScreenHeight = function()
        return height
    end,
}
local font = {
    GetStringWidthUTF8 = function(_, text)
        return utf8.len(text) * 6
    end,
    DrawStringScaledUTF8 = function(_, text, x, y, sx, sy, color)
        draws[#draws + 1] = { text = text, x = x, y = y, width = utf8.len(text) * 6 * sx }
        assert(sx == 0.6 and sy == 0.6 and color[1] == 1 and color[4] == 1)
    end,
}
local huds = {
    ["0"] = { x = 100, y = 20 },
    ["1"] = { x = 340, y = 25 },
    ["2"] = { x = 110, y = 230 },
    ["3"] = { x = 350, y = 235 },
}
local replace
local render = dofile(root .. "/src/bridge/presentation/ping.lua")(
    {
        presentation_player_huds = function()
            reads = reads + 1
            return huds
        end,
    },
    dofile(root .. "/tests/fixtures/net_phases.lua"),
    function(...)
        return replace and replace(...)
    end
)
local status = {
    prepared = true,
    phase = 3,
    players = 4,
    connected = 15,
    network1 = 35,
    network2 = 150,
    network3 = 280,
    sync1 = 70,
    sync2 = 230,
    sync3 = 360,
}
local held = false
local locale = dofile(root .. "/src/bridge/presentation/menu_locale.lua")
ButtonAction = { ACTION_MAP = 13 }
Input = {
    IsActionPressed = function(action, device)
        assert(action == ButtonAction.ACTION_MAP and device == 0)
        return held
    end,
}
local function draw(language)
    draws = {}
    render(status, font, locale(false, language or "zh"))
end
-- Each guest's measured value follows that controller's native HUD anchor.
draw()
assert(#draws == 3)
for i, slot in ipairs({ "1", "2", "3" }) do
    assert(draws[i].text == status["network" .. slot] .. " ms")
    assert(draws[i].x == huds[slot].x + 12 and draws[i].y == huds[slot].y - 17)
end
-- Claim just guest 2; the rest keep their normal label, coordinates and order.
local called = {}
replace = function(owner, x, y, scale, network, sync)
    local hud = huds[tostring(owner - 1)]
    assert(x == hud.x + 12 and y == hud.y - 17 and scale == 0.6)
    assert(network == status["network" .. (owner - 1)] and sync == status["sync" .. (owner - 1)])
    called[#called + 1] = owner
    return owner == 2
end
draw()
assert(table.concat(called, ",") == "2,3,4")
assert(
    #draws == 2 and draws[1].text:find("150 ms", 1, true) and draws[2].text:find("280 ms", 1, true)
)
replace = nil
status.players, status.connected = 2, 3
held = true
draw("en")
assert(draws[1].text == "Ping 35 ms / Sync 70 ms")
for _, ping in ipairs({ 0, 99, 100, 199, 200, 12345 }) do
    status.network1 = ping
    draw()
    assert(#draws == 1 and draws[1].text == "Ping " .. ping .. " ms / 同步 70 ms")
end
for _, ping in ipairs({ -1, -10 }) do
    status.network1 = ping
    draw()
    assert(draws[1].text == "Ping — / 同步 70 ms")
end
status.network1, status.sync1 = nil, -1
status.ping1 = 50 -- Prediction's retained RTT must not masquerade as a fresh reading.
draw()
assert(draws[1].text == "Ping — / 同步 —")
status.network1, status.sync1 = 50, nil
draw()
assert(draws[1].text == "Ping 50 ms / 同步 —")
-- Local-view reordering and room/floor changes provide fresh native anchors.
huds["1"] = { x = 140.5, y = 20.5 }
draw()
assert(draws[1].x == 152 and draws[1].y == 3)
width, height = 640, 360
huds["1"] = { x = 639, y = 2 }
status.network1, status.sync1 = 65534, 65534
draw()
assert(draws[1].x + draws[1].width < width and draws[1].y == 1)
held = false
draw()
assert(draws[1].text == "65534 ms" and draws[1].x + draws[1].width < width)
status.network1 = -1
draw()
assert(draws[1].text == "—")
status.connected = 1
draw()
assert(#draws == 0)
status.connected, huds["1"] = 3, nil
draw()
assert(#draws == 0)
local before = reads
status.prepared = false
draw()
assert(#draws == 0 and reads == before)
status.prepared, status.phase = true, 2
draw()
assert(#draws == 0 and reads == before)
print("PASS dual network/sync HUD, independent unknown values, anchors, resizing and cleanup")
