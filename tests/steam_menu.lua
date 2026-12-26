local root = assert(arg[1])
local phase = dofile(root .. "/tests/fixtures/net_phases.lua")
local model = dofile(root .. "/src/bridge/presentation/menu_model.lua")(
    phase,
    dofile(root .. "/tests/fixtures/net_commands.lua"),
    dofile(root .. "/src/bridge/core/endpoint.lua"),
    dofile(root .. "/src/bridge/presentation/menu_characters.lua")(),
    string.format
)
local ui = { page = "modes", port = "30220", ip = "", errorText = "" }
local status = { phase = phase.idle, steamAvailable = true }
local room = { id = "109775243000000001", name = "Room", players = 7, limit = 8, pingMs = 50 }
local other = { id = "109775243000000002", name = "Other", players = 1, limit = 8 }
local rooms = { room, other }
local action, value
local deps = {
    native = {
        menu_official = function() end,
        net_steam_list = function()
            return rooms
        end,
    },
    command = function(name, arg)
        action, value = name, arg
    end,
    hide = function() end,
}
local choices, challenges = { 0, 1, 2 }, {}
local function byLabel()
    local result = {}
    for _, row in ipairs(model.rows(ui, status, choices, challenges, deps)) do
        result[row.label .. (row.value and "  " .. row.value or "")] = row
    end
    return result
end
local menu = byLabel()
assert(menu["官方联机"] and menu["局域网联机"] and menu["Steam 联机"])
menu["Steam 联机"].action()
byLabel()["创建私人房间"].action()
assert(action == "steam_create")
byLabel()["公开房间"].action()
assert(action == "steam_browse" and ui.page == "steamList")
menu = byLabel()
assert(menu["Other  状态同步  1/8  --ms"].roomSummary == "状态同步  1/8  --ms")
assert(menu["Room  状态同步  7/8  50ms"].roomName == "Room")
room.lockstep = true
assert(byLabel()["Room  帧同步  7/8  50ms"].roomName == "Room")
room.lockstep = false
ui.selection = 2
other.pingMs = 0
rooms = { other, room }
local sorted = model.rows(ui, status, {}, {}, deps)
assert(sorted[2].label == "Other  状态同步  1/8  0ms" and ui.selection == 3)
sorted[ui.selection].action()
assert(action == "steam_join" and value == room.id)
rooms = { other }
assert(byLabel()["刷新"] and ui.selection == 1)
ui.selection = 3
rooms = { other, room }
assert(byLabel()["返回"] and ui.selection == 4)
status.steamBusy = true
assert(not byLabel()["Room  状态同步  7/8  50ms"].enabled)
byLabel()["返回"].action()
assert(action == "steam_cancel" and ui.page == "steam")
ui.page, status.phase, status.hosting, status.transport = "steamOptions", phase.lobby, 1, "steam"
byLabel()["可见性：私人"].action()
assert(action == "steam_visibility")
status.hosting = 0
assert(not byLabel()["可见性：私人"])
byLabel()["邀请 Steam 好友"].action()
assert(action == "steam_invite")
ui.page, status.phase, status.transport, status.steamBusy = "steamInvite", phase.idle, "udp", false
byLabel()["忽略邀请"].action()
assert(action == "steam_dismiss" and ui.page == "modes")
status.steamAvailable = false
assert(not byLabel()["Steam 联机"] and byLabel()["局域网联机"])
-- Exercise the actual settings adapter and navigation, including a filter
-- that excludes rooms with no latency sample and one-click saved hosting.
local values = {
    ["network.sync_mode"] = "state",
    ["network.input_hz"] = "60",
    ["logging.level"] = "INFO",
    ["players.others_opacity"] = "100",
    ["players.disconnect_bot"] = "false",
    ["players.movement_prediction"] = "true",
    ["diagnostics.performance"] = "false",
    ["diagnostics.sample_interval_ms"] = "1000",
    ["chat.toggle_key"] = "192",
    ["chat.background_opacity"] = "70",
    ["chat.background_image"] = "",
    ["chat.background_color"] = "000000",
    ["chat.border_color"] = "000000",
    ["chat.text_color"] = "ffffff",
}
deps.native.menu_settings = function()
    return values
end
deps.native.menu_text_begin = function(initial, kind)
    assert(initial == "192" and kind == "setting")
end
deps.native.net_saved_info = function()
    error("Opening a transport menu must not look up a save")
