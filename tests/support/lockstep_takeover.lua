-- Send menu actions at the render boundary without grabbing desktop focus.
local takeoverFixture
local function checkStandInExplosion(native)
    local heads = native.rooms_heads()
    local a, b = Isaac.GetPlayer(heads["0"]), Isaac.GetPlayer(heads["1"])
    local function check(source, target)
        target:ResetDamageCooldown()
        local hp = target:GetHearts() + target:GetSoulHearts()
        assert(hp > 0 and not target:HasInvincibility(), "Invalid stand-in explosion target")
        local bomb = source:FireBomb(target.Position, Vector.Zero)
        target:TakeDamage(1, DamageFlag.DAMAGE_EXPLOSION, EntityRef(bomb), 0)
        bomb:Remove()
        assert(
            target:GetHearts() + target:GetSoulHearts() == hp,
            "Friendly explosion crossed a stand-in"
        )
    end
    check(a, b)
    check(b, a)
    Isaac.DebugString("LAN_NETWORK STAND_IN_EXPLOSION_PASS")
end
do
    local render = assert(_IsaacLanMenuRender)
    local active, elapsed, tested = false, 0, false
    local down, left, right, back = 40, 37, 39, 27
    local keys = {
        [8] = right,
        [17] = down,
        [27] = left,
        [36] = down,
        [45] = down,
        [54] = right,
        [130] = back,
    }
    function _IsaacLanMenuRender(available, visible, key, typed, x, y, click, ...)
        if active then
            elapsed = elapsed + 1
            local result =
                render(available, visible, keys[elapsed] or 0, typed, -100, -100, false, ...)
            if elapsed == 130 then
                local values = _IsaacLan.menu_settings()
                assert(not result, "Settings did not close")
                assert(values["network.sync_mode"] == "state", "Mode was not saved")
                assert(values["players.others_opacity"] == "95", "Opacity was not saved")
                assert(values["players.disconnect_bot"] == "true", "Takeover was not enabled")
                active, tested = false, true
                Isaac.DebugString("LAN_NETWORK SETTINGS_PASS")
            end
            return result
        end
        return render(available, visible, key, typed, x, y, click, ...)
    end
    takeoverFixture = function(s)
        if s.prepared and s.verified and s.verified >= 30 and not tested and not active then
            assert(_IsaacLanChatSubmit("/settings"))
            active = true
        end
        if s.prepared and s.verified and s.verified >= 250 then
            assert(tested and s.lockstep, "Settings altered the active session")
        end
    end
end
