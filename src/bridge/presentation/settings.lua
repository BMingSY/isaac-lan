-- The native parser validates each write. The menu retains only values
-- acknowledged by the local configuration store.
return function(native, text, save)
    local settings = {}
    local toggle = { "false", "true" }
    local labels = {
        state = "状态同步",
        lockstep = "帧同步",
        ["false"] = "关闭",
        ["true"] = "开启",
    }
    local definitions = {
        { "建房同步模式", "network.sync_mode", { "state", "lockstep" } },
        { "队友不透明度", "players.others_opacity", "percent" },
        { "移动预测", "players.movement_prediction", toggle },
        { "断线托管", "players.disconnect_bot", toggle },
        { "输入频率", "network.input_hz", { "30", "60" }, " Hz" },
        { "聊天键码", "chat.toggle_key" },
        { "聊天背景不透明度", "chat.background_opacity", "percent" },
        { "聊天背景图", "chat.background_image" },
        { "背景色", "chat.background_color" },
        { "边框色", "chat.border_color" },
        { "文字色", "chat.text_color" },
        { "日志等级", "logging.level", { "DEBUG", "INFO", "WARN", "ERROR" } },
        { "性能统计", "diagnostics.performance", toggle },
        { "采样间隔", "diagnostics.sample_interval_ms", nil, " ms" },
    }
    local function cycle(options, value, delta)
        for index, option in ipairs(options) do
            if value == option then
                return options[(index + delta - 1) % #options + 1]
            end
        end
        return options[1]
    end
    function settings.open(ui, page, index)
        ui.settingsReturn = { page = ui.page, index = index, scroll = ui.listScroll }
        ui.page, ui.selection, ui.listScroll, ui.errorText = page, 1, 1, ""
        if page == "settings" then
            ui.values = native.menu_settings()
        end
    end
    function settings.apply(ui, key, value)
        local ok, reason = save(key, value)
        if ok then
            ui.values = native.menu_settings()
            ui.errorText = reason and "背景图无法加载，已使用纯色" or ""
        else
            ui.errorText = reason == "invalid" and "设置值无效，请检查后重试"
                or "无法保存设置，请检查配置文件"
        end
        return ok
    end
    function settings.rows(ui, row)
        for _, definition in ipairs(definitions) do
            local name, key, options, unit = table.unpack(definition, 1, 4)
            local current = ui.values[key]
            local display = text(labels[current] or (current == "" and "无" or current))
            if key == "chat.background_image" and current ~= "" then
                display = current:match("[^/\\]+$") or current
            end
            local function change(delta)
                local value
                if options == "percent" then
                    local number = tonumber(current)
                    value = tostring(
                        number == 100 and delta > 0 and 0
                            or number == 0 and delta < 0 and 100
                            or math.max(0, math.min(100, number + delta * 5))
                    )
                else
                    value = cycle(options, current, delta)
                end
                settings.apply(ui, key, value)
            end
            local function edit()
                ui.editing, ui.settingKey, ui.setting, ui.errorText = "setting", key, current, ""
                native.menu_text_begin(current, "setting")
            end
            local function select()
                if options then
                    change(1)
                else
                    edit()
                end
            end
            local item = row(
                text(name),
                select,
                true,
                options and change or nil,
                ui.settingKey == key and "setting" or nil
            )
            item.value = display .. (unit or (options == "percent" and "%" or ""))
        end
    end
    local filters = {
        { "延迟上限", "ping", { 0, 50, 100, 150, 200, 300 }, " ms" },
        { "房间人数", "players", { 0, 1, 2, 3, 4, 5, 6, 7 } },
        { "同步模式", "mode", { 0, "state", "lockstep" } },
        { "房间类型", "challenge", { 0, "普通", "挑战" } },
    }
    function settings.filters(ui, row)
        ui.filters = ui.filters or {}
        for _, def in ipairs(filters) do
            local name, key, options, unit = table.unpack(def, 1, 4)
            local value = ui.filters[key] or 0
            local function change(delta)
                ui.filters[key] = cycle(options, value, delta)
                ui.steamRooms = nil
            end
            local display = value == 0 and text("不限")
                or type(value) == "number" and tostring(value) .. (unit or "")
                or text(labels[value] or value)
            row(text(name), function()
                change(1)
            end, true, change).value =
                display
        end
    end
    function settings.filtered(rooms, f)
        if not f then
            return rooms
        end
        local result = {}
        for _, room in ipairs(rooms) do
            if
                ((f.ping or 0) == 0 or room.pingMs and room.pingMs <= f.ping)
                and ((f.players or 0) == 0 or room.players == f.players)
                and ((f.mode or 0) == 0 or (room.lockstep and "lockstep" or "state") == f.mode)
                and (
                    (f.challenge or 0) == 0
                    or (room.challenge and "挑战" or "普通") == f.challenge
                )
            then
                result[#result + 1] = room
            end
        end
        return result
    end
    function settings.presets(row, definitions, command)
        local teleport, shared = 0, 0
        for _, def in ipairs(definitions) do
            if def.key == "autoTeleport" then
                teleport = def.flag
            elseif def.key ~= "friendlyFire" then
                shared = shared | def.flag
            end
        end
        local function preset(name, mask)
            row(text(name), function()
                command("room_options", tostring(mask))
            end)
        end
        preset("自由探索", 0)
        preset("全队同行", teleport)
        if shared ~= 0 then
            preset("协作共享", shared | teleport)
        end
    end
    return settings
end
