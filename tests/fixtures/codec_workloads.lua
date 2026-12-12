-- Use the same fixed view shapes as the layer, combat and Mod state fixtures.
return function(root, fixture)
    fixture = fixture or dofile(root .. "/tests/fixtures/codec_view.lua")(root)
    local schema = dofile(root .. "/src/bridge/sync/world_schema.lua")
    local fields = dofile(root .. "/src/bridge/sync/fields.lua")
    local types = dofile(root .. "/tests/fixtures/game_enums.lua").EntityType
    local E, S = fields.entity, fields.sprite
    local result = {}
    local function add(name, view, dense)
        result[#result + 1] = {
            name = name,
            value = schema.pack(view),
            dense = dense,
            memo = function()
                return { [view.actors[1]] = false, [view.room] = false }
            end,
        }
    end
    local function tears(count, packed)
        local rows = {}
        for index = 1, count do
            local row = fixture.entity(index)
            rows[index] = packed and fixture.packFields(row) or row
        end
        return rows
    end
    add("baseline", fixture.view(1))
    add("inventory-300", fixture.view(300))
    add("inventory-500", fixture.view(500))
    add("tears-500", fixture.view(1, tears(500)))
    add("combined", fixture.view(300, tears(500)))
    add("packed-tears-500", fixture.view(1, tears(500, true)))
    add("packed-combined", fixture.view(300, tears(500, true)))

    -- Deterministic mixed barrage, with both collidable enemy fire and player beams.
    local rows = {}
    local tearCount, projectileCount, beamCount = 500, 192, 64
    local barrage = fixture.view(300, rows)
    local owner = barrage.actors[1][fields.actor.entity][E.id]
    for index = 1, tearCount + projectileCount + beamCount do
        local row = fixture.entity(index)
        local x, y = 64.0 + (index * 37) % 480, 96.0 + (index * 13) % 288
        row[E.position], row[E.velocity] = { x, y }, { index % 9 - 4.0, index % 11 - 5.0 }
        row[E.spawner] = owner
        if index > tearCount + projectileCount then
            local endX, endY = x + 80.0, y + 16.0
            local line = string.pack(">I2ffff", 2, x, y, endX, endY)
            row[E.type], row[E.frame] = types.ENTITY_LASER, false
            row[E.typed] = { 11.0, 11.0, 11.0, 160.0, 3.0, 10, 82.0, false, false, 0.0, false }
            row[E.laserPath] = string.pack(">BffffffI4", 255, x, y, endX, endY, 82.0, 1.0, 2)
                .. line
                .. line
            row[E.laserEndPoint] = { endX, endY }
            row[E.sprite][S.path], row[E.sprite][S.animation] =
                "gfx/007.000_laser.anm2", "LargeLaser"
        elseif index > tearCount then
            row[E.type], row[E.frame], row[E.spawner] = types.ENTITY_PROJECTILE, false, 0
            row[E.combat] = fields.combat.projectile
            row[E.typed] = { -32.0, -1.0, 0.1, 1.0, 1.0, 1.0, 0.0, 0.0 }
            row[E.sprite][S.path], row[E.sprite][S.animation] =
                "gfx/009.000_projectile.anm2", "RegularTear"
        end
        -- Only tears in this mix use the native packed entity plan.
        rows[index] = index <= tearCount and fixture.packFields(row) or row
    end
    add("late-combat", barrage, true)
    return result
end