end
deps.settings = dofile(root .. "/src/bridge/presentation/settings.lua")(
    deps.native,
    string.format,
    function(k, v)
        if v == "bad" then
            return false, "invalid"
        end
        values[k] = v
        return true
    end
)
other.pingMs = nil
status.steamAvailable = true
assert(not byLabel()["设置"])
byLabel()["局域网联机"].action()
assert(byLabel()["创建房间"] and not byLabel()["按存档建房 · 状态同步"])
byLabel()["设置"].action()
assert(ui.page == "settings")
byLabel()["建房同步模式  状态同步"].change(1)
assert(values["network.sync_mode"] == "lockstep")
byLabel()["队友不透明度  100%"].change(-1)
assert(values["players.others_opacity"] == "95")
byLabel()["断线托管  关闭"].action()
assert(values["players.disconnect_bot"] == "true")
byLabel()["聊天键码  192"].action()
assert(ui.settingKey == "chat.toggle_key" and not deps.settings.apply(ui, ui.settingKey, "bad"))
assert(ui.errorText ~= "" and values[ui.settingKey] == "192")
assert(deps.settings.apply(ui, ui.settingKey, "119") and ui.errorText == "")
ui.editing = nil
byLabel()["返回"].action()
assert(ui.page == "lan")
byLabel()["返回"].action()
byLabel()["Steam 联机"].action()
assert(not byLabel()["按存档建房 · 帧同步"])
byLabel()["创建私人房间"].action()
assert(action == "steam_create" and value == "")
byLabel()["公开房间"].action()
byLabel()["筛选"].action()
byLabel()["延迟上限  不限"].change(1)
byLabel()["返回"].action()
assert(ui.steamRooms == nil)
menu = byLabel()
assert(#ui.steamRooms == 1 and ui.steamRooms[1] == room)
room.challenge = true
assert(#deps.settings.filtered(rooms, { challenge = "挑战", players = 7, mode = "state" }) == 1)
assert(
    #deps.settings.filtered(rooms, { challenge = "挑战", players = 7, mode = "lockstep" }) == 0
)
ui.page, status.phase, status.hosting = "rules", phase.lobby, 1
deps.options = {
    { key = "friendlyFire", name = "友伤", flag = 1 },
    { key = "sharedClearCharge", name = "充能", flag = 2 },
    { key = "autoTeleport", name = "传送", flag = 8, groups = {} },
}
byLabel()["规则预设"].action()
byLabel()["协作共享"].action()
assert(action == "room_options" and tonumber(value) == 10)
model.back(ui)
status.hosting = 0
assert(not byLabel()["规则预设"])

ui.page, ui.seed, ui.difficulty = "lan", "", 0
status.hosting, status.players, status.ready0, status.eligible0 = 1, 1, 1, true
deps.character = function(id)
    return "Character " .. id
end
deps.native.max_players = 8
status.choice0 = 0
assert(byLabel()["开始游戏"].enabled)
byLabel()["开始游戏"].action()
assert(action == "start" and value == "RANDOM:0:0:0:0:0")
status.savedPlayers = 1
byLabel()["继续上次联机"].action()
assert(action == "resume" and value == "")
challenges["1"] = { requiredPlayers = 2, character = 1, name = "Challenge", id = 1 }
status.challenge = 1
assert(not byLabel()["需要 2 名玩家"].enabled and not byLabel()["继续上次联机"])
byLabel()["LANBot"].action()
byLabel()["添加 LANBot"].action()
assert(action == "bots" and value[1] == 1)
status.players, status.botCount, status.choice1 = 2, 1, 1
status.ready1, status.eligible1 = 1, true
assert(not byLabel()["P2  Character 1"].enabled)
status.challenge = 0
byLabel()["P2  Character 1"].change(-1)
assert(action == "bots" and value[1] == 0)
byLabel()["移除 P2"].action()
assert(action == "bots" and #value == 0)
status.players, status.choice7 = 8, 1
byLabel()["添加 LANBot"].action()
assert(ui.errorText == "房间已满")
status.players = 2
byLabel()["返回"].action()
assert(ui.page == "lan" and byLabel()["开始游戏"].enabled)
assert(byLabel()["继续上次联机"].enabled)
status.botCount = 0
assert(not byLabel()["继续上次联机"].enabled)
status.hosting = 0
assert(not byLabel()["LANBot"])
