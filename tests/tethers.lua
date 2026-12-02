local root = assert(arg[1])
local V = {}
V.__index = V
local function Vector(x, y)
    return setmetatable({ X = x, Y = y }, V)
end
function V.__sub(a, b)
    return Vector(a.X - b.X, a.Y - b.Y)
end
function V.__add(a, b)
    return Vector(a.X + b.X, a.Y + b.Y)
end
function V.__mul(a, b)
    return Vector(a.X * b, a.Y * b)
end
local rendered, pointers, offsets = {}, {}, {}
local owner = {
    Position = Vector(20, 10),
    Exists = function()
        return true
    end,
}
local entity = {
    Type = 3,
    Visible = true,
    Position = Vector(60, 10),
    Exists = function()
        return true
    end,
    GetSprite = function()
        return "body"
    end,
}
local bytes = string.pack(">I2fffffffff", 3, 20, 10, -8, 40, 12, -12, 60, 10, -6)
local module = dofile(root .. "/src/bridge/presentation/tethers.lua")(
    {
        familiar_tether_render = function(body, sprite, value, x, y)
            assert(body == "body" and sprite.path == "native cord")
            rendered[#rendered + 1] = value
            offsets[#offsets + 1] = Vector(x, y)
            return true
        end,
    },
    Vector,
    function()
        return {}
    end,
    { ENTITY_FAMILIAR = 3 },
    function(value)
        local pointer = { Ref = value }
        pointers[#pointers + 1] = pointer
        return pointer
    end,
    function(value)
        return value
    end
)
local function draw(x, y)
    module.render(entity, Vector(x or 0, y or 0))
end
local value = { bytes, { path = "native cord" }, 7, { 20, 10 }, { 60, 10 } }
module.apply(entity, value, function(sprite, pose)
    sprite.path = pose.path
end)
module.link(entity, value, function(id)
    assert(id == 7)
    return owner
end)
owner.Position = Vector(23, 12)
entity.Position = Vector(65, 8)
draw(21, -8)
local n, x, y, z, mx, my, mz, tx, ty, tz = string.unpack(">I2fffffffff", rendered[1])
assert(n == 3 and x == 23 and y == 12 and tx == 65 and ty == 8 and mx == 44 and my == 12)
assert(z == -8 and mz == -12 and tz == -6, "Tether interpolation changed its altitude")
module.render({ Visible = true }, Vector(5, 5))
assert(#rendered == 1, "Another familiar's render callback drew this tether")
draw(-17, 4)
assert(rendered[2] == rendered[1] and value[1] == bytes, "Repeated drawing accumulated prediction")
assert(offsets[1].X == 21 and offsets[1].Y == -8 and offsets[2].X == -17 and offsets[2].Y == 4)
module.apply(entity, false)
draw()
assert(#rendered == 2, "Removed tether survived the next snapshot")
for _ = 1, 500 do
    module.apply({}, false)
end
for _ = 1, 60 do
    draw()
end
assert(#pointers == 2, "Tether-free entities allocated render records")
local function install()
    module.apply(entity, value, function(sprite)
        sprite.path = "native cord"
    end)
    module.link(entity, value, function()
        return owner
    end)
end
install()
draw()
assert(#rendered == 3)
pointers[#pointers - 1].Ref = nil
draw()
assert(#rendered == 3, "Expired entity pointer was rendered")
install()
module.reset()
draw()
assert(#rendered == 3, "Room/floor reset retained an offscreen tether")
install()
draw()
assert(#rendered == 4, "Reused authority ID lost its new tether")
-- A familiar can remain alive in another loaded room after its owner leaves.
-- Current-view membership, not pointer lifetime, decides what may render.
module.beginView()
module.endView()
draw()
assert(#rendered == 4, "An offscreen live familiar retained its rope")
module.beginView()
install()
module.endView()
draw()
assert(#rendered == 5, "A returning live familiar lost its rope")
print("PASS independent tether endpoints, native altitude, repeated render and removal")
