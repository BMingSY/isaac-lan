local testInput = assert(_IsaacLanTestInput)
-- Native held bindings and render positions, including unsent input changes.
local native = assert(_IsaacLan)
local calibrateSpeeds = _IsaacLanTest and _IsaacLanTest.inputResponseSpeeds
local speedChanges = { [60] = 0.6, [220] = 1.3, [380] = 2 }
local host, port
if _IsaacLanTest then
    host, port = _IsaacLanTest.host, _IsaacLanTest.port
else
    local f = assert(io.open("./lan-test-role.txt", "r"))
    host = f:read("*l") == "host"
    f:close()
    f = assert(io.open("./lan-test-menu-port.txt", "r"))
    port = f:read("*l")
    f:close()
end
local function report(text)
    Isaac.DebugString("LAN_NETWORK " .. text)
end
local frame = _IsaacLanFrame
local renders, linked, chosen, finished = 0, false, false, false
local movementRenders, captureCount = 0, 0
-- XInput D-pad masks issued to the isolated physical device.
local up, down, left, right = 1, 2, 4, 8
local phases = { right, 0, left, 0, down, 0, up, 0, right, left, 0 }
local held, changedAt, edge = 0, 0, 0
local sent, preview, previewSequence = Vector(0, 0), Vector(0, 0), 0
local beforeVelocity, afterVelocity = Vector(0, 0), Vector(0, 0)
local correctionStep, correctionDt = 0, 0
local confirmedTick, confirmedSequence, confirmedPosition, confirmedVelocity =
    -1, -1, Vector.Zero, Vector.Zero
local predictionError = -1
local fastApplies, fullApplies = 0, 0
local correctionSpeedMax = 0
local makePrediction = _IsaacLanPrediction.new
_IsaacLanPrediction.new = function(position)
    local model = makePrediction(position)
    local step = model.step
    model.step = function(self, ...)
        beforeVelocity = Vector(self.velocity.X, self.velocity.Y)
        local result = step(self, ...)
        confirmedTick, confirmedSequence = self.confirmedTick or -1, self.acknowledged
        confirmedPosition, confirmedVelocity = self.authority, self.authorityVelocity
        predictionError = self.errorSquared and math.sqrt(self.errorSquared) or -1
        local dt = math.max(0, math.min(select(4, ...), 0.05))
        local correction = assert(self.correctionStep)
        assert(correction <= 120 * dt + 0.00001, "Authority correction exceeded display budget")
        if dt > 0 then
            correctionSpeedMax = math.max(correctionSpeedMax, correction / dt)
        end
        afterVelocity = Vector(self.velocity.X, self.velocity.Y)
        correctionStep, correctionDt = correction, dt
        return result
    end
    return model
