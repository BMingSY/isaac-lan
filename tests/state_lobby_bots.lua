-- One isolated host per process in the solo case. The mixed case uses both
-- processes for a real join, with the same host-driven input and save exit.
local native, config = _IsaacLan, _IsaacLanTest
local frame, phase = _IsaacLanFrame, native.net_phases()
local solo = config.soloMode ~= nil
local hosting = config.host or solo
local teamwork = config.route == "lobby-teamwork"
local challenge = config.route == "lobby-challenge"
local luckGame = 1002
local checkedMinimum, directedAt
local bots = config.route == "lobby-solo" and 0 or teamwork and 2 or 1
local humans = solo and 1 or 2
local renders, linked, chosen, started, done = 0, false, false, false, false
local placed, followed, spreadAt, saving, resuming, savedOptions, savedMode
local port = assert(tonumber(config.port)) + (config.host and 0 or 1)
local function actor(slot)
    return Isaac.GetPlayer(assert(native.rooms_heads()[tostring(slot)]))
end
local gate = native.net_gate
native.net_gate = function(capture, update, ...)
    return gate(capture, function(tick, ...)
        update(tick, ...)
        if bots == 0 or tick < 60 or not native.rooms_ready() then
            return
        end
        local leader, bot = actor(0), actor(humans)
        if not placed then
            local center = Game():GetRoom():GetCenterPos()
            leader.Position, bot.Position = center - Vector(120, 0), center + Vector(120, 0)
            leader.Velocity, bot.Velocity = Vector.Zero, Vector.Zero
            if teamwork then
                local other = actor(humans + 1)
                other.Position, other.Velocity = bot.Position, Vector.Zero
            end
            placed = tick
        elseif teamwork then
            local other = actor(humans + 1)
            -- Both followers spawn on the same point. A momentary divergence
            -- while passing through the player is not sustained separation.
            if
                leader.Position:Distance(bot.Position) < 130
                and leader.Position:Distance(other.Position) < 130
                and other.Position:Distance(bot.Position) > 48
            then
                spreadAt = spreadAt or tick
                if tick - spreadAt >= 12 then
                    followed = true
                end
            else
                spreadAt = nil
            end
        elseif leader.Position:Distance(bot.Position) < 130 then
            followed = true
        end
        assert(followed or tick < placed + 300, "LANBot did not approach host")
    end, ...)
end
function _IsaacLanFrame()
    renders = renders + 1
    if not linked and renders >= (config.host and 300 or 420) then
        linked = true
        if hosting then
            _IsaacLanCommand("host", solo and (port .. " " .. config.soloMode) or port)
            if challenge then
                _IsaacLanCommand("challenge", tostring(luckGame))
            elseif bots > 0 then
                _IsaacLanCommand("bots", { 0, 0 })
                if not teamwork then
                    _IsaacLanCommand("bots", { 0 })
                end
            end
        else
            _IsaacLanCommand("join", "127.0.0.1:" .. config.port)
        end
        Isaac.DebugString("LAN_NETWORK MENU_READY")
    end
    local status = frame()
    assert(status.phase ~= phase.failed, status.error)
    if saving then
        if
            status.scene == 1
            and status.phase == phase.idle
            and not status.prepared
            and status.draining == 0
        then
            if hosting then
                local count, options, stored, mode = native.net_saved_info()
                assert(
                    count == humans + bots
                        and mode == savedMode
                        and stored == bots
                        and options == savedOptions,
                    "Missing saved lobby configuration"
                )
                local otherMode = mode == "state" and "lockstep" or "state"
                _IsaacLanCommand("host", port .. " " .. otherMode)
            else
                -- Let the host drain the old connection and bind the same port.
                linked, renders = false, 300
            end
            chosen, started, saving, resuming = false, false, false, true
            placed, followed, spreadAt = nil, nil, nil
        end
        return status
    end
    if status.phase == phase.lobby and not chosen then
        if resuming then
            assert(status.botCount == 0 and status.players == (hosting and 1 or humans))
            assert(status.lockstep ~= (savedMode == "lockstep"))
            if hosting then
                assert(native.net_configure_options(savedOptions ~ 1))
            end
        end
        chosen = true
        _IsaacLanCommand("choose", "0:1")
    end
    if challenge and not checkedMinimum and status.phase == phase.lobby and status.ready0 == 1 then
        assert(status.challenge == luckGame and status.players == 1 and status.eligible0)
        assert(not native.net_start("HGQRLGKP", 0, 0), "Single-seat challenge started")
        checkedMinimum = true
        _IsaacLanCommand("bots", { 0 })
        _IsaacLanCommand("choose", "0:1")
        return status
    end
    if
        hosting
        and not started
        and status.phase == phase.lobby
        and status.players == (resuming and humans or humans + bots)
        and status.ready0 == 1
        and (humans == 1 or status.ready1 == 1)
    then
        started = true
        if resuming then
            assert(status.roomOptions ~= savedOptions)
            assert(_IsaacLanCommand("resume") ~= false)
        else
            assert(status.botCount == bots and (bots == 0 or status["ready" .. humans] == 1))
            _IsaacLanCommand("start", "HGQRLGKP:0" .. string.rep(":0", humans + bots))
        end
    end
    local info = native.api_info()
    if
        status.phase == phase.running
        and status.prepared
        and info.ready == 1
        and status.verified > 60
    then
        assert(status.players == humans + bots and status.botCount == bots)
        if resuming then
            assert(status.lockstep == (savedMode == "lockstep"))
            assert(status.roomOptions == savedOptions)
        end
        assert(status.connected == (1 << humans) - 1)
        assert(
            info.connected == (1 << status.players) - 1 and info.bots == ((1 << bots) - 1) << humans
        )
        assert(actor(0) and Game():GetNumPlayers() == status.players)
        if
            status.verified > (hosting and 185 or 120) and (not hosting or bots == 0 or followed)
        then
            if challenge then
                assert(checkedMinimum and info.challenge == luckGame and info.bots == 2)
                done = true
            elseif not resuming then
                savedMode = status.lockstep and "lockstep" or "state"
                savedOptions = status.roomOptions
                assert(not solo or savedMode == config.soloMode)
                saving = true
                if hosting then
                    assert(native.net_command(native.net_commands().saveExit))
                end
            elseif config.route == "lobby-companion" and not directedAt then
                local index = native.rooms_heads()["0"]
                assert(native.actor_ghost(index, 1) and actor(0):IsCoopGhost())
                assert(_IsaacLanChatSubmit("/lanbot lead 2p"))
                local accepted = false
                for _, line in ipairs(_IsaacLanChatMessages()) do
                    accepted = accepted or line.text == "2P LANBot 带队"
                end
                assert(accepted, "Host could not appoint a surviving companion")
                directedAt = status.verified
                return status
            elseif directedAt and status.verified - directedAt < 15 then
                return status
            else
                if directedAt then
                    assert(
                        native.actor_ghost(native.rooms_heads()["0"], 0)
                            and not actor(0):IsCoopGhost()
                    )
                    Isaac.DebugString("LAN_NETWORK SIDE lobby-companion leader_released=true")
                end
                done = true
            end
            Isaac.DebugString(
                "LAN_NETWORK SIDE "
                    .. config.route
                    .. " humans="
                    .. humans
                    .. " bots="
                    .. bots
                    .. " resumed="
                    .. tostring(resuming == true)
                    .. " followed="
                    .. tostring(followed)
            )
        end
    end
    return status
end
return {
    done = function()
        return done
    end,
    cleanup = function() end,
}
