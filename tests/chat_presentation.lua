local root = assert(arg[1])
local party = dofile(root .. "/src/bridge/core/party.lua")
local factory = dofile(root .. "/src/bridge/presentation/chat.lua")
local layout = dofile(root .. "/src/bridge/presentation/chat_layout.lua")
local fonts = dofile(root .. "/src/bridge/presentation/fonts.lua")
local resources = dofile(root .. "/tests/fixtures/presentation_assets.lua")(arg[2] == "vanilla")
local commands = dofile(root .. "/src/bridge/api/chat_commands.lua")(2048)
local completion = dofile(root .. "/src/bridge/presentation/chat_completion.lua")
local roomDefinitions = dofile(root .. "/src/bridge/core/room_types.lua")
local draws, loads, missing = {}, {}, false
local texts, availability, controlsPolled, sceneReady = {}, {}, 0, false
local mouse = { x = -1000, y = -1000, down = false }
local copied, copySucceeds = {}, true
local restartChord, emoteEnabled, modal = false, false, false
local acceptedInputs, confirmInput = 0, false
local screenWidth, screenHeight = 640, 360
local mirror = false
function Game()
    return {
        GetRoom = function()
            return {
                IsMirrorWorld = function()
                    return mirror
                end,
            }
        end,
    }
end
function Vector(x, y)
    return { X = x, Y = y }
end
function Color(r, g, b, a)
    return { R = r, G = g, B = b, A = a }
end
KColor = Color
function Sprite()
    return {
        Load = function(self, path)
            loads[path] = (loads[path] or 0) + 1
            if missing and path == "custom.anm2" then
                error("missing cached image")
            end
            self.path = path
        end,
        SetFrame = function() end,
        IsLoaded = function(self)
            return self.path ~= nil
        end,
        Render = function(self, position, topLeft, bottomRight)
            draws[#draws + 1] = {
                path = self.path,
                color = self.Color,
                scale = self.Scale,
                position = position,
                topLeft = topLeft,
                bottomRight = bottomRight,
            }
        end,
    }