end
local out
if not host then
    if io then
        out = assert(io.open("./lan-test-digest-response.csv", "w"))
    else
        -- No filesystem API under --no-luadebug. Buffer until measurement
        -- finishes so logging does not change the measured render timings.
        local lines = {}
        out = {
            write = function(_, line)
                assert(#lines < 10000, "Input response sample limit exceeded")
                lines[#lines + 1] = line:gsub("\n$", "")
            end,
            flush = function()
                for _, line in ipairs(lines) do
                    report("INPUT_RESPONSE_CSV " .. line)
                end
                lines = {}
            end,
            close = function() end,
        }
    end
end
if out then
    out:write(
        "time,frame,tick,capture,sequence,sent_x,sent_y,raw_x,raw_y,preview_x,preview_y,x,y,before_vx,before_vy,after_vx,after_vy,correction_step,edge,injected_ms,correction_dt,confirmed_tick,confirmed_sequence,confirmed_x,confirmed_y,confirmed_vx,confirmed_vy,replay_error\n"
    )
end
local function direction(bytes)
    local values = testInput.decode(bytes).values
    return Vector(
        (values[1] - values[0]) / testInput.maxValue,
        (values[3] - values[2]) / testInput.maxValue
    )
end
function _IsaacLanFrame()
    renders = renders + 1
    if not linked and renders >= (host and 300 or 360) then
        linked = true
        _IsaacLanCommand(host and "host" or "join", host and port or "127.0.0.1:" .. port)
        report("MENU_READY")
    end
    local s = frame()
    if s.phase == 2 and not chosen then
        _IsaacLanCommand("choose", "0:1")
        chosen = true
    end
    if host and s.phase == 2 and s.players == 2 and s.ready0 == 1 and s.ready1 == 1 then
        _IsaacLanCommand("start", "YV039KQF:0:0:0:0:0")
    end
    local buttons = 0
    if not host and s.prepared and s.verified >= 60 and s.verified < 500 then
        movementRenders = movementRenders + 1
        -- Odd durations sweep the phase between 60 Hz input and 30 Hz simulation.
        buttons = phases[math.floor(movementRenders / 11) % #phases + 1]
    end
    if held ~= buttons then
        held, changedAt, edge = buttons, Isaac.GetTime(), edge + 1
    end
    native.test_gamepad(buttons)
    if s.phase == 4 or s.phase == 9 then
        report("FAILED " .. s.error)
    end
    if s.verified >= 550 and not finished then
        if not host then
            report("RESPONSE_APPLIES half=" .. fastApplies .. " full=" .. fullApplies)
            report("RESPONSE_CORRECTION_SPEED_MAX " .. correctionSpeedMax)
            -- Arrival phase can consistently favor either boundary. Requiring
            -- both makes a healthy, phase-aligned connection fail at random.
            assert(fastApplies + fullApplies > 300, "Snapshot application window was not exercised")
        end
        finished = true
        if out then
            out:flush()
        end
        report("PASS immediate native input response")
    end
    return s
end
local gate = native.net_gate
native.net_gate = function(capture, before, collect, restore, present, beginFloor, ...)
    return gate(
        function()
            local bytes = capture()
            captureCount = captureCount + 1
            sent = direction(bytes)
            return bytes
        end,
        function(t, n, b)
            before(t, n, b)
            if calibrateSpeeds and speedChanges[t] then
                local p = Isaac.GetPlayer(native.rooms_heads()["1"])
                p.MoveSpeed = speedChanges[t]
                p.Position, p.Velocity = Vector(320, 280), Vector.Zero
                report("INPUT_RESPONSE_SPEED tick=" .. t .. " speed=" .. p.MoveSpeed)
            end
            if t == 0 then
                for i = 0, Game():GetNumPlayers() - 1 do
                    local p = Isaac.GetPlayer(i)
                    p.Position = Vector(320, 220 + i * 60)
                    p:SetMinDamageCooldown(10000)
                end
                for _, e in ipairs(Isaac.GetRoomEntities()) do
                    if e.Type ~= 1 then
                        e:Remove()
                    end
                end
                local room = Game():GetRoom()
                for i = 0, room:GetGridSize() - 1 do
                    local grid = room:GetGridEntity(i)
                    if
                        grid
                        and grid:GetType() ~= GridEntityType.GRID_DOOR
                        and room:GetGridCollision(i) ~= GridCollisionClass.COLLISION_WALL
                    then
                        room:RemoveGridEntity(i, 0, false)
                    end
                end
                room:SetClear(true)
            end
        end,
        collect,
        function(bytes, tick, ack, betweenUpdates, stable, ...)
            local applied = restore(bytes, tick, ack, betweenUpdates, stable, ...)
            if applied ~= false then
                if betweenUpdates then
                    fastApplies = fastApplies + 1
                else
                    fullApplies = fullApplies + 1
                end
            end
            return applied
        end,
        function(input, sequence, ...)
            preview, previewSequence = direction(input), sequence
            present(input, sequence, ...)
        end,
        beginFloor,
        ...
    )
end
Isaac.AddCallback(
    { Name = "Isolated native input response observer" },
    ModCallbacks.MC_POST_RENDER,
    function()
        if finished or host or not _IsaacLanStatus().prepared or not native.rooms_ready() then
            return
        end
        -- Observe the independently injected control, including turns, releases and
        -- changes missed by the game's input sampler or local prediction.
        local rawX = held == right and 1 or held == left and -1 or 0
        local rawY = held == down and 1 or held == up and -1 or 0
        local p = Isaac.GetPlayer(native.rooms_heads()["1"])
        out:write(
            string.format(
                "%.3f,%d,%d,%d,%d,%.4f,%.4f,%.4f,%.4f,%.4f,%.4f,%.6f,%.6f,%.6f,%.6f,%.6f,%.6f,%.6f,%d,%d,%.9f,%d,%d,%.6f,%.6f,%.6f,%.6f,%.6f\n",
                Isaac.GetTime() / 1000,
                renders,
                _IsaacLanStatus().verified,
                captureCount,
                previewSequence,
                sent.X,
                sent.Y,
                rawX,
                rawY,
                preview.X,
                preview.Y,
                p.Position.X,
                p.Position.Y,
                beforeVelocity.X,
                beforeVelocity.Y,
                afterVelocity.X,
                afterVelocity.Y,
                correctionStep,
                edge,
                changedAt,
                correctionDt,
                confirmedTick,
                confirmedSequence,
                confirmedPosition.X,
                confirmedPosition.Y,
                confirmedVelocity.X,
                confirmedVelocity.Y,
                predictionError
            )
        )
        correctionStep, correctionDt, predictionError = 0, 0, -1
    end
)

-- Explicit test-only lifecycle consumed by both suite coordinators.
return {
    done = function()
        return finished
    end,
    cleanup = function()
        _IsaacLanPrediction.new = makePrediction
        if out then
            out:close()
            out = nil
        end
    end,
}
