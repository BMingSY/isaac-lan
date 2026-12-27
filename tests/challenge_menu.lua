local root = assert(arg[1])
local vanilla = arg[2] == "vanilla"
local enums = dofile(root .. "/tests/fixtures/game_enums.lua")
PlayerType, RoomType = enums.PlayerType, enums.RoomType
Options = { Language = "zh" }
local labels, commands = {}, {}
local renderedPortraits = {}
local scaledLabels, renderedMarks = {}, {}
local labelPositions, renderedSwitches = {}, {}
local drawCount, cursorOrder = 0, nil
local titleDraws = {}
local options = { { flag = 1, key = "friendlyFire", name = "队友伤害", shortName = "友伤" } }
local noop = function() end
ButtonAction = { ACTION_MAP = 13 }
Input = { IsActionPressed = noop }
local remembered = { "", 29506 }
local savedCount = 0
local vector = {}
vector.__index = vector
local function vec(x, y)
    return setmetatable({ X = x, Y = y }, vector)
end
vector.__add = function(a, b)
    return vec(a.X + b.X, a.Y + b.Y)
end
vector.__sub = function(a, b)
    return vec(a.X - b.X, a.Y - b.Y)
end
vector.LengthSquared = function(v)
    return v.X * v.X + v.Y * v.Y
end
Vector = setmetatable({ Zero = vec(0, 0) }, {
    __call = function(_, x, y)
        return vec(x, y)
    end,
})
KColor = function(r, g, b, a)
    return { r, g, b, a }
