local root = assert(arg[1])
local enums = dofile(root .. "/tests/fixtures/game_enums.lua")
local charge, frame, mode = 0, 0, 0
local settings = { ChargeBars = true }
local draws, loads, updates = 0, 0, 0
local function sprite()
    return {
        Load = function(_, path)
            assert(path == "gfx/chargebar.anm2")
            loads = loads + 1
        end,
        SetFrame = function(self, animation, value)
            self.animation, self.value = animation, value
        end,
        IsFinished = function(self, name)
            return self.finished == name
        end,
        IsPlaying = function(self, name)
            return self.animation == name
        end,
        Play = function(self, name)
            self.animation = name
        end,
        Update = function()
            updates = updates + 1
        end,
        Render = function(_, position)
            assert(position == 23)
            draws = draws + 1
        end,
    }
end
local room = {
    GetRenderMode = function()
        return mode
    end,
    GetRenderScrollOffset = function()
        return 3
    end,
}
local run = {
    GetRoom = function()
        return room
    end,
    GetFrameCount = function()
        return frame
    end,
    IsPaused = function()
        return false
    end,
    ScreenShakeOffset = 2,
}
local display = dofile(root .. "/src/bridge/compat/items/incubus.lua")(
    {
        incubus_charge = function(s)
            assert(s == "familiar")
            return charge
        end,
    },
    enums.EntityType,
    enums.FamiliarVariant,
    sprite,
    function()
        return run
    end,
    function(p)
        return p
    end,
    settings,
    function(x, y)
        assert(x == 12 and y == -35)
        return 12
    end,
    { RENDER_WATER_REFLECT = 1 }
)
local visuals = dofile(root .. "/src/bridge/compat/visuals.lua")(display)
local function familiar()
    local data = {}
    return {
        Type = 3,
        Variant = 80,
        SubType = 0,
        Position = 10,
        PositionOffset = 1,
        Visible = true,
        GetSprite = function()
            return "familiar"
        end,
        GetData = function()
            return data
        end,
    }
end
local a, b = familiar(), familiar()
local function show(value)
    frame, charge = frame + 1, value
    visuals.apply(b, visuals.capture(a))
    display.render(b, 5)
end
assert(visuals.capture(a) == false)
show(0)
assert(loads == 0 and draws == 0)
show(29)
local bar = b:GetData().isaacLanIncubusBar.sprite
assert(bar.animation == "Charging" and bar.value == 29 and draws == 1)
display.render(a, 5)
assert(draws == 1, "The authoritative familiar drew a duplicate bar")
mode = 1
display.render(b, 5)
assert(draws == 1, "The room reflection redrew the bar")
mode = 0
show(100)
assert(bar.animation == "StartCharged" and updates == 1)
display.render(b, 5)
assert(updates == 1, "Repeated render advanced the animation twice")
bar.finished = "StartCharged"
show(100)
assert(bar.animation == "Charged")
show(0)
assert(bar.animation == "Disappear")
bar.finished = "Disappear"
show(0)
assert(not b:GetData().isaacLanIncubusBar)
settings.ChargeBars = false
show(99)
assert(loads == 1 and not b:GetData().isaacLanIncubusBar)
settings.ChargeBars = true
show(43)
assert(loads == 2)
assert(not pcall(visuals.apply, b, 101))
b.Variant = 48
assert(visuals.capture(b) == false)
print(
    "PASS per-Incubus native charge, disabled and reflected rendering, release and repeated frames"
)
