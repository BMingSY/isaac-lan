local makeAudio = dofile(assert(arg[1]) .. "/src/bridge/presentation/audio.lua")
local fire, fireRoom, otherRoom = 269, { dimension = 0, index = 71 }, { dimension = 0, index = 70 }
local volume, pitch, starts, stops, adjustments = 0.25, 1, 0, 0, 0
local playing = {}
local sfx = {
    IsPlaying = function(_, id)
        return playing[id] ~= nil
    end,
    Play = function(_, id, v, delay, loop, p, pan)
        assert(id == fire and loop and delay == 2 and pan == 0)
        playing[id], starts = { v, p }, starts + 1
    end,
    Stop = function(_, id)
        assert(playing[id])
        playing[id], stops = nil, stops + 1
    end,
    AdjustVolume = function(_, id, value)
        playing[id][1], adjustments = value, adjustments + 1
    end,
    AdjustPitch = function(_, id, value)
        playing[id][2], adjustments = value, adjustments + 1
    end,
}
local host = makeAudio({
    sound_events = function(slot, dimension, index)
        assert(slot == 1 and dimension == 0)
        return "", index == fireRoom.index and string.pack(">I4ff", fire, volume, pitch) or ""
    end,
}, function()
    error("Capturing room ambience queried the host's physical mixer")
end)
local guest = makeAudio({}, function()
    return sfx
end)
local function receive(view)
    guest.apply(host.capture(1, view), 100)
end
receive(fireRoom)
receive(fireRoom)
assert(starts == 1 and adjustments == 0 and playing[fire][1] == volume)
volume, pitch = 0.75, 1.25
receive(fireRoom)
receive(fireRoom)
assert(
    starts == 1 and adjustments == 2 and playing[fire][1] == volume and playing[fire][2] == pitch
)
receive(otherRoom)
receive(otherRoom)
assert(stops == 1 and not playing[fire])
receive(fireRoom)
guest.reset()
guest.reset()
assert(starts == 2 and stops == 2 and not playing[fire])
print("PASS per-room sustained sound, adjustments, replay and cleanup")

local laugh =
    dofile(assert(arg[1]) .. "/tests/fixtures/game_enums.lua").SoundEffect.SOUND_MOM_VOX_EVILLAUGH
local beep, plays = 3, {}
local listener = makeAudio({}, function()
    return {
        Play = function(_, id, v, delay, loop, p, pan)
            assert(v == 0.5 and delay == 10 and not loop and p == 1.25 and pan == -0.5)
            plays[#plays + 1] = id
        end,
    }
end, laugh)
local function event(serial, tick, id)
    return string.pack(">I4I4I4fI4Bff", serial, tick, id, 0.5, 10, 0, 1.25, -0.5)
end
local warning = event(1, 100, laugh)
listener.apply({ event(3, 110, beep), {} }, 120)
listener.apply({ warning .. event(2, 100, beep), {} }, 130)
listener.apply({ warning, {} }, 130)
listener.apply({ event(4, 100, laugh) .. event(5, 120, beep), {} }, 131)
assert(#plays == 2 and plays[1] == beep and plays[2] == laugh)
listener.reset()
listener.apply({ warning .. event(2, 100, laugh), {} }, 100)
assert(#plays == 4 and plays[3] == laugh and plays[4] == laugh)
print("PASS delayed room warnings, unseen serials, expiry and session reset")

-- A fast pickup can overtake the full view containing another sound.
-- Only its own serial is suppressed, including on duplicated packets.
local pickup = 234
local earlier, coin = event(20, 100, beep), event(21, 101, pickup)
local quick = makeAudio({
    sound_events = function(slot)
        assert(slot == 1)
        return earlier .. coin .. event(22, 102, laugh)
    end,
}, function()
    return {
        Play = function(_, id)
            plays[#plays + 1] = id
        end,
    }
end, laugh, { SOUND_PENNYPICKUP = pickup })
assert(quick.preview(1, 102) == coin and not quick.preview(1, 105))
plays = {}
quick.playPreview(earlier, 102)
quick.playPreview(coin, 99)
quick.playPreview(coin, 105)
quick.playPreview(coin:sub(2), 102)
assert(#plays == 0)
quick.playPreview(coin, 102)
quick.playPreview(coin, 103)
quick.apply({ earlier .. coin, {} }, 103)
quick.playPreview(coin, 104)
assert(#plays == 2 and plays[1] == pickup and plays[2] == beep)
quick.reset()
quick.apply({ coin, {} }, 102)
quick.playPreview(coin, 102)
assert(#plays == 3 and plays[3] == pickup)