end
Color = KColor
Sprite = function()
    return {
        Load = function(self, path)
            if vanilla then
                assert(
                    not path:find("gfx/ui/main menu/online", 1, true),
                    "Vanilla menu requested online DLC art"
                )
            end
            self.path = path
        end,
        IsLoaded = function(self)
            return self.path ~= nil
        end,
        ReplaceSpritesheet = function(self, layer, path)
            assert(path:match("^resources%-dlc3%.zh/font/TeamMeatFontExtended16Bold_[01]%.png$"))
            self.sheets = self.sheets or {}
            self.sheets[layer] = path
        end,
        LoadGraphics = noop,
        Play = function(self, animation)
            if animation ~= "missing" then
                self.animation = animation
            end
        end,
        GetAnimation = function(self)
            return self.animation
        end,
        SetFrame = function(self, animation)
            self.animation = animation
        end,
        Render = function(self, position)
            if self.path == "cache/menu/online.anm2" then
                assert(self.sheets[0] and self.sheets[9])
                titleDraws[#titleDraws + 1] = { position, self.animation, self.Rotation }
            elseif self.path == "gfx/ui/completion_widget.anm2" then
                renderedMarks[#renderedMarks + 1] = { table.unpack(self.layers) }
            elseif self.path ~= "gfx/ui/bossoverlay_whiteout.anm2" then
                renderedPortraits[#renderedPortraits + 1] = { self.path, self.animation }
            end
        end,
        RenderLayer = function(self, _, position)
            if self.path == "gfx/ui/main menu/pageswapwidget.anm2" then
                renderedSwitches[#renderedSwitches + 1] = position
            elseif self.path == "gfx/ui/main menu/gamemenu.anm2" then
                drawCount = drawCount + 1
                cursorOrder = drawCount
            end
        end,
        SetLayerFrame = function(self, layer, frame)
            self.layers = self.layers or {}
            self.layers[layer + 1] = frame
        end,
    }
end
local function recordLabel(text, x, y, color)
    drawCount = drawCount + 1
    labels[text] = color
    labelPositions[text] = { x = x, y = y, order = drawCount }
end
Font = function()
    return {
        Load = function(_, path)
            if vanilla then
                assert(
                    Options.Language == "zh"
                            and path:find("resources-dlc3.zh/font/TeamMeatFontExtended", 1, true) == 1
                        or Options.Language ~= "zh"
                            and path:find("font/TeamMeatFont", 1, true) == 1,
                    "Expected a native Repentance menu font"
                )
            end
        end,
        IsLoaded = function()
            return true
        end,
        GetStringWidthUTF8 = function(_, value)
            return utf8.len(value) * 8
        end,
        DrawStringUTF8 = function(_, text, x, y, color)
            recordLabel(text, x, y, color)
        end,
        DrawStringScaledUTF8 = function(_, text, x, y, scale, _, color)
            recordLabel(text, x, y, color)
            scaledLabels[#scaledLabels + 1] = { text = text, x = x, y = y, scale = scale }
        end,
    }
end
Isaac = {
    DebugString = noop,
    GetScreenWidth = function()
        return 480
    end,
    GetScreenHeight = function()
        return 270
    end,
}
local status = {
    phase = 2,
    hosting = 1,
    players = 2,
    slot = 0,
    choice0 = 0,
    choice1 = 0,
    ready0 = 0,
    ready1 = 0,
    connected = 3,
    port = 29506,
    transport = "udp",
    savedPlayers = 2,
    eligible0 = true,
    eligible1 = true,
}
local available = true
local characters = { 0, 23 }
local catalog = {
    ["0"] = {
        name = "Isaac",
        animation = "01_Isaac",
        portraitAnm2Path = "native-normal.anm2",
        tainted = false,
    },
    ["23"] = {
        name = "Cain",
        animation = "03_Cain",
        portraitAnm2Path = "native-tainted.anm2",
        tainted = true,
    },
}
_IsaacLanStatus = function()
    return status
end
_IsaacLan = {
    max_players = dofile(root .. "/src/bridge/core/party.lua").capacity,
    presentation_assets = dofile(root .. "/tests/fixtures/presentation_assets.lua")(vanilla),
    menu_official = not vanilla and noop or nil,
    net_room_options = function()
        return options
    end,
    net_phases = function()
        return dofile(root .. "/tests/fixtures/net_phases.lua")
    end,
    net_commands = function()
        return dofile(root .. "/tests/fixtures/net_commands.lua")
    end,
    presentation_player_huds = function()
        return {}
    end,
    menu_text_end = noop,
    menu_connection = function()
        return table.unpack(remembered)
    end,
    menu_connection_save = function(address, port)
        remembered, savedCount = { address, port }, savedCount + 1
    end,
    menu_text_begin = noop,
    net_characters = function()
        return characters, catalog
    end,
    net_challenges = function()
        return {
            ["1001"] = {
                id = 1001,
                name = "恶魔形态",
                character = 23,
                difficulty = 0,
                nextBag = 1,
                available = available,
                team_available = available,
            },
        }
    end,
}
_IsaacLanModules = {
    ["presentation/chat_layout"] = dofile(root .. "/src/bridge/presentation/chat_layout.lua"),
    ["presentation/menu_locale"] = dofile(root .. "/src/bridge/presentation/menu_locale.lua"),
    ["presentation/fonts"] = dofile(root .. "/src/bridge/presentation/fonts.lua"),
    ["presentation/menu_assets"] = dofile(root .. "/src/bridge/presentation/menu_assets.lua"),
    ["presentation/restart"] = dofile(root .. "/src/bridge/presentation/restart.lua"),
    ["presentation/vote_progress"] = dofile(root .. "/src/bridge/presentation/vote_progress.lua"),
    ["presentation/animation_skip"] = dofile(root .. "/src/bridge/presentation/animation_skip.lua"),
    ["presentation/update_notice"] = dofile(root .. "/src/bridge/presentation/update_notice.lua"),
    ["api/public"] = { menuSettings = { entries = {} }, hud = {} },
    ["presentation/menu_model"] = dofile(root .. "/src/bridge/presentation/menu_model.lua"),
    ["presentation/menu_characters"] = dofile(
        root .. "/src/bridge/presentation/menu_characters.lua"
    ),
    ["core/room_types"] = dofile(root .. "/src/bridge/core/room_types.lua"),
    ["core/endpoint"] = dofile(root .. "/src/bridge/core/endpoint.lua"),
    ["presentation/ping"] = dofile(root .. "/src/bridge/presentation/ping.lua"),
}
_IsaacLanCommand = function(name, value)
    commands[#commands + 1] = { name, value }
    if name == "challenge" then
        status.challenge = tonumber(value)
        status.ready0, status.ready1 = 0, 0
        if status.challenge ~= 0 then
            status.choice0, status.choice1 = 23, 23
            status.random0, status.random1 = false, false
        end
    elseif name == "choose" or name == "choose_random" then
        local character, ready = value:match("^(%d+):(%d+)$")
        status["random" .. status.slot] = name == "choose_random"
        status["choice" .. status.slot], status["ready" .. status.slot] =
            name == "choose_random" and (character == "1" and 23 or 0) or tonumber(character),
            tonumber(ready)
    elseif name == "room_options" then
        status.roomOptions = tonumber(value)
        status.ready0, status.ready1 = 0, 0
    end
end
dofile(root .. "/src/bridge/presentation/menu.lua")
local updateVersion = ""
local removedFooters = {
    "方向选择 · 确认进入 · 返回退出",
    "方向选择 · 确认进入",
    "输入后确认 · 支持粘贴",
    "方向选择 · 确认勾选 · 返回退出",
    "方向查看 · 返回退出",
    "共同楼层 · 分头探索",
    "Move to select / Confirm to enter / Back to exit",
    "Move to select / Confirm to enter",
    "Type or paste, then confirm",
    "Move to select / Confirm to toggle / Back to exit",
    "Move to browse / Back to exit",
    "Same floor / Explore separately",
}
local function draw(key, visible, mx, my, clicked)
    labels = {}
    renderedPortraits = {}
    scaledLabels = {}
    renderedMarks = {}
    labelPositions, renderedSwitches = {}, {}
    drawCount, cursorOrder = 0, nil
    local result = _IsaacLanMenuRender(
        true,
        visible ~= false,
        key or 0,
        "",
        mx or -100,
        my or -100,
        clicked or false,
        "",
        "",
        updateVersion,
        true
    )
    for _, footer in ipairs(removedFooters) do
        assert(not labels[footer], "Unexpected menu footer: " .. footer)
    end
    return result
end
do
    local registry = dofile(root .. "/src/bridge/api/menu_settings.lua")(noop)
    _IsaacLanModules["api/public"].menuSettings = registry
    local function register(id, onChange)
        return registry.register("example", {
            id = id,
            name = id,
            choices = { "On", "Off" },
            onChange = onChange,
        })
    end
    local oldHost, oldSlot = status.hosting, status.slot
    status.hosting, status.slot = 0, 1
    local remove = register("first", noop)
    local calls = 0
    register("second", function()
        calls = calls + 1
        error("disabled by test")
    end)
    _IsaacLanMenuOpen(true)
    draw()
    for _ = 1, 3 do
        draw(40)
    end
    draw(13)
    draw(40)
    remove()
    draw(13)
    assert(calls == 0 and #commands == 0, "Reordered settings consumed a stale confirm")
    draw(13)
    assert(calls == 1 and #registry.entries == 0)
    draw(13)
    assert(labels["离开房间"] and #commands == 0, "Fell through to the lobby")
    draw(13)
    assert(not commands[1] or commands[1][1] ~= "close", "Disabled setting selected Leave")
    commands = {}
    status.hosting, status.slot = oldHost, oldSlot
end
_IsaacLanMenuOpen(true)
draw()
draw(40)
draw(40) -- Mode row.
for _ = 1, 4 do
    draw(39)
end
draw()
assert(labels["1001 恶魔形态"] and labels["返回"])
draw(13)
draw()
assert(status.challenge == 1001 and status.choice0 == 23 and status.ready0 == 0)
local accent = assert(labels["挑战：1001 恶魔形态"])
assert(accent[1] == 0.45 and not labels["继续上次联机"])
-- Character row is locked, even when unready; mode row can return to normal.
draw(38)
draw(38)
local count = #commands
draw(39)
draw(69)
assert(#commands == count)
draw(40)
draw(40)
draw(39)
draw()
assert(status.challenge == 0 and labels["普通"] and labels["继续上次联机"])
do
    local mismatch, missing = "P2 的 Mod 与房主不同", "无法核对 P2 的 Mod"
    status.modDifferentSlots = 2
    draw()
    assert(labels[mismatch] and not labels[missing])
    status.saveError = "无法读取联机存档"
    draw()
    assert(labels[status.saveError] and not labels[mismatch])
    status.saveError, status.modDifferentSlots, status.modUncheckedSlots = nil, 0, 2
    draw()
    assert(labels[missing] and not labels[mismatch])
    status.modDifferentSlots, status.modUncheckedSlots = 2, 1
    draw()
    assert(labels["队友之间的 Mod 不一致"] and not labels[mismatch])
    status.modDifferentSlots, status.modUncheckedSlots = 0, 0
    draw()
    assert(
        not labels[missing] and not labels[mismatch] and not labels["队友之间的 Mod 不一致"]
    )
end
-- The same E/menu shoulder event switches groups; arrows stay in the group.
_IsaacLanMenuOpen(true)
status.choice0 = 0
catalog["0"].counterpart, catalog["23"].counterpart = 23, 0
draw(69)
draw()
assert(status.choice0 == 23 and labels["里·该隐"])
assert(renderedPortraits[1][1] == "native-tainted.anm2" and renderedPortraits[1][2] == "03_Cain")
draw(39)
draw()
assert(status.choice0 == 23 and status.random0 and labels["?"])
assert(renderedPortraits[1][2] == "00_Random")
draw(69)
draw()
assert(status.choice0 == 0 and status.random0 and labels["?"])
assert(#renderedSwitches == 2 and renderedSwitches[1].X > labelPositions["?"].x)
assert(not labels["E / RB：表／里"])
-- Both player cards stay anonymous after ready, and completion marks stay hidden.
status.random1, status.ready1, status.ready0 = true, 1, 1
draw()
assert(renderedPortraits[1][2] == "00_Random" and renderedPortraits[2][2] == "00_Random")
assert(not labels["以撒"] and not labels["里·该隐"] and #renderedMarks == 0)
status.random1, status.ready1, status.ready0 = false, 0, 0
-- The native widget also provides a mouse hit target.
draw(0, true, renderedSwitches[1].X, renderedSwitches[1].Y, true)
assert(status.random0 and status.choice0 == 23)
draw(69)
draw(39)
assert(status.choice0 == 0)
draw()
assert(labels["以撒"] and not labels["Isaac"])
characters = { 0 }
draw(69)
assert(status.choice0 == 0)
characters = { 0, 23 }
-- Native metadata and ordering include dynamically registered Mod roles.
local longName = "LAN Extremely Long Mod Character Name"
catalog["4096"] = {
    name = longName,
    animation = "目录角色",
    portraitAnm2Path = "mod-menu.anm2",
    tainted = false,
}
catalog["41"] = {
    name = "无菜单画像",
    animation = "missing",
    portraitAnm2Path = "mod-menu.anm2",
    tainted = true,
}
characters = { 0, 4096, 23, 41 }
draw(39)
draw()
assert(status.choice0 == 4096 and labels[longName])
local nameRenders = 0
for _, label in ipairs(scaledLabels) do
    if label.text == longName then
        nameRenders = nameRenders + 1
        local width = utf8.len(longName) * 8 * label.scale
        assert(label.scale > 0 and label.scale < 1)
        assert(width <= (label.x == 49 and 105 or 110) + 0.001)
    end
end
assert(nameRenders == 2, "Long Mod name did not fit both the row and player card")
assert(renderedPortraits[1][1] == "mod-menu.anm2" and renderedPortraits[1][2] == "目录角色")
draw(39)
draw()
assert(status.choice0 == 0 and status.random0 and labels["?"])
draw(69)
draw(39)
assert(status.choice0 == 23)
draw(39)
draw()
assert(status.choice0 == 41 and labels["无菜单画像"])
assert(renderedPortraits[1][2] == "00_Random")
draw(39)
draw(69)
draw(39)
assert(status.choice0 == 0)
-- Mod names remain untouched even when they match a vanilla English name.
catalog["42"] = {
    name = "Isaac",
    animation = "ModIsaac",
    portraitAnm2Path = "mod-menu.anm2",
    tainted = false,
}
characters, status.choice0 = { 42 }, 42
draw()
assert(labels["Isaac"] and not labels["以撒"])
for _, role in ipairs({
    { 1, "Magdalene", false, "抹大拉" },
    { 4, "???", false, "???" },
    { 19, "Jacob", false, "雅各与以扫" },
    { 21, "Isaac", true, "里·以撒" },
    { 25, "???", true, "里·???" },
    { 37, "Jacob", true, "里·雅各" },
}) do
    catalog[tostring(role[1])] = {
        name = role[2],
        animation = "",
        portraitAnm2Path = "",
        tainted = role[3],
    }
    characters, status.choice0 = { role[1] }, role[1]
    draw()
    assert(labels[role[4]])
end
status.choice0 = 0
characters = {}
count = #commands
draw(39)
assert(#commands == count)
characters = { 0, 23 }
-- An unavailable challenge stays visible and cannot be selected.
available = false
draw(40)
draw(40)
for _ = 1, 4 do
    draw(39)
end
draw()
count = #commands
draw(13)
assert(#commands == count and status.challenge == 0 and labels["全员需解锁底片与里该隐"])
draw(40)
assert(
    not labels["全员需解锁底片与里该隐"],
    "Back inherited the first challenge's unlock hint"
)
draw(38)
assert(labels["全员需解锁底片与里该隐"])
draw(0, true, 65, 216)
assert(not labels["全员需解锁底片与里该隐"], "Hovering Back kept the previous hint")
available = true
-- Guest sees selected rules but has no mode-changing action.
status.challenge, status.hosting, status.slot = 1001, 0, 1
_IsaacLanMenuOpen(true)
draw()
assert(labels["挑战：1001 恶魔形态"])
status.eligible1 = false
draw(40)
count = #commands
draw(13)
assert(#commands == count and labels["P2 需解锁底片与里该隐"])
status.eligible1 = true
_IsaacLanMenuOpen(true)
draw()
count = #commands
draw(39)
assert(#commands == count)
-- Gameplay has no challenge title or next-seat text overlay.
status.phase, status.prepared = 3, true
for n = 2, 4 do
    status.players, status.connected = n, (1 << n) - 1
    for slot = 0, n - 1 do
        status.slot = slot
        draw(0, false)
        for label in pairs(labels) do
            assert(not label:find("挑战") and not label:find("百宝袋"))
        end
    end
end
status.hosting, status.slot = 1, 0
draw()
assert(labels["结束挑战"] and labels["关闭菜单"] and not labels["保存并退出"])
if vanilla then
    Options.Language = "en"
    draw()
    assert(labels["End Challenge"] and labels["Close Menu"])
    Options.Language = "zh"
end
status.challenge = 0
draw()
assert(labels["保存并退出"])
local actions = dofile(root .. "/src/bridge/presentation/menu_model.lua")(
    _IsaacLan.net_phases(),
    _IsaacLan.net_commands(),
    _IsaacLanModules["core/endpoint"],
    _IsaacLanModules["presentation/menu_characters"](),
    _IsaacLanModules["presentation/menu_locale"](true)
)
local sent, hidden = {}, 0
local deps = {
    native = _IsaacLan,
    command = function(action, value)
        sent[#sent + 1] = { action, value }
    end,
    hide = function()
        hidden = hidden + 1
    end,
}
local ui = { page = "lan" }
local function action(label, running)
    local rows = actions.rows(ui, running, {}, {}, deps)
    for _, row in ipairs(rows) do
        if row.label == label then
            assert(row.enabled)
            row.action()
            return
        end
    end
    error("Missing action: " .. label)
end
action("暂停全队", { phase = 3, hosting = 1, slot = 0, pause = 0 })
action("解除暂停", { phase = 3, hosting = 1, slot = 0, pause = 1, pauseOwner = 0 })
action("保存并退出", { phase = 3, hosting = 1, slot = 0 })
action("重连游戏", { phase = 3, hosting = 0, slot = 1 })
action("离开游戏", { phase = 3, hosting = 0, slot = 1 })
for i = 1, 3 do
    assert(sent[i][1] == "control" and sent[i][2] == tostring(i))
end
assert(sent[4][1] == "reconnect" and sent[5][1] == "leave")
do
    local guest = { phase = 3, hosting = 0, slot = 1, lockstep = true }
    local rows = actions.rows(ui, guest, {}, {}, deps)
    assert(rows[1].label == "重连游戏" and rows[1].enabled)
    for _, hosting in ipairs({ 0, 1 }) do
        local waiting = { phase = 9, hosting = hosting, lockstep = true, recovering = hosting == 0 }
        local options, notice = actions.rows(ui, waiting, {}, {}, deps)
        assert(notice == "lockstep_wait" and #options == 1 and options[1].label == "离开房间")
    end
end
for _, phase in ipairs({ 1, 7, 9, 3, 4 }) do
    local recovering = { phase = phase, hosting = 0, slot = 1, recovering = true }
    local rows, notice = actions.rows(ui, recovering, {}, {}, deps)
    assert(#rows == 2 and rows[1].label == "重连游戏" and rows[2].label == "离开游戏")
    assert(rows[1].enabled == (phase == 4) and rows[2].enabled)
    assert(notice == (phase == 4 and "reconnect_failed" or "reconnecting"))
end
status.hosting, status.recovering, status.prepared = 0, true, false
for _, phase in ipairs({ 1, 7, 9, 4 }) do
    status.phase = phase
    labels = {}
    assert(_IsaacLanMenuRender(false, false, 0, "", -1000, -1000, false, "", ""))
    assert(labels[phase == 4 and "重连失败，请重试" or "正在重连…"])
    assert(labels["重连游戏"] and labels["离开游戏"] and not labels["暂停全队"])
    assert(not labels["方向选择 · 确认进入 · 返回退出"])
end
do
    -- The native exit can finish without changing the failed phase. A
    -- selection left on Leave during loading must not survive into Retry.
    status.prepared = true
    local function recoveryKey(key, mx, my, click)
        return _IsaacLanMenuRender(false, false, key, "", mx, my, click, "", "")
    end
    recoveryKey(40, -1000, -1000, false)
    status.prepared = false
    recoveryKey(0, 80, 188, false)
    recoveryKey(13, 80, 188, false)
    assert(commands[#commands][1] == "reconnect", "Return activated Leave after recovery")
    recoveryKey(40, 80, 188, false)
    recoveryKey(13, 80, 188, false)
    assert(commands[#commands][1] == "leave", "Cannot deliberately leave after recovery")
end
status.hosting, status.recovering, status.prepared, status.phase = 0, false, true, 3
assert(
    not _IsaacLanMenuRender(false, true, 0, "", -1000, -1000, false, "", ""),
    "Recovered game kept capturing input"
)
assert(
    _IsaacLanMenuRender(false, true, 0, "", -1000, -1000, false, "", ""),
    "A later manual menu open was hidden"
)
status.hosting, status.prepared = 1, false
assert(hidden == 1)
action("关闭菜单", { phase = 3, hosting = 1, slot = 0, pause = 1, pauseOwner = 0 })
assert(hidden == 2 and #sent == 5)
-- Reconnect/loading/game cards use the run roster, even when lobby choices
-- were never selected (fresh rejoin) or differ from a resumed save.
catalog["1"].animation = "02_Magdalene"
catalog["1"].portraitAnm2Path = "native-normal.anm2"
local roster = { 1, 23, 4096, 41 }
for slot, id in ipairs(roster) do
    status["character" .. (slot - 1)] = id
    status["choice" .. (slot - 1)] = 0
end
for _, phase in ipairs({ 9, 7, 3, 9 }) do
    status.phase = phase
    for n = 2, 4 do
        status.players = n
        draw()
        assert(labels["抹大拉"] and labels["里·该隐"] and not labels["以撒"])
        for slot = 1, n do
            local entry = catalog[tostring(roster[slot])]
            local expected = entry.animation == "missing" and "00_Random" or entry.animation
            assert(renderedPortraits[slot][2] == expected, "Run card used a lobby portrait")
        end
        assert(n < 3 or labels[longName])
        assert(n < 4 or labels["无菜单画像"])
    end
end
status.players, status.phase, status.connected = 8, _IsaacLan.net_phases().running, 255
for slot = 0, 7 do
    status["character" .. slot] = 0
end
draw()
for seat = 1, 8 do
    assert(labels["P" .. seat .. "  以撒"], "Expanded menu omitted a run seat")
end
-- A new lobby returns to its own selections rather than retaining the run.
status.phase, status.prepared = 10, false
_IsaacLanMenuOpen(true)
draw()
assert(labels["队友结算中"] and labels["离开房间"])
assert(not labels["开始游戏"] and not labels["队友可以继续游戏"])
status.phase, status.players = 2, 2
draw()
assert(labels["以撒"] and not labels["里·该隐"])
assert(labels["准备"] and labels["开始游戏"] and not labels["队友结算中"])
assert(renderedPortraits[1][2] == "01_Isaac" and renderedPortraits[2][2] == "01_Isaac")
-- A returning LAN page uses each game's normal Back action.
status.phase, status.prepared = 0, false
_IsaacLanMenuOpen(true)
count = #commands
if not vanilla then
    assert(draw(27))
end
assert(not draw(27))
assert(#commands == count)
print("PASS challenge selection, role cards, reconnect roster, clean HUD and transient exit")

status.pendingSave, status.saveError = 1, "联机存档保存失败"
_IsaacLanMenuOpen(true)
draw()
assert(labels["重新保存"] and labels[status.saveError])
assert(not labels["创建房间"] and not labels["加入房间"])
draw(13)
assert(commands[#commands][1] == "retry_save", "Pending snapshot offered no retry action")
status.pendingSave, status.saveError = 0, ""
draw()
assert(labels["创建房间"] and not labels["重新保存"])

-- Compatibility failures retain full versions, including a long prerelease,
-- without UTF-8 truncation or colliding with the existing menu controls.
status.phase, status.hosting, status.players = 4, 0, 1
_IsaacLanMenuOpen(true)
local localVersion = "0.6.0-rc." .. string.rep("1", 23)
for reason, title in pairs({
    version = "无法加入：Isaac LAN 版本不一致",
    fingerprint = "无法加入：版本号相同，但构建不一致",
    protocol = "无法加入：联机协议不一致",
    unavailable = "无法加入：未能核对房主版本",
}) do
    local remote = reason == "unavailable" and ""
        or (reason == "version" and "0.7.0-rc." .. string.rep("2", 23) or localVersion)
    status.compatibilityError =
        { reason = reason, localVersion = localVersion, remoteVersion = remote }
    draw()
    local versions = "房主："
        .. (remote == "" and "未知" or remote)
        .. "　你的版本："
        .. localVersion
    assert(
        labels[title]
            and labels[versions]
            and labels["请确认双方使用相同版本和构建的 Isaac LAN。"]
    )
    assert(labels["加入房间"] and not labels["P1"] and not labels["准备"])
    assert(utf8.len(versions) and labelPositions[title].y > labelPositions["返回"].y)
    assert(
        labelPositions[versions].y > labelPositions[title].y and labelPositions[versions].y < 260
    )
    assert(
        remote == "" or #scaledLabels > 0,
        "Long versions were truncated instead of fitting the footer"
    )
end
status.compatibilityError = { reason = "luaRuntime", localVersion = "5.3", remoteVersion = "5.4" }
draw()
assert(
    labels["无法加入：游戏的 Lua 运行时不一致"]
        and labels["房主：Lua 5.4　你：Lua 5.3"]
)
status.phase, status.compatibilityError = 1, nil
draw()
assert(
    not labels["无法加入：未能核对房主版本"],
    "Retry retained the previous mismatch"
)
do
    status.phase = 4
    status.modError = {
        reason = "files",
        missing = { "GoodTrip", "中文 Mod" },
        extra = { "Planetarium Chance" },
        changed = { "EID" },
    }
    draw()
    local title = "与房主的 Mod 不一致"
    assert(labels[title] and labels["缺少：GoodTrip、中文 Mod"])
    assert(labels["多余：Planetarium Chance"] and labels["版本或文件不同：EID"])
    assert(labelPositions[title].x > labelPositions["返回"].x + 140)
    assert(labelPositions["版本或文件不同：EID"].y < 260)
    local long = string.rep("测", 51)
    status.modError.missing = { long, string.rep("A", 22), string.rep("B", 22), "GoodTrip" }
    draw()
    assert(labels[title] and labels["1/2"] and labels["缺少：" .. string.rep("测", 26)])
    assert(not labels["版本或文件不同：EID"])
    draw(39)
    assert(labels["2/2"] and labels["版本或文件不同：EID"])
    draw(37)
    assert(labels["1/2"])
    draw(0, true, 286, 213, true)
    assert(labels["2/2"])
    status.modError = { reason = "order" }
    draw()
    assert(labels["Mod 文件相同，但加载顺序不同"] and not labels[title])
    assert(
        labels["请全队重启游戏后重试"] and labels["若仍失败，一起停用可疑 Mod"]
    )
    status.modError = { reason = "registration" }
    draw()
    assert(
        labels["Mod 文件相同，但注册的 Mod 不同"]
            and not labels["Mod 文件相同，但加载顺序不同"]
    )
    status.modError = { reason = "unchecked" }
    draw()
    assert(labels["无法核对 Mod，请检查文件并重启游戏"])
    status.phase = 1
    draw()
    assert(not labels["无法核对 Mod，请检查文件并重启游戏"])
    status.modError = nil
end
status.phase, status.hosting, status.players = 0, 1, 2

-- An unrestricted challenge keeps ordinary character cycling on both peers.
local phaseValues = dofile(root .. "/tests/fixtures/net_phases.lua")
local model = dofile(root .. "/src/bridge/presentation/menu_model.lua")(
    phaseValues,
    dofile(root .. "/tests/fixtures/net_commands.lua"),
    _IsaacLanModules["core/endpoint"],
    _IsaacLanModules["presentation/menu_characters"](),
    _IsaacLanModules["presentation/menu_locale"](true)
)
for _, host in ipairs({ 0, 1 }) do
    local lobby =
        { phase = phaseValues.lobby, hosting = host, players = 2, slot = 1 - host, lockstep = true }
    local page = { page = "lan", difficulty = 3, seed = "" }
    local deps = {
        character = tostring,
        command = function(name, value)
            assert(name == "challenge" and value == "0")
        end,
    }
    local labels = {}
    for _, row in ipairs(model.rows(page, lobby, { 0 }, {}, deps)) do
        labels[row.label] = row
    end
    local rules = assert(labels["帧同步 · 规则：无"])
    assert(rules.enabled)
    rules.action()
    assert(page.page == "rules")
    page.page = "lan"
    if host == 1 then
        labels["贪婪加强"].action()
        assert(page.difficulty == 3 and page.page == "challenges")
    end
end
do
    local registry = dofile(root .. "/src/bridge/api/menu_settings.lua")(error)
    local value = 1
    local remove = registry.register("skin", {
        id = "hearts",
        name = "队友血量",
        choices = { "原版", "隐藏" },
        onChange = function(index)
            value = index
        end,
    })
    for _, host in ipairs({ 0, 1 }) do
        local lobby = { phase = phaseValues.lobby, hosting = host, players = 2, slot = 1 - host }
        local page = { page = "lan", difficulty = 0, seed = "" }
        local deps = { character = tostring, modSettings = registry.entries, command = error }
        local function rows()
            return model.rows(page, lobby, { 0 }, {}, deps)
        end
        local lobbyRows = rows()
        local index = #lobbyRows - 1
        assert(lobbyRows[index].label == "Mod 设置")
        lobbyRows[index].action()
        assert(rows()[1].label == "队友血量：原版")
        rows()[1].change(-1)
        assert(value == 2 and rows()[1].label == "队友血量：隐藏")
        rows()[1].action()
        if host == 0 then
            rows()[2].action()
        else
            remove()
            assert(rows()[index].label == "离开房间")
        end
        assert(
            page.page == "lan"
                and page.selection == 1
                and page.modFocus == "modSettings"
                and value == 1
        )
    end
end
do
    local localSlot = 0x8002
    local list = {
        [tostring(localSlot)] = {
            id = localSlot,
            route = "external",
            name = "雷霆",
            team_available = true,
            difficulty = 0,
        },
    }
    local lobby =
        { phase = phaseValues.lobby, hosting = 1, players = 2, slot = 0, challenge = localSlot }
    local selected
    local deps = {
        character = tostring,
        options = options,
        command = function(action, value)
            selected = { action, value }
        end,
    }
    local page = { page = "challenges", difficulty = 0, seed = "" }
    local rows = model.rows(page, lobby, { 0 }, list, deps)
    assert(rows[1].label == "雷霆" and rows[1].enabled)
    rows[1].action()
    assert(selected[1] == "challenge" and selected[2] == tostring(localSlot))
    local function findRow(label)
        for _, row in ipairs(model.rows(page, lobby, { 0 }, list, deps)) do
            if row.label == label then
                return row
            end
        end
        error("Missing menu row " .. label)
    end
    assert(findRow("挑战：雷霆") and findRow("状态同步 · 规则：无").enabled)
    list[tostring(localSlot)].roomOptionsLocked = true
    assert(not findRow("状态同步 · 规则：无").enabled)
    lobby.hosting, lobby.slot, lobby.challenge = 0, 1, -1
    assert(not findRow("缺少房主所选挑战或版本不兼容").enabled)
end
for _, host in ipairs({ 0, 1 }) do
    local selected
    local rows = model.rows(
        { page = "lan", difficulty = 0, seed = "" },
        {
            phase = phaseValues.lobby,
            hosting = host,
            players = 2,
            slot = 0,
            challenge = 1002,
            choice0 = 0,
            ready0 = 0,
        },
        { 0, 1, 23 },
        { ["1002"] = { id = 1002, name = "运气游戏", character = 65535, difficulty = 0 } },
        {
            character = tostring,
            command = function(action, value)
                selected = { action, value }
            end,
            connected = function()
                return true
            end,
        }
    )
    assert(rows[1].enabled and rows[1].label == "0")
    rows[1].change(1)
    assert(selected[1] == "choose" and selected[2] == "1:0")
end

do
    local function start(count, bots, challenge)
        local lobby = {
            phase = phaseValues.lobby,
            hosting = 1,
            slot = 0,
            players = count,
            challenge = challenge,
            botCount = bots,
            ready0 = 1,
            eligible0 = true,
            ready1 = 1,
            eligible1 = true,
        }
        local rows = model.rows({ page = "lan", difficulty = 0, seed = "" }, lobby, { 0 }, {
            ["1003"] = {
                id = 1003,
                name = "吃鸡",
                character = 0,
                difficulty = 0,
                minimumPlayers = 2,
            },
        }, { character = tostring, command = function() end })
        for _, row in ipairs(rows) do
            if row.label == "开始游戏" then
                return row.enabled
            end
            if row.label == "至少需要 2 名玩家" then
                assert(not row.enabled)
                return false
            end
        end
        error("Missing start row")
    end
    assert(start(1, 0, 0) and not start(1, 0, 1003))
    assert(start(2, 1, 1003) and start(2, 0, 1003))
end
-- Native seed effects leave the ordinary lobby map seed independent.
for id, name in pairs({ [1008] = "幺幺幺九", [1009] = "圣诞快乐" }) do
    local lobby = {
        phase = phaseValues.lobby,
        hosting = 1,
        slot = 0,
        players = 2,
        challenge = id,
        ready0 = 1,
        ready1 = 1,
        eligible0 = true,
        eligible1 = true,
    }
    local challenges = {
        [tostring(id)] = { id = id, name = name, character = 65535, difficulty = 0 },
    }
    for _, seed in ipairs({ "", "YV039KQF" }) do
        local selected
        local rows = model.rows(
            { page = "lan", seed = seed, difficulty = 0 },
            lobby,
            { 0 },
            challenges,
            {
                character = tostring,
                hide = noop,
                command = function(action, value)
                    assert(action == "start")
                    selected = value
                end,
            }
        )
        for _, row in ipairs(rows) do
            if row.label == "开始游戏" then
                assert(row.enabled)
                row.action()
            end
        end
        assert(selected == (seed == "" and "RANDOM" or seed) .. ":0:0:0:0:0")
    end
end

-- Save on confirmed edits/connection attempts and reconstruct a fresh menu VM.
status = { phase = 0, hosting = 0, players = 0 }
remembered = { "room.example.com", 31234 }
dofile(root .. "/src/bridge/presentation/menu.lua")
_IsaacLanMenuOpen(true)
draw()
assert(labels["room.example.com"] and labels["端口：31234"])
draw(40) -- Address.
draw(13)
_IsaacLanMenuRender(true, true, 13, "192.168.1.42", -100, -100, false, "", "")
assert(remembered[1] == "192.168.1.42" and remembered[2] == 31234)
draw(40) -- Port.
draw(13)
local beforeSave = savedCount
_IsaacLanMenuRender(true, true, 13, "0", -100, -100, false, "", "")
assert(savedCount == beforeSave and remembered[2] == 31234)
_IsaacLanMenuRender(true, true, 13, "32123", -100, -100, false, "", "")
assert(remembered[2] == 32123)
dofile(root .. "/src/bridge/presentation/menu.lua")
_IsaacLanMenuOpen(true)
draw()
assert(labels["192.168.1.42"] and labels["端口：32123"])
-- Exercise the render/edit path that receives the native editor's buffer each frame.
for _, case in ipairs({
    { "::1", "::1", 32123 },
    { "[2001:db8::abcd]", "[2001:db8::abcd]", 32123 },
    { "fe80::1%12", "fe80::1%12", 32123 },
    { "::ffff:192.168.1.1", "::ffff:192.168.1.1", 32123 },
    { "[::1]:31415", "::1", 31415 },
}) do
    _IsaacLanMenuOpen(true)
    draw(40)
    draw(13)
    if case[1] == "::1" then
        for i = 1, #case[1] do
            _IsaacLanMenuRender(true, true, 0, case[1]:sub(1, i), -100, -100, false, "", "")
        end
    end
    _IsaacLanMenuRender(true, true, 13, case[1], -100, -100, false, "", "")
    assert(remembered[1] == case[2] and remembered[2] == case[3])
    draw(40)
    draw(40)
    draw(13)
    local command = commands[#commands]
    local host, port = _IsaacLanModules["core/endpoint"].parse(command[2])
    assert(command[1] == "join" and host == (case[2]:match("^%[(.*)%]$") or case[2]))
    assert(port == case[3])
end
for _, port in ipairs({ "", "0", "65536", "123.5" }) do
    local prefs = { page = "lan", ip = "room.example.com", port = port }
    local count = savedCount
    local rows = actions.rows(prefs, status, {}, {}, deps)
    rows[1].action()
    rows[4].action()
    assert(savedCount == count, "Invalid port overwrote saved preferences")
end
local prefs = { page = "lan", ip = "host.example.com", port = "01234" }
local rows = actions.rows(prefs, status, {}, {}, deps)
rows[4].action()
assert(remembered[1] == prefs.ip and remembered[2] == 1234)
assert(sent[#sent][1] == "join" and sent[#sent][2] == "host.example.com:1234")

-- Repentance opens LAN directly. Plus offers its official online mode first.
status = { phase = 0, hosting = 0, players = 0 }
_IsaacLanMenuOpen(false)
draw()
if not vanilla then
    assert(labels["联机模式"] and labels["局域网联机"] and labels["官方联机"])
    draw(40)
    draw(13)
    draw()
end
assert(labels["创建房间"] and not labels["官方联机"])
if vanilla then
    assert(not draw(27), "Back from Repentance LAN must return to the main menu")
    _IsaacLanMenuOpen(false)
    draw(38) -- Wrap to the visible Back row.
    local back = labelPositions["返回"].order
    assert(
        cursorOrder and cursorOrder < back and back < labelPositions["局域网联机"].order,
        "Repentance needs the Back label between its cursor and the LAN heading"
    )
    assert(not draw(13), "The Back row must return directly to the Repentance main menu")
else
    assert(draw(27), "Back from Plus LAN must keep the mode chooser open")
    draw()
    assert(labels["联机模式"] and not labels["创建房间"])
    assert(not draw(27), "Back from the chooser must return to the main menu")
end
for _, host in ipairs({ "2001:db8::abcd", "[2001:db8::abcd]", "fe80::1%12", "::ffff:127.0.0.1" }) do
    prefs.ip = host
    rows = actions.rows(prefs, status, {}, {}, deps)
    rows[4].action()
    local address, port = _IsaacLanModules["core/endpoint"].parse(sent[#sent][2])
    assert(sent[#sent][1] == "join" and port == 1234)
    assert(address == (host:match("^%[(.*)%]$") or host))
    assert(remembered[1] == host and remembered[2] == 1234)
end

-- The row follows the moving paper and is never painted by the fixed overlay.
do
    status = { phase = 0, hosting = 0, players = 0 }
    Options = { Language = "zh" }
    titleDraws = {}
    _IsaacLanMainMenuEntry(184, 97)
    assert(#titleDraws == (vanilla and 1 or 0))
    if vanilla then
        local first = titleDraws[1][1]
        assert(titleDraws[1][2] == "Chinese" and titleDraws[1][3] == -15)
        _IsaacLanMainMenuEntry(204, 157)
        assert(titleDraws[2][1].X == first.X + 20 and titleDraws[2][1].Y == first.Y + 60)
    end
    Options.Language = "en"
    _IsaacLanMainMenuEntry(184, 97)
    assert(not vanilla or titleDraws[#titleDraws][2] == "English")
    titleDraws = {}
    assert(not _IsaacLanMenuRender(true, false, 0, "", 0, 0, false, "", ""))
    assert(#titleDraws == 0)
    Options.Language = "zh"
end

-- Each card renders its owner's twelve native single-player layers.
status = {
    phase = 2,
    hosting = 1,
    players = 2,
    slot = 0,
    choice0 = 0,
    choice1 = 23,
    ready0 = 1,
    ready1 = 1,
    connected = 3,
    roomOptions = 0,
    savedPlayers = 2,
    transport = "udp",
    port = 29506,
    marks0 = { 0, 1, 2, 0, 1, 2, 0, 1, 2, 0, 1, 2 },
    marks1 = { 2, 1, 0, 2, 1, 0, 2, 1, 0, 2, 1, 0 },
}
_IsaacLanMenuOpen(true)
draw()
assert(#renderedMarks == 2 and renderedMarks[1][1] == 0 and renderedMarks[2][1] == 2)
assert(
    labels["状态同步 · 规则：无"]
        and not labels["[ ] 队友伤害"]
        and labels["继续上次联机"]
        and not labels["载入上次规则"]
)
do
    local dispatch, attempted = _IsaacLanCommand, 0
    status.eligible0, status.eligible1 = true, true
    status.savedPlayers = 3
    for _ = 1, 6 do
        draw(40)
    end
    _IsaacLanCommand = function(action)
        assert(action == "resume")
        attempted = attempted + 1
        return false
    end
    local warning = "上次联机需要 3 名玩家"
    assert(not labels[warning])
    draw(13)
    assert(labels[warning] and attempted == 1)
    draw(38)
    assert(not labels[warning], "Moving away left an obsolete warning")
    draw(40)
    draw(32)
    assert(labels[warning] and labels["继续上次联机"] and attempted == 2)
    status.savedPlayers = 2
    status.ready1 = 0
    draw()
    assert(not labels[warning], "Matching party size retained a warning")
    draw(13)
    assert(labels["请全员准备后续玩"] and attempted == 3)
    status.ready1 = 1
    draw()
    assert(not labels["请全员准备后续玩"])
    _IsaacLanCommand = function(action)
        assert(action == "resume")
        error("请与上次的队友一起续玩")
    end
    draw(13)
    assert(labels["请与上次的队友一起续玩"])
    status.ready1 = 0
    draw()
    assert(not labels["请与上次的队友一起续玩"])
    status.ready1 = 1
    status.eligible0, status.eligible1 = nil, nil
    _IsaacLanCommand = dispatch
    _IsaacLanMenuOpen(true)
    draw()
end
for _ = 1, 4 do
    draw(40)
end
draw(13)
draw()
assert(labels["房间规则"] and labels["已启用 0 项"] and labels["[ ] 队友伤害"])
assert(status.roomOptions == 0, "Opening rules changed their state")
draw(13)
draw()
assert(status.roomOptions == 1 and status.ready0 == 0 and status.ready1 == 0)
assert(labels["[x] 队友伤害"] and labels["已启用 1 项"] and labels["返回"])
draw(27)
draw()
assert(labels["状态同步 · 规则：友伤"] and labels["继续上次联机"])
draw(13) -- Back restored the rules entry, rather than the character row.
draw()
assert(labels["房间规则"])
draw(27)
status.hosting, status.slot = 0, 1
_IsaacLanMenuOpen(true)
draw()
draw(40)
draw(40)
local previousCommands = #commands
draw(13)
draw()
assert(labels["已启用 1 项 · 只读"] and labels["[x] 队友伤害"])
draw(13)
assert(#commands == previousCommands and status.roomOptions == 1, "guest edited room rules")
status.roomOptions = 0 -- Host changes while the guest's list remains open.
draw()
assert(labels["已启用 0 项 · 只读"] and labels["[ ] 队友伤害"])
draw(27)
draw()
assert(labels["状态同步 · 规则：无"])
draw(13)
draw()
assert(labels["已启用 0 项 · 只读"], "Guest Back did not restore the rules entry")
status.phase = phaseValues.waiting
draw()
assert(#renderedMarks == 0, "Loading a saved character displayed unrelated lobby-choice marks")
assert(not labels["房间规则"], "Rules page survived a lobby lifecycle change")

labels = {}
_IsaacLanMenuRender(false, false, 0, "", -1000, -1000, false, "", "")
assert(labels["正在重连…"] and not labels["正在当前层归队 · 队友继续游戏"])

-- Future independent checkboxes retain other flags when toggled.
local selected
local rows = model.rows(
    { page = "rules", difficulty = 0, seed = "" },
    { phase = 2, hosting = 1, players = 2, slot = 0, roomOptions = 3 },
    { 0 },
    {},
    {
        character = tostring,
        connected = function()
            return true
        end,
        command = function(action, value)
            selected = { action, value }
        end,
        options = { { flag = 1, name = "first" }, { flag = 2, name = "second" } },
    }
)
for _, row in ipairs(rows) do
    if row.label == "first" then
        assert(row.checked)
        row.action()
        assert(selected[1] == "room_options" and selected[2] == "2")
    end
end
-- Overflow remains a six-row viewport with an independently positioned Back.
for i = 1, 11 do
    options[#options + 1] = { flag = 1 << i, name = "规则 " .. i, shortName = "规" .. i }
end
status.phase, status.hosting, status.slot, status.savedPlayers = 2, 1, 0, 0
status.roomOptions = 1 | (1 << 2) | (1 << 10)
_IsaacLanMenuOpen(true)
draw()
assert(labels["状态同步 · 规则：友伤 +2"] and not labels["[x] 队友伤害"])
for _ = 1, 4 do
    draw(40)
end
draw(13)
draw()
local function visibleRules()
    local count = 0
    for label, point in pairs(labelPositions) do
        if label:match("^%[[ x]%]") then
            count = count + 1
            assert(point.y >= 100 and point.y <= 185, "Rule escaped its viewport")
        end
    end
    assert(count == 6 and labelPositions["返回"].y == 214)
end
visibleRules()
assert(labels["1-6 / 12"] and labels["[ ] 规则 5"] and not labels["[ ] 规则 6"])
for _ = 1, 6 do
    draw(40)
end
draw()
visibleRules()
assert(labels["2-7 / 12"] and not labels["[x] 队友伤害"] and labels["[ ] 规则 6"])
local previousMask = status.roomOptions
draw(13)
draw()
assert(status.roomOptions == (previousMask | (1 << 6)) and labels["已启用 4 项"])
for _ = 1, 6 do
    draw(40)
end
draw()
visibleRules()
assert(labels["7-12 / 12"] and labels["[ ] 规则 11"])
draw(13) -- Back stays accessible after the final rule.
draw()
assert(labels["状态同步 · 规则：友伤 +3"])
draw(13)
draw()
assert(labels["1-6 / 12"], "Reopening rules retained an unrelated scroll offset")
previousCommands = #commands
draw(0, true, 180, 202, true) -- Mouse page-down control.
draw()
visibleRules()
assert(labels["7-12 / 12"] and #commands == previousCommands)
draw(0, true, 159, 202, true) -- Mouse page-up control.
draw()
assert(labels["1-6 / 12"])
previousMask = status.roomOptions
draw(0, true, 70, 117, true) -- Adjacent hitboxes must not toggle two rules.
assert(#commands == previousCommands + 1 and status.roomOptions == (previousMask ~ 2))
draw()
assert(labels["[x] 规则 1"] and labels["[x] 队友伤害"])
draw(0, true, 70, 217, true) -- Fixed Back also works with the mouse.
draw()
assert(labels["状态同步 · 规则：友伤 +4"])
-- A challenge adds a guest status row; Back still selects the actual rules entry.
status.hosting, status.slot, status.challenge = 0, 1, 1001
_IsaacLanMenuOpen(true)
draw()
for _ = 1, 3 do
    draw(40)
end
draw(13)
draw()
assert(labels["已启用 5 项 · 只读"])
previousCommands = #commands
draw(0, true, 70, 117, true)
assert(#commands == previousCommands, "Read-only mouse click sent a mutation")
draw(27)
draw(13)
draw()
assert(labels["已启用 5 项 · 只读"], "Challenge guest returned to the wrong row")
for i = #options, 2, -1 do
    options[i] = nil
end
-- Lock both the lobby entry and a rules page left open when the challenge changes.
local ordinaryChallenges = _IsaacLan.net_challenges
_IsaacLan.net_challenges = function()
    local definitions = ordinaryChallenges()
    definitions["1003"] = {
        id = 1003,
        name = "吃鸡",
        character = 0,
        difficulty = 0,
        roomOptionsLocked = true,
        available = true,
        team_available = true,
    }
    return definitions
end
status.challenge, status.roomOptions = 1003, 1
status.hosting, status.slot = 1, 0
draw()
assert(labels["已启用 1 项 · 只读"])
previousCommands = #commands
draw(13)
draw(0, true, 70, 100, true)
assert(#commands == previousCommands and status.roomOptions == 1)
draw(27)
for _, host in ipairs({ 0, 1 }) do
    status.hosting, status.slot = host, 1 - host
    _IsaacLanMenuOpen(true)
    draw()
    local point = assert(labelPositions["状态同步 · 规则：友伤"])
    draw(0, true, point.x + 5, point.y + 2, true)
    draw(13)
    draw()
    assert(labels["状态同步 · 规则：友伤"] and not labels["已启用 1 项 · 只读"])
    local ui = { page = "lan", difficulty = 0, seed = "" }
    local lockedRows = model.rows(ui, status, { 0 }, _IsaacLan.net_challenges(), {
        character = tostring,
        options = options,
        command = function()
            error("Locked room rule sent a command")
        end,
    })
    for _, row in ipairs(lockedRows) do
        if row.label == "状态同步 · 规则：友伤" then
            assert(not row.enabled)
            row.action()
            assert(ui.page == "lan", "Locked room rules opened their editor")
        end
    end
end
status.challenge, status.hosting, status.slot = 0, 1, 0
draw()
local point = assert(labelPositions["状态同步 · 规则：友伤"])
draw(0, true, point.x + 5, point.y + 2, true)
draw()
assert(labels["已启用 1 项"] and not labels["已启用 1 项 · 只读"])
draw(13)
assert(status.roomOptions == 0, "Leaving the locked challenge did not restore editing")
print("PASS personal completion layers, host-only independent rules and resume selection")
print("PASS rules submenu, summaries, scrolling, read-only updates and keyboard/mouse navigation")
print("PASS locked challenge rules on both peers, stale rules pages and returning to ordinary mode")

-- Selecting an early challenge moves focus to lobby row 3. That focus change
-- must not activate challenge row 3 again during the same render pass.
_IsaacLan.net_challenges = function()
    local result = {}
    for id, name in pairs({
        [1001] = "恶魔形态",
        [1002] = "运气游戏",
        [1003] = "吃鸡",
        [1004] = "超大房间",
        [1005] = "你的准星",
        [1006] = "挑战45",
        [1007] = "捕风捉影",
        [1008] = "幺幺幺九",
        [1009] = "圣诞快乐",
    }) do
        result[tostring(id)] = {
            id = id,
            name = name,
            character = 65535,
            difficulty = 0,
            available = true,
            team_available = true,
        }
    end
    return result
end
status.phase, status.hosting, status.slot, status.challenge = 2, 1, 0, 1001
for index = 1, 9 do
    _IsaacLanMenuOpen(true)
    draw(40)
    draw(40)
    draw(13) -- Selected challenge's mode row opens the list.
    for _ = 2, index do
        draw(40)
    end
    local before = #commands
    draw(13)
    assert(status.challenge == 1000 + index, "Challenge selection was overwritten in one frame")
    assert(#commands == before + 1, "A confirmation activated multiple menu rows")
end
_IsaacLanMenuOpen(true)
draw(40)
draw(40)
draw(13)
draw()
assert(labels["1-6 / 9"] and labels["1006 挑战45"] and not labels["1007 捕风捉影"])
assert(labelPositions["返回"].y == 214)
local beforePage = #commands
draw(0, true, 180, 202, true)
assert(labels["4-9 / 9"] and labels["1009 圣诞快乐"] and not labels["1001 恶魔形态"])
assert(#commands == beforePage and labelPositions["返回"].y == 214)
draw(0, true, 159, 202, true)
assert(labels["1-6 / 9"] and #commands == beforePage)
draw(0, true, 180, 202, true)
local last = labelPositions["1009 圣诞快乐"]
draw(0, true, last.x, last.y, true)
assert(status.challenge == 1009 and #commands == beforePage + 1)
draw(13)
draw()
assert(labels["1-6 / 9"], "Reopening challenges must reset its scroll")
local allChallenges = _IsaacLan.net_challenges
_IsaacLan.net_challenges = function()
    local definitions = allChallenges()
    definitions["1004"].team_available = false
    return definitions
end
local locked = labelPositions["1004 超大房间"]
draw(0, true, locked.x, locked.y, true)
assert(labels["全员需解锁子宫"] and not labels["全员需解锁底片与里该隐"])
draw(0, true, 65, 216, true)
assert(not labels["全员需解锁子宫"] and #commands == beforePage + 1)
_IsaacLan.net_challenges = allChallenges
print("PASS challenge paging, fixed Back, unlock hints and single activation")

-- Drive the actual menu entry with the same extra arguments as the native
-- frontend, proving the notice owns input before any ordinary menu action.
local continued, exited = 0, 0
_IsaacLan.update_continue = function()
    continued = continued + 1
    updateVersion = ""
end
_IsaacLan.update_exit = function()
    exited = exited + 1
    updateVersion = ""
    return true
end
status.phase, status.prepared, status.recovering = _IsaacLan.net_phases().idle, false, false
updateVersion = "0.7.1"
dofile(root .. "/src/bridge/presentation/menu.lua")
local commandsBefore = #commands
draw(13, false)
assert(labels["新版 Isaac LAN 已下载"] and exited == 0)
draw(0, false)
draw(40, false)
draw(13, false)
assert(continued == 1 and exited == 0 and #commands == commandsBefore)
for _ = 1, 20 do
    draw(0, false)
    assert(not labels["新版 Isaac LAN 已下载"])
end
dofile(root .. "/src/bridge/presentation/menu.lua")
draw(0, false)
assert(
    not labels["新版 Isaac LAN 已下载"],
    "Rebuilding Lua cannot reopen a dismissed native notice"
)
updateVersion = "0.7.2"
draw(0, false)
draw(0, false)
draw(13, false)
assert(exited == 1 and #commands == commandsBefore)
print("PASS menu integration: update input ownership, continue, reconstruction and default exit")

-- Auto teleport is one rule with a nested, independently selectable type list.
local teleportChallenges = _IsaacLan.net_challenges
_IsaacLan.net_challenges = function()
    local definitions = teleportChallenges()
    definitions["1003"].roomOptionsLocked = true
    return definitions
end
local expectedOptions = dofile(root .. "/tests/fixtures/room_options.lua")(RoomType)
for i, definition in ipairs(expectedOptions) do
    options[i] = definition
end
local allRoomFlags = options[4].flag
local bossFlag, hiddenFlag = options[4].groups[2].flag, options[4].groups[5].flag
local function clickLabel(label)
    local at = assert(labelPositions[label], "Missing visible menu label: " .. label)
    draw(0, true, at.x + 3, at.y + 2, true)
    draw()
end
status.phase, status.hosting, status.slot, status.challenge = 2, 1, 0, 0
status.roomOptions, status.savedPlayers, status.ready0, status.ready1 = 7, 0, 1, 1
_IsaacLanMenuOpen(true)
draw()
clickLabel("状态同步 · 规则：友伤 +2")
clickLabel("自动传送：关闭 >")
assert(labels["自动传送"] and labels["已选 0 类"] and labels["1-6 / 9"])
assert(status.ready0 == 1 and status.ready1 == 1, "Opening the type list cleared readiness")
clickLabel("[ ] Boss 房")
assert(not labels["[ ] 干净卧室"] and not labels["[ ] 传送出口"])
assert(status.roomOptions == (7 | bossFlag) and labels["已选 1 类"])
assert(status.ready0 == 0 and status.ready1 == 0)
-- Scroll to the hidden-room group, whose ultra-secret flag exceeds 32 bits.
for _ = 1, 3 do
    draw(40)
end
draw()
assert(labels["[ ] 隐藏房"] and labelPositions["返回"].y == 214)
clickLabel("[ ] 隐藏房")
assert(status.roomOptions == (7 | bossFlag | hiddenFlag) and labels["已选 2 类"])
draw(27)
draw()
assert(labels["自动传送：2 类 >"] and labels["已启用 4 项"])
draw(13)
draw()
assert(labels["1-6 / 9"], "Nested Back did not restore the auto-teleport entry")
clickLabel("全选")
assert(status.roomOptions == (7 | allRoomFlags) and labels["已选 7 类"])
clickLabel("清空")
assert(status.roomOptions == 7 and labels["已选 0 类"], "Clear removed unrelated rules")
clickLabel("[ ] Boss 房")
-- A challenge can lock a page already open; no stale action may change rules.
status.challenge = 1003
draw()
previousCommands = #commands
clickLabel("清空")
clickLabel("[x] Boss 房")
assert(#commands == previousCommands and labels["已选 1 类 · 只读"])
status.challenge, status.hosting, status.slot = 0, 0, 1
draw()
previousCommands = #commands
clickLabel("全选")
clickLabel("清空")
clickLabel("[x] Boss 房")
draw(32)
assert(#commands == previousCommands, "Guest edited auto teleport through the submenu")
status.roomOptions = 7 | bossFlag | hiddenFlag -- authoritative update while guest is viewing
status.savedOptions = status.roomOptions
draw()
assert(labels["已选 2 类 · 只读"])
draw(27)
draw(13)
draw()
assert(labels["自动传送"] and labels["已选 2 类 · 只读"])
status.phase = phaseValues.waiting
draw()
assert(not labels["自动传送"], "Nested type list survived leaving the lobby")
print(
    "PASS auto teleport: seven room groups, high bits, bulk actions, nested Back and guest read-only updates"
)

local groupedUi = { page = "autoTeleport", difficulty = 0, seed = "" }
local groupedStatus = {
    phase = 2,
    hosting = 1,
    roomOptions = 7 | (options[4].firstRoomFlag << (RoomType.ROOM_BOSS - RoomType.ROOM_DEFAULT)),
}
local changed
local groupedRows = model.rows(groupedUi, groupedStatus, {}, {}, {
    options = options,
    command = function(action, value)
        changed = { action, tonumber(value) }
    end,
})
assert(
    #groupedRows == 10,
    "The simplified menu must contain seven groups, two bulk actions and Back"
)
for _, row in ipairs(groupedRows) do
    if row.label == "Boss 房" then
        assert(row.checked)
        row.action()
        assert(
            changed[1] == "room_options" and changed[2] == 7,
            "A partial old group toggled its unselected members on"
        )
    end
end

-- Use the same open menu while the game changes language. Plus retains the
-- existing Chinese LAN page in every game locale. User input stays verbatim.
do
    remembered = { "", 29506 }
    status = { phase = 0, hosting = 0, players = 0 }
    Options.Language = "en"
    dofile(root .. "/src/bridge/presentation/menu.lua")
    _IsaacLanMenuOpen(true)
    draw()
    if vanilla then
        assert(
            labels["LAN Co-op"]
                and labels["Create Room"]
                and labels["Enter Host IP"]
                and labels["Port: 29506"]
        )
        assert(labels["Join Room"] and labels["Back"] and not labels["局域网联机"])
        status = {
            phase = 2,
            hosting = 1,
            players = 2,
            slot = 0,
            choice0 = 23,
            choice1 = 0,
            eligible0 = true,
            eligible1 = true,
            ready1 = 1,
            connected = 3,
            transport = "udp",
            port = 29506,
        }
        draw()
        assert(
            labels["Tainted Cain"]
                and labels["Isaac"]
                and labels["Seed: Random"]
                and labels["Open Slot"]
        )
        assert(labels["State sync · Rules: None"] and labels["Choosing"] and labels["Ready"])
        for _ = 1, 4 do
            draw(40)
        end
        draw(13)
        draw()
        assert(labels["Room Rules"] and labels["[ ] Friendly Fire"])
        Options.Language = "zh"
        draw()
        assert(labels["房间规则"] and labels["[ ] 队友伤害"] and not labels["Room Rules"])
        Options.Language = "fr"
        draw()
        assert(labels["Room Rules"] and labels["Back"])
        status = {
            phase = 4,
            compatibilityError = { reason = "version", localVersion = "1.2", remoteVersion = "2.3" },
        }
        draw()
        assert(labels["Cannot join: Isaac LAN versions differ"] and labels["Host: 2.3 / You: 1.2"])
        status.compatibilityError = nil
        status.modError = { reason = "files", missing = { "GoodTrip" }, extra = { "A", "B" } }
        draw()
        assert(
            labels["Mods differ from the host"]
                and labels["Missing: GoodTrip"]
                and labels["Extra: A, B"]
        )
        status.modError = nil
    else
        assert(labels["局域网联机"] and labels["创建房间"] and not labels["Create Room"])
    end
    Options.Language = "zh"
end
print("PASS live Chinese and English Repentance LAN, English fallback and original Plus locale")

do
    status = { phase = 0, steamAvailable = true }
    if _IsaacLan.menu_official then
        local originalOfficial = _IsaacLan.menu_official
        local officialCalls = 0
        _IsaacLan.menu_official = function()
            officialCalls = officialCalls + 1
        end
        _IsaacLanMenuOpen(false)
        draw()
        local steam = assert(labelPositions["Steam 联机"])
        assert(draw(13, true, steam.x, steam.y, true), "Click on Steam opened official Online")
        draw()
        assert(labels["创建私人房间"] and officialCalls == 0)
        _IsaacLanMenuOpen(false)
        draw()
        assert(
            draw(13, true, -100, -100, true) and officialCalls == 0,
            "Off-menu click confirmed a row"
        )
        assert(not draw(13) and officialCalls == 1, "Explicit official Online lost confirmation")
        _IsaacLan.menu_official = originalOfficial
    end
    local longName = string.rep("地下室", 12)
    _IsaacLan.net_steam_list = function()
        return {
            { id = "1", name = longName, players = 1, limit = 4, pingMs = 50 },
            { id = "2", name = "Caves", players = 2, limit = 4 },
        }
    end
    _IsaacLanMenuOpen(false)
    draw()
    if _IsaacLan.menu_official then
        draw(40)
    end
    draw(40)
    draw(13)
    draw(40)
    draw(13)
    draw()
    local known, missing =
        assert(labelPositions["状态同步  1/4  50ms"]),
        assert(labelPositions["状态同步  2/4  --ms"])
    assert(known.x == missing.x and known.y < missing.y and labelPositions.Caves)
    local prefix
    for label, at in pairs(labelPositions) do
        if label:sub(-#"…") == "…" and at.y == known.y then
            prefix = label:sub(1, -#"…" - 1)
            assert(at.x < known.x)
        end
    end
    assert(prefix and #prefix > 0 and utf8.len(prefix) and longName:sub(1, #prefix) == prefix)
end

do
    status = { phase = 0, transport = "udp", steamAvailable = true }
    _IsaacLanMenuOpen(true, "steam")
    draw()
    assert(labels["创建私人房间"] and not labels["输入房主的 IP"])
    status.transport, status.steamCanRejoin = "steam", true
    _IsaacLanMenuOpen(true, "steam")
    draw()
    assert(labels["重连游戏"] and labels["离开房间"] and not labels["创建私人房间"])
    local before = #commands
    assert(not draw(27))
    assert(#commands == before, "Hiding the room menu discarded Steam membership")
    _IsaacLanMenuOpen(false)
    draw(13)
    assert(commands[#commands][1] == "steam_rejoin")
    draw(40)
    draw(13)
    assert(commands[#commands][1] == "close")
    status.transport, status.steamCanRejoin = "udp", false
    draw()
    assert(labels["创建私人房间"] and not labels["重连游戏"])
    _IsaacLanMenuOpen(true, "lan")
    draw()
    assert(labels["输入房主的 IP"] and not labels["创建私人房间"])
end

do
    -- The Steam overlay has already obtained consent. No pause-menu action is needed.
    status = {
        phase = phaseValues.idle,
        transport = "steam",
        steamCanRejoin = true,
        steamInvite = "original-room",
        steamInviteRejoin = true,
    }
    local before = #commands
    _IsaacLanMenuOpen(true, "steam")
    draw()
    draw()
    assert(#commands == before + 1 and commands[#commands][1] == "steam_accept")
    status.steamInvite = nil
    draw()
    status.phase, status.steamInvite, status.recovering = phaseValues.failed, "original-room", true
    draw()
    assert(#commands == before + 2 and commands[#commands][1] == "steam_accept")
    status.steamInvite = nil
    draw()
    status.phase, status.transport, status.steamInvite, status.steamInviteRejoin =
        phaseValues.idle, "udp", "cold-start-room", false
    draw()
    assert(commands[#commands][1] == "steam_accept" and #commands == before + 3)
end
