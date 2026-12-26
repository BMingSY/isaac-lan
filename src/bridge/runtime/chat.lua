return function(deps, wire)
    local party = deps.party
    local limits = deps.limits
    local dice = deps.dice
    local chat = { messages = {}, bubbles = {}, emotes = {}, revision = 0 }
    local nonce, sequence, outputSequence = deps.nonce(), 0, 0
    local executingOwner
    local seen, outputSeen, commands, outbox = {}, {}, {}, {}
    local function length(text)
        if type(text) ~= "string" or text:find("[%z\1-\8\11\12\14-\31\127]") then
            return nil
        end
        return utf8.len(text)
    end
    local function append(value)
        value.time = deps.clock()
        chat.messages[#chat.messages + 1] = value
        if #chat.messages > limits.history then
            table.remove(chat.messages, 1)
        end
        chat.revision = chat.revision + 1
        if value.bubble then
            chat.bubbles[value.owner] = value
        end
    end
    local function send(slot, bytes)
        local queued = false
        for _, item in ipairs(outbox) do
            queued = queued or item.slot == slot
        end
        if not queued and deps.send(slot, bytes) then
            return true
        end
        if #outbox >= 64 then
            return false
        end
        outbox[#outbox + 1] = { slot = slot, bytes = bytes, expires = deps.clock() + 5000 }
        return true
    end
    -- Visibility and bubble presentation are independent. Host output may be
    -- addressed to the command's owner, room or entire party.
    function chat.output(text, options)
        options = options or {}
        assert(
            options.audience == nil
                or options.audience == "self"
                or options.audience == "party"
                or options.audience == "room"
        )
        local info = deps.info()
        local count = length(text)
        if not count or #text > limits.commandBytes or text == "" then
            return false
        end
        local owner = options.owner or executingOwner or info.slot
        if type(owner) ~= "number" or owner % 1 ~= 0 or owner < 0 or owner >= info.players then
            return false
        end
        local party, room = options.audience == "party", options.audience == "room"
        if (party or room or owner ~= info.slot) and info.hosting ~= 1 then
            return false
        end
        local origin
        if room then
            origin = info.ready == 1 and deps.context(owner)
            if not origin or origin.index == nil or origin.dimension == nil then
                return false
            end
            text = "【房间】" .. text
            if #text > limits.commandBytes then
                return false
            end
        end
        local function receives(slot)
            if room then
                local context = deps.context(slot)
                return context
                    and context.index == origin.index
                    and context.dimension == origin.dimension
            end
            return party or slot == owner
        end
        local value = {
            text = text,
            owner = owner,
            kind = options.kind or "system",
            bubble = options.bubble == true,
        }
        if receives(info.slot) then
            append(value)
        end
        if party or room or owner ~= info.slot then
            outputSequence = outputSequence + 1
            value.sequence, value.nonce = outputSequence, nonce
            local bytes = wire.encodeOutput(value)
            for slot = 1, info.players - 1 do
                if (info.connected & ~(info.bots or 0) & (1 << slot)) ~= 0 and receives(slot) then
                    send(slot, bytes)
                end
            end
        end
        return true
    end
    local function errorTo(text, owner)
        return chat.output(text, { owner = owner, audience = "self" })
    end
    local function scope(text)
        local body = text:match("^(.-)%s+%-%-room%s*$")
        if body then
            return body, "room"
        end
        return text, "party"
    end
    local function parseRebirth(args)
        local target = args:match("^%s*(.-)%s*$"):lower()
        if target == "" or target == "self" then
            return { kind = "rebirth", target = "self" }
        end
        local number = party.number(target:match("^(%d+)p?$") or target:match("^p(%d+)$"))
        if number then
            return { kind = "rebirth", target = number - 1 }
        end
        return nil,
            "用 /rebirth 让自己重生，或用 /rebirth 2p 让队友重生（1p 至 8p）"
    end
    local function revive(owner, target)
        local slot = target == "self" and owner or target
        local result = deps.revive(slot)
        if result == "revived" then
            return string.format("%dP 已重生", slot + 1)
        elseif result == "alive" then
            return string.format("%dP 当前不是合作幽灵", slot + 1)
        elseif result == "offline" then
            return string.format("%dP 未在线", slot + 1)
        elseif result == "forbidden" then
            return "当前挑战禁止合作复活"
        end
        return "当前无法重生"
    end
    function chat.parse(text)
        local count = length(text)
        if not count or #text > limits.commandBytes then
            return nil, "输入无效或命令过长"
        end
        text = text:gsub("[\r\n\t]", " "):gsub("^%s+", "")
        if text:match("^%s*$") then
            return nil
        end
        if text:sub(1, 1) ~= "/" then
            -- A pasted Lua command with a missing/mistyped console prefix must
            -- not expose script paths to the party or create a speech bubble.
            local command = text:match("^(%S+)")
            if
                command == "lua"
                or command == "luarun"
                or text:find("%f[%w_]dofile%s*%(")
                or text:find("%f[%w_]loadfile%s*%(")
            then
                return nil, "控制台命令请使用 /console 命令"
            end
            if count > limits.characters then
                return nil, "每条聊天最多 " .. limits.characters .. " 字"
            end
            local body, audience = scope(text)
            if body:match("^%s*$") or text:match("^%-%-room%s*$") then
                return nil, "请输入内容"
            end
            return { kind = "text", text = body, audience = audience }
        end
        local name, args = text:match("^/([^%s]+)%s?(.*)$")
        if not name then
            return nil, "请输入命令"
        end
        local lower = name:lower()
        if lower == "h" or lower == "help" then
            return { kind = "help" }
        end
        if lower == "e" or lower == "echo" then
            return { kind = "echo", text = args }
        end
        local entry = deps.commands.byName[lower]
        if entry and entry.execute then
            return { kind = "custom", entry = entry, name = lower, text = args }
        end
        if lower:match("^[%dd]") then
            local body, audience = scope(text:sub(2))
            local parsed, reason = dice.parse(body, limits.dice)
            if not parsed then
                return nil, reason
            end
            return { kind = "dice", dice = parsed, audience = audience }
        end
        if lower == "settings" and deps.settings then
            return { kind = "settings" }
        end
        if lower == "lanbot" then
            return { kind = "bot", text = args }
        end
        if lower == "opacity" then
            return { kind = "opacity", text = args }
        end
        if lower == "feedback" or lower == "fb" then
            return { kind = "feedback", text = args }
        end
        if lower == "rebirth" then
            return parseRebirth(args)
        end
        if lower == "watch" then
            local number = party.number(args:lower():match("^(%d+)p$"))
            if not number and args:lower() ~= "off" then
                return nil, "用法：/watch 2p 或 /watch off"
            end
            return {
                kind = "teleport",
                target = {
                    kind = "watch",
                    slot = number and tonumber(number) - 1 or -1,
                },
            }
        end
        if lower == "tp" then
            local target, reason = deps.teleport.parse(args)
            if not target then
                return nil, reason
            end
            return { kind = "teleport", target = target }
        end
        if lower == "console" or lower == "c" then
            args = args:gsub("^%s+", "")
            if args == "" then
                return nil, "用法：/console 原版命令，例如 /c giveitem c1"
            end
            local verb, rest = args:match("^(%S+)%s*(.*)$")
            if verb:lower() == "rebirth" then
                return parseRebirth(rest)
            end
            if deps.info().lockstep == 1 and not deps.validLockstepConsole(args) then
                return nil,
                    "帧同步支持 rewind、g、remove、spawn 和 stage，请使用数字编号"
            end
            return { kind = "native", text = args }
        end
        return nil, "未知聊天命令；原版命令请使用 /console 命令"
    end
    local function rollExpression(owner, parsed, audience, draw)
        local info = deps.info()
        if
            (info.hosting ~= 1 and not (info.lockstep == 1 and draw))
            or type(owner) ~= "number"
            or owner % 1 ~= 0
            or owner < 0
            or owner >= info.players
            or (info.connected & (1 << owner)) == 0
        then
            return nil
        end
        local result, total = dice.roll(parsed, draw or deps.roll)
        if not result then
            errorTo("掷骰失败，请重试", owner)
            return nil
        end
        chat.output(
            (owner + 1) .. "P 掷骰：" .. result,
            { owner = owner, audience = audience, bubble = true }
        )
        return total
    end
    -- Gameplay callers retain the numeric single-die API and party audience.
    function chat.roll(owner, sides, draw)
        if type(sides) ~= "number" or sides % 1 ~= 0 or sides < 1 or sides > limits.dice then
            return nil
        end
        return rollExpression(
            owner,
            dice.parse(string.format("d%d", sides), limits.dice),
            "party",
            draw
        )
    end
    local function accept(sender, request)
        local ledger = seen[sender]
        if not ledger or ledger.nonce ~= request.nonce then
            -- A new connection may have a new Lua environment; transport owns
            -- sender identity. Retain old nonces to reject delayed replays.
            ledger = ledger or { retired = {} }
            if ledger.retired[request.nonce] then
                return
            end
            if ledger.nonce then
                ledger.retired[ledger.nonce] = true
            end
            ledger.nonce, ledger.sequence = request.nonce, 0
            seen[sender] = ledger
        end
        if request.sequence <= ledger.sequence then
            return
        end
        ledger.sequence = request.sequence
        if request.id then
            if request.id < 1 or request.id > deps.emotes then
                return
            end
            local value = { owner = sender, id = request.id, time = deps.clock() }
            chat.emotes[sender] = value
            outputSequence = outputSequence + 1
            value.sequence, value.nonce = outputSequence, nonce
            local info, bytes = deps.info(), wire.encodeEmote(value)
            for slot = 1, info.players - 1 do
                if (info.connected & ~(info.bots or 0) & (1 << slot)) ~= 0 then
                    send(slot, bytes)
                end
            end
            return
        end
        local parsed, reason = chat.parse(request.text)
        if parsed and parsed.audience == "room" then
            local info, context = deps.info(), deps.context(sender)
            if info.ready ~= 1 or not context then
                errorTo("房间消息未发送：游戏尚未就绪", sender)
                return
            end
            if
                info.runId ~= request.run
                or info.worldEpoch ~= request.epoch
                or context.index ~= request.room
                or context.dimension ~= request.dimension
            then
                errorTo("房间消息未发送：角色或房间已变化", sender)
                return
            end
        end
        if not parsed then
            if reason then
                errorTo(reason, sender)
            end
        elseif parsed.kind == "text" then
            chat.output(
                parsed.text,
                { owner = sender, audience = parsed.audience, bubble = true, kind = "team" }
            )
        elseif parsed.kind == "dice" then
            rollExpression(sender, parsed.dice, parsed.audience)
        elseif parsed.kind == "native" or parsed.kind == "teleport" or parsed.kind == "rebirth" then
            if deps.info().ready ~= 1 then
                errorTo("命令未执行：游戏尚未就绪", sender)
                return
            end
            if #commands >= 16 then
                errorTo("命令队列已满", sender)
                return
            end
            request.owner, request.command, request.kind =
                sender, parsed.text or parsed.target, parsed.kind
            commands[#commands + 1] = request
        else
            errorTo("此命令在本机执行", sender)
        end
    end
    function chat.submit(text)
        local parsed, reason = chat.parse(text)
        local info = deps.info()
        if not parsed then
            if reason then
                errorTo(reason)
            end
            return false
        end
        if parsed.kind ~= "text" then
            -- Keep the submitted command locally, even when native execution is silent.
            append({
                text = text:gsub("[\r\n\t]", " "),
                owner = info.slot,
                kind = "system",
                command = true,
                bubble = false,
            })
        end
        if parsed.kind == "help" then
            for _, line in ipairs({
                "/h /help：命令帮助",
                "/e /echo 文字：仅自己可见",
                table.concat(dice.help(limits.dice), "\n"),
                "聊天／掷骰末尾加 --room：仅当前房间共享",
                "/c /console 命令：原版控制台",
                "/tp help：传送命令",
                "/rebirth [1p-8p]：让自己或队友重生",
                "/settings：联机设置",
                "/watch 2p 或 off：幽灵跟随",
                "/lanbot help：托管命令",
                "/opacity help：玩家不透明度",
                "/feedback /fb 描述：上传日志并反馈问题",
            }) do
                chat.output(line, { audience = "self" })
            end
            for _, entry in ipairs(deps.commands.entries) do
                if entry.help then
                    chat.output(entry.help, { audience = "self" })
                end
            end
            return true
        elseif parsed.kind == "custom" then
            local entry = parsed.entry
            local ok, result = pcall(entry.execute, parsed.text, {
                ownerId = info.slot + 1,
                name = entry.names[1],
                alias = parsed.name,
            })
            if not ok then
                deps.log(entry.namespace .. " chat_command_error=" .. tostring(result))
                errorTo("Mod 命令执行失败", info.slot)
            elseif
                result ~= nil and not chat.output(result, { owner = info.slot, audience = "self" })
            then
                errorTo("Mod 命令返回的文字无效或过长", info.slot)
            end
            return true
        elseif parsed.kind == "teleport" and parsed.target.kind == "help" then
            chat.output(deps.teleport.help(), { audience = "self" })
            return true
        elseif parsed.kind == "echo" then
            chat.output(parsed.text, { audience = "self" })
            return true
        elseif parsed.kind == "settings" then
            deps.settings()
            return true
        elseif parsed.kind == "bot" then
            chat.output(deps.bot(parsed.text), { audience = "self" })
            return true
        elseif parsed.kind == "opacity" then
            chat.output(deps.opacity(parsed.text), { audience = "self" })
            return true
        elseif parsed.kind == "feedback" then
            chat.output(deps.feedback(parsed.text), { audience = "self" })
            return true
        end
        local context = deps.context(info.slot) or {}
        sequence = sequence + 1
        local request = {
            sequence = sequence,
            nonce = nonce,
            run = info.runId or "",
            epoch = info.worldEpoch or 0,
            room = context.index or 0,
            dimension = context.dimension or 0,
            text = text,
        }
        if info.hosting == 1 then
            accept(info.slot, request)
            return true
        end
        if deps.send(0, wire.encodeRequest(request)) then
            return true
        end
        errorTo("消息未发送，连接尚未就绪")
        return false
    end
    function chat.sendEmote(id)
        if type(id) ~= "number" or id % 1 ~= 0 or id < 1 or id > deps.emotes then
            return false
        end
        sequence = sequence + 1
        local request = { sequence = sequence, owner = 255, id = id, nonce = nonce }
        local info = deps.info()
        if info.hosting == 1 then
            accept(info.slot, request)
            return true
        end
        return deps.send(0, wire.encodeEmote(request))
    end
    function chat.poll()
        local info = deps.info()
        for _ = 1, 32 do
            local sender, bytes = deps.receive()
            if sender == nil then
                break
            end
            local ok, value = pcall(wire.decode, bytes, party.capacity)
            if ok then
                if
                    info.hosting == 1
                    and (
                        value.packet == wire.request
                        or (value.packet == wire.emote and value.owner == 255)
                    )
                then
                    accept(sender, value)
                elseif
                    info.hosting ~= 1
                    and sender == 0
                    and (
                        (
                            value.packet == wire.output
                            and length(value.text)
                            and #value.text <= limits.commandBytes
                        )
                        or (
                            value.packet == wire.emote
                            and value.owner < party.capacity
                            and value.id >= 1
                            and value.id <= deps.emotes
                        )
                    )
                then
                    local last = outputSeen[value.nonce] or 0
                    if value.sequence > last then
                        outputSeen[value.nonce] = value.sequence
                        if value.packet == wire.emote then
                            value.time = deps.clock()
                            chat.emotes[value.owner] = value
                        else
                            append(value)
                        end
                    end
                end
            end
        end
        local pending = outbox
        outbox = {}
        local blocked = {}
        for _, item in ipairs(pending) do
            if item.expires > deps.clock() and (info.connected & (1 << item.slot)) ~= 0 then
                if blocked[item.slot] or not deps.send(item.slot, item.bytes) then
                    blocked[item.slot] = true
                    outbox[#outbox + 1] = item
                end
            end
        end
    end
    function chat.busy()
        return deps.teleport and deps.teleport.busy()
    end
    function chat.schedule(publish, tag)
        local request = commands[1]
        if request and publish(tag, request.owner, wire.encodeRequest(request)) then
            table.remove(commands, 1)
            return true
        end
    end
    function chat.step(sender, bytes)
        if deps.teleport then
            deps.teleport.step()
        end
        local info, request = deps.info()
        if info.lockstep == 1 then
            if not sender then
                return
            end
            local ok, value = pcall(wire.decode, bytes, party.capacity)
            if not ok or value.packet ~= wire.request then
                return
            end
            local parsed = chat.parse(value.text)
            if
                not parsed
                or (
                    parsed.kind ~= "teleport"
                    and parsed.kind ~= "native"
                    and parsed.kind ~= "rebirth"
                )
            then
                return
            end
            request = value
            request.owner, request.command, request.kind =
                sender, parsed.text or parsed.target, parsed.kind
        elseif #commands > 0 then
            request = table.remove(commands, 1)
        else
            return
        end
        local context = deps.context(request.owner)
        if
            info.ready ~= 1
            or (info.connected & (1 << request.owner)) == 0
            or info.runId ~= request.run
            or info.worldEpoch ~= request.epoch
            or not context
            or context.index ~= request.room
            or context.dimension ~= request.dimension
        then
            if info.hosting == 1 then
                errorTo("命令未执行：角色或房间已变化", request.owner)
            end
            return
        end
        executingOwner = request.owner
        local execute = deps.execute
        if request.kind == "teleport" then
            execute = deps.teleport.execute
        elseif request.kind == "rebirth" then
            execute = revive
        end
        local ok, result = pcall(execute, request.owner, request.command)
        executingOwner = nil
        if info.hosting ~= 1 then
            return
        end
        if not ok then
            result = "命令执行失败：" .. tostring(result)
        end
        result = result or "命令未执行：游戏尚未就绪"
        -- Keep native multiline output readable without exceeding wire bounds.
        for line in result:gmatch("[^\r\n]+") do
            while #line > limits.commandBytes do
                local ending = limits.commandBytes
                while line:byte(ending + 1) and line:byte(ending + 1) & 0xc0 == 0x80 do
                    ending = ending - 1
                end
                errorTo(line:sub(1, ending), request.owner)
                line = line:sub(ending + 1)
            end
            errorTo(line, request.owner)
        end
    end
    function chat.reset()
        if deps.teleport then
            deps.teleport.reset()
        end
        chat.messages, chat.bubbles, chat.emotes = {}, {}, {}
        chat.revision = chat.revision + 1
        seen, outputSeen, commands, outbox = {}, {}, {}, {}
        nonce, sequence, outputSequence = deps.nonce(), 0, 0
    end
    function chat.clearBubbles()
        chat.bubbles, chat.emotes = {}, {}
    end
    return chat
end