end
function Font()
    return {
        Load = function(_, path)
            assert(path == resources.fonts.small.path)
        end,
        IsLoaded = function()
            return true
        end,
        GetStringWidthUTF8 = function(_, value)
            return (utf8.len(value) or 0) * 5
        end,
        DrawStringScaledUTF8 = function(_, value, x, y, _, _, color)
            texts[#texts + 1] = { text = value, color = color, x = x, y = y }
        end,
    }
end
Isaac = {
    GetScreenWidth = function()
        return screenWidth
    end,
    GetScreenHeight = function()
        return screenHeight
    end,
    GetPlayer = function(index)
        return { Position = Vector(140 + index * 100, 150) }
    end,
    WorldToScreen = function(position)
        return position
    end,
}
local function create(image, opacity, options, messages, service)
    local input = { open = true, text = "", cursor = 0, anchor = 0, composition = "", scroll = 0 }
    local bubbles = {}
    for _, message in ipairs(messages or {}) do
        if message.bubble then
            bubbles[message.owner] = message
        end
    end
    local ui = factory({
        font = function()
            return fonts(resources.fonts)("small")
        end,
        game = Game,
        native = {
            chat_style = {
                opacity = opacity or 70,
                background = 0x231b18,
                border = 0x79604c,
                text = 0xe8dfcb,
                image = image or "",
                image_width = 420,
                image_height = 192,
            },
            chat_ui_caret = function() end,
            chat_ui_pointer = function()
                return mouse
            end,
            chat_ui_copy = function(value)
                copied[#copied + 1] = value
                return copySucceeds
            end,
            chat_ui_reset = function() end,
            chat_ui_accept = function()
                acceptedInputs = acceptedInputs + 1
            end,
            chat_ui_text = function(value)
                input.text, input.cursor, input.anchor = value, #value, #value
            end,
            chat_ui_available = function(value)
                availability[#availability + 1] = value
                if not value then
                    input.open = false
                end
            end,
            chat_ui_state = function()
                return input
            end,
            chat_controls = function()
                controlsPolled = controlsPolled + 1
                return { restart = restartChord, confirm = confirmInput }
            end,
            chat_ui_open = function(value)
                input.open = value
            end,
            chat_ui_modal = function(value)
                modal = value
            end,
            emote_poll = not (options and options.noEmotes) and function(_, enabled)
                emoteEnabled = enabled
                return { open = false, selected = 0 }
            end,
            api_info = function()
                return { ready = sceneReady and 1 or 0 }
            end,
            rooms_positions = function()
                local positions = {}
                for owner = 0, 3 do
                    positions[tostring(owner)] = { index = 84, dimension = 0 }
                end
                return positions
            end,
            api_actors = function()
                local actors = {}
                for owner = 0, 3 do
                    actors[#actors + 1] = { index = owner, owner = owner + 1, role = 1 }
                end
                return actors
            end,
            api_with_local_view = function(callback)
                callback()
            end,
        },
        chat = service
            or {
                revision = 1,
                messages = messages or { { kind = "team", owner = 0, text = "你好", time = 0 } },
                bubbles = bubbles,
                emotes = {},
            },
        phase = { lobby = 2, running = 3, waiting = 9 },
        clock = function()
            return 1000
        end,
        limits = { characters = 60, commandBytes = 2048 },
        options = options or { FoundHUD = false, ExtraHUDStyle = 0, HUDOffset = 0 },
        completion = completion(roomDefinitions, 2048, commands, party),
    }, layout)
    ui.input = input
    return ui
end
local ui = create()
ui.render({ phase = 2 })
assert(loads["custom.anm2"] == nil, "Solid default loaded a background image")
assert(draws[5].path == "gfx/ui/bossoverlay_whiteout.anm2" and draws[5].color.A == 0.7)
draws = {}
ui.input.open = false
ui.render({ phase = 2 })
assert(draws[5].color.A == 0.7, "Recent messages lost their translucent solid background")
draws = {}
ui = create("custom.anm2", 45)
ui.render({ phase = 2 })
assert(draws[1].path == "custom.anm2" and draws[1].color.A == 0.45)
assert(
    draws[1].color.R == 1 and draws[1].scale.X * 420 >= 210,
    "Image was tinted or incorrectly fitted"
)
local expanded = draws[1]
ui.render({ phase = 2 })
assert(loads["custom.anm2"] == 1, "Image was reloaded every frame")
draws = {}
ui.input.open = false
ui.render({ phase = 2 })
assert(draws[1].path == "custom.anm2", "Recent messages lost their image background")
local collapsed = draws[1]
assert(
    collapsed.scale.X == expanded.scale.X and collapsed.scale.Y == expanded.scale.Y,
    "Collapsing chat squeezed the whole image instead of cropping it"
)
assert(
    collapsed.position.X == expanded.position.X and collapsed.position.Y == expanded.position.Y,
    "Collapsing chat moved the background image"
)
assert(expanded.topLeft.Y == 0 and collapsed.topLeft.Y > 0, "Upper image was not cropped")
assert(collapsed.bottomRight.Y == 0, "Collapsing chat cropped the bottom of the image")
assert(
    math.abs((192 - collapsed.topLeft.Y) * collapsed.scale.Y - 31) < 0.001,
    "Crop did not leave the single recent line and its padding"
)
local recent = {
    { kind = "team", owner = 0, text = "one", time = 0 },
    { kind = "team", owner = 1, text = "two", time = 0 },
    { kind = "team", owner = 2, text = "three", time = 0 },
}
ui, draws = create("custom.anm2", 45, nil, recent), {}
ui.input.open = false
ui.render({ phase = 2 })
assert(draws[1].scale.Y == collapsed.scale.Y and draws[1].topLeft.Y < collapsed.topLeft.Y)
-- Expired rows change only the crop; the surviving row also fades the background.
recent[1].time, recent[2].time, recent[3].time = -6000, -6000, -4500
draws = {}
ui.render({ phase = 2 })
assert(draws[1].topLeft.Y == collapsed.topLeft.Y and draws[1].scale.Y == expanded.scale.Y)
assert(draws[1].color.A > 0 and draws[1].color.A < expanded.color.A)
ui.input.open, draws = true, {}
ui.render({ phase = 2 })
assert(draws[1].topLeft.Y == 0 and draws[1].scale.Y == expanded.scale.Y)
local beforeDrag = draws[1]
mouse = { x = beforeDrag.position.X + 30, y = beforeDrag.position.Y + 20, down = true }
ui.render({ phase = 2 })
mouse.x, mouse.y, draws = mouse.x + 40, mouse.y - 20, {}
ui.render({ phase = 2 })
local moved = draws[1]
assert(
    moved.position.X == beforeDrag.position.X + 40
        and moved.position.Y == beforeDrag.position.Y - 20
)
mouse.down, ui.input.open, draws = false, false, {}
ui.render({ phase = 2 })
assert(draws[1].position.Y == moved.position.Y and draws[1].topLeft.Y == collapsed.topLeft.Y)
screenWidth, screenHeight, draws = 480, 270, {}
ui.render({ phase = 2 })
local resizedImage = draws[1]
ui.input.open, draws = true, {}
ui.render({ phase = 2 })
assert(resizedImage.scale.X == draws[1].scale.X and resizedImage.scale.Y == draws[1].scale.Y)
assert(resizedImage.position.Y == draws[1].position.Y and draws[1].topLeft.Y == 0)
ui.input.open, recent[3].time, draws = false, -6000, {}
ui.render({ phase = 2 })
assert(#draws == 0, "Expired messages left an image panel behind")
screenWidth, screenHeight = 640, 360
missing, draws = true, {}
create("custom.anm2", 45).render({ phase = 2 })
assert(#draws > 0)
assert(draws[5].color.A == 0.45, "Image fallback lost configured opacity")
for _, draw in ipairs(draws) do
    assert(draw.path ~= "custom.anm2", "Failed image was rendered instead of the fallback")
end
missing, draws = false, {}
local options = { FoundHUD = true, ExtraHUDStyle = 1, HUDOffset = 1 }
local status = { phase = 3, prepared = true }
ui = create(nil, nil, options)
ui.render(status)
local initial = draws[5].position
assert(initial.X >= 96, "Chat overlaps the stat HUD at maximum HUD offset")
assert(initial.X + draws[5].scale.X * 480 <= screenWidth - 84)
mouse = { x = initial.X + 30, y = initial.Y + 20, down = true }
ui.render(status)
mouse.x, mouse.y = mouse.x + 80, mouse.y - 20
draws = {}
ui.render(status)
assert(
    draws[5].position.X == initial.X + 80 and draws[5].position.Y == initial.Y - 20,
    "Dragging the history did not move the panel"
)
mouse.down, draws = false, {}
ui.input.open = false
ui.render(status)
assert(draws[5].position.X == initial.X + 80, "Closing input lost the chosen position")
ui.input.open, draws = true, {}
ui.render(status)
assert(draws[5].position.Y == initial.Y - 20, "Reopening input lost the chosen position")
-- A manual position can cross both HUD columns and the top/bottom HUD margins.
mouse = { x = initial.X + 110, y = initial.Y, down = true }
ui.render(status)
mouse.x, mouse.y, draws = -1000, -1000, {}
ui.render(status)
assert(draws[5].position.X == 0 and draws[5].position.Y == 0, "HUD blocked a drag to the edge")
mouse.down, draws = false, {}
ui.render(status)
for _, enabled in ipairs({ false, true }) do
    options.FoundHUD, options.ExtraHUDStyle, options.HUDOffset =
        enabled, enabled and 1 or 0, enabled and 1 or 0
    draws = {}
    ui.render(status)
    assert(draws[5].position.X == 0 and draws[5].position.Y == 0, "HUD moved a manual position")
end
ui.input.open, draws = false, {}
ui.render(status)
ui.input.open, draws = true, {}
ui.render(status)
assert(draws[5].position.X == 0 and draws[5].position.Y == 0)
mouse = { x = 30, y = 20, down = true }
ui.render(status)
mouse.x, mouse.y, draws = 1000, 1000, {}
ui.render(status)
assert(draws[5].position.X + draws[5].scale.X * 480 == screenWidth)
assert(draws[5].position.Y + draws[5].scale.Y * 270 == screenHeight)
mouse.down = false
screenWidth, screenHeight, draws = 480, 270, {}
ui.render(status)
local resized = draws[5]
assert(
    resized.position.X >= 0 and resized.position.X + resized.scale.X * 480 <= 480,
    "Resized panel left the screen horizontally"
)
assert(
    resized.position.Y >= 0 and resized.position.Y + resized.scale.Y * 270 <= 270,
    "Resized panel left the screen"
)
mouse = {
    x = resized.position.X + 30,
    y = resized.position.Y + resized.scale.Y * 270 - 10,
    down = true,
}
ui.render(status)
mouse.x, draws = mouse.x - 70, {}
ui.render(status)
assert(draws[5].position.X == resized.position.X, "Clicking the input line started a drag")
-- Enter and controller confirmation use the real service without accepting an empty draft.
local service = dofile(root .. "/src/bridge/runtime/chat.lua")({
    party = party,
    limits = { characters = 60, commandBytes = 2048, history = 200, dice = 999 },
    commands = commands,
    nonce = function()
        return string.rep("0", 32)
    end,
    info = function()
        return { slot = 0, hosting = 1, players = 1, connected = 1 }
    end,
    clock = function()
        return 1000
    end,
    send = function()
        error("Empty input reached the network")
    end,
}, dofile(root .. "/src/bridge/runtime/chat_wire.lua"))
ui = create(nil, nil, nil, nil, service)
for _, text in ipairs({ "", "   ", "\t" }) do
    for _, keyboard in ipairs({ true, false }) do
        ui.input.text, ui.input.cursor, ui.input.anchor = text, #text, 0
        ui.input.submit, confirmInput, ui.scroll = keyboard, not keyboard, 2
        ui.step({ phase = 2 })
        assert(ui.input.open and ui.input.text == text and ui.input.cursor == #text)
        assert(ui.input.anchor == 0 and ui.scroll == 2 and acceptedInputs == 0)
        assert(#service.messages == 0 and service.revision == 0 and next(service.bubbles) == nil)
    end
end
confirmInput = false
-- Only LAN lobby/game/waiting may capture input or draw the chat interface.
ui = create()
for _, phase in ipairs({ 2, 3, 9 }) do
    ui.step({ phase = phase })
    assert(availability[#availability], "LAN chat did not enable input")
end
local polled = controlsPolled
for _, phase in ipairs({ 0, 1, 4, 5, 6, 7, 8 }) do
    draws, texts = {}, {}
    ui.step({ phase = phase })
    ui.render({ phase = phase })
    assert(not availability[#availability] and not ui.input.open, "Offline chat retained input")
    assert(controlsPolled == polled, "Offline chat polled chat controls")
    assert(#draws == 0 and #texts == 0, "Offline chat was rendered")
end
screenWidth, screenHeight, texts, draws = 640, 360, {}, {}
local messages = {}
for owner = 0, 3 do
    messages[#messages + 1] = {
        kind = "team",
        owner = owner,
        text = "发言" .. owner + 1,
        time = 0,
        bubble = true,
    }
end
messages[#messages + 1] = {
    kind = "system",
    owner = 0,
    text = "/c g c333",
    time = 0,
    command = true,
}
messages[#messages + 1] = {
    kind = "system",
    owner = 0,
    text = "1P 掷骰：D6 = 4",
    time = 0,
    bubble = true,
}
sceneReady = true
ui = create(nil, nil, nil, messages)
ui.render({ phase = 3, prepared = true, slot = 0, connected = 15 })
local function drawn(value)
    for _, item in ipairs(texts) do
        if item.text == value then
            return item.color
        end
    end
    error("Missing rendered text: " .. value)
end
local function colorKey(color)
    return color.R .. ":" .. color.G .. ":" .. color.B
end
local colors, bubbleColors = {}, {}
for owner = 0, 3 do
    local color = drawn(owner + 1 .. "P：发言" .. owner + 1)
    local key = colorKey(color)
    assert(not colors[key], "Players share a chat text color")
    assert(math.max(color.R, color.G, color.B) > 0.8, "Chat text is too dark for its panel")
    colors[key] = true
    local bubble = drawn(owner == 0 and "1P 掷骰：D6 = 4" or "发言" .. owner + 1)
    key = colorKey(bubble)
    assert(not bubbleColors[key], "Players share a bubble text color")
    assert(
        math.max(bubble.R, bubble.G, bubble.B) < 0.5,
        "Bubble text is too light for its background"
    )
    bubbleColors[key] = true
end
local commandColor = drawn("system: /c g c333")
assert(
    commandColor.R == 0xe8 / 255 and commandColor.G == 0xdf / 255 and commandColor.B == 0xcb / 255
)
local diceRows = {}
for _, item in ipairs(texts) do
    if item.text == "1P 掷骰：D6 = 4" then
        diceRows[#diceRows + 1] = item.color
    end
end
assert(
    #diceRows == 2 and colorKey(diceRows[2]) == colorKey(drawn("1P：发言1")),
    "Dice history lost its owner color"
)
for _, reflected in ipairs({ false, true, false }) do
    mirror, draws = reflected, {}
    local bubbleUI = create(nil, nil, nil, {
        { kind = "team", owner = 0, text = "镜子", time = 0, bubble = true },
    })
    bubbleUI.input.open = false
    bubbleUI.render({ phase = 3, prepared = true, slot = 0, connected = 1 })
    local bubbleX
    for _, draw in ipairs(draws) do
        if draw.path == "gfx/OnlineEmotes.anm2" then
            bubbleX = draw.position.X
        end
    end
    assert(bubbleX == (reflected and 500 or 140), "Chat bubble detached from its mirrored actor")
end
sceneReady, texts = false, {}
ui = create("custom.anm2", 70, nil, messages)
ui.render({ phase = 2 })
local customRows = {}
for _, item in ipairs(texts) do
    if item.text == "1P：发言1" then
        customRows[#customRows + 1] = item
    end
end
assert(#customRows == 2, "Custom background text has no contrast shadow")
local shadow, label = customRows[1], customRows[2]
assert(shadow.x == label.x + 1 and shadow.y == label.y + 1)
assert(
    shadow.color.R < label.color.R
        and shadow.color.G < label.color.G
        and shadow.color.B < label.color.B
)
-- Copy is a release action on one button per message, including wrapped history.
mouse, texts, draws = { x = -1000, y = -1000, down = false }, {}, {}
local long = string.rep("完整中文消息", 8)
messages = {
    { kind = "team", owner = 1, text = long, time = 0 },
    { kind = "system", owner = 0, text = "/c g c333", command = true, time = 0 },
}
ui = create(nil, nil, nil, messages)
ui.input.text, ui.input.cursor, ui.input.anchor = "保留草稿", #"保留草稿", 0
ui.render({ phase = 2 })
local bounds = layout.panel(screenWidth, screenHeight, {}, nil)
local buttonX, commandY = bounds.x + bounds.width - 10, bounds.bottom - 24 - layout.lineHeight
local function pointer(x, y, down)
    mouse, draws, texts = { x = x, y = y, down = down }, {}, {}
    ui.render({ phase = 2 })
end
local function click(y)
    pointer(buttonX, y + 5, true)
    pointer(buttonX, y + 5, false)
end
local lineY = commandY - layout.lineHeight
click(lineY - layout.lineHeight)
assert(#copied == 0, "Every wrapped line received its own copy button")
pointer(buttonX, lineY + 5, true)
pointer(buttonX, lineY + 5, true)
assert(#copied == 0, "Holding a button repeatedly copied text")
pointer(buttonX, lineY + 5, false)
assert(#copied == 1 and copied[1] == long, "Copy lost hidden text or added a player prefix")
assert(draws[5].position.X == bounds.x and draws[5].position.Y == bounds.y, "Copy started a drag")
assert(ui.input.text == "保留草稿" and ui.input.anchor == 0, "Copy changed the draft selection")
click(commandY)
assert(#copied == 2 and copied[2] == "/c g c333", "Copied command contains the system label")
pointer(buttonX, lineY + 5, true)
pointer(buttonX, commandY + 5, false)
assert(#copied == 2, "Releasing over another message copied the wrong message")
pointer(buttonX, commandY + 5, true)
pointer(bounds.x + 20, commandY + 5, false)
assert(#copied == 2, "Releasing outside the button copied text")
pointer(bounds.x + 30, bounds.y + 10, true)
pointer(buttonX, commandY + 5, false)
assert(#copied == 2, "Ending a drag over copy copied a message")
-- Only part of this message is visible; scrolling must still copy its full original text.
local previousUI, largeOutput = ui, string.rep("中文记录", 70)
ui = create(nil, nil, nil, {
    { kind = "system", owner = 0, text = largeOutput, time = 0 },
    { kind = "system", owner = 0, text = "last output", time = 0 },
})
ui.scroll = 2
click(commandY)
assert(#copied == 3 and copied[3] == largeOutput)
ui = previousUI
pointer(buttonX, commandY + 5, true)
ui.input.open = false
pointer(buttonX, commandY + 5, false)
assert(#copied == 3, "Closing input retained a pending copy")
ui.input.open = true
ui.scroll = 0
copySucceeds = false
click(commandY)
assert(#copied == 4 and ui.input.text == "保留草稿", "Clipboard failure changed the editor")
copySucceeds = true
pointer(buttonX, commandY + 5, true)
ui.reset()
ui.input = { open = true, text = "", cursor = 0, anchor = 0, composition = "" }
pointer(buttonX, commandY + 5, false)
assert(#copied == 4, "Session reset retained a pending copy")
ui.input.open = false
click(commandY)
assert(#copied == 4, "Collapsed history exposed a copy action")
-- The full restart chord dismisses local overlays while retaining the draft.
restartChord = true
ui.input.open, ui.input.text, ui.wheel = true, "保留草稿", true
ui.step({ phase = 3, prepared = true })
assert(not ui.input.open and not ui.wheel and not modal and not emoteEnabled)
assert(ui.input.text == "保留草稿")
restartChord = false
-- Suggestions share the input panel without sending commands, dragging it or
-- stealing message-copy clicks. The native editor still owns history and IME.
local submissions = {}
ui = create(nil, nil, nil, {}, {
    revision = 0,
    messages = {},
    emotes = {},
    submit = function(value)
        submissions[#submissions + 1] = value
        return true
    end,
})
local function typeText(value)
    ui.input.text, ui.input.cursor, ui.input.anchor = value, #value, #value
end
local function tab()
    ui.input.complete = true
    ui.step({ phase = 2 })
    ui.input.complete = false
end
local function drawHints()
    texts = {}
    ui.render({ phase = 2 })
    return texts
end
local function textStarting(prefix)
    for _, value in ipairs(texts) do
        if value.text:sub(1, #prefix) == prefix then
            return value
        end
    end
end
typeText("/")
drawHints()
assert(textStarting("/help") and textStarting("Tab 补全"))
assert(not textStarting("/opacity"), "Suggestion list exceeded its visible row limit")
assert(ui.input.text == "/" and #submissions == 0, "Preview changed or submitted the draft")
tab()
assert(ui.input.text == "/help ")
drawHints()
tab()
assert(ui.input.text == "/c ", "Tab did not cycle the original prefix")
drawHints()
for _ = 1, 5 do
    tab()
    drawHints()
end
assert(textStarting("/e"), "Active suggestion scrolled outside the visible list")
-- Typing and recalling history replace the previous cycle context.
typeText("/c ")
drawHints()
local give = assert(textStarting("giveitem"), "Native command suggestions were not rendered")
local hintX, hintY = give.x + 3, give.y + 4
local beforeCopy = #copied
mouse = { x = hintX, y = hintY, down = true }
drawHints()
mouse.down = false
drawHints()
assert(ui.input.text == "/c giveitem ", "Click did not fill the chosen suggestion")
assert(#copied == beforeCopy and #submissions == 0, "Suggestion click copied or executed content")
drawHints()
assert(textStarting("/c giveitem <道具ID>"), "Completed command lost its parameter hint")
typeText("/c giveitem c333")
tab()
assert(ui.input.text == "/c giveitem c333", "Tab replaced a native argument")
typeText("/tp bo")
ui.input.composing, ui.input.composition = true, "中"
drawHints()
assert(not textStarting("boss") and not textStarting("Tab 补全"))
tab()
assert(ui.input.text == "/tp bo", "Completion interrupted IME")
ui.input.composing, ui.input.composition = false, ""
ui.input.anchor = 0
tab()
assert(ui.input.text == "/tp bo", "Completion replaced selected text")
ui.input.anchor = ui.input.cursor
tab()
assert(ui.input.text == "/tp boss ")
ui.input.open = false
drawHints()
assert(not textStarting("Tab 补全"), "Closed input retained hints")
ui.input.open = true
typeText("/op")
drawHints()
local option = assert(textStarting("/opacity"))
mouse = { x = option.x + 3, y = option.y + 4, down = true }
drawHints()
typeText("/feedback")
mouse.down = false
drawHints()
assert(ui.input.text == "/feedback", "A stale mouse press rewrote edited input")
local editor = ui.input
ui.reset()
ui.input = editor
typeText("/c g")
ui.input.open = true
tab()
assert(ui.input.text == "/c g ", "Reset retained an old completion cycle")
assert(#submissions == 0)
print(
    "PASS chat appearance, private history, LAN input, HUD dragging, message copy and completion UI"
)

texts, draws, sceneReady = {}, {}, true
local beforeOnlineLoads = loads["gfx/OnlineEmotes.anm2"] or 0
local withoutEmotes = create(
    nil,
    75,
    { noEmotes = true, FoundHUD = false, ExtraHUDStyle = 0, HUDOffset = 0 },
    {
        { kind = "team", owner = 0, text = "fallback bubble", time = 0, bubble = true },
    }
)
withoutEmotes.step({ phase = 3, prepared = true, slot = 0, connected = 15 })
withoutEmotes.render({ phase = 3, prepared = true, slot = 0, connected = 15 })
assert(
    (loads["gfx/OnlineEmotes.anm2"] or 0) == beforeOnlineLoads,
    "Unavailable emote assets loaded"
)
assert(drawn("fallback bubble"), "Chat bubble fallback did not render")
