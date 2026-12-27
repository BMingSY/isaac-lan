local root = assert(arg[1], "repository root required")
local modules = {}
for _, name in ipairs({
    "navigation",
    "hazards",
    "terrain",
    "pvp",
    "combat",
    "items",
    "resources",
    "greed",
    "royale",
    "planner",
    "observe",
}) do
    modules["lanbot/" .. name] = dofile(root .. "/src/bridge/lanbot/" .. name .. ".lua")
end
modules.lanbot = dofile(root .. "/src/bridge/lanbot.lua")
local nav = modules["lanbot/navigation"]
local combat = modules["lanbot/combat"](
    nav,
    modules["lanbot/hazards"](nav),
    modules["lanbot/items"],
    modules["lanbot/pvp"]
)
local planner = modules["lanbot/planner"](nav, modules["lanbot/greed"], modules["lanbot/items"])
local count = 0
local function test(name, fn)
    local ok, reason = pcall(fn)
    assert(ok, name .. ": " .. tostring(reason))
    count = count + 1
end
local function snapshot()
    local walk = {}
    for i = 1, 120 do
        walk[i] = true
    end
    return {
        frame = 1,
        world = "run:1",
        room = "0:1",
        clear = true,
        partyReady = true,
        actor = {
            x = 160,
            y = 160,
            vx = 0,
            vy = 0,
            radius = 10,
            speed = 260,
            range = 260,
            keys = 2,
            health = 6,
            items = 0,
        },
        map = { x = 0, y = 0, step = 40, width = 12, height = 10, walk = walk },
        enemies = {},
        dangers = {},
        pickups = {},
        doors = {},
        shotLine = function()
            return true
        end,
    }
end
local function door(slot, to, options)
    local d = { slot = slot, to = to, x = 440, y = 160, dx = 1, dy = 0, open = true }
    for key, value in pairs(options or {}) do
        d[key] = value
    end
    return d
end
local function fixture()
    local obs, info = snapshot(), { active = 1, authority = 1, runId = "run" }
    local source = { active = false, mask = 0, calls = 0 }
    local observations, logs = 0, {}
    local env = {
        info = function()
            return info
        end,
        input = function(active, mask, bomb)
            source.active, source.mask, source.calls = active, mask, source.calls + 1
            source.bomb = bomb
        end,
        observe = function(frame)
            observations = observations + 1
            obs.frame = frame
            return obs
        end,
        clock = function()
            return 0
        end,
        log = function(message)
            logs[#logs + 1] = message
        end,
    }
    return modules.lanbot(env, modules),
        source,
        obs,
        info,
        env,
        function()
            return observations
        end,
        logs
end
do
    local function skirmish()
        local obs, memory = snapshot(), { style = "balanced" }
        obs.actor.damage, obs.royale = 3.5, { survival = true }
        local function rival(seat, x, y)
            return {
                id = "rival:" .. seat,
                seat = seat,
                x = x,
                y = y,
                radius = 10,
                rival = true,
                attackable = true,
                health = 6,
                threat = 2,
            }
        end
        local a, b = rival(2, 160, 80), rival(3, 320, 160)
        local function aim(frame)
            obs.frame = frame
            local target = combat.focus(obs, memory)
            memory.targetId = target and target.id
            return combat.shoot(obs, target, memory)
        end
        obs.enemies = { a, b }
        return obs, a, b, aim
    end
    test("royale breaks a blocked lock for a clear shot at a newcomer", function()
        local obs, a, b, aim = skirmish()
        a.health = 1
        obs.enemies = { a }
        assert(aim(1) == 64)
        a.y, a.vy = 90, 60
        obs.shotLine = function(_, target)
            return target ~= a
        end
        obs.enemies = { a, b }
        assert(aim(2) == 32, "Kept aiming at a rival behind cover")
        obs.enemies = { a }
        assert(aim(3) == 0, "Shot at a rival after it disappeared")
        obs.shotLine = snapshot().shotLine
        assert(aim(4) == 64)
    end)
    test("royale values a wounded rival only in a usable firing lane", function()
        local obs, a, b, aim = skirmish()
        a.y, b.health, obs.actor.damage = 40, 2, 12
        obs.enemies = { a }
        assert(aim(1) == 64)
        obs.enemies = { a, b }
        assert(aim(2) == 32, "Used NPC damage as a player finishing threshold")
        b.x = 500
        assert(aim(3) == 64, "Chased a distant wounded rival over an open shot")
        b.x, b.health = 320, 0
        assert(aim(4) == 64, "Zero red and soul hearts do not promise an easy kill")
        obs.enemies = { b }
        assert(aim(5) == 32)
    end)
    test("royale keeps comparable lanes stable but retries an unproductive target", function()
        local obs, a, b, aim = skirmish()
        a.y = 0
        assert(aim(1) == 64)
        obs.enemies = { b, a }
        for tick = 2, 60 do
            b.x = 320 + (tick % 2 == 0 and 5 or -5)
            assert(aim(tick) == 64)
        end
        assert(aim(300) == 32)
    end)
    test("royale keeps melee contact and ignores walls that the shot can cross", function()
        local obs, a, b, aim = skirmish()
        obs.actor.melee, obs.actor.range, b.health = true, 72, 1
        assert(aim(1) == 64)
        obs.actor.melee, obs.actor.range, b.seat = nil, 260, a.seat
        b.x = 290
        obs.map.walk[nav.cell(obs.map, 160, 120)] = false
        assert(aim(2) == 64, "Classified another body of the same player as a third party")
        b.health, b.seat = 6, 3
        assert(aim(3) == 64, "Used the walking grid in place of the firing line")
    end)
    test("a wounded ranged bot sidesteps a crossfire and resumes combat", function()
        local obs, a, b = skirmish()
        local memory = { style = "balanced", focus = {} }
        local function ready()
            return true
        end
        a.x, a.y, b.x = 64, 160, 256
        obs.actor.health, obs.actor.tearSpeed, obs.clear = 2, 300, false
        local goal = combat.interrupt(obs, memory, ready, a)
        assert(goal and goal.task == "retreat" and goal.x == obs.actor.x)
        assert(nav.distance(goal, a) > 96 and nav.distance(goal, b) > 96)
        assert(combat.move(obs, goal, memory.style, 0) & 12 ~= 0)
        assert(combat.shoot(obs, a, memory) == 16, "Stopped returning fire")
        obs.frame = 3
        assert(combat.interrupt(obs, memory, ready, a).id == goal.id)
        obs.actor.x, obs.actor.y = goal.x, goal.y
        obs.frame = 15
        assert(not combat.interrupt(obs, memory, ready, a))
        obs.actor.y, obs.frame = 160, 18
        assert(not combat.interrupt(obs, memory, ready, a), "Chained retreats indefinitely")
        obs.frame = 130
        assert(combat.interrupt(obs, memory, ready, a))
    end)
    test("retreat yields to safe recovery, dodges and unavailable routes", function()
        local obs, a, b = skirmish()
        local memory = { style = "cautious", focus = {} }
        obs.actor.health, obs.clear = 1, false
        local heart = { id = "soul", heal = true, x = 80, y = 160 }
        obs.pickups = { heart }
        local function choose()
            return combat.interrupt(obs, memory, function()
                return true
            end, a)
        end
        assert(choose().task == "recover")
        heart.y, heart.x = 40, 160
        assert(choose().task == "retreat", "Ran through a player for a heart")
        obs.dangers = { { x = 160, y = 125, vx = 0, vy = 240, radius = 8 } }
        assert(choose().task == "evade")
        obs.dangers, obs.frame = {}, 25
        heart.paid = true
        assert(not combat.interrupt(obs, memory, function()
            return false
        end, b))
        obs.pickups = {}
        for i = 1, #obs.map.walk do
            obs.map.walk[i] = i == nav.cell(obs.map, 160, 160)
        end
        obs.frame = 140
        assert(not choose(), "Retreated into a wall")
    end)
    test("a duel uses cover briefly without sending melee or a winner away", function()
        local obs, a = skirmish()
        local p = obs.actor
        obs.enemies, p.health, p.tearSpeed, obs.clear = { a }, 1, 300, false
        local function choose()
            return combat.interrupt(obs, { style = "balanced", focus = {} }, function()
                return true
            end, a)
        end
        obs.shotLine = function(from)
            return from.x < 215
        end
        local cover = choose()
        assert(cover and cover.x >= 215, "Skipped cover on the safe side")
        p.health = 6
        assert(not choose())
        p.health, p.melee = 1, true
        assert(not choose())
        p.melee, a.health = nil, 1
        assert(not choose())
        a.health, obs.royale.outside = 6, true
        assert(not choose())
        obs.royale.outside, obs.royale.survival = false, false
        assert(not choose())
    end)
    test("a duel waits for a shot before backing away and abandons a stale retreat", function()
        local obs, a = skirmish()
        obs.clear, obs.enemies, obs.actor.health = false, { a }, 2
        local memory = { style = "balanced", focus = {} }
        local open = true
        local function choose()
            obs.frame = obs.frame + 1
            return combat.interrupt(obs, memory, function()
                return open
            end, a)
        end
        a.x = 210
        assert(not choose(), "Backed away before lining up a shot")
        a.x, open = 160, false
        assert(not choose())
        open = true
        a.health = 0
        assert(choose(), "Unavailable lanes used up the chance to retreat")
        a.health = 1
        assert(not choose(), "Kept running from a newly wounded opponent")
        a.health, obs.frame = 6, 80
        local goal = assert(choose())
        a.x, a.y = goal.x, goal.y
        assert(not choose(), "Walked into a player who moved onto the retreat point")
    end)
    test(
        "critical recovery does not cross an opponent even if the heart is further away",
        function()
            local obs, a = skirmish()
            obs.clear, obs.enemies, obs.actor.health = false, { a }, 1
            a.x, a.y = 200, 160
            obs.pickups = { { id = "red", heal = true, x = 280, y = 160 } }
            local function recover()
                return combat.interrupt(obs, { style = "balanced", focus = {} }, function()
                    return true
                end, a)
            end
            assert(recover().task == "retreat")
            a.x = 151
            assert(recover().task == "recover", "Prevented movement away from an overlap")
        end
    )
    test("knockback cannot turn a short retreat into a long run across the room", function()
        local obs, a, b = skirmish()
        obs.actor.health, obs.clear = 1, false
        a.x, a.y, b.x = 64, 160, 256
        local memory = { style = "balanced", focus = {} }
        local function choose()
            return combat.interrupt(obs, memory, function()
                return true
            end, a)
        end
        local point = assert(choose())
        -- Move the fight far enough that a previous point still looks safe
        -- but no longer represents a short sidestep from the new position.
        local offset = point.y < obs.actor.y and 100 or -100
        obs.actor.y, a.y, b.y = 160 + offset, 160 + offset, 160 + offset
        obs.frame = 2
        local nextPoint = assert(choose())
        assert(nav.distance(nextPoint, obs.actor) <= obs.map.step * 2)
    end)
    test("a firing lane can screen a second opponent without hiding the target", function()
        local obs, a, b = skirmish()
        a.x, a.y, b.x, b.y = 240, 160, 80, 80
        obs.shotLine = function(from, to)
            return to == a or from.y < 220
        end
        local goal = assert(combat.goal(obs, a, "balanced"))
        assert(obs.shotLine(goal, a) and not obs.shotLine(goal, b))
        b.seat = a.seat
        assert(combat.goal(obs, a, "balanced").y == 160)
    end)
end
test("blocked aim switches target but keeps a productive lane", function()
    local obs, memory = snapshot(), { style = "balanced" }
    local a = { id = "first", x = 270, y = 160, radius = 10, attackable = true, health = 12 }
    local b = { id = "second", x = 340, y = 160, radius = 10, attackable = true, health = 12 }
    obs.enemies = { a, b }
    assert(combat.focus(obs, memory) == a)
    obs.frame, a.health = 200, 10
    assert(combat.focus(obs, memory) == a)
    obs.frame = 270
    assert(combat.focus(obs, memory) == a)
    obs.frame = 445
    assert(combat.focus(obs, memory) == b)
    obs.enemies = { a }
    assert(combat.focus(obs, memory) == a)
end)
test("an ineffective stationary volley changes lanes without crossing hazards", function()
    local obs, memory = snapshot(), { style = "balanced" }
    local enemy = { id = "alone", x = 310, y = 160, radius = 10, health = 12, attackable = true }
    obs.clear, obs.enemies = false, { enemy }
    obs.map.zones = { { x = 160, y = 120, radius = 23 } }
    assert(combat.focus(obs, memory) == enemy)
    obs.frame = 250
    assert(combat.focus(obs, memory) == enemy)
    local step = assert(memory.focus.sidestep)
    assert(step.y > obs.actor.y and nav.line(obs.map, obs.actor, step, obs.actor.radius))
    obs.frame, enemy.health = 251, 9
    assert(combat.focus(obs, memory) == enemy and not memory.focus.sidestep)
    obs.frame, obs.actor.x = 500, 250
    assert(combat.focus(obs, memory) == enemy and not memory.focus.sidestep)
    obs.frame, enemy.boss = 760, true
    assert(combat.focus(obs, memory) == enemy and not memory.focus.sidestep)
end)
test("long extrapolation is reserved for tracking and remains bounded", function()
    assert(nav.controlDelay(nil) == nav.controlDelay(100))
    assert(nav.controlDelay(450) == nav.controlDelay(300))
    assert(nav.controlDelay(450, true) == nav.controlDelay(400, true))
    assert(nav.controlDelay(450, true) > nav.controlDelay(450))
    assert(nav.controlDelay(150, true) == nav.controlDelay(150))
end)
test("healing yields to imminent danger and never buys a heart", function()
    local bot, source, obs = fixture()
    obs.clear, obs.actor.health = false, 1
    obs.pickups = { { id = "heart", heal = true, x = 222, y = 160 } }
    obs.enemies = { { id = "enemy", attackable = true, x = 380, y = 160, radius = 10 } }
    bot.command("on")
    bot.step(1)
    bot.step(2)
    assert(bot.task == "recover" and source.mask & 32 ~= 0)
    obs.dangers = { { x = 160, y = 125, vx = 0, vy = 240, radius = 8 } }
    bot.step(3)
    assert(bot.task == "evade" and source.mask & 15 ~= 0)
    obs.dangers = {}
    bot.step(4)
    assert(bot.task == "evade")
    obs.pickups[1].paid = true
    bot.step(16)
    assert(bot.task == "attack")
    bot.command("pause")
    assert(not bot.focus and not bot.escapeUntil and not source.active)
end)
test("protect exposed hearts without chasing unsafe or reserved shields", function()
    local bot, _, obs = fixture()
    obs.clear, obs.actor.protectRed = false, true
    local shield = { id = "soul", heal = true, shield = true, x = 230, y = 160 }
    obs.pickups = { { id = "red", heal = true, x = 180, y = 160 }, shield }
    bot.command("on")
    bot.step(1)
    bot.step(2)
    assert(bot.task == "recover" and bot.plan.goal.id == shield.id)
    shield.reserved = true
    bot.step(3)
    assert(bot.task ~= "recover")
    shield.reserved = false
    obs.dangers = { { x = 218, y = 160, radius = 12 } }
    bot.step(4)
    assert(bot.task ~= "recover")
    obs.dangers, obs.actor.protectRed = {}, false
    bot.step(5)
    assert(bot.task ~= "recover")
end)
do
    local resources = modules["lanbot/resources"](nav, modules["lanbot/items"])
    local function exchange(kind)
        local obs, plan = snapshot(), planner.new()
        obs.actor.coins, obs.actor.bombs, obs.actor.shield = 0, 1, 0
        obs.actor.canBomb, obs.controlDelay, obs.bystanders = true, 1 / 30, {}
        local offer = { id = "offer", x = 192, y = 160, kind = kind }
        obs.trades = { offer }
        plan:observe(obs)
        return obs, plan, offer
    end
    test("a sticky nickel consumes one press, then escape survives delayed observation", function()
        local bot, source, obs = fixture()
        local setup = exchange("nickel")
        obs.trades, obs.actor, obs.controlDelay, obs.bystanders =
            setup.trades, setup.actor, 1 / 30, {}
        bot.command("on")
        bot.step(1)
        bot.step(2)
        assert(not source.bomb)
        bot.step(11)
        assert(source.bomb and bot.task == "plant_bomb")
        bot.step(12)
        assert(not source.bomb and bot.task == "blast_escape" and source.mask & 15 ~= 0)
        obs.liveBomb = true
        bot.step(13)
        obs.liveBomb = false
        bot.step(80)
        bot.step(100)
        assert(not source.bomb and not bot.plan.blast and not bot.plan.settle)
        obs.room = "0:2"
        bot.step(101)
        assert(not source.bomb and not bot.plan.blast)
    end)
    test("a last bomb requires a gain, a safe escape and no teammate crossing the blast", function()
        local obs, plan, offer = exchange("nickel")
        local function decide()
            return resources.choose(plan, obs, "run")
        end
        obs.actor.coins = 98
        assert(not decide())
        obs.actor.coins = 94
        obs.bystanders = { { x = 400, y = 160, radius = 10, vx = -210, vy = 0 } }
        assert(not decide())
        obs.bystanders, obs.liveBomb = {}, true
        assert(not decide())
        obs.liveBomb, obs.controlDelay = false, 0.3
        assert(not decide())
        obs.controlDelay = 1 / 30
        obs.dangers = { { x = 40, y = 40, radius = 15 } }
        assert(not decide())
        obs.dangers = {}
        assert(decide() and plan.settle)
        obs.frame = 12
        for cell = 1, #obs.map.walk do
            obs.map.walk[cell] = false
        end
        assert(not decide() and not plan.blast and not plan:available(offer.id, obs.frame))
        obs.world, offer.kind = "run:2", "stone"
        plan:observe(obs)
        assert(decide() and not plan.blast)
    end)
    test("followers leave room to plant and recover the nickel after its pickup delay", function()
        local obs, plan, offer = exchange("nickel")
        obs.squad, obs.leader = {}, { x = 380, y = 160, room = obs.room }
        obs.bystanders = { { x = 380, y = 160, radius = 10, vx = 0, vy = 0 } }
        offer.x = 362
        local function decide()
            return resources.choose(plan, obs, "follow")
        end
        assert(decide().task == "blast_wait")
        obs.frame = 70
        assert(not decide(), "A teammate parked at a coin must not hold a follower forever")
        offer.x = 192
        assert(decide() and plan.settle)
        obs.frame = 80
        assert(decide().bomb)
        obs.liveBomb = true
        assert(resources.escape(plan, obs).task == "blast_escape")
        obs.frame, obs.trades, obs.liveBomb = 150, nil, false
        assert(not resources.escape(plan, obs) and not decide())
        obs.pickups = { { id = offer.id, x = 410, y = 160, nickel = true } }
        obs.frame = 155
        assert(decide().id == offer.id)
        obs.room = "0:3"
        plan:observe(obs)
        assert(not plan.reward and not plan.blast)
    end)
    test("only one lobby companion trades and leaves promptly when the leader moves on", function()
        local obs, plan, offer = exchange("locked")
        obs.actor.keys = 1
        assert(not resources.choose(plan, obs, "hold"))
        assert(not resources.choose(plan, obs, "follow"))
        obs.squad, obs.leader, obs.assignments = {}, { room = obs.room }, {}
        local purchase = resources.choose(plan, obs, "follow")
        assert(purchase.paid and purchase.id == offer.id)
        assert(not resources.choose(plan, obs, "follow"))
        obs.assignments, obs.leader.room = {}, "0:3"
        assert(not resources.choose(plan, obs, "follow"))
        obs.actor.keys = 0
        assert(not resources.choose(plan, obs, "run"))
        obs.actor.freeKey = true
        assert(resources.choose(plan, obs, "explore").paid)
    end)
    test("use the full wallet for high-value goods and prioritize soul protection", function()
        local obs, plan, offer = exchange("shop")
        offer.price, offer.itemScore = 15, 55
        obs.actor.coins = 14
        assert(not resources.choose(plan, obs, "run"))
        obs.actor.coins = 15
        assert(resources.choose(plan, obs, "run").paid)
        offer.itemScore = 20
        assert(not resources.choose(plan, obs, "run"))
        offer.itemScore, offer.price, offer.bomb = nil, 5, true
        obs.actor.coins, obs.actor.bombs, obs.actor.protectRed = 5, 0, true
        assert(resources.choose(plan, obs, "run").id == offer.id)
        obs.trades[2] =
            { id = "soul", kind = "shop", price = 5, heal = true, shield = true, x = 290, y = 160 }
        assert(resources.choose(plan, obs, "run").id == "soul")
        assert(not resources.choose(plan, obs, "hold"))
        obs.actor.shield, obs.actor.bombs = 2, 1
        assert(not resources.choose(plan, obs, "run"))
    end)
end
test("pacing without progress releases a door and resets on arrival", function()
    local obs, plan = snapshot(), planner.new()
    plan:observe(obs)
    local goal = { id = "east", x = 380, y = 160, task = "move_to_door" }
    for frame = 1, 181 do
        obs.frame, obs.actor.y = frame, frame % 2 == 1 and 160 or 180
        assert(plan:waypoint(obs, goal))
    end
    obs.frame = 182
    assert(select(2, plan:waypoint(obs, goal)) == "route_blocked")
    assert(not plan:available(goal.id, 183))
    obs.world = "run:2"
    plan:observe(obs)
    assert(plan:available(goal.id, 184) and plan:waypoint(obs, goal))
end)
test("commands validate without side effects", function()
    local bot, source, _, info = fixture()
    assert(bot.command(""):find("on | pause"))
    for _, command in ipairs({
        "on extra",
        "mode unknown",
        "mode run extra",
        "style unknown",
        "unknown",
        "next extra",
    }) do
        assert(bot.command(command):find("error="))
        assert(bot.state == "off" and source.calls == 0)
    end
    assert(bot.command("resume"):find("use_on_first"))
    info.active = 0
    assert(bot.command("on"):find("lan_game_required"))
end)
test("on is idempotent; pause/off restore manual input", function()
    local bot, source = fixture()
    bot.command("on")
    bot.step(1)
    bot.step(2)
    local calls = source.calls
    bot.command("on")
    assert(source.calls == calls)
    bot.command("pause")
    assert(bot.state == "paused" and not source.active and source.mask == 0)
    bot.command("pause")
    assert(bot.state == "paused")
    bot.command("resume")
    assert(bot.state == "running")
    bot.command("off")
    bot.command("off")
    assert(bot.state == "off" and not source.active)
end)
test("configuration survives pause/off but resets with session", function()
    local bot, _, _, info = fixture()
    bot.command("mode explore")
    bot.command("style cautious")
    assert(bot.state == "off")
    bot.command("on")
    bot.command("pause")
    bot.command("off")
    assert(bot.mode == "explore" and bot.style == "cautious")
    bot.command("on")
    info.runId = "another"
    bot.poll()
    assert(bot.state == "off" and bot.mode == "run" and bot.style == "balanced" and not bot.runId)
    bot.poll()
    bot.command("mode hold")
    bot.poll()
    assert(bot.mode == "hold")
end)
test("render deduplication and transition neutrality", function()
    local bot, source, obs, _, _, observations = fixture()
    obs.doors = { door(2, "0:2") }
    bot.command("on")
    bot.step(1)
    assert(source.active and source.mask == 0)
    bot.step(1)
    assert(observations() == 1)
    bot.step(2)
    assert(source.mask ~= 0)
    obs.room = "0:2"
    bot.step(3)
    assert(source.mask == 0)
    obs.world = "run:2"
    bot.step(4)
    assert(source.mask == 0 and not bot.plan.nodes["0:1"])
end)
test("waiting releases gameplay, reconnect does not resume", function()
    local bot, source, _, info, env = fixture()
    bot.command("on")
    env.observe = function()
        return nil, "dead"
    end
    bot.step(1)
    assert(source.active and source.mask == 0 and bot.reason == "dead")
    env.observe = function()
        return nil, "interface_or_transition"
    end
    bot.step(2)
    assert(source.mask == 0 and bot.reason == "interface_or_transition")
    info.active = 0
    bot.poll()
    assert(bot.state == "off" and not source.active)
    info.active = 1
    bot.step(3)
    assert(not source.active)
end)
test("actor replacement clears old input and local path", function()
    local bot, source, obs = fixture()
    obs.actor.id = "first"
    obs.doors = { door(2, "0:2") }
    bot.command("on")
    bot.step(1)
    bot.step(2)
    assert(source.mask ~= 0)
    obs.actor.id = "replacement"
    bot.step(3)
    assert(source.mask == 0 and bot.actor == "replacement" and not bot.plan.advance)
end)
test("next survives walking through known rooms to the exit", function()
    local bot, _, obs = fixture()
    bot.command("mode explore")
    bot.command("on")
    obs.exit = { x = 300, y = 160 }
    obs.doors = { door(2, "0:2") }
    bot.step(1)
    obs.room, obs.exit, obs.doors = "0:2", nil, { door(0, "0:1"), door(2, "0:3") }
    bot.step(2)
    obs.room, obs.doors = "0:3", { door(0, "0:2") }
    bot.step(3)
    assert(not bot.command("next"):find("error="))
    bot.step(4)
    assert(bot.plan.advance and bot.task == "move_to_door")
    obs.room, obs.doors = "0:2", { door(0, "0:1"), door(2, "0:3") }
    bot.step(5)
    bot.step(6)
    assert(bot.plan.advance and bot.task == "move_to_door")
    obs.room, obs.exit, obs.partyReady = "0:1", { x = 300, y = 160 }, false
    bot.step(7)
    bot.step(8)
    assert(bot.plan.advance and bot.task == "move_to_exit")
end)
test("policy errors pause and release", function()
    local bot, source, _, _, env, _, logs = fixture()
    bot.command("on")
    env.observe = function()
        error("fixture failure")
    end
    bot.step(1)
    assert(bot.state == "paused" and not source.active and bot.reason == "decision_error")
    assert(#logs == 1 and logs[1]:find("fixture failure"))
end)
test("exploration returns through visited branches and terminates", function()
    local plan, obs = planner.new(), snapshot()
    obs.doors = { door(2, "0:2"), door(1, "0:3") }
    plan:observe(obs)
    obs.room = "0:2"
    obs.doors = { door(0, "0:1") }
    plan:observe(obs)
    assert(plan:choose(obs, "explore", "balanced").door.to == "0:1")
    obs.room = "0:3"
    obs.doors = { door(0, "0:1") }
    plan:observe(obs)
    local goal, reason = plan:choose(obs, "explore", "balanced")
    assert(not goal and reason == "exploration_complete")
end)
test("run rejoins an unfinished fight after exhausting the free branch", function()
    local plan, obs = planner.new(), snapshot()
    obs.room, obs.clear = "0:86", false
    plan:observe(obs)
    local entrance = door(2, "0:86")
    obs.room, obs.clear, obs.doors = "0:85", true, { entrance }
    obs.leader = { owner = 2, room = "0:86" }
    plan:observe(obs)
    assert(plan:choose(obs, "run", "balanced").door == entrance)
    assert(not plan:choose(obs, "explore", "balanced"))
    assert(not plan:choose(obs, "hold", "balanced"))
    entrance.cost = true
    assert(not plan:choose(obs, "run", "balanced"))
    entrance.cost, obs.leader = nil, nil
    assert(not plan:choose(obs, "run", "balanced"))
    obs.room, obs.doors = "0:86", {}
    plan:observe(obs)
    obs.room, obs.doors, obs.leader = "0:85", { entrance }, { owner = 2, room = "0:86" }
    plan:observe(obs)
    assert(not plan:choose(obs, "run", "balanced"), "Exhausted bots can cross forever")
end)
test("a party bounced out of combat retries the free door only once", function()
    local obs, plan = snapshot(), planner.new()
    local entrance = door(2, "0:86")
    local function enter(frame, here)
        obs.frame, obs.clear = frame, here
        obs.room = here and "0:85" or "0:86"
        obs.doors = here and { entrance } or { door(0, "0:85") }
        obs.leader = { owner = 2, room = obs.room }
        plan:observe(obs)
    end
    enter(1, true)
    enter(60, false)
    enter(100, true)
    assert(not plan:choose(obs, "explore", "balanced"))
    entrance.cost = true
    assert(not plan:choose(obs, "run", "balanced"))
    entrance.cost = nil
    assert(plan:choose(obs, "run", "balanced").door == entrance)
    enter(165, false)
    enter(211, true)
    assert(not plan:choose(obs, "run", "balanced"))
end)
test("explore ignores known exit until next", function()
    local plan, obs = planner.new(), snapshot()
    obs.exit = { x = 200, y = 200 }
    obs.doors = { door(2, "0:2") }
    plan:observe(obs)
    obs.room, obs.exit = "0:2", nil
    obs.doors = { door(0, "0:1"), door(2, "0:3") }
    plan:observe(obs)
    assert(plan:choose(obs, "explore", "balanced").door.to == "0:3")
    assert(plan:nextExit())
    assert(plan:choose(obs, "explore", "balanced").door.to == "0:1")
    obs.world = "run:2"
    plan:observe(obs)
    assert(not plan.advance and not plan:nextExit())
end)
test("run finishes a reachable side branch before entering the boss room", function()
    local plan, obs = planner.new(), snapshot()
    obs.doors = { door(1, "0:branch"), door(2, "0:fork") }
    plan:observe(obs)
    obs.room = "0:fork"
    obs.doors = { door(0, "0:1"), door(1, "0:boss", { boss = true }) }
    plan:observe(obs)
    assert(plan:choose(obs, "run", "balanced").door.to == "0:1")
    plan:block("door:1:0:boss", obs.frame + 10)
    plan:block("door:0:0:1", obs.frame + 5)
    assert(select(2, plan:choose(obs, "run", "balanced")) == "route_blocked")
    obs.frame = obs.frame + 5
    assert(plan:choose(obs, "run", "balanced").door.to == "0:1")
    obs.frame = obs.frame + 5
    plan:block("door:0:0:1", obs.frame + 5)
    assert(plan:choose(obs, "run", "balanced").door.to == "0:boss")
end)
test("a nearby branch beats a round trip to a distant treasure room", function()
    local plan, obs = planner.new(), snapshot()
    obs.doors = { door(1, "0:gold", { treasure = true }), door(2, "0:fork") }
    plan:observe(obs)
    obs.room = "0:fork"
    obs.doors = { door(0, "0:1"), door(1, "0:branch") }
    plan:observe(obs)
    assert(plan:choose(obs, "run", "balanced").door.to == "0:branch")
    obs.room, obs.doors = "0:branch", { door(0, "0:fork") }
    plan:observe(obs)
    assert(plan:choose(obs, "run", "balanced").door.to == "0:fork")
end)
test("save the last key for treasure until free branches are exhausted", function()
    local plan, obs = planner.new(), snapshot()
    local shop = door(0, "0:shop", { shop = true, locked = true, open = false })
    local branch = door(1, "0:branch")
    local vault = door(2, "0:gold", { treasure = true, locked = true, open = false })
    obs.actor.keys, obs.doors = 1, { shop, branch }
    plan:observe(obs)
    assert(plan:choose(obs, "run", "balanced").door == branch)
    obs.doors = { shop, branch, vault }
    plan:observe(obs)
    assert(plan:choose(obs, "run", "balanced").door == vault)
    assert(plan:choose(obs, "run", "cautious").door == branch)
    obs.doors = { shop, vault }
    plan:observe(obs)
    assert(plan:choose(obs, "run", "cautious").door == vault)
    obs.actor.keys = 0
    assert(select(2, plan:choose(obs, "run", "balanced")) == "resource_missing")
    obs.actor.keys, obs.doors = 1, { shop }
    plan:observe(obs)
    assert(plan:choose(obs, "run", "balanced").door == shop)
end)
test("equal routes favor the nearer door and keep it while taking a detour", function()
    local plan, obs = planner.new(), snapshot()
    local far = door(0, "0:left", { x = 0, dx = -1 })
    local near = door(2, "0:right")
    obs.actor.x, obs.doors = 320, { far, near }
    plan:observe(obs)
    local goal = plan:choose(obs, "explore", "balanced")
    assert(goal.door == near and plan:waypoint(obs, goal))
    obs.actor.x = 180
    assert(plan:choose(obs, "explore", "balanced").door == near)
    near.open = false
    plan:observe(obs)
    assert(plan:choose(obs, "explore", "balanced").door == far)
end)
test("pickup contact times out without claiming the reward and can be retried", function()
    local plan, obs = planner.new(), snapshot()
    obs.boss = true
    obs.pickups = { { id = "reward", x = obs.actor.x, y = obs.actor.y, collectible = true } }
    obs.doors = { door(2, "0:next") }
    plan:observe(obs)
    local goal = plan:choose(obs, "run", "balanced")
    assert(goal.task == "pickup" and plan:waypoint(obs, goal))
    obs.frame = 182
    plan:observe(obs)
    assert(select(2, plan:waypoint(obs, goal)) == "route_blocked")
    assert(not plan.bossClaims[obs.room])
    assert(plan:choose(obs, "run", "balanced").door.to == "0:next")
    obs.frame = obs.frame + 300
    plan:observe(obs)
    assert(plan:choose(obs, "run", "balanced").id == "reward")
    obs.pickups = {}
    plan:observe(obs)
    assert(plan.bossClaims[obs.room] == 1)
end)
test("follow catches up, keeps its distance, stops on disconnect and leaves loot alone", function()
    local bot, _, obs = fixture()
    obs.leader = { owner = 2, room = obs.room, x = 350, y = 160 }
    obs.buttons = { { id = "button", x = 200, y = 150 } }
    obs.pickups = { { id = "item", x = 220, y = 150, collectible = true } }
    obs.exit = { x = 300, y = 160 }
    assert(bot.command("mode follow"):find("mode=follow"))
    bot.command("on")
    bot.step(1)
    bot.step(2)
    assert(bot.task == "follow" and bot.plan.goal.id == "follow:2")
    obs.leader.x = 280
    bot.step(3)
    assert(bot.task == "follow")
    obs.leader.x = 230
    bot.step(4)
    assert(bot.reason == "with_party")
    obs.leader.x = 280
    bot.step(5)
    assert(bot.reason == "with_party" and not bot.plan.goal)
    obs.leader = nil
    bot.step(6)
    assert(bot.reason == "wait_for_party" and not bot.plan.goal)
    assert(bot.command("next"):find("next_requires_run_or_explore"))
end)
test("followers approach a teammate on protected loot, a pit or a doorway", function()
    for _, kind in ipairs({ "shop", "pedestal", "pit", "door" }) do
        local bot, source, obs = fixture()
        obs.leader = { owner = 1, room = obs.room, x = 400, y = 160 }
        if kind ~= "shop" then
            obs.squad = { count = 1, rank = 0, allies = { obs.leader } }
        end
        local map, p = obs.map, obs.actor
        if kind == "shop" or kind == "pedestal" then
            map.zones = { { x = 400, y = 160, radius = 32, purchase = true, id = kind } }
        else
            if kind == "door" then
                obs.doors, obs.leader.x = { door(2, "0:5") }, 440
            end
            map.walk[nav.cell(map, obs.leader.x, obs.leader.y)] = false
        end
        assert(not nav.path(map, p, obs.leader, p.radius), "Exact destination became passable")
        bot.command("mode follow")
        bot.command("on")
        for frame = 1, 120 do
            bot.step(frame)
            local mask = source.mask
            local dx = (mask & 2 ~= 0 and 1 or 0) - (mask & 1 ~= 0 and 1 or 0)
            local dy = (mask & 8 ~= 0 and 1 or 0) - (mask & 4 ~= 0 and 1 or 0)
            local speed = p.speed / (dx ~= 0 and dy ~= 0 and math.sqrt(2) or 1)
            p.vx, p.vy = p.vx * 0.88 + dx * speed * 0.12, p.vy * 0.88 + dy * speed * 0.12
            p.x, p.y = p.x + p.vx / 60, p.y + p.vy / 60
            assert(not map.allowedPickup and not map.allowedExit)
            assert(nav.passable(map, p.x, p.y, p.radius), "Crossed protected " .. kind)
        end
        assert(nav.distance(p, obs.leader) <= 80, "Did not approach " .. kind)
        assert(bot.reason == "with_party" and source.mask & 15 == 0)
    end
end)
test("a stranded teammate can return without waiting for the old route cooldown", function()
    local bot, source, obs = fixture()
    obs.leader = { owner = 1, room = obs.room, x = 440, y = 160 }
    for y = 0, 360, 40 do
        obs.map.walk[nav.cell(obs.map, 360, y)] = false
    end
    bot.command("mode follow")
    bot.command("on")
    bot.step(1)
    bot.step(2)
    assert(bot.reason == "route_blocked" and source.mask & 15 == 0)
    bot.step(3)
    assert(bot.task == "wait" and bot.reason == "route_blocked")
    obs.leader.x = 320
    bot.step(4)
    assert(bot.task == "follow" and source.mask & 2 ~= 0, "Blocked a new follow destination")
end)
test("follow can retrace known doors but never pays or guesses a route", function()
    local obs, plan = snapshot(), planner.new()
    obs.leader = { owner = 2, room = "0:5" }
    obs.doors = { door(2, "0:5") }
    plan:observe(obs)
    obs.room = "0:2"
    obs.doors = {
        door(0, "0:1"),
        door(1, "0:5", { open = false, locked = true }),
        door(2, "0:4", { treasure = true }),
    }
    plan:observe(obs)
    assert(plan:choose(obs, "follow").door.to == "0:1")
    obs.clear = false
    assert(select(2, plan:choose(obs, "follow")) == "room_not_clear")
    obs.clear = true
    plan:block("door:0:0:1", obs.frame + 5)
    assert(select(2, plan:choose(obs, "follow")) == "wait_for_route")
    obs.frame = obs.frame + 6
    assert(plan:choose(obs, "follow").door.to == "0:1")
    obs.world = "run:2"
    plan:observe(obs)
    assert(select(2, plan:choose(obs, "follow")) == "wait_for_route")
end)
test("followers retrace a recent free stop if the leader crosses two doors", function()
    local obs, plan = snapshot(), planner.new()
    obs.doors, obs.leader = { door(2, "0:2") }, { owner = 1, room = "0:2" }
    plan:observe(obs)
    obs.frame, obs.leader.room = 2, "0:3"
    plan:observe(obs)
    assert(plan:choose(obs, "follow").door.to == "0:2")
    obs.doors[1].locked = true
    assert(not plan:choose(obs, "follow"))
    obs.doors[1].locked, obs.doors[1].skip = false, true
    assert(not plan:choose(obs, "follow"))
    obs.doors[1].skip, obs.frame = false, 1000
    plan:observe(obs)
    assert(not plan:choose(obs, "follow"))
    obs.world = "run:next"
    plan:observe(obs)
    assert(not plan:choose(obs, "follow"))
end)
test("followers take a known multihop route to the newest reachable stop", function()
    local function follow(intermediate, first, change)
        local obs, plan = snapshot(), planner.new()
        obs.room, obs.leader = "Y", { owner = 1, room = "X" }
        obs.doors = { door(2, "B", intermediate) }
        plan:observe(obs)
        obs.room, obs.doors = "X", { door(2, "Y", first), door(0, "A") }
        for frame, room in ipairs({ "A", "B", "C" }) do
            obs.frame, obs.leader.room = frame, room
            plan:observe(obs)
        end
        if change then
            change(obs)
            plan:observe(obs)
        end
        local goal = plan:choose(obs, "follow")
        return goal and goal.door.to
    end
    assert(follow() == "Y")
    assert(follow({ cost = true }) == "A")
    assert(follow({ skip = true }) == "A")
    assert(follow({ locked = true }) == "A")
    assert(follow(nil, { open = false }) == "A")
    assert(not follow(nil, nil, function(obs)
        obs.leader.owner = 2
    end))
    assert(not follow(nil, nil, function(obs)
        obs.frame = 1000
    end))
    assert(not follow(nil, nil, function(obs)
        obs.world = "another floor"
    end))
end)
test("a clear exit may stop waiting only for separated bots", function()
    local obs, plan = snapshot(), planner.new()
    obs.exit, obs.partyReady, obs.waitingForBots = { x = 320, y = 160 }, false, true
    for _, frame in ipairs({ 1, 2, 361, 362 }) do
        obs.frame = frame
        plan:observe(obs)
        assert(obs.partyReady == (frame == 362))
    end
    obs.partyReady, obs.waitingForBots, obs.frame = false, false, 780
    plan:observe(obs)
    assert(not obs.partyReady)
end)
test("offline and actual control delay use the same bounded RTT", function()
    assert(nav.controlDelay(0) == 1 / 30 and nav.controlDelay(-1) == nav.controlDelay(100))
    assert(
        nav.controlDelay(300) == nav.controlDelay(999)
            and nav.controlDelay(300) > nav.controlDelay(250)
    )
end)
test("hold stays; run waits for party; next bypass is one-shot", function()
    local bot, _, obs = fixture()
    obs.exit = { x = 320, y = 160 }
    obs.partyReady = false
    bot.command("on")
    bot.step(1)
    bot.step(2)
    assert(bot.reason == "wait_for_party")
    bot.command("mode hold")
    assert(bot.command("next"):find("next_requires"))
    bot.step(3)
    assert(bot.reason == "room_clear")
    bot.command("mode explore")
    assert(not bot.command("next"):find("error="))
    bot.step(4)
    assert(bot.task == "move_to_exit")
    obs.world = "run:2"
    bot.step(5)
    assert(not bot.plan.advance)
end)
test("keys and paid/unsafe branches are excluded", function()
    local plan, obs = planner.new(), snapshot()
    obs.actor.keys = 0
    obs.doors = { door(2, "0:2", { open = false, locked = true }), door(1, "0:3", { skip = true }) }
    plan:observe(obs)
    local goal, reason = plan:choose(obs, "run", "balanced")
    assert(not goal and reason == "resource_missing")
    obs.actor.keys = 1
    assert(plan:choose(obs, "run", "balanced").door.to == "0:2")
    obs.room, obs.doors = "0:2", { door(0, "0:1") }
    plan:observe(obs)
    assert(plan.nodes["0:1"].edges[2].open and not plan.nodes["0:1"].edges[2].locked)
end)
test("boss reward is limited after actual pickup", function()
    local plan, obs = planner.new(), snapshot()
    obs.boss = true
    obs.pickups = { { id = "item1", x = 200, y = 160, collectible = true } }
    plan:observe(obs)
    assert(plan:choose(obs, "run", "balanced").id == "item1")
    obs.actor.items = 1
    plan:observe(obs)
    obs.pickups = { { id = "item2", x = 240, y = 160, collectible = true } }
    assert(not plan:choose(obs, "run", "balanced"))
end)
test("A-star detours around obstacles without cutting corners", function()
    local obs = snapshot()
    local map = obs.map
    for row = 1, 6 do
        map.walk[row * map.width + 6] = false
    end
    local from, to = { x = 120, y = 120 }, { x = 320, y = 120 }
    assert(not nav.line(map, from, to, 10))
    local path = assert(nav.path(map, from, to, 10, 640))
    local previous = from
    for _, point in ipairs(path) do
        assert(nav.line(map, previous, point, 10))
        previous = point
    end
    assert(previous.x == to.x and previous.y == to.y)
    assert(not nav.path(map, from, to, 10, 1))
end)
test("swapping an active boss reward still counts toward the one-reward limit", function()
    local plan, obs = planner.new(), snapshot()
    obs.boss = true
    obs.pickups = { { id = "active1", x = 170, y = 160, collectible = true } }
    plan:observe(obs)
    assert(plan:choose(obs, "run", "balanced").id == "active1")
    obs.pickups = { { id = "active2", x = 240, y = 160, collectible = true } }
    plan:observe(obs)
    assert(obs.actor.items == 0 and not plan:choose(obs, "run", "balanced"))
end)
test("door corridor only permits selected doorway", function()
    local obs = snapshot()
    for row = 0, 9 do
        obs.map.walk[row * 12 + 12] = false
    end
    local point = { x = 470, y = 160 }
    assert(not nav.passable(obs.map, point.x, point.y, 10))
    assert(nav.passable(obs.map, point.x, point.y, 10, door(2, "0:2")))
    assert(not nav.passable(obs.map, point.x, point.y + 35, 10, door(2, "0:2")))
end)
test("continuous movement reaches nearby waypoints and crosses the selected door", function()
    for _, settings in ipairs({ { x = 384, y = 154 }, { x = 160, y = 160 } }) do
        local obs, plan = snapshot(), planner.new()
        obs.actor.x, obs.actor.y = settings.x, settings.y
        local selected = door(2, "0:2")
        obs.doors = { selected }
        for row = 0, 9 do
            obs.map.walk[row * 12 + 12] = false
        end
        local crossed = false
        for frame = 1, 300 do
            obs.frame = frame
            plan:observe(obs)
            local goal = assert(plan:choose(obs, "explore", "balanced"))
            local waypoint = plan:waypoint(obs, goal)
            local buttons = combat.move(obs, waypoint, "balanced", 0, selected)
            local dx = ((buttons & 2) ~= 0 and 1 or 0) - ((buttons & 1) ~= 0 and 1 or 0)
            local dy = ((buttons & 8) ~= 0 and 1 or 0) - ((buttons & 4) ~= 0 and 1 or 0)
            local scale = dx ~= 0 and dy ~= 0 and 0.7071 or 1
            local p = obs.actor
            p.vx = p.vx * 0.88 + dx * scale * p.speed * 0.12
            p.vy = p.vy * 0.88 + dy * scale * p.speed * 0.12
            p.x, p.y = p.x + p.vx / 60, p.y + p.vy / 60
            if p.x >= selected.x then
                assert(math.abs(p.y - selected.y) + p.radius <= 22)
                crossed = true
                break
            end
        end
        assert(crossed, "Planner stalled before the doorway")
    end
end)
test("stuck targets cool down and alternate doors are chosen", function()
    local plan, obs = planner.new(), snapshot()
    obs.doors = { door(2, "0:2"), door(1, "0:3") }
    plan:observe(obs)
    local goal = plan:choose(obs, "explore", "balanced")
    plan:waypoint(obs, goal)
    obs.frame = 123
    local waypoint, reason = plan:waypoint(obs, goal)
    assert(not waypoint and reason == "route_blocked")
    assert(plan:choose(obs, "explore", "balanced").id ~= goal.id)
end)
test("combat styles change actual positioning and ignore invulnerable targets", function()
    local obs = snapshot()
    local target = { id = "enemy", x = 400, y = 160, radius = 12, attackable = true }
    obs.enemies = { { id = "immune", x = 161, y = 160, radius = 12, attackable = false }, target }
    assert(combat.target(obs, "balanced") == target)
    local aggressive, cautious =
        combat.goal(obs, target, "aggressive"), combat.goal(obs, target, "cautious")
    assert(aggressive.x ~= cautious.x)
    target.x, target.y = 5, 5
    local corner = assert(combat.goal(obs, target, "balanced"))
    assert(nav.passable(obs.map, corner.x, corner.y, obs.actor.radius))
end)
test("delayed tears use the edge of range only against a lone contact boss", function()
    local obs = snapshot()
    local boss = {
        id = "boss",
        x = 390,
        y = 160,
        radius = 29,
        attackable = true,
        contact = true,
        boss = true,
    }
    obs.clear, obs.dangers, obs.actor.tearSpeed = false, { boss }, 300
    local function distance()
        local lane = assert(combat.goal(obs, boss, "balanced"))
        assert(nav.passable(obs.map, lane.x, lane.y, obs.actor.radius))
        return nav.distance(lane, boss)
    end
    local direct = distance()
    obs.controlDelay = 1 / 30 + 0.15
    local delayed = distance()
    assert(delayed > direct and delayed <= obs.actor.range + boss.radius)
    obs.controlDelay = 1 / 30 + 0.2
    assert(distance() == direct, "Tried to brake beyond the contact radius")
    obs.controlDelay = 1 / 30 + 0.15
    obs.actor.tearSpeed = nil
    assert(distance() == direct, "Overextended an unsupported weapon")
    obs.actor.tearSpeed = 300
    obs.dangers[2] = { x = 410, y = 40, radius = 4 }
    assert(distance() < direct, "Prioritized a boss lane over other hazards")
end)
test("a delayed sidestep follows the incoming charge axis", function()
    local obs = snapshot()
    obs.clear, obs.actor.tearSpeed, obs.controlDelay = false, 300, 1 / 30 + 0.13
    local p = obs.actor
    p.x, p.y = 220, 180
    for _, axis in ipairs({ { 1, 0, 12 }, { -1, 0, 12 }, { 0, 1, 3 }, { 0, -1, 3 } }) do
        obs.dangers = {
            {
                x = p.x + axis[1] * 175,
                y = p.y + axis[2] * 175,
                vx = -axis[1] * 560,
                vy = -axis[2] * 560,
                radius = 25,
                contact = true,
                boss = true,
            },
        }
        local move = combat.move(obs, nil, "balanced", 0)
        assert(move ~= 0 and move & axis[3] == move, "Failed to move across a head-on charge")
    end
end)
test("close a lone rival's dodge window without rushing a crowd", function()
    local obs = snapshot()
    local target = { x = 320, y = 160, radius = 10, id = "rival", rival = true }
    obs.enemies, obs.actor.tearSpeed = { target }, 300
    local function range()
        return nav.distance(combat.goal(obs, target, "balanced"), target)
    end
    local duel = range()
    assert(duel >= 38 and duel <= 60)
    obs.enemies[2] = { id = "second" }
    local crowd = range()
    assert(crowd > duel)
    obs.enemies[2], target.rival = nil, nil
    assert(range() == crowd, "Changed regular enemy engagement")
end)
test("a cornered fighter evades out of a blocked door cell without crossing it", function()
    local bot, source, obs = fixture()
    local p = obs.actor
    p.x, p.y = 418, 155
    obs.map.walk[nav.cell(obs.map, 440, 160)] = false
    obs.clear = false
    obs.enemies = { { id = "rival", x = 238, y = 155, radius = 10, attackable = true } }
    obs.dangers = { { x = 338, y = 155, vx = 300, vy = 0, radius = 5 } }
    assert(not nav.passable(obs.map, p.x, p.y, p.radius))
    bot.command("on")
    bot.step(1)
    bot.step(2)
    assert(source.mask & 1 ~= 0 and source.mask & 12 ~= 0, "Pinned against the door")
    assert(not nav.line(obs.map, p, { x = 430, y = 155 }, p.radius))
    for frame = 3, 14 do
        local previous = p.x
        local dx = ((source.mask & 2) ~= 0 and 1 or 0) - ((source.mask & 1) ~= 0 and 1 or 0)
        p.x = p.x + dx * 2
        assert(p.x <= previous, "Advanced into the unselected door")
        if nav.passable(obs.map, p.x, p.y, p.radius) then
            return
        end
        obs.dangers[1].x = obs.dangers[1].x + 5
        bot.step(frame)
    end
    error("Did not get out of the blocked doorway")
end)
test("all nine movements evaluated; incoming bullet is avoided", function()
    local obs = snapshot()
    obs.dangers = { { x = 250, y = 160, vx = -300, vy = 0, radius = 5 } }
    local button, _, evaluated = combat.move(obs, nil, "balanced", 0)
    assert(evaluated == 9 and (button & (4 | 8)) ~= 0)
end)
test("laser segment and upcoming explosion trigger evasive movement", function()
    local obs = snapshot()
    obs.dangers = { { x = 0, y = 160, bx = 440, by = 160, radius = 8 } }
    assert((combat.move(obs, nil, "cautious", 0) & (4 | 8)) ~= 0)
    obs.dangers = { { x = 160, y = 160, at = 0.1, radius = 40 } }
    assert(combat.move(obs, nil, "balanced", 0) ~= 0)
end)
test("charge hold/release and aim/line/range checks", function()
    local obs, memory = snapshot(), {}
    local target = { id = "enemy", x = 300, y = 160, radius = 12, attackable = true }
    assert(combat.shoot(obs, target, memory) == 32)
    obs.actor.charge = 30
    assert(combat.shoot(obs, target, memory) == 32)
    obs.frame = 31
    assert(combat.shoot(obs, target, memory) == 0)
    obs.frame = 32
    assert(combat.shoot(obs, target, memory) == 0)
    obs.frame = 33
    assert(combat.shoot(obs, target, memory) == 0)
    obs.frame = 34
    assert(combat.shoot(obs, target, memory) == 32)
    combat.shoot(obs, nil, memory)
    assert(not memory.charging)
    obs.actor.charge = nil
    obs.shotLine = function()
        return false
    end
    assert(combat.shoot(obs, target, memory) == 0)
end)

test("run finishes reachable branches before selecting a known exit", function()
    local plan, obs = planner.new(), snapshot()
    obs.exit = { id = "floor-exit", x = 240, y = 160 }
    obs.doors = { door(2, "0:2"), door(1, "0:3") }
    plan:observe(obs)
    assert(plan:choose(obs, "run", "balanced").task == "move_to_door")
    obs.room, obs.exit, obs.doors = "0:2", nil, { door(0, "0:1") }
    plan:observe(obs)
    assert(plan:choose(obs, "run", "balanced").door.to == "0:1")
    obs.room, obs.doors = "0:3", { door(0, "0:1") }
    plan:observe(obs)
    assert(plan:choose(obs, "run", "balanced").door.to == "0:1")
    obs.room, obs.exit, obs.doors =
        "0:1", plan.nodes["0:1"].exit, { door(2, "0:2"), door(1, "0:3") }
    obs.partyReady = false
    plan:observe(obs)
    local goal, reason = plan:choose(obs, "run", "balanced")
    assert(not goal and reason == "wait_for_party")
    assert(plan:nextExit())
    assert(plan:choose(obs, "run", "balanced").task == "move_to_exit")
end)
test("next uses the current exit when several rooms have exits", function()
    local plan, obs = planner.new(), snapshot()
    obs.exit, obs.doors = { x = 200, y = 160 }, { door(2, "0:2") }
    plan:observe(obs)
    obs.room, obs.doors = "0:2", { door(0, "0:1") }
    plan:observe(obs)
    assert(plan:nextExit())
    assert(plan:choose(obs, "explore", "balanced").task == "move_to_exit")
end)
test("observed doors replace stale edges and failures belong to their source room", function()
    local plan, obs = planner.new(), snapshot()
    obs.doors = { door(2, "0:2"), door(1, "0:3") }
    plan:observe(obs)
    plan:block("door:2:0:2", 300)
    assert(not plan:available("door:2:0:2", 1))
    obs.room, obs.doors = "0:3", { door(2, "0:2") }
    plan:observe(obs)
    assert(plan:available("door:2:0:2", 1))
    obs.doors = {}
    plan:observe(obs)
    assert(not next(plan.nodes["0:3"].edges))
end)
test("reach both buttons through spike corridors without touching a spike", function()
    local function cross(delayedFrames)
        local bot, source, obs, info = fixture()
        local p, map = obs.actor, obs.map
        map.x, map.y, map.width, map.height, map.zones = 40, 120, 15, 9, {}
        p.x, p.y, p.radius = delayedFrames == 0 and 306 or 334, 400, 10
        obs.controlDelay = 1 / 30 + delayedFrames / 60
        obs.buttons, obs.clear = {}, false
        for row = 0, 8 do
            for col = 0, 14 do
                local cell = row * map.width + col + 1
                local pos = nav.position(map, cell)
                local side = math.min(col, 14 - col)
                local rock = side == 1 and row == 2 or side <= 2 and row == 3
                map.walk[cell] = side > 0 and row > 0 and row < 8 and not rock
                if side == 2 and row == 2 then
                    pos.id = "plate:" .. cell
                    obs.buttons[#obs.buttons + 1] = pos
                elseif
                    (col == 7 and (row == 1 or row == 4))
                    or math.max(math.abs(side - 4), math.abs(row - 4)) == 1
                then
                    pos.radius, pos.spike = 19, true
                    map.zones[#map.zones + 1] = pos
                    obs.dangers[#obs.dangers + 1] = pos
                end
            end
        end
        bot.command("on")
        local retain = math.sqrt(0.775)
        local history = {}
        for tick = 1, 600 do
            info.nowMs = tick * 1000 / 60
            bot.step(tick)
            history[tick] = source.mask
            local mask = history[tick - delayedFrames] or 0
            assert(bot.state == "running" and mask & 240 == 0)
            local dx = ((mask & 2) ~= 0 and 1 or 0) - ((mask & 1) ~= 0 and 1 or 0)
            local dy = ((mask & 8) ~= 0 and 1 or 0) - ((mask & 4) ~= 0 and 1 or 0)
            local scale = dx ~= 0 and dy ~= 0 and 0.7071 or 1
            p.vx, p.vy =
                p.vx * retain + dx * scale * p.speed * (1 - retain),
                p.vy * retain + dy * scale * p.speed * (1 - retain)
            local x, y = p.x + p.vx / 60, p.y + p.vy / 60
            -- Walls stop the player. A spike is passable in-game and must not
            -- be treated as a wall that can brake a bad turn.
            if not nav.passable(map, x, p.y, p.radius) then
                assert(nav.zonesAllow(map, x, p.y, p.radius), "Crossed a spike horizontally")
                x, p.vx = p.x, 0
            end
            if not nav.passable(map, x, y, p.radius) then
                assert(nav.zonesAllow(map, x, y, p.radius), "Crossed a spike vertically")
                y, p.vy = p.y, 0
            end
            p.x, p.y = x, y
            for i, button in ipairs(obs.buttons) do
                if nav.distance(p, button) < 14 then
                    table.remove(obs.buttons, i)
                    break
                end
            end
            if #obs.buttons == 0 then
                return
            end
        end
        error("Stalled before activating both buttons")
    end
    cross(0)
    cross(9) -- 75 ms each way at 60 Hz.
end)
test("buttons are attempted before room clear and need actual activation", function()
    local plan, obs = planner.new(), snapshot()
    obs.clear = false
    obs.buttons = { { id = "one", x = 160, y = 160 }, { id = "two", x = 300, y = 160 } }
    plan:observe(obs)
    assert(plan:choose(obs, "explore", "balanced").id == "one")
    obs.frame = 40
    assert(plan:choose(obs, "explore", "balanced").id == "one")
    obs.buttons = { obs.buttons[2] }
    assert(plan:choose(obs, "explore", "balanced").id == "two")
    obs.actor.x, obs.frame = 300, 41
    plan:choose(obs, "explore", "balanced")
    obs.frame = 140
    local goal, reason = plan:choose(obs, "explore", "balanced")
    assert(not goal and reason == "button_not_activated")
    obs.buttons, obs.clear = {}, true
    plan:observe(obs)
    goal, reason = plan:choose(obs, "explore", "balanced")
    assert(not goal and reason == "exploration_complete")
end)
test("exit contact circles protect every exit and allow outward recovery", function()
    local obs = snapshot()
    local first = { id = "a", x = 200, y = 160, radius = 24, exit = true }
    local second = { id = "b", x = 320, y = 160, radius = 24, exit = true }
    obs.map.zones = { first, second }
    assert(not nav.passable(obs.map, 170, 160, 10))
    assert(not nav.line(obs.map, obs.actor, { x = 250, y = 160 }, 10))
    obs.map.allowedExit = "a"
    assert(nav.passable(obs.map, 200, 160, 10))
    assert(not nav.passable(obs.map, 320, 160, 10))
    obs.map.allowedExit = nil
    assert(nav.line(obs.map, { x = 180, y = 160 }, { x = 150, y = 160 }, 10))
    assert(not nav.line(obs.map, { x = 180, y = 160 }, { x = 190, y = 160 }, 10))
end)
test("timed traps wait for a sufficient window without cooling down a valid route", function()
    local plan, obs = planner.new(), snapshot()
    for i = 1, 120 do
        obs.map.walk[i] = false
    end
    for col = 2, 9 do
        obs.map.walk[4 * 12 + col + 1] = true
    end
    obs.actor.x, obs.actor.y, obs.actor.radius = 120, 160, 6
    obs.map.timed, obs.map.speed = true, 200
    local spike = { id = "spike", x = 200, y = 160, radius = 19, timed = true, safeFor = 0 }
    obs.map.zones = { spike }
    local goal = { id = "button", task = "press_button", x = 280, y = 160 }
    plan:observe(obs)
    local point, reason = plan:waypoint(obs, goal)
    assert(
        point
            and point.x > obs.actor.x
            and point.x < 175
            and reason == "wait_for_trap"
            and plan:available(goal.id, obs.frame)
    )
    obs.frame = 200
    assert(select(2, plan:waypoint(obs, goal)) == "wait_for_trap")
    local looter = planner.new()
    obs.clear = true
    obs.pickups = { { id = "coin", x = goal.x, y = goal.y } }
    looter:observe(obs)
    local coin = assert(looter:choose(obs, "run", "balanced"))
    assert(coin.task == "pickup")
    assert(select(2, looter:waypoint(obs, coin)) == "wait_for_trap")
    obs.frame, obs.actor.x = 315, 140
    assert(select(2, looter:waypoint(obs, coin)) == "wait_for_trap")
    obs.frame = 420
    assert(select(2, looter:waypoint(obs, coin)) == "wait_for_trap")
    obs.frame = 510
    assert(select(2, looter:waypoint(obs, coin)) == "route_blocked")
    assert(not looter:available(coin.id, obs.frame))
    assert(not looter:choose(obs, "run", "balanced"))
    assert(select(2, plan:waypoint(obs, goal)) == "wait_for_trap")
    obs.actor.x = 120
    local route = {
        id = "door:2:east",
        task = "move_to_door",
        door = door(2, "east", { x = 312 }),
        x = 320,
        y = 160,
    }
    local crossing = planner.new()
    crossing:observe(obs)
    assert(select(2, crossing:waypoint(obs, route)) == "wait_for_trap")
    obs.frame = obs.frame + 1201
    assert(select(2, crossing:waypoint(obs, route)) == "route_blocked")
    assert(not crossing:available(route.id, obs.frame))
    assert(crossing:available(route.id, obs.frame + 1000))
    spike.safeFor = 0.1
    assert(not nav.path(obs.map, obs.actor, goal, 6))
    spike.safeFor = 2
    assert(plan:waypoint(obs, goal))
    spike.timed, obs.map.timed = false, false
    assert(select(2, plan:waypoint(obs, goal)) == "route_blocked")
end)
local function checkSpikeCrossing(goal)
    local obs, plan = snapshot(), planner.new()
    local map = obs.map
    obs.clear, map.timed, map.speed = goal.door ~= nil, true, 200
    for cell = 1, #map.walk do
        map.walk[cell] = cell >= 51 and cell <= 59
    end
    obs.actor.x, obs.actor.y = 80, 160
    map.zones = {}
    for _, x in ipairs({ 120, 160, 200, 280, 320, 360 }) do
        map.zones[#map.zones + 1] = { x = x, y = 160, radius = 19, timed = true, safeFor = 1.1 }
    end
    plan:observe(obs)
    local first = assert(plan:waypoint(obs, goal))
    assert(
        first.x == 240
            and first.y == 160
            and nav.passable(map, first.x, first.y, 10, nil, math.huge)
    )
    obs.frame, obs.actor.x = 61, first.x
    for _, zone in ipairs(map.zones) do
        zone.safeFor = 0
    end
    assert(select(2, plan:waypoint(obs, goal)) == "wait_for_trap")
    obs.frame = 181
    for _, zone in ipairs(map.zones) do
        zone.safeFor = 1.1
    end
    assert(plan:waypoint(obs, goal).x == 400)
end
test("a long spike crossing waits on safe tiles between windows", function()
    checkSpikeCrossing({ id = "button", x = 400, y = 160, task = "press_button" })
end)
test("cross a cleared spike corridor towards a door in separate safe windows", function()
    local route = {
        id = "door:2:east",
        task = "move_to_door",
        door = door(2, "east", { x = 432 }),
        x = 450,
        y = 160,
    }
    checkSpikeCrossing(route)
end)
test("complete spike cycles use simulation ticks and reset at identity boundaries", function()
    local terrain = modules["lanbot/terrain"]()
    terrain:reset("w", "r", "p")
    assert(terrain:spikes(1, 1, 0) == 0)
    for tick = 1, 9 do
        terrain:spikes(1, 1, tick)
    end
    for tick = 10, 19 do
        terrain:spikes(1, 0, tick)
    end
    for tick = 20, 49 do
        terrain:spikes(1, 1, tick)
    end
    for tick = 50, 59 do
        terrain:spikes(1, 0, tick)
    end
    assert(terrain:spikes(1, 1, 60) > 0.8)
    assert(terrain:spikes(1, 1, 60) == terrain:spikes(1, 1, 60))
    for tick = 61, 88 do
        terrain:spikes(1, 1, tick)
    end
    assert(terrain:spikes(1, 1, 88) == 0)
    assert(terrain:spikes(1, 1, 200) == 0) -- Missed observations invalidate the learned phase.
    terrain:reset("w", "next", "p")
    assert(terrain:spikes(1, 1, 60) == 0)
    terrain:reset("w", "next", "replacement")
    assert(terrain:spikes(1, 1, 60) == 0)
end)
test("continuous danger checks catch fast crossings and compensate view age", function()
    local obs = snapshot()
    local hazards = modules["lanbot/hazards"](nav)
    obs.dangers = { { x = 100, y = 160, vx = 6000, radius = 4 } }
    assert(hazards.risk(obs, obs.actor, obs.actor, 0, 1 / 30, combat.styles.balanced) > 2800)
    obs.dangers = { { x = 100, y = 160, vx = 300, radius = 4 } }
    obs.age = 0.2
    assert(hazards.risk(obs, obs.actor, obs.actor, 0, 0.01, combat.styles.balanced) > 2800)
    obs.dangers = { { x = 160, y = 160, at = 1, radius = 85 } }
    assert(hazards.risk(obs, obs.actor, obs.actor, 0, 0.3, combat.styles.balanced) == 0)
end)
test("nearby waypoints do not truncate danger prediction", function()
    local obs = snapshot()
    obs.dangers = { { x = 260, y = 160, vx = -300, radius = 5 } }
    local move = combat.move(obs, { x = 162, y = 160 }, "balanced", 2)
    assert((move & (4 | 8)) ~= 0)
end)
test("firing lanes avoid danger and targets remain stable for similar distances", function()
    local obs = snapshot()
    local enemy = { id = "a", x = 400, y = 160, radius = 12, attackable = true }
    local ordinary = assert(combat.goal(obs, enemy, "balanced"))
    obs.dangers = { { x = ordinary.x, y = ordinary.y, radius = 30 } }
    assert(combat.goal(obs, enemy, "balanced").id ~= ordinary.id)
    obs.enemies = { enemy, { id = "b", x = 380, y = 160, radius = 12, attackable = true } }
    assert(combat.target(obs, "balanced", "a").id == "a")
    enemy.attackable = false
    assert(combat.target(obs, "balanced", "a").id == "b")
end)

-- Exercise the game adapter with documented API-shaped fakes. No game process.
EntityFlag = { FLAG_FRIENDLY = 1, FLAG_CHARM = 2, FLAG_NO_TARGET = 4 }
EntityType = {
    ENTITY_PLAYER = 1,
    ENTITY_TEAR = 2,
    ENTITY_FAMILIAR = 3,
    ENTITY_SLOT = 6,
    ENTITY_PROJECTILE = 9,
    ENTITY_FIREPLACE = 33,
    ENTITY_STONEHEAD = 42,
    ENTITY_CONSTANT_STONE_SHOOTER = 202,
    ENTITY_GAPING_MAW = 235,
    ENTITY_BROKEN_GAPING_MAW = 236,
    ENTITY_STONEY = 302,
    ENTITY_WIZOOB = 219,
    ENTITY_EFFECT = 1000,
}
PlayerType = { PLAYER_AZAZEL = 7 }
WeaponType = {
    WEAPON_TEARS = 1,
    WEAPON_BRIMSTONE = 2,
    WEAPON_KNIFE = 4,
    WEAPON_TECH_X = 9,
    WEAPON_BONE = 10,
    WEAPON_SPIRIT_SWORD = 11,
}
CollectibleType = { COLLECTIBLE_CHOCOLATE_MILK = 69 }
ItemType = { ITEM_PASSIVE = 1, ITEM_ACTIVE = 3 }
CacheFlag = { CACHE_DAMAGE = 1, CACHE_FIREDELAY = 2 }
GridCollisionClass = {
    COLLISION_NONE = 0,
    COLLISION_PIT = 1,
    COLLISION_OBJECT = 2,
    COLLISION_WALL_EXCEPT_PLAYER = 5,
}
GridEntityType = {
    GRID_POOP = 14,
    GRID_TRAPDOOR = 17,
    GRID_STAIRS = 18,
    GRID_PRESSURE_PLATE = 20,
    GRID_SPIKES = 8,
    GRID_SPIKES_ONOFF = 9,
}
EffectVariant = {
    HEAVEN_LIGHT_DOOR = 39,
    CREEP_RED = 22,
    CREEP_GREEN = 23,
    CREEP_YELLOW = 24,
    CREEP_WHITE = 25,
    CREEP_BLACK = 26,
}
RoomType = {
    ROOM_SHOP = 2,
    ROOM_GREED_EXIT = 24,
    ROOM_BOSS = 5,
    ROOM_TREASURE = 4,
    ROOM_CURSE = 10,
    ROOM_SACRIFICE = 13,
    ROOM_SECRET = 7,
    ROOM_SUPERSECRET = 8,
    ROOM_CHALLENGE = 11,
}
PickupVariant = {
    PICKUP_COLLECTIBLE = 100,
    PICKUP_HEART = 10,
    PICKUP_COIN = 20,
    PICKUP_KEY = 30,
    PICKUP_BOMB = 40,
    PICKUP_CHEST = 50,
    PICKUP_BOMBCHEST = 51,
    PICKUP_LOCKEDCHEST = 60,
    PICKUP_BIGCHEST = 340,
    PICKUP_TROPHY = 370,
}
CoinSubType = { COIN_STICKYNICKEL = 6, COIN_NICKEL = 2 }
BombSubType = { BOMB_NORMAL = 1, BOMB_DOUBLEPACK = 2, BOMB_GOLDEN = 4, BOMB_TROLL = 3 }
TrinketType = { TRINKET_SHORT_FUSE = 133, TRINKET_PAPER_CLIP = 19 }
HeartSubType = {
    HEART_SOUL = 3,
    HEART_HALF_SOUL = 8,
    HEART_BLACK = 6,
    HEART_BONE = 11,
    HEART_GOLDEN = 7,
    HEART_ROTTEN = 12,
    HEART_BLENDED = 10,
    HEART_ETERNAL = 4,
}
Vector = function(x, y)
    return { X = x, Y = y }
end
local function fakePlayer(seed)
    return setmetatable({
        InitSeed = seed,
        Type = 1,
        Variant = 0,
        Position = Vector(seed, 160),
        Velocity = Vector(0, 0),
        Size = 10,
        MoveSpeed = 1,
        TearRange = 260,
        MaxFireDelay = 10,
        ControlsEnabled = true,
        ControlsCooldown = 0,
        CanFly = false,
    }, {
        __index = {
            IsCoopGhost = function()
                return false
            end,
            AreControlsEnabled = function()
                return true
            end,
            IsDead = function()
                return false
            end,
            GetNumKeys = function()
                return 2
            end,
            GetCollectibleCount = function()
                return 0
            end,
            GetHearts = function()
                return 6
            end,
            GetSoulHearts = function()
                return 0
            end,
            GetEffectiveMaxHearts = function()
                return 8
            end,
            GetPlayerType = function()
                return 0
            end,
            HasWeaponType = function()
                return false
            end,
            HasCollectible = function()
                return false
            end,
            CanPickupItem = function()
                return true
            end,
            CanPickRedHearts = function()
                return false
            end,
            CanPickSoulHearts = function()
                return true
            end,
            GetNumCoins = function()
                return 0
            end,
            GetNumBombs = function()
                return 0
            end,
            GetNumGigaBombs = function()
                return 0
            end,
            HasGoldenKey = function()
                return false
            end,
            HasGoldenBomb = function()
                return false
            end,
            HasTrinket = function()
                return false
            end,
        },
    })
end
local roster = { [0] = fakePlayer(100), [2] = fakePlayer(200) }
local entities, paused, viewed = {}, false, false
local greed, greedStage, greedWave, difficulty, challenge = false, 1, 0, 2, 0
local aliases, roomFlags = {}, 0
RoomDescriptor = { FLAG_PRESSURE_PLATES_TRIGGERED = 1 }
local room = {
    GetGridPosition = function(_, i)
        return Vector(i % 12 * 40, math.floor(i / 12) * 40)
    end,
    GetFrameCount = function()
        return 0
    end,
    GetGridWidth = function()
        return 12
    end,
    GetGridSize = function()
        return 120
    end,
    GetGridEntity = function()
        return nil
    end,
    GetGridCollision = function()
        return 0
    end,
    IsPositionInRoom = function()
        return true
    end,
    IsClear = function()
        return true
    end,
    GetType = function()
        return 1
    end,
    GetDoor = function()
        return nil
    end,
    CheckLine = function()
        return true
    end,
}
Game = function()
    return {
        IsPaused = function()
            return paused
        end,
        IsGreedMode = function()
            return greed
        end,
        Challenge = challenge,
        Difficulty = difficulty,
        GetLevel = function()
            assert(viewed)
            return {
                GreedModeWave = greedWave,
                GetStage = function()
                    return greedStage
                end,
                GetRoomByIdx = function(_, index)
                    return { Data = {}, SafeGridIndex = aliases[index] or index, Flags = roomFlags }
                end,
            }
        end,
        GetRoom = function()
            assert(viewed)
            return room
        end,
    }
end
local positions = { ["0"] = { index = 1, dimension = 0 }, ["1"] = { index = 2, dimension = 0 } }
local native = {
    api_actors = function()
        return { { index = 0, owner = 1 }, { index = 2, owner = 2 } }
    end,
    rooms_positions = function()
        return positions
    end,
}
local bridge = {
    ready = function()
        return true
    end,
    withView = function(fn)
        viewed = true
        fn()
        viewed = false
    end,
}
local callbacks, output = {}, {}
Isaac = {
    GetItemConfig = function()
        return {
            GetCollectible = function()
                return { Type = ItemType.ITEM_PASSIVE }
            end,
        }
    end,
    GetPlayer = function(index)
        assert(not viewed, "global roster read inside local view")
        return assert(roster[index])
    end,
    GetRoomEntities = function()
        assert(viewed)
        return entities
    end,
    AddCallback = function(_, id, fn)
        assert(not callbacks[id])
        callbacks[id] = fn
    end,
    GetTime = function()
        return 0
    end,
    DebugString = function() end,
    ConsoleOutput = function(message)
        output[#output + 1] = message
    end,
}
local observe = modules["lanbot/observe"](
    native,
    bridge,
    nav,
    modules["lanbot/terrain"],
    modules["lanbot/items"]
)
local localInfo = {
    ready = 1,
    active = 1,
    slot = 1,
    connected = 3,
    authority = 0,
    runId = "run",
    worldEpoch = 1,
    tick = 1,
    nowMs = 0,
}
test("observer binds owning actor before scoping room; waits for remote party", function()
    local obs = assert(observe.read(1, localInfo))
    assert(obs.actor.x == 200 and not obs.partyReady)
    assert(obs.leader.owner == 1 and obs.leader.room == "0:1" and obs.leader.x == nil)
    positions["0"].index = 2
    obs = assert(observe.read(2, localInfo))
    assert(obs.partyReady and obs.leader.x == roster[0].Position.X)
    localInfo.connected = 2
    assert(not observe.read(2, localInfo).leader)
    localInfo.connected = 3
    roster[2] = fakePlayer(250)
    assert(observe.read(3, localInfo).actor.x == 250)
    roster[2].IsDead = function()
        return true
    end
    local missing, reason = observe.read(4, localInfo)
    assert(not missing and reason == "dead")
    roster[2] = fakePlayer(200)
end)
test("observer excludes empty grid outside room walls and L-shaped cutouts", function()
    local inside = room.IsPositionInRoom
    room.IsPositionInRoom = function(_, pos, margin)
        assert(viewed and margin == 0)
        return pos.X >= 40
            and pos.X <= 400
            and pos.Y >= 40
            and pos.Y <= 320
            and not (pos.X >= 240 and pos.Y < 160)
    end
    local obs = assert(observe.read(1, localInfo))
    assert(not nav.passable(obs.map, 0, 80, 0))
    assert(not nav.passable(obs.map, 440, 80, 0))
    assert(not nav.passable(obs.map, 280, 80, 0))
    assert(nav.passable(obs.map, 80, 80, 0))
    assert(nav.passable(obs.map, 280, 200, 0))
    room.IsPositionInRoom = inside
end)
test("observer handles gameplay gate and pause", function()
    localInfo.ready = 0
    local obs, reason = observe.read(1, localInfo)
    assert(not obs and reason == "view_not_ready")
    localInfo.ready = 1
    paused = true
    obs, reason = observe.read(2, localInfo)
    assert(not obs and reason == "interface_or_transition")
    paused = false
end)
test(
    "Greed observer drives native start and Boss buttons, protects live and bonus buttons",
    function()
        local original = room.GetGridEntity
        local animation = "Off"
        local plate = {
            State = 0,
            GetType = function()
                return GridEntityType.GRID_PRESSURE_PLATE
            end,
            GetVariant = function()
                return 2
            end,
            GetSprite = function()
                return {
                    GetAnimation = function()
                        return animation
                    end,
                }
            end,
        }
        room.GetGridEntity = function(_, index)
            return index == 52 and plate or nil
        end
        greed = true
        local obs = assert(observe.read(1, localInfo))
        assert(obs.greed.stage == 1 and obs.greed.wave == 0 and obs.greed.bossWave == 10)
        assert(#obs.buttons == 1 and obs.buttons[1].greed)
        local plan = planner.new()
        plan:observe(obs)
        assert(plan:choose(obs, "run", "balanced").task == "press_button")
        obs.partyReady = false
        assert(select(2, plan:choose(obs, "run", "balanced")) == "wait_for_party")
        greedWave, animation = 1, "OffRed"
        obs = assert(observe.read(2, localInfo))
        assert(#obs.buttons == 0 and #obs.dangers == 1 and #obs.map.zones == 1)
        local zone = obs.map.zones[1]
        assert(
            not nav.line(
                obs.map,
                { x = zone.x - 80, y = zone.y },
                { x = zone.x + 80, y = zone.y },
                10
            )
        )
        greedWave, animation = 8, "OffSkull"
        assert(#observe.read(3, localInfo).buttons == 1)
        greedWave, animation = 10, "OffPentagram"
        assert(#observe.read(4, localInfo).buttons == 0)
        difficulty, greedWave, animation = 3, 9, "OffSkull"
        obs = assert(observe.read(5, localInfo))
        assert(obs.greed.bossWave == 11 and #obs.buttons == 1)
        greedWave = 11
        assert(#observe.read(6, localInfo).buttons == 0)
        greedStage, greedWave, animation = 7, 0, "Off"
        assert(#observe.read(7, localInfo).buttons == 0)
        greed, greedStage, greedWave, difficulty = false, 1, 0, 2
        obs = assert(observe.read(8, localInfo))
        assert(not obs.greed and #obs.buttons == 0 and #obs.map.zones == 0)
        challenge = 1
        local missing, reason = observe.read(9, localInfo)
        assert(not missing and reason == "unsupported_run")
        challenge, room.GetGridEntity = 0, original
    end
)
test("Greed run prioritizes its real exit door over optional treasure exploration", function()
    local plan, obs = planner.new(), snapshot()
    obs.doors = { door(0, "0:2", { treasure = true }), door(2, "0:3", { greedExit = true }) }
    plan:observe(obs)
    assert(plan:choose(obs, "run", "balanced").door.to == "0:3")
    assert(plan:choose(obs, "explore", "balanced").door.to == "0:2")
end)
test(
    "blocked route shoots a real poop and resumes only after the grid is actually broken",
    function()
        local bot, source, obs = fixture()
        obs.doors = { door(2, "0:2") }
        obs.breakables = {}
        for row = 0, 9 do
            local cell = row * 12 + 6
            obs.map.walk[cell] = false
            obs.breakables[#obs.breakables + 1] = {
                id = "poop:" .. cell,
                cell = cell,
                x = 200,
                y = row * 40,
                radius = 20,
                attackable = true,
                breakable = true,
            }
        end
        bot.command("on")
        bot.step(1)
        bot.step(2)
        assert(bot.task == "clear_obstacle" and source.mask & 240 ~= 0)
        local broken = assert(bot.plan.breaking)
        for frame = 3, 10 do
            bot.step(frame)
            assert(bot.plan.breaking == broken and source.mask & 240 ~= 0)
            for _, poop in ipairs(obs.breakables) do
                assert(not obs.map.walk[poop.cell])
            end
        end
        -- Supply the native tear collision result; the bot never changes this map.
        for i, poop in ipairs(obs.breakables) do
            if poop.id == broken then
                obs.map.walk[poop.cell] = true
                table.remove(obs.breakables, i)
                break
            end
        end
        bot.step(250)
        assert(not bot.plan.breaking and bot.task == "move_to_door" and source.mask & 15 ~= 0)
        obs.world = "run:2"
        bot.step(251)
        assert(not bot.plan.breaking and source.mask == 0)
    end
)
test(
    "poop route identification leaves rock walls and all original grid collisions intact",
    function()
        local plan, obs = planner.new(), snapshot()
        for row = 0, 9 do
            obs.map.walk[row * 12 + 6] = false
        end
        obs.breakables = { { id = "poop:1", cell = 1, x = 0, y = 0, radius = 20 } }
        plan:observe(obs)
        assert(not plan:obstacle(obs, { x = 320, y = 160 }))
        for row = 0, 9 do
            assert(not obs.map.walk[row * 12 + 6])
        end
    end
)
test("a free healing goal behind one poop gap in a rock wall triggers normal shooting", function()
    local bot, source, obs = fixture()
    obs.actor.x, obs.actor.y, obs.actor.radius = 200, 280, 12
    obs.pickups = { { id = "heart", x = 440, y = 280, radius = 10, heal = true } }
    for row = 0, 9 do
        obs.map.walk[row * 12 + 9] = false
    end
    obs.breakables = {
        {
            id = "poop",
            x = 320,
            y = 280,
            cell = 93,
            radius = 20,
            breakable = true,
            attackable = true,
        },
    }
    bot.command("mode hold")
    bot.command("on")
    bot.step(1)
    bot.step(2)
    assert(bot.task == "clear_obstacle" and source.mask & 240 ~= 0)
end)
test("observer accepts a native first hit on its poop but rejects another blocking grid", function()
    local grid, collision, line, gridIndex =
        room.GetGridEntity, room.GetGridCollision, room.CheckLine, room.GetGridIndex
    local state = 0
    room.GetGridEntity = function(_, index)
        if index == 52 then
            return {
                State = state,
                GetType = function()
                    return GridEntityType.GRID_POOP
                end,
            }
        end
    end
    room.GetGridCollision = function(_, index)
        return index == 52 and state < 1000 and GridCollisionClass.COLLISION_OBJECT or 0
    end
    local traceEnd, aheadBlocked = nil, false
    room.CheckLine = function(_, _, to)
        traceEnd = to
        return false, { X = 136, Y = 160 }
    end
    room.GetGridIndex = function(_, position)
        return position.X < 140 and 51 or 52
    end
    room.GetGridCollision = function(_, index)
        return (index == 52 and state < 1000 or index == 51 and aheadBlocked)
                and GridCollisionClass.COLLISION_OBJECT
            or 0
    end
    local obs = assert(observe.read(1, localInfo))
    assert(#obs.breakables == 1 and not obs.map.walk[53])
    assert(obs.shotLine({ x = 80, y = 160 }, obs.breakables[1]))
    assert(traceEnd.X == 160 and traceEnd.Y == 160)
    aheadBlocked = true
    assert(not obs.shotLine({ x = 80, y = 160 }, obs.breakables[1]))
    state = 1000
    obs = assert(observe.read(2, localInfo))
    assert(#obs.breakables == 0 and obs.map.walk[53])
    room.GetGridEntity, room.GetGridCollision, room.CheckLine, room.GetGridIndex =
        grid, collision, line, gridIndex
end)
test(
    "known Greed shops are revisited for affordable missing resources and then stop attracting routes",
    function()
        local plan, obs = planner.new(), snapshot()
        obs.greed, obs.actor.keys, obs.actor.coins = { stage = 1, wave = 0, bossWave = 10 }, 0, 0
        obs.doors = { door(0, "0:shop", { shop = true }), door(2, "0:exit", { greedExit = true }) }
        plan:observe(obs)
        obs.room, obs.shop, obs.doors = "0:shop", true, { door(0, "0:1") }
        obs.shopOffers = { { key = true, price = 5 }, { recovery = true, price = 3 } }
        plan:observe(obs)
        obs.room, obs.shop, obs.doors =
            "0:1",
            false,
            { door(0, "0:shop", { shop = true }), door(2, "0:exit", { greedExit = true }) }
        obs.actor.coins = 27
        plan:observe(obs)
        assert(plan:choose(obs, "run", "balanced").door.to == "0:shop")
        obs.actor.keys, obs.actor.needsHeal = 1, true
        assert(plan:choose(obs, "run", "balanced").door.to == "0:shop")
        obs.actor.needsHeal = false
        assert(plan:choose(obs, "run", "balanced").door.to == "0:exit")
        obs.actor.keys, obs.room, obs.shop, obs.doors, obs.shopOffers =
            0, "0:shop", true, { door(0, "0:1") }, {}
        plan:observe(obs)
        obs.room, obs.shop, obs.doors =
            "0:1",
            false,
            { door(0, "0:shop", { shop = true }), door(2, "0:exit", { greedExit = true }) }
        plan:observe(obs)
        assert(plan:choose(obs, "run", "balanced").door.to == "0:exit")
    end
)
test("client observation ages, goes neutral when stale, then recovers", function()
    localInfo.nowMs = 100
    assert(observe.read(1, localInfo).age == 0.1)
    localInfo.nowMs = 300
    local obs, reason = observe.read(2, localInfo)
    assert(not obs and reason == "stale_view")
    localInfo.tick = 2
    assert(observe.read(3, localInfo).age == 0)
    localInfo.nowMs = 0
end)
test("accepted actor pose ignores prediction, expires and follows cache clearing", function()
    local pose = dofile(root .. "/src/bridge/sync/actor_pose.lua")
    local motion = {}
    local player = {
        ControllerIndex = 2,
        Position = Vector(198, 277),
    }
    motion[42] = {
        actor = true,
        controller = 2,
        at = 1,
        target = Vector(244, 277),
        velocity = Vector(-1, 0),
        display = player.Position,
    }
    local value = assert(pose(motion, 42, player.ControllerIndex, 1.1))
    assert(value.x == 244 and value.vx == -60 and player.Position.X == 198)
    value.x = 0
    assert(pose(motion, 42, player.ControllerIndex, 1.1).x == 244, "Borrowed pose was mutated")
    assert(not pose(motion, 42, player.ControllerIndex, 1.3), "Expired pose used for input")
    player.ControllerIndex = 1
    assert(not pose(motion, 42, player.ControllerIndex, 1.1), "Replacement actor inherited pose")
    assert(not pose({}, 42, player.ControllerIndex, 1.1), "Cleared room cache retained pose")
end)
test(
    "client observation uses accepted positions when prediction is already outside chest",
    function()
        local old = roster[2].Position
        roster[2].Position = Vector(198, 277)
        local reader = modules["lanbot/observe"](
            native,
            bridge,
            nav,
            modules["lanbot/terrain"],
            modules["lanbot/items"],
            function(p)
                if p == roster[2] then
                    return { x = 244, y = 277, vx = 0, vy = 0 }
                end
                return { x = p.Position.X, y = p.Position.Y, vx = 0, vy = 0 }
            end
        )
        local obs = assert(reader.read(1, localInfo))
        assert(obs.actor.x == 244 and roster[2].Position.X == 198)
        local waiting = modules["lanbot/observe"](
            native,
            bridge,
            nav,
            modules["lanbot/terrain"],
            modules["lanbot/items"],
            function()
                return nil
            end
        )
        local missing, reason = waiting.read(1, localInfo)
        assert(not missing and reason == "view_not_ready")
        roster[2].Position = old
    end
)
local function fakeEntity(kind, flags)
    local e = {
        InitSeed = 10 + kind,
        Type = kind,
        Variant = 0,
        Position = Vector(300, 160),
        Velocity = Vector(0, 0),
        Size = 10,
        HitPoints = 10,
        SpawnerType = 0,
    }
    e.Exists = function()
        return true
    end
    e.IsDead = function()
        return false
    end
    e.GetEntityFlags = function()
        return flags or 0
    end
    e.ToNPC = function()
        return kind == 20 and e or nil
    end
    e.IsActiveEnemy = function()
        return true
    end
    e.IsInvincible = function()
        return false
    end
    e.IsVulnerableEnemy = function()
        return false
    end
    e.IsBoss = function()
        return false
    end
    e.ToPickup = function()
        return kind == 5 and e or nil
    end
    e.ToLaser = function()
        return nil
    end
    e.ToBomb = function()
        return nil
    end
    return e
end
test(
    "bot batch shares geometry and live targets but not flight or personal danger rankings",
    function()
        local old, fly, previous = room.GetGridCollision, roster[2].CanFly, entities
        local calls, conversions = 0, 0
        room.GetGridCollision = function(_, index)
            calls = calls + 1
            return index == 22 and GridCollisionClass.COLLISION_PIT or 0
        end
        local npc = fakeEntity(20)
        npc.ToNPC = function()
            conversions = conversions + 1
            return npc
        end
        entities = { npc }
        for i = 1, 90 do
            entities[i + 1] = fakeEntity(EntityType.ENTITY_PROJECTILE)
            entities[i + 1].InitSeed = i
        end
        local batch = { rooms = {} }
        roster[2].CanFly = false
        local a = assert(observe.read(1, localInfo, batch))
        roster[2].CanFly = true
        local b = assert(observe.read(1, localInfo, batch))
        assert(not a.map.walk[23] and b.map.walk[23])
        assert(calls == room:GetGridSize() and conversions == 1)
        assert(a.enemies[1] and b.enemies[1] and a.enemies[1] ~= b.enemies[1])
        assert(#a.dangers == #b.dangers and #a.dangers > 0 and a.dangers[1] ~= b.dangers[1])
        assert(observe.read(2, localInfo, { rooms = {} }))
        assert(calls == 2 * room:GetGridSize() and conversions == 2)
        room.GetGridCollision, roster[2].CanFly, entities = old, fly, previous
    end
)
do
    local previous = positions["0"].index
    local rules = dofile(root .. "/src/bridge/compat/challenges/battle_royale_rules.lua")
    local function royaleFixture(actorPose)
        positions["0"].index = 1
        local model = rules.new(2)
        local bot, source, _, info, env = fixture()
        for k, v in pairs(localInfo) do
            info[k] = v
        end
        info.bots, info.challenge, info.authority = 2, rules.id, actorPose and 0 or 1
        model.start({ 0, 3, 3, 3 })
        model.step(1, 3)
        local royale = modules["lanbot/royale"](rules, function()
            return model.state
        end, function(e)
            return e
        end)
        env.observe = modules["lanbot/observe"](
            native,
            bridge,
            nav,
            modules["lanbot/terrain"],
            modules["lanbot/items"],
            actorPose,
            nil,
            nil,
            royale
        ).read
        local function read()
            return env.observe(info.tick * 2, info)
        end
        bot.command("on")
        return read, model, info, bot, source, env, royale
    end
    test("royale sees only visible living rivals and ignores own or unidentified tears", function()
        local read, model, info = royaleFixture()
        local function tear(source)
            local e = fakeEntity(EntityType.ENTITY_TEAR)
            e.SpawnerEntity = source
            e.Velocity = Vector(5, 0)
            return e
        end
        local host, twin = roster[0], fakePlayer(215)
        local oldActors = native.api_actors
        roster[3] = twin
        native.api_actors = function()
            return { { index = 0, owner = 1 }, { index = 2, owner = 2 }, { index = 3, owner = 2 } }
        end
        local own, unknown, hidden = tear(twin), tear(), tear(host)
        own.Parent, unknown.Parent, hidden.Visible = host, unknown, false
        local familiar = fakeEntity(EntityType.ENTITY_FAMILIAR)
        familiar.ToFamiliar = function()
            return { Player = host }
        end
        entities = { tear(host), tear(roster[2]), own, unknown, hidden, tear(tear(familiar)) }
        local function empty()
            local obs = assert(read())
            assert(#obs.enemies == 0 and #obs.dangers == 0 and not obs.leader and not obs.squad)
        end
        empty()
        aliases[1] = 2
        local obs = read()
        assert(#obs.enemies == 1 and obs.enemies[1].attackable and not obs.enemies[1].contact)
        assert(not obs.clear and #obs.dangers == 2 and obs.dangers[1].vx == 150)
        host.Visible = false
        empty()
        host.Visible, host.IsCoopGhost = true, function()
            return true
        end
        empty()
        host.IsCoopGhost, host.IsDead = nil, function()
            return true
        end
        empty()
        host.IsDead, positions["0"].dimension = nil, 1
        empty()
        positions["0"].dimension, info.connected = 0, 2
        empty()
        info.connected, model.state.alive = 3, 2
        empty()
        info.challenge, info.roomOptions = 0, 0xffff
        obs = read()
        assert(obs.leader and obs.squad and #obs.enemies == 0 and #obs.dangers == 0)
        aliases[1], roster[3], native.api_actors, entities = nil, nil, oldActors, {}
    end)
    test("royale replica targets accepted poses and drops unavailable actors", function()
        local accepted = { x = 310, y = 150, vx = 30, vy = 20 }
        local read = royaleFixture(function(p)
            if p == roster[0] then
                return accepted
            end
            return { x = 200, y = 160, vx = 0, vy = 0 }
        end)
        positions["0"].index = 2
        local enemy = read().enemies[1]
        assert(enemy.x == accepted.x and enemy.vx == accepted.vx)
        accepted = nil
        assert(#read().enemies == 0)
        positions["0"].index = 1
    end)
    test("royale lobby bots shoot rivals, evade incoming tears and stop on elimination", function()
        local _, model, info, _, _, env, royale = royaleFixture()
        local brain
        local takeover = dofile(root .. "/src/bridge/lanbot/takeover.lua")({
            info = env.info,
            solo = royale.active,
            create = function(slot, input)
                assert(slot == info.slot)
                env.input = input
                brain = modules.lanbot(env, modules)
                return brain
            end,
        })
        local function step(tick)
            info.tick = tick
            local bytes, mask = takeover.step(tick, 1, 2, 2)
            assert(mask == 2 and brain.state == "running")
            return bytes:byte(1)
        end
        positions["0"].index = 2
        assert(step(0) == 0 and brain.mode == "run")
        assert(step(1) & 240 == 16)
        local tear = fakeEntity(EntityType.ENTITY_TEAR)
        tear.Position, tear.Velocity, tear.SpawnerEntity = Vector(200, 125), Vector(0, 8), roster[0]
        entities = { tear }
        assert(step(2) & 15 ~= 0 and brain.task == "evade")
        positions["0"].index, entities = 1, {}
        assert(step(3) & 240 == 0 and not brain.targetId)
        model.step(1, 1)
        assert(step(4) == 0 and not brain.targetId)
        assert(model.enter(0) and step(5) == 0)
        takeover.reset()
    end)
    local function open(index, x, kind)
        return {
            TargetRoomIndex = index,
            TargetRoomType = kind or 1,
            Position = Vector(x, 160),
            IsOpen = function()
                return true
            end,
            IsLocked = function()
                return false
            end,
        }
    end
    local function arena(name, scenario)
        test(name, function()
            local read, model, info, bot, source = royaleFixture()
            local oldDoor, host, body = room.GetDoor, roster[0], roster[2]
            roster[0], roster[2] = fakePlayer(100), fakePlayer(200)
            local doors = { [0] = open(1, 0), [2] = open(3, 440) }
            room.GetDoor = function(_, slot)
                return doors[slot]
            end
            local function step(tick)
                info.tick = tick
                bot.step(tick * 2)
                assert(bot.state == "running", bot.status())
                return source.mask
            end
            scenario(step, bot, doors, model, info, read)
            room.GetDoor, roster[0], roster[2] = oldDoor, host, body
            positions["0"].index, positions["1"].index, entities = 1, 2, {}
        end)
    end
    arena(
        "royale leaves an unresponsive ordinary plate only through an open safe door",
        function(step, bot, doors)
            local grid, clear = room.GetGridEntity, room.IsClear
            local plate = {
                State = 0,
                GetType = function()
                    return GridEntityType.GRID_PRESSURE_PLATE
                end,
                GetVariant = function()
                    return 0
                end,
            }
            room.GetGridEntity = function(_, index)
                return index == 53 and plate or nil
            end
            room.IsClear = function()
                return false
            end
            doors[0] = nil
            local passable, locked = false, false
            doors[2].IsOpen = function()
                return passable
            end
            doors[2].IsLocked = function()
                return locked
            end
            step(1)
            assert(step(2) == 0 and bot.task == "press_button")
            for tick = 3, 60 do
                assert(step(tick) == 0)
            end
            assert(bot.reason == "button_not_activated")
            passable, locked = true, true
            assert(step(61) == 0 and bot.reason == "button_not_activated")
            locked, doors[2].TargetRoomType = false, RoomType.ROOM_BOSS
            assert(step(62) == 0 and bot.reason == "button_not_activated")
            doors[2].TargetRoomType = 1
            assert(step(63) & 2 ~= 0 and bot.task == "move_to_door")
            room.GetGridEntity, room.IsClear = grid, clear
        end
    )
    arena(
        "royale searches inward without consulting later circles or remote positions",
        function(step, bot, doors, model, info, read)
            local function direction()
                local plan = planner.new()
                local obs = read()
                plan:observe(obs)
                return plan:choose(obs, "run").door.index
            end
            assert(direction() == 3)
            model.state.zones = { 0, 0, 0, 0 }
            positions["0"].index = 3
            assert(direction() == 3)
            info.challenge = 0
            assert(direction() == 1, "Cooperative exploration changed")
        end
    )
    arena(
        "royale investigates a seen departure and stops firing without tracking across rooms",
        function(step, bot, doors)
            doors[0] = open(1, 0, RoomType.ROOM_TREASURE)
            positions["0"].index = 2
            roster[0].Position.X, roster[0].Velocity.X = 410, 1
            step(1)
            assert(step(2) & 240 == 32)
            positions["0"].index, roster[0].Position.X = 1, 30
            local buttons = step(3)
            assert(
                buttons & 2 ~= 0
                    and buttons & 240 == 0
                    and not bot.targetId
                    and bot.task == "pursue"
            )
            positions["0"].index, roster[0].Position.X = 4, 300
            assert(step(4) & 2 ~= 0 and bot.task == "pursue")
            assert(step(3 + 2 * rules.framesPerSecond) & 1 ~= 0 and bot.task == "move_to_door")
        end
    )
    arena(
        "royale limits a search to the last visible point and clears it on interrupted views",
        function(step, bot, doors, model, info)
            positions["0"].index = 2
            step(1)
            step(2)
            roster[0].Visible, roster[0].Position.X = false, 400
            assert(step(3) & 1 ~= 0 and bot.task == "pursue" and not bot.targetId)
            info.ready = 0
            assert(step(4) == 0)
            info.ready = 1
            assert(step(5) & 2 ~= 0 and bot.task == "move_to_door")
            roster[0].Visible = true
            step(6)
            positions["0"].index = 1
            model.step(1, 2, true)
            step(7)
            assert(bot.task ~= "pursue", "Pursued an eliminated rival")
        end
    )
    arena(
        "royale cancels the pursuit when an exit closes or falls outside the new circle",
        function(step, bot, doors, model)
            positions["0"].index, positions["1"].index = 3, 3
            doors[0], doors[2] = open(2, 0), open(4, 440)
            roster[0].Position.X, roster[0].Velocity.X = 30, -1
            step(1)
            step(2)
            positions["0"].index = 2
            assert(step(3) & 1 ~= 0 and bot.task == "pursue")
            doors[0].IsOpen = function()
                return false
            end
            assert(step(4) & 2 ~= 0 and bot.task == "move_to_door")
            doors[0], positions["0"].index = open(2, 0), 3
            step(5)
            positions["0"].index = 2
            model.step(rules.shrinkFrames[1], 3)
            assert(step(6) & 2 ~= 0 and bot.task == "move_to_door")
        end
    )
    arena(
        "royale forgets observations across room, round and mode boundaries",
        function(step, bot, doors, model)
            positions["0"].index = 2
            step(1)
            step(2)
            positions["0"].index, positions["1"].index = 1, 4
            doors[0], doors[2] = open(3, 0), open(5, 440)
            assert(step(3) == 0)
            assert(step(4) & 2 ~= 0 and bot.task == "move_to_door")
            positions["0"].index = 4
            step(5)
            model.start({ 0, 3, 3, 3 })
            model.step(1, 3)
            positions["0"].index = 1
            assert(step(6) == 0)
            assert(step(7) & 2 ~= 0 and bot.task == "move_to_door")
            positions["0"].index = 4
            step(8)
            bot.command("mode hold")
            positions["0"].index = 1
            assert(step(9) == 0 and bot.reason == "room_clear")
            bot.command("mode run")
            assert(step(10) & 2 ~= 0 and bot.task == "move_to_door")
        end
    )
    arena("royale does not give up a critical heart to follow a rival", function(step, bot)
        roster[2].GetHearts = function()
            return 1
        end
        positions["0"].index = 2
        step(1)
        step(2)
        positions["0"].index = 1
        local heart = fakeEntity(5)
        heart.Variant, heart.SubType, heart.Price, heart.Wait =
            PickupVariant.PICKUP_HEART, HeartSubType.HEART_SOUL, 0, 0
        entities = { heart }
        assert(step(3) & 2 ~= 0 and bot.task == "pickup")
    end)
    arena(
        "royale patrols a known safe branch after exploring the other one",
        function(step, bot, doors)
            positions["0"].index = 9
            local function visit(tick, index, left, right)
                positions["1"].index = index
                doors[0], doors[2] = left and open(left, 0), right and open(right, 440)
                step(tick)
            end
            visit(1, 1, nil, 2)
            visit(31, 2, 1, 3)
            visit(71, 3, 2)
            visit(92, 2, 1, 3)
            assert(step(93) & 1 ~= 0 and bot.task == "move_to_door", bot.status())
            doors[0] = nil
            assert(step(94) & 15 == 0, "Reversed immediately into the most recently visited room")
            assert(step(155) & 2 ~= 0)
        end
    )
    arena(
        "royale holds the final safe room away from exits and resumes fighting on contact",
        function(step, bot, doors, model)
            positions["1"].index = 3
            roster[2].Position.X = 90
            doors[0], doors[2] = open(2, 0), open(4, 440)
            model.step(rules.shrinkFrames[#rules.shrinkFrames], 3)
            step(1)
            assert(step(2) & 2 ~= 0 and bot.task == "guard_circle")
            roster[2].Position = Vector(220, 180)
            assert(step(3) == 0 and bot.reason == "guard_circle")
            positions["0"].index = 3
            roster[0].Position.Y = 180
            assert(step(4) & 240 == 16 and bot.task == "attack")
            positions["0"].index = 4
            step(5)
            assert(not bot.targetId and bot.task ~= "pursue")
        end
    )
    arena(
        "royale guards beside a blocked center and respects hold",
        function(step, bot, doors, model, info, read)
            positions["1"].index = 3
            roster[2].Position.X = 90
            model.step(rules.shrinkFrames[#rules.shrinkFrames], 3)
            local collision = room.GetGridCollision
            room.GetGridCollision = function(_, i)
                return i == 53 and GridCollisionClass.COLLISION_OBJECT
                    or GridCollisionClass.COLLISION_NONE
            end
            step(1)
            assert(step(2) & 2 ~= 0 and bot.task == "guard_circle")
            local guard, obs = bot.plan.goal, read()
            assert(nav.passable(obs.map, guard.x, guard.y, obs.actor.radius))
            assert(not nav.passable(obs.map, 220, 180, obs.actor.radius))
            bot.command("mode hold")
            assert(step(3) == 0)
            room.GetGridCollision = collision
        end
    )
    test(
        "royale explores without a leader and retreats through known doors after a shrink",
        function()
            local read, model, _, bot, source = royaleFixture()
            local oldDoor = room.GetDoor
            local doors = { [0] = open(1, 0, RoomType.ROOM_TREASURE), [2] = open(3, 440) }
            room.GetDoor = function(_, slot)
                return doors[slot]
            end
            bot.step(1)
            bot.step(2)
            assert(bot.task == "move_to_door" and source.mask & 1 ~= 0)
            model.step(rules.shrinkFrames[1], 3)
            positions["0"].index = 2
            bot.step(3)
            assert(
                bot.task == "move_to_door" and source.mask & 2 ~= 0,
                "Fought a rival outside the circle"
            )
            positions["1"].index = 3
            doors[0], doors[2] = open(2, 0), open(4, 440, RoomType.ROOM_BOSS)
            local obs = read()
            local plan = planner.new()
            plan:observe(obs)
            assert(not plan:choose(obs, "run"), "Left the circle or entered a forbidden Boss room")
            room.GetDoor, positions["0"].index, positions["1"].index = oldDoor, 1, 2
        end
    )
    test("royale takes a useful Boss reward without blocking the next round", function()
        local read, model, info = royaleFixture()
        assert(model.step(1, 2) == "winner" and model.enter(1) and model.clear(1))
        model.state.portal = { kind = "next", dimension = 0, room = 2, x = 100, y = 160 }
        local reward = fakeEntity(5)
        reward.Variant, reward.SubType = PickupVariant.PICKUP_COLLECTIBLE, 1
        reward.Price, reward.Wait = 0, 0
        entities = { reward }
        local function goal(tick)
            info.tick = tick
            local obs = read()
            local plan = planner.new()
            plan:observe(obs)
            return plan:choose(obs, "run", "balanced")
        end
        assert(goal(1).task == "pickup", "Skipped a useful reward")
        assert(not goal(1 + 4 * rules.framesPerSecond), "Stalled in the reward room")
        entities = {}
    end)
    test(
        "royale winner leaves and re-enters the round exit, then collects the final trophy",
        function()
            local read, model, info, bot, source = royaleFixture()
            assert(model.step(1, 2) == "winner" and not read())
            assert(model.enter(1))
            local boss = fakeEntity(20)
            boss.IsVulnerableEnemy = function()
                return true
            end
            entities = { boss }
            assert(#read().enemies == 1)
            assert(model.clear(1))
            local portal = { kind = "next", dimension = 0, room = 1, x = 200, y = 160 }
            model.state.portal = portal
            local coin = fakeEntity(5)
            coin.Variant, coin.Price, coin.Wait = PickupVariant.PICKUP_COIN, 0, 0
            entities = { coin }
            assert(not read().exit)
            portal.room, portal.dimension = 2, 1
            assert(not read().exit)
            portal.dimension = 0
            local function step(tick)
                info.tick = tick
                bot.step(tick * 2)
                assert(bot.state == "running")
            end
            step(1)
            step(2)
            assert(bot.task == "wait_for_exit" and source.mask & 15 ~= 0)
            roster[2].Position.X = 300
            step(3)
            step(32)
            assert(bot.task ~= "move_to_exit")
            step(35)
            assert(
                bot.task == "move_to_exit" and source.mask & 1 ~= 0 and not portal.contactBlocked
            )
            assert(model.leave(1))
            step(36)
            assert(source.mask == 0)
            model.state.portal = nil
            model.start({ 0, 3, 3, 3 })
            assert(model.step(1, 2) == "winner" and model.enter(1) and model.clear(1))
            local trophy = fakeEntity(5)
            trophy.Variant, trophy.Wait, trophy.Position.X = PickupVariant.PICKUP_TROPHY, 30, 140
            entities = { trophy, coin }
            assert(not read().exit)
            step(37)
            trophy.Wait = 0
            step(68)
            assert(bot.task == "move_to_exit" and source.mask & 1 ~= 0)
            roster[2].Position.X, entities = 200, {}
        end
    )
    positions["0"].index = previous
end
test("a visible boss can signal a landing, hidden bodies cannot", function()
    local boss = fakeEntity(20)
    boss.IsBoss = function()
        return true
    end
    boss.IsInvincible = boss.IsBoss
    boss.CollisionDamage = 0
    entities = { boss }
    local function observeBoss()
        local obs = assert(observe.read(1, localInfo))
        local enemy = obs.enemies[1]
        assert(enemy.boss and not enemy.attackable and not enemy.contact and #obs.dangers == 0)
        return enemy
    end
    assert(not observeBoss().hidden)
    boss.Visible = false
    assert(observeBoss().hidden)
    boss.Visible = true
    boss.GetEntityFlags = function()
        return EntityFlag.FLAG_NO_TARGET
    end
    assert(observeBoss().hidden)
    entities = {}
end)
test("idle bots sidestep the landing but reserve charged shots and prioritize adds", function()
    local bot, source, obs = fixture()
    local boss = {
        id = "boss",
        boss = true,
        radius = 30,
        x = 160,
        y = 160,
        contact = false,
        attackable = false,
    }
    obs.clear, obs.enemies, obs.actor.tearSpeed = false, { boss }, 300
    bot.command("mode hold")
    bot.command("on")
    bot.step(1)
    bot.step(2)
    assert(source.mask & 15 ~= 0, "Waited under the landing point")
    boss.x = 280
    bot.step(3)
    assert(source.mask & 240 == 32, "Missed a clear lane before landing")
    obs.shotLine = function()
        return false
    end
    bot.step(4)
    assert(source.mask & 240 == 0)
    obs.shotLine = function()
        return true
    end
    obs.actor.tearSpeed, obs.actor.charge = nil, 30
    bot.step(5)
    assert(source.mask & 240 == 0)
    obs.actor.tearSpeed, obs.actor.charge = 300, nil
    obs.enemies[2] = { id = "add", attackable = true, x = 160, y = 60, radius = 10 }
    bot.step(6)
    assert(source.mask & 240 == 64 and bot.targetId == "add")
    obs.enemies[2], boss.hidden = nil, true
    bot.step(7)
    assert(source.mask == 0)
    boss.hidden, obs.clear = false, true
    bot.step(8)
    assert(source.mask == 0 and bot.state == "running")
end)
test("dense outgoing fire cannot displace a shot on a collision course", function()
    entities = {}
    for i = 1, 96 do
        local bullet = fakeEntity(EntityType.ENTITY_PROJECTILE)
        bullet.Position, bullet.Velocity = Vector(280, 200), Vector(20, 0)
        bullet.InitSeed = i
        entities[i] = bullet
    end
    local incoming = fakeEntity(EntityType.ENTITY_PROJECTILE)
    incoming.Position, incoming.Velocity = Vector(300, 160), Vector(-10, 0)
    entities[97] = incoming
    local obs = assert(observe.read(1, localInfo))
    entities = {}
    obs.clear = false
    assert(#obs.dangers == 64)
    assert(combat.move(obs, nil, "balanced", 0) & 12 ~= 0, "Ignored a head-on shot")
end)
test("a fast actor can dodge inside a pocket without leaving the walkable area", function()
    local obs = snapshot()
    obs.clear, obs.actor.speed = false, 400
    obs.dangers = { { x = 206, y = 160, vx = -160, vy = 0, radius = 5 } }
    for cell in ipairs(obs.map.walk) do
        local pos = nav.position(obs.map, cell)
        obs.map.walk[cell] = math.abs(pos.x - 160) <= 40 and math.abs(pos.y - 160) <= 40
    end
    local move = combat.move(obs, nil, "balanced", 0)
    assert(move & 12 ~= 0, "Rejected all lateral steps because they end at a wall")
end)
test("shorter crossing lanes preserve spacing against charges and bosses", function()
    local obs = snapshot()
    obs.actor.tearSpeed = 300
    local enemy =
        { id = "runner", x = 335, y = 160, vx = 0, vy = 0, radius = 15, attackable = true }
    local function range()
        return nav.distance(enemy, assert(combat.goal(obs, enemy, "balanced")))
    end
    local still = range()
    enemy.vy = 110
    assert(range() < still)
    enemy.vx = -200
    assert(range() == still)
    enemy.vx, enemy.vy = 0, obs.actor.speed
    assert(range() == still)
    enemy.vy, enemy.boss = 110, true
    assert(range() == still)
end)
test("ordinary tears catch a crossing target without bypassing range or cover", function()
    local p = roster[2]
    p.ShotSpeed = 1
    p.HasWeaponType = function(_, kind)
        return kind == WeaponType.WEAPON_TEARS
    end
    local obs = assert(observe.read(1, localInfo))
    p.ShotSpeed, p.HasWeaponType = nil, nil
    local target = { x = 340, y = 216, vx = 0, vy = -120, radius = 10, attackable = true }
    assert(combat.shoot(obs, target, {}) == 32, "Waited until the enemy crossed the lane")
    target.vy = 120
    assert(combat.shoot(obs, target, {}) == 0)
    target.vy, target.x = -120, 500
    assert(combat.shoot(obs, target, {}) == 0)
    target.x = 340
    obs.shotLine = function()
        return false
    end
    assert(combat.shoot(obs, target, {}) == 0)
end)
test("dodging an incoming volley waits for sideways drift to settle before shooting", function()
    local obs, memory = snapshot(), { style = "balanced" }
    local target = { id = "shooter", x = 350, y = 160, radius = 15, attackable = true }
    obs.actor.tearSpeed = 300
    obs.clear, obs.enemies = false, { target }
    obs.dangers = { { x = 280, y = 160, vx = -250, vy = 0, radius = 5 } }
    obs.actor.vy = 180
    local function shoot()
        local focused = combat.focus(obs, memory)
        local _, _, _, launch = combat.move(obs, nil, memory.style, 0)
        return combat.shoot(obs, focused, memory, launch)
    end
    assert(shoot() == 0, "Fired on alignment despite lateral drift")
    obs.frame, obs.actor.vy = 2, 0
    assert(shoot() == 32, "Failed to exploit a clear shot against a stationary enemy")
    obs.frame, obs.actor.vy = 3, 180
    assert(shoot() == 0)
    obs.frame = 33
    assert(shoot() == 32, "Persistent drift starved direct shots")
end)
test("fast turns get direct shots if no reliable interception opens", function()
    local obs, memory = snapshot(), { style = "balanced" }
    obs.actor.tearSpeed, obs.controlDelay = 300, 0.2
    local target = { id = "runner", x = 380, y = 160, radius = 10, attackable = true }
    obs.enemies = { target }
    local fired = 0
    for frame = 1, 60 do
        obs.frame, target.vy = frame, frame % 2 == 0 and 240 or -240
        local buttons = combat.shoot(obs, combat.focus(obs, memory), memory)
        if buttons ~= 0 then
            assert(buttons == 32)
            fired = fired + 1
        end
    end
    assert(fired >= 2 and fired < 60, "Either starved the shot or never waited for a lead")
    target.vy = 0
    assert(combat.shoot(obs, target, memory) == 32, "Did not respond when the target stopped")
    target.x, target.y, target.vx = 212, 60, -100
    assert(combat.shoot(obs, target, memory) == 64, "Failed to intercept across a vertical lane")
    target.breakable = true
    assert(combat.shoot(obs, target, memory) == 0, "Applied motion lead to a breakable")
end)
test("player drift changes the predicted crossing, not charge controls", function()
    local obs = snapshot()
    obs.actor.tearSpeed = 300
    local target = { id = "enemy", x = 310, y = 210, radius = 10, attackable = true }
    assert(combat.shoot(obs, target, {}) == 0)
    obs.actor.vy = 160
    assert(combat.shoot(obs, target, {}) == 32)
    obs.actor.vy = -160
    assert(combat.shoot(obs, target, {}) == 0)
    local p = roster[2]
    for _, weapon in ipairs({
        WeaponType.WEAPON_KNIFE,
        WeaponType.WEAPON_BRIMSTONE,
        WeaponType.WEAPON_TECH_X,
    }) do
        p.HasWeaponType = function(_, kind)
            return kind == weapon or kind == WeaponType.WEAPON_TEARS
        end
        local actor = assert(observe.read(1, localInfo)).actor
        p.HasWeaponType = nil
        assert(actor.charge and not actor.melee and not actor.tearSpeed)
    end
end)
test("charge weapons release on the primary slot of the accepted view", function()
    local pose = dofile(root .. "/src/bridge/sync/weapon_pose.lua")
    local p, info = roster[2], {}
    for key, value in pairs(localInfo) do
        info[key] = value
    end
    local target = { id = "enemy", x = 340, y = 160, radius = 10, attackable = true }
    local kind, bytes
    p.HasWeaponType = function(_, weapon)
        return weapon == kind or weapon == WeaponType.WEAPON_TEARS
    end
    p.GetSprite = function()
        return p
    end
    native.actor_pose = function(sprite)
        assert(info.authority == 1, "Used a client's predicted charge")
        assert(sprite == p and viewed)
        return bytes
    end
    local reader = modules["lanbot/observe"](
        native,
        bridge,
        nav,
        modules["lanbot/terrain"],
        modules["lanbot/items"],
        function(player)
            return { x = player.Position.X, y = player.Position.Y, vx = 0, vy = 0 }, bytes
        end,
        nil,
        pose
    )
    local function shoot(memory, frame, charge, limit, primary)
        local record = ">I4ffffI4"
        bytes = string.pack(">BBI4I4fB", 0, 0, 0, 0, 0, 1)
            .. string.pack(record, kind, 0, p.MaxFireDelay, 1, 1, 0)
            .. string.pack(">B", 1)
            .. string.pack(record, primary or kind, 0, p.MaxFireDelay, charge, limit, 0)
            .. string.pack(">BBB", 0, 0, 0)
        info.tick = frame
        return combat.shoot(assert(reader.read(frame, info)), target, memory)
    end
    for authority = 0, 1 do
        info.authority = authority
        for _, case in ipairs({
            { kind = WeaponType.WEAPON_BRIMSTONE, limit = 32, delay = 32 },
            { kind = WeaponType.WEAPON_KNIFE, limit = 40, delay = 10, recovery = 20 },
            { kind = WeaponType.WEAPON_TECH_X, limit = 30, delay = 10 },
        }) do
            kind, p.MaxFireDelay = case.kind, case.delay
            local memory, limit = {}, case.limit
            for tick = 0, limit - 1 do
                assert(shoot(memory, 1 + 2 * tick, tick, limit) == 32, "Released a partial charge")
            end
            local full = 1 + 2 * limit
            assert(shoot(memory, full, limit, limit) == 0, "Kept holding a fully charged weapon")
            assert(shoot(memory, full + 2, limit, limit) == 0)
            assert(shoot(memory, full + 3, limit, limit) == 32)
            assert(shoot(memory, full + 6, limit, limit) == 32, "Reused a full charge")
            local resume = full + 8
            for tick = 0, case.recovery or 0 do
                assert(
                    shoot(memory, resume + 2 * tick, 0, limit) == 32,
                    "Ignored the knife's return"
                )
            end
            resume = resume + 2 * (case.recovery or 0)
            assert(shoot(memory, resume + 2, 1, limit) == 32)
            assert(shoot(memory, resume + 2 * limit - 2, limit - 1, limit) == 32)
            assert(shoot(memory, resume + 2 * limit, limit, limit) == 0, "Missed the next cycle")
        end
        local modified = {}
        assert(shoot(modified, 1, 0, 6.5) == 32 and shoot(modified, 15, 7, 6.5) == 0)
        local stalled = {}
        assert(shoot(stalled, 1, 10, 30) == 32 and shoot(stalled, 121, 10, 30) == 0)
        for _, limit in ipairs({ 0, -1 }) do
            local memory = {}
            assert(shoot(memory, 1, 0, limit) == 32)
            assert(shoot(memory, 67, 0, limit) == 0, "Lost the fire-delay fallback")
        end
        local memory = {}
        assert(shoot(memory, 1, 0, 2, WeaponType.WEAPON_TEARS) == 32)
        assert(shoot(memory, 6, 2, 2, WeaponType.WEAPON_TEARS) == 32, "Read a different weapon")
        assert(shoot(memory, 67, 2, 2, WeaponType.WEAPON_TEARS) == 0)
    end
    p.GetSprite, p.HasWeaponType, native.actor_pose = nil, nil, nil
end)
test("room entry drops the old charge and waits for a fresh cycle", function()
    local bot, source, obs = fixture()
    obs.clear = false
    obs.enemies = { { id = "enemy", x = 340, y = 160, radius = 10, attackable = true } }
    obs.actor.weapon, obs.actor.charge, obs.actor.chargeProgress = WeaponType.WEAPON_KNIFE, 80, 0.8
    bot.command("on")
    bot.step(1)
    bot.step(2)
    assert(source.mask & 32 ~= 0)
    obs.room, obs.actor.chargeProgress = "0:2", 1
    bot.step(3)
    assert(source.mask == 0)
    bot.step(4)
    bot.step(6)
    assert(source.mask & 32 ~= 0, "The old room's charge leaked into a new shot")
    obs.actor.chargeProgress = 0.5
    bot.step(7)
    obs.actor.chargeProgress = 1
    bot.step(8)
    assert(source.mask & 240 == 0, "Failed to release the new room's attack")
end)
test("a charged attack follows a new lane before release and resets on weapon change", function()
    local obs, memory = snapshot(), {}
    local right = { id = "a", x = 340, y = 160, radius = 10, attackable = true }
    local above = { id = "b", x = 160, y = 60, radius = 10, attackable = true }
    obs.actor.charge, obs.actor.weapon = 30, WeaponType.WEAPON_KNIFE
    assert(combat.shoot(obs, right, memory) == 32)
    obs.frame = 31
    assert(combat.shoot(obs, above, memory) == 64, "Released in the old direction")
    obs.frame = 32
    assert(combat.shoot(obs, above, memory) == 64)
    obs.frame = 33
    obs.shotLine = function()
        return false
    end
    assert(combat.shoot(obs, above, memory) == 64, "Released into cover")
    obs.frame, obs.shotLine = 34, snapshot().shotLine
    assert(combat.shoot(obs, above, memory) == 0)
    obs.frame = 37
    assert(combat.shoot(obs, right, memory) == 32)
    obs.frame, obs.actor.weapon = 67, WeaponType.WEAPON_TECH_X
    assert(combat.shoot(obs, right, memory) == 32, "New weapon inherited the old timer")
    obs.frame = 97
    assert(combat.shoot(obs, right, memory) == 0)
end)
test("sword and bone users close to striking distance and release between swings", function()
    local p = roster[2]
    for _, kind in ipairs({ WeaponType.WEAPON_BONE, WeaponType.WEAPON_SPIRIT_SWORD }) do
        p.HasWeaponType = function(_, weapon)
            return kind == weapon
        end
        local obs = assert(observe.read(1, localInfo))
        p.HasWeaponType = nil
        obs.clear = false
        local target =
            { id = "npc", x = 360, y = 160, radius = 10, attackable = true, contact = true }
        obs.enemies, obs.dangers = { target }, { target }
        assert(combat.shoot(obs, target, {}) == 0, "Swung at a distant target")
        local bot, source, world = fixture()
        world.clear, world.actor, world.enemies, world.dangers =
            false, obs.actor, obs.enemies, obs.dangers
        bot.command("on")
        local swings, holding = 0, false
        for frame = 1, 100 do
            bot.step(frame)
            local body = world.actor
            local swing = source.mask & 240 ~= 0
            if swing and not holding then
                assert(source.mask & 32 ~= 0 and nav.distance(body, target) <= 90)
                swings = swings + 1
            end
            holding = swing
            local dx = (source.mask & 2 ~= 0 and 1 or 0) - (source.mask & 1 ~= 0 and 1 or 0)
            body.vx = body.vx * 0.88 + dx * body.speed * 0.12
            body.x = body.x + body.vx / 60
            assert(nav.distance(body, target) > body.radius + target.radius)
        end
        assert(swings >= 2, "Never reached the enemy or kept the attack button held")
    end
end)
test("lobby companions protect pedestals and share only nearby usable hearts", function()
    local host, first, second = roster[0], roster[2], fakePlayer(300)
    local previous = positions["0"].index
    local previousActors = native.api_actors
    positions["0"].index, positions["2"], roster[3] = 2, { index = 2, dimension = 0 }, second
    native.api_actors = function()
        -- Not seat order. A companion must not choose a different recipient.
        return { { index = 3, owner = 3 }, { index = 0, owner = 1 }, { index = 2, owner = 2 } }
    end
    local hp = { [host] = 2, [first] = 2, [second] = 2 }
    for player in pairs(hp) do
        player.GetHearts = function(p)
            return hp[p]
        end
    end
    local heart, pedestal = fakeEntity(5), fakeEntity(5)
    heart.Variant, heart.SubType, heart.Price, heart.Wait =
        PickupVariant.PICKUP_HEART, HeartSubType.HEART_SOUL, 0, 0
    heart.Position = Vector(250, 160)
    pedestal.Variant, pedestal.SubType, pedestal.Price, pedestal.Wait =
        PickupVariant.PICKUP_COLLECTIBLE, 1, 0, 0
    pedestal.Position = Vector(140, 160)
    entities = { heart, pedestal }
    local info = {
        active = 1,
        authority = 1,
        bots = 6,
        connected = 7,
        slot = 1,
        ready = 1,
        runId = "team",
        worldEpoch = 1,
        tick = 0,
    }
    local function view(slot)
        info.slot = slot
        return assert(observe.read(1, info))
    end
    local a, b = view(1), view(2)
    assert(a.squad.rank == 0 and b.squad.rank == 1 and b.squad.count == 2)
    assert(#a.pickups == 0 and #b.pickups == 0, "Human tie must win")
    assert(not nav.line(a.map, a.actor, a.leader, a.actor.radius), "Path crossed free pedestal")
    assert(
        not nav.line(a.map, a.actor, { x = 300, y = 160 }, a.actor.radius),
        "Path crossed reserved heart"
    )
    heart.SubType = HeartSubType.HEART_BLENDED
    hp[host] = 6
    assert(#view(1).pickups == 1 and #view(2).pickups == 0, "Equal bots contested a heart")
    heart.Position.X = 275
    assert(#view(1).pickups == 0 and #view(2).pickups == 1, "Nearer bot lost a tie")
    hp[first] = 1
    assert(#view(1).pickups == 1 and #view(2).pickups == 0, "Low health must outrank distance")
    hp[host] = 1
    host.CanPickSoulHearts = function()
        return false
    end
    assert(#view(1).pickups == 1, "Ineligible human reserved the heart")
    host.CanPickSoulHearts = nil
    positions["0"].index = 5
    assert(#view(1).pickups == 1 and view(2).leader.room == "0:5")
    hp[first], hp[second] = 5, 5
    assert(#view(1).pickups == 0 and #view(2).pickups == 0, "Healthy bots took spare healing")
    host.IsDead = function()
        return true
    end
    assert(not view(2).leader, "Bots should not chase each other without a human")
    host.IsDead = nil
    positions["0"].index = 2
    greed = true
    host.GetCollectibleCount = function()
        return 9
    end
    assert(#view(0).pickups == 2, "Greed reserved an item for a companion who cannot take it")
    greed, info.bots = false, 0
    assert(not view(1).squad and #view(1).pickups == 2, "Bot policy leaked to ordinary loot")
    host.GetCollectibleCount = nil
    positions["0"].index, positions["2"], roster[3] = previous, nil, nil
    host.GetHearts, first.GetHearts, native.api_actors, entities = nil, nil, previousActors, {}
end)
test("client replicas remain targets; friendly OR charmed entities excluded", function()
    entities = {
        fakeEntity(20, 0),
        fakeEntity(20, EntityFlag.FLAG_FRIENDLY),
        fakeEntity(20, EntityFlag.FLAG_CHARM),
    }
    local obs = observe.read(1, localInfo)
    assert(#obs.enemies == 1 and obs.enemies[1].attackable)
    localInfo.authority = 1
    assert(not observe.read(2, localInfo).enemies[1].attackable)
    localInfo.authority = 0
    entities = { fakeEntity(20, EntityFlag.FLAG_NO_TARGET) }
    obs = observe.read(3, localInfo)
    assert(#obs.enemies == 1 and not obs.enemies[1].attackable and #obs.dangers == 1)
end)
test(
    "only unsealed nickels are loose coins and nearby players are resolved before scoping",
    function()
        local p, prior = roster[2], positions["0"].index
        local coin, troll = fakeEntity(5), fakeEntity(5)
        coin.Variant, coin.SubType, coin.Price, coin.Wait =
            PickupVariant.PICKUP_COIN, CoinSubType.COIN_STICKYNICKEL, 0, 0
        troll.Variant, troll.SubType, troll.Price, troll.Wait =
            PickupVariant.PICKUP_BOMB, BombSubType.BOMB_TROLL, 0, 0
        entities, positions["0"].index = { coin, troll }, positions["1"].index
        p.GetNumBombs = function()
            return 1
        end
        p.GetSoulHearts = function()
            return 1
        end
        local obs = assert(observe.read(1, localInfo))
        assert(obs.actor.protectRed and #obs.pickups == 0 and obs.trades[1].kind == "nickel")
        assert(obs.actor.canBomb and obs.bystanders[1].x == roster[0].Position.X)
        p.GetNumGigaBombs = function()
            return 1
        end
        assert(not observe.read(2, localInfo).actor.canBomb)
        p.GetNumGigaBombs, p.GetNumBombs = nil, nil
        coin.SubType = CoinSubType.COIN_NICKEL
        p.GetSoulHearts = function()
            return 2
        end
        obs = assert(observe.read(3, localInfo))
        assert(not obs.actor.protectRed and obs.pickups[1].nickel and not obs.trades)
        p.GetSoulHearts, entities, positions["0"].index = nil, {}, prior
    end
)
test("a shop permits only the selected normal purchase, never health deals or hold mode", function()
    local old, player = room.GetType, roster[2]
    room.GetType = function()
        return RoomType.ROOM_SHOP
    end
    player.GetNumCoins = function()
        return 5
    end
    local bomb, deal = fakeEntity(5), fakeEntity(5)
    bomb.Variant, bomb.SubType, bomb.Wait, bomb.Price =
        PickupVariant.PICKUP_BOMB, BombSubType.BOMB_NORMAL, 0, 5
    deal.Variant, deal.SubType, deal.Wait, deal.Price = PickupVariant.PICKUP_COLLECTIBLE, 1, 0, -1
    deal.InitSeed, deal.Position = 455, Vector(140, 100)
    entities = { bomb, deal }
    local obs, plan = assert(observe.read(1, localInfo)), planner.new()
    assert(#obs.trades == 1 and obs.trades[1].bomb and #obs.pickups == 0)
    plan:observe(obs)
    local trade = modules["lanbot/resources"](nav, modules["lanbot/items"])
    assert(not trade.choose(plan, obs, "hold"))
    assert(not nav.passable(obs.map, 300, 160, 10))
    obs.map.allowedPickup = trade.choose(plan, obs, "run").id
    assert(nav.passable(obs.map, 300, 160, 10) and not nav.passable(obs.map, 140, 100, 10))
    entities, room.GetType, player.GetNumCoins = {}, old, nil
end)
test("free useful soul heart picked with full red health; paid pickup excluded", function()
    local heart, paid = fakeEntity(5), fakeEntity(5)
    heart.Variant, heart.SubType, heart.Price, heart.Wait = 10, 3, 0, 0
    paid.Variant, paid.SubType, paid.Price, paid.Wait = 100, 1, 15, 0
    entities = { heart, paid }
    local obs = observe.read(1, localInfo)
    assert(#obs.pickups == 1 and obs.pickups[1].heal)
    entities = {}
end)
test(
    "Greed shopping requires funds and need; poor-value items and heart deals stay excluded",
    function()
        local player = roster[2]
        local coins, keys, heal, kind =
            player.GetNumCoins, player.GetNumKeys, player.CanPickRedHearts, room.GetType
        local wallet, keyCount, hurt = 4, 0, false
        player.GetNumCoins = function()
            return wallet
        end
        player.GetNumKeys = function()
            return keyCount
        end
        player.CanPickRedHearts = function()
            return hurt
        end
        room.GetType = function()
            return RoomType.ROOM_SHOP
        end
        local key, heart, item, deal = fakeEntity(5), fakeEntity(5), fakeEntity(5), fakeEntity(5)
        key.Variant, key.Price, key.Wait = PickupVariant.PICKUP_KEY, 5, 0
        heart.Variant, heart.SubType, heart.Price, heart.Wait =
            PickupVariant.PICKUP_HEART, HeartSubType.HEART_SOUL, 3, 0
        item.Variant, item.SubType, item.Price, item.Wait =
            PickupVariant.PICKUP_COLLECTIBLE, 1, 15, 0
        deal.Variant, deal.SubType, deal.Price, deal.Wait =
            PickupVariant.PICKUP_COLLECTIBLE, 1, -1, 0
        entities, greed = { key, heart, item, deal }, true
        local obs = assert(observe.read(1, localInfo))
        assert(#obs.pickups == 0 and #obs.shopOffers == 3)
        wallet = 27
        obs = assert(observe.read(2, localInfo))
        assert(#obs.pickups == 1 and obs.pickups[1].key and obs.pickups[1].price == 5)
        keyCount, hurt = 1, true
        obs = assert(observe.read(3, localInfo))
        assert(#obs.pickups == 1 and obs.pickups[1].heal and obs.pickups[1].price == 3)
        obs.clear = true
        local plan = planner.new()
        plan:observe(obs)
        assert(not plan:choose(obs, "hold", "balanced"), "Stand-in planned a paid pickup")
        obs.pickups[1].paid, obs.pickups[1].price = false, 0
        assert(plan:choose(obs, "hold", "balanced").task == "pickup")
        hurt = false
        assert(#observe.read(4, localInfo).pickups == 0)
        greed = false
        assert(#observe.read(5, localInfo).pickups == 0)
        entities = {}
        player.GetNumCoins, player.GetNumKeys, player.CanPickRedHearts, room.GetType =
            coins, keys, heal, kind
    end
)
test(
    "only the selected purchase can be crossed and the permission expires with its goal",
    function()
        local bot, source, obs = fixture()
        local key = { id = "shop:key", x = 280, y = 160, price = 5, paid = true }
        obs.pickups = { key }
        obs.map.zones = {
            { id = key.id, x = key.x, y = key.y, radius = 30, purchase = true },
            { id = "shop:collectible", x = 320, y = 280, radius = 30, purchase = true },
        }
        bot.command("on")
        bot.step(1)
        bot.step(2)
        assert(bot.task == "pickup" and source.mask & 15 ~= 0 and obs.map.allowedPickup == key.id)
        assert(nav.line(obs.map, obs.actor, key, obs.actor.radius))
        assert(not nav.passable(obs.map, 320, 280, obs.actor.radius))
        obs.pickups = {}
        bot.step(3)
        assert(
            not obs.map.allowedPickup and not nav.passable(obs.map, key.x, key.y, obs.actor.radius)
        )
    end
)
test(
    "free active items never cause repeated swaps when a primary active is already equipped",
    function()
        local config, active = Isaac.GetItemConfig, roster[2].GetActiveItem
        local equipped = 105
        Isaac.GetItemConfig = function()
            return {
                GetCollectible = function()
                    return { Type = ItemType.ITEM_ACTIVE }
                end,
            }
        end
        roster[2].GetActiveItem = function()
            return equipped
        end
        local item = fakeEntity(5)
        item.Variant, item.SubType, item.Price, item.Wait =
            PickupVariant.PICKUP_COLLECTIBLE, 706, 0, 0
        entities = { item }
        local obs = assert(observe.read(1, localInfo))
        assert(#obs.pickups == 0 and #obs.map.zones == 1 and obs.map.zones[1].purchase)
        assert(not nav.passable(obs.map, item.Position.X, item.Position.Y, obs.actor.radius))
        equipped = 0
        obs = assert(observe.read(2, localInfo))
        assert(#obs.pickups == 1 and #obs.map.zones == 0)
        equipped = 706
        item.SubType = 105
        assert(#observe.read(3, localInfo).pickups == 0)
        entities = {}
        Isaac.GetItemConfig, roster[2].GetActiveItem = config, active
    end
)
test("observer protects exits and unselected doorways from ordinary movement", function()
    local getGrid, getDoor = room.GetGridEntity, room.GetDoor
    room.GetGridEntity = function(_, index)
        if index == 52 then
            return {
                GetType = function()
                    return GridEntityType.GRID_TRAPDOOR
                end,
                State = 1,
            }
        end
    end
    room.GetDoor = function(_, slot)
        if slot == 2 then
            return {
                Position = Vector(440, 160),
                TargetRoomType = 1,
                TargetRoomIndex = 3,
                IsOpen = function()
                    return true
                end,
                IsLocked = function()
                    return false
                end,
            }
        end
    end
    local obs = observe.read(1, localInfo)
    assert(obs.exit.cell == 53 and not obs.map.walk[53] and not obs.map.walk[60])
    assert(not nav.passable(obs.map, 440, 160, 10))
    assert(nav.passable(obs.map, 440, 160, 10, obs.doors[1]))
    room.GetGridEntity, room.GetDoor = getGrid, getDoor
end)
test(
    "generated item pickups and challenge trophies use normal pickup and exit navigation",
    function()
        local item = fakeEntity(5)
        item.Variant, item.SubType, item.Price, item.Wait =
            PickupVariant.PICKUP_COLLECTIBLE, -1, 0, 0
        entities = { item }
        assert(#observe.read(1, localInfo).pickups == 1, "Generated passive was ignored")
        item.Variant, item.Wait = PickupVariant.PICKUP_TROPHY, 30
        assert(not observe.read(2, localInfo).exit, "Trophy drop delay was ignored")
        item.Wait = 0
        local obs = assert(observe.read(3, localInfo))
        assert(obs.exit and obs.exit.kind == "trophy" and #obs.pickups == 0)
        entities = {}
    end
)
test("closed Boss exit retreats, waits for native opening and then contacts it", function()
    local getGrid, player = room.GetGridEntity, roster[2]
    local oldPosition, oldVelocity = player.Position, player.Velocity
    local trapdoor = {
        State = 0,
        GetType = function()
            return GridEntityType.GRID_TRAPDOOR
        end,
    }
    room.GetGridEntity = function(_, index)
        return index == 52 and trapdoor or nil
    end
    player.Position, player.Velocity = Vector(160, 160), Vector(0, 0)
    local bot, source, _, _, env = fixture()
    local observed, opened, contacted, retreat, awaySince = nil, false, false, 0, nil
    env.observe = function(frame)
        observed = assert(observe.read(frame, localInfo))
        return observed
    end
    bot.command("mode hold")
    bot.command("on")
    for frame = 1, 360 do
        bot.step(frame)
        assert(bot.state == "running", bot.reason)
        if not opened then
            assert(
                not observed.exit and bot.task ~= "move_to_exit",
                "Closed trapdoor became a route"
            )
        end
        local dx = ((source.mask & 2) ~= 0 and 1 or 0) - ((source.mask & 1) ~= 0 and 1 or 0)
        local dy = ((source.mask & 8) ~= 0 and 1 or 0) - ((source.mask & 4) ~= 0 and 1 or 0)
        if dx ~= 0 and dy ~= 0 then
            dx, dy = dx * 0.7071, dy * 0.7071
        end
        local velocity = player.Velocity
        velocity.X, velocity.Y =
            velocity.X * 0.775 + dx * (260 / 30) * 0.225,
            velocity.Y * 0.775 + dy * (260 / 30) * 0.225
        player.Position.X = player.Position.X + velocity.X
        player.Position.Y = player.Position.Y + velocity.Y
        local distance = nav.distance(
            { x = player.Position.X, y = player.Position.Y },
            { x = 160, y = 160 }
        )
        retreat = math.max(retreat, distance)
        -- Independent native model; production can only observe this state.
        if not opened and distance > 50 then
            awaySince = awaySince or frame
            if frame - awaySince >= 30 then
                opened, trapdoor.State = true, 1
                bot.command("mode run")
            end
        elseif opened and distance < 20 then
            contacted = true
            break
        end
    end
    assert(
        opened and contacted and retreat > 50,
        "Closed exit did not open/contact: opened="
            .. tostring(opened)
            .. " contacted="
            .. tostring(contacted)
            .. " retreat="
            .. retreat
            .. " task="
            .. bot.task
            .. " reason="
            .. tostring(bot.reason)
            .. " mask="
            .. source.mask
    )
    bot.command("off")
    room.GetGridEntity, player.Position, player.Velocity = getGrid, oldPosition, oldVelocity
end)
test("both actors leave a chest so native collision delay can expire before re-entry", function()
    for _, boundary in ipairs({ 0, 81 }) do
        local bots, sources, observations = {}, {}, {}
        local bodies =
            { { x = 200, y = 160, vx = 0, vy = 0 }, { x = 225, y = 190, vx = 0, vy = 0 } }
        if boundary > 0 then
            bodies = {
                { x = 200 + boundary, y = 160, vx = 0, vy = 0 },
                { x = 200, y = 160 + boundary, vx = 0, vy = 0 },
            }
        end
        local delay, opened, away, sawContact = 10, false, false, false
        for slot = 1, 2 do
            local bot, source, obs = fixture()
            bots[slot], sources[slot], observations[slot] = bot, source, obs
            obs.actor = bodies[slot]
            for key, value in pairs(snapshot().actor) do
                if obs.actor[key] == nil then
                    obs.actor[key] = value
                end
            end
            obs.exit = {
                id = "native-chest",
                x = 200,
                y = 160,
                radius = 24,
                contactRadius = 60,
                contactWait = true,
                exit = true,
            }
            obs.map.zones = { obs.exit }
            bot.command("on")
        end
        for frame = 1, 360 do
            -- Independent native collision/update model: Lua Wait remains zero,
            -- but overlap while DropDelay is positive refreshes it to ten updates.
            local blocked, overlap = false, false
            for _, body in ipairs(bodies) do
                local distance = nav.distance(body, { x = 200, y = 160 })
                blocked = blocked or distance < 82
                overlap = overlap or distance < 55
            end
            if overlap then
                sawContact = true
                if delay > 0 then
                    delay = 10
                else
                    opened = true
                end
            else
                delay = math.max(0, delay - 1)
                away = true
            end
            if opened then
                break
            end
            for slot, bot in ipairs(bots) do
                local obs = observations[slot]
                obs.frame, obs.simulationTick = frame, frame
                obs.exit.contactBlocked = blocked
                bot.step(frame)
                assert(bot.state == "running", bot.reason)
                if frame == 1 then
                    local status = bot.command("next")
                    assert(not status:find("error=", 1, true), status)
                end
            end
            for slot, body in ipairs(bodies) do
                local buttons = sources[slot].mask
                local dx = ((buttons & 2) ~= 0 and 1 or 0) - ((buttons & 1) ~= 0 and 1 or 0)
                local dy = ((buttons & 8) ~= 0 and 1 or 0) - ((buttons & 4) ~= 0 and 1 or 0)
                if dx ~= 0 and dy ~= 0 then
                    dx, dy = dx * 0.7071, dy * 0.7071
                end
                body.vx, body.vy =
                    body.vx * 0.775 + dx * 260 * 0.225, body.vy * 0.775 + dy * 260 * 0.225
                body.x, body.y = body.x + body.vx / 30, body.y + body.vy / 30
            end
        end
        assert(
            sawContact and away and opened and delay == 0,
            "Chest overlap kept native drop delay alive"
        )
        for _, bot in ipairs(bots) do
            bot.command("off")
        end
    end
end)
test("only a selected exit task authorizes its contact zone", function()
    local bot, _, _, _, env = fixture()
    local observed
    env.observe = function(frame)
        observed = snapshot()
        observed.frame = frame
        observed.exit = { id = "exit:57", x = 320, y = 160, cell = 57, radius = 24, exit = true }
        observed.map.zones, observed.map.exitCells = { observed.exit }, { [57] = true }
        observed.map.walk[57] = false
        return observed
    end
    bot.command("mode explore")
    bot.command("on")
    bot.step(1)
    bot.step(2)
    assert(not observed.map.walk[57])
    bot.command("mode run")
    bot.step(3)
    assert(not observed.map.walk[57] and bot.task == "move_to_exit")
    assert(observed.map.allowedExit == "exit:57" and nav.passable(observed.map, 320, 160, 10))
end)
test("touch a big chest from the side without entering its overlapping Void portal", function()
    local bot, source, obs = fixture()
    local chest = {
        id = "chest",
        kind = "bigchest",
        x = 200,
        y = 160,
        radius = 24,
        contactRadius = 60,
        contactWait = true,
        exit = true,
    }
    local portal = { id = "void", x = 200, y = 160, radius = 24, exit = true }
    obs.exit, obs.map.zones = chest, { portal, chest }
    obs.actor.x, obs.actor.y = 300, 240
    local opened, entered, delay = false, false, 10
    bot.command("on")
    for frame = 1, 360 do
        local body = obs.actor
        -- Native chest collision is a wide ellipse, while the portal activates
        -- near its center. This world model independently performs contact.
        local overlap = ((body.x - 200) / 55) ^ 2 + ((body.y - 160) / 30) ^ 2 < 1
        entered = entered or nav.distance(body, portal) < 22
        if overlap then
            if delay > 0 then
                delay = 10
            else
                opened = true
            end
        else
            delay = math.max(0, delay - 1)
        end
        if opened or entered then
            break
        end
        obs.frame, obs.simulationTick = frame, frame
        chest.contactBlocked = nav.distance(body, chest) < 82
        bot.step(frame)
        assert(bot.state == "running", bot.reason)
        if bot.task == "move_to_exit" then
            assert(obs.map.allowedExit == "chest")
            assert(not nav.passable(obs.map, portal.x, portal.y, body.radius))
        end
        local buttons = source.mask
        local dx = ((buttons & 2) ~= 0 and 1 or 0) - ((buttons & 1) ~= 0 and 1 or 0)
        local dy = ((buttons & 8) ~= 0 and 1 or 0) - ((buttons & 4) ~= 0 and 1 or 0)
        if dx ~= 0 and dy ~= 0 then
            dx, dy = dx * 0.7071, dy * 0.7071
        end
        body.vx, body.vy = body.vx * 0.775 + dx * 260 * 0.225, body.vy * 0.775 + dy * 260 * 0.225
        body.x, body.y = body.x + body.vx / 30, body.y + body.vy / 30
    end
    assert(opened and not entered, "BOT failed native chest contact or entered the Void")
end)
test("replica retreats its actual body when prediction already left the chest", function()
    local oldLocal, oldRemote = roster[2].Position, roster[0].Position
    local chest = fakeEntity(5)
    chest.Position, chest.Variant, chest.Wait, chest.State =
        Vector(320, 160), PickupVariant.PICKUP_BIGCHEST, 0, 0
    entities = { chest }
    local actual, velocity = 244, 0
    roster[2].Position, roster[0].Position = Vector(199, 160), Vector(430, 160)
    local reader = modules["lanbot/observe"](
        native,
        bridge,
        nav,
        modules["lanbot/terrain"],
        modules["lanbot/items"],
        function(p)
            return {
                x = p == roster[2] and actual or 430,
                y = 160,
                vx = p == roster[2] and velocity or 0,
                vy = 0,
            }
        end
    )
    local bot, source, _, _, env = fixture()
    env.info, env.observe = function()
        return localInfo
    end, reader.read
    bot.command("on")
    local left
    for frame = 1, 12 do
        localInfo.tick = frame
        roster[2].Position = Vector(actual - 45, 160)
        bot.step(frame)
        if frame == 2 then
            assert(
                (source.mask & 1) ~= 0,
                "Predicted clearance stopped actual retreat: "
                    .. bot.status()
                    .. " mask="
                    .. source.mask
            )
        end
        velocity = velocity * 0.775 + ((source.mask & 1) ~= 0 and -260 or 0) * 0.225
        actual = actual + velocity / 30
        left = left or actual < 238
    end
    assert(left, "Actual body never left the contact boundary")
    bot.command("off")
    roster[2].Position, roster[0].Position, entities = oldLocal, oldRemote, {}
end)
test("observer selects the big chest before an optional Void trapdoor", function()
    local oldGrid = room.GetGridEntity
    local chest = fakeEntity(5)
    chest.Position, chest.Variant, chest.Wait, chest.State =
        Vector(160, 160), PickupVariant.PICKUP_BIGCHEST, 0, 0
    room.GetGridEntity = function(_, index)
        if index == 52 then
            return {
                State = 1,
                GetType = function()
                    return GridEntityType.GRID_TRAPDOOR
                end,
            }
        end
    end
    entities = { chest }
    local obs = observe.read(1, localInfo)
    assert(#obs.exits == 2 and obs.exit.kind == "bigchest")
    obs.map.allowedExit = obs.exit.id
    assert(not nav.passable(obs.map, 160, 160, 10), "Void protection was removed")
    entities, room.GetGridEntity = {}, oldGrid
end)
test("adapter observes ordinary unpressed buttons without treating rewards as puzzles", function()
    local getGrid, isClear = room.GetGridEntity, room.IsClear
    local plate = {
        State = 0,
        GetType = function()
            return GridEntityType.GRID_PRESSURE_PLATE
        end,
        GetVariant = function()
            return 0
        end,
    }
    room.GetGridEntity = function(_, index)
        return index == 52 and plate or nil
    end
    room.IsClear = function()
        return false
    end
    local obs = observe.read(1, localInfo)
    assert(not obs.clear and #obs.buttons == 1)
    plate.State = 1
    assert(#observe.read(2, localInfo).buttons == 1)
    plate.State = 3
    assert(#observe.read(3, localInfo).buttons == 0)
    plate.State, plate.GetVariant = 0, function()
        return 1
    end
    assert(#observe.read(4, localInfo).buttons == 0)
    room.GetGridEntity, room.IsClear = getGrid, isClear
end)
test("adapter guards multiple trapdoors and stairs even before clear", function()
    local getGrid, isClear = room.GetGridEntity, room.IsClear
    room.GetGridEntity = function(_, index)
        if index == 52 or index == 56 or index == 80 then
            return {
                GetType = function()
                    return index == 80 and GridEntityType.GRID_STAIRS
                        or GridEntityType.GRID_TRAPDOOR
                end,
                State = 1,
            }
        end
    end
    local obs = observe.read(1, localInfo)
    assert(#obs.exits == 2 and #obs.map.zones == 3)
    obs.map.allowedExit = obs.exit.id
    assert(nav.passable(obs.map, obs.exit.x, obs.exit.y, 10))
    assert(not nav.passable(obs.map, 320, 160, 10))
    room.IsClear = function()
        return false
    end
    obs = observe.read(2, localInfo)
    assert(not obs.exit and #obs.map.zones == 3)
    room.GetGridEntity, room.IsClear = getGrid, isClear
end)
test("adapter avoids hostile creep and respects flight and friendly ownership", function()
    local creep = fakeEntity(EntityType.ENTITY_EFFECT)
    creep.Variant = EffectVariant.CREEP_RED
    entities = { creep }
    local obs = observe.read(1, localInfo)
    assert(#obs.dangers == 1 and not nav.passable(obs.map, 300, 160, 10))
    roster[2].CanFly = true
    assert(#observe.read(2, localInfo).dangers == 0)
    roster[2].CanFly = false
    creep.SpawnerType = EntityType.ENTITY_PLAYER
    assert(#observe.read(3, localInfo).dangers == 0)
    entities = {}
end)
test("clear-room travel retains the safe lane after a spike-room button is pressed", function()
    local bot, source, obs = fixture()
    obs.map.zones = {
        { id = "spikes:1", x = 120, y = 200, radius = 19, spike = true },
        { id = "spikes:2", x = 200, y = 200, radius = 19, spike = true },
    }
    obs.dangers = obs.map.zones
    obs.doors = { door(3, "0:2", { x = 160, y = 360, dx = 0, dy = 1 }) }
    bot.command("on")
    bot.step(1)
    bot.step(2)
    assert(
        bot.task == "move_to_door" and (source.mask & 15) == 8,
        "Would not enter the safe gap after clearing"
    )
    assert(not nav.line(obs.map, obs.actor, obs.dangers[1], obs.actor.radius))
    assert(not nav.line(obs.map, obs.actor, obs.dangers[2], obs.actor.radius))
end)
test("the safe approach to a timed spike lets a replica clear its arrival door", function()
    local bot, source, obs = fixture()
    obs.actor.x, obs.actor.y = 310, 384.6
    obs.doors = { door(3, "0:84", { x = 320, y = 440, dx = 0, dy = 1 }) }
    obs.map.x, obs.map.y, obs.map.width, obs.map.height = 40, 120, 15, 9
    obs.map.timed = true
    obs.controlDelay, obs.age = nav.controlDelay(150), 0.06
    local spike =
        { id = "spikes:82", x = 320, y = 320, radius = 19, spike = true, timed = true, safeFor = 0 }
    obs.map.zones, obs.dangers = { spike }, { spike }
    for i = 1, 135 do
        local point = nav.position(obs.map, i)
        obs.map.walk[i] = point.x == 320 and point.y <= 400
    end
    bot.command("on")
    bot.step(1)
    bot.step(2)
    assert(bot.task == "leave_door" and source.mask & 4 ~= 0)
    assert(not nav.line(obs.map, obs.actor, spike, obs.actor.radius))
end)
test("replica spikes use the last confirmed room frame despite local animation flips", function()
    local original = room.GetGridEntity
    local spike = { State = 0, Timeout = 30 }
    function spike:GetType()
        return GridEntityType.GRID_SPIKES_ONOFF
    end
    function spike:ToSpikes()
        return self
    end
    room.GetGridEntity = function(_, index)
        return index == 52 and spike or nil
    end
    local state, tick
    local replica = modules["lanbot/observe"](
        native,
        bridge,
        nav,
        modules["lanbot/terrain"],
        modules["lanbot/items"],
        nil,
        nil,
        nil,
        nil,
        function(index, kind)
            assert(index == 52 and kind == spike:GetType())
            return state, tick
        end
    )
    for frame = 0, 180 do
        tick = frame
        state = frame % 120 >= 30 and frame % 120 < 90 and 1 or 0
        spike.State = 1 - state
        local obs = assert(replica.read(frame, localInfo))
        local window = obs.map.zones[1].safeFor
        if frame < 150 then
            assert(window == 0, "Crossed before observing a full cycle")
        elseif frame == 150 then
            assert(window > 1.6 and window < 2 - obs.controlDelay)
            spike.State = state
            assert(replica.read(frame, localInfo).map.zones[1].safeFor == window)
        end
    end
    state, tick = nil, nil
    assert(replica.read(181, localInfo).map.zones[1].safeFor == 0)
    room.GetGridEntity = original
end)
test("cleared retracted spikes pass; unknown and active spikes still block", function()
    local getGrid, isClear = room.GetGridEntity, room.IsClear
    local spike = { State = 1, Timeout = -1 }
    spike.GetType = function()
        return GridEntityType.GRID_SPIKES_ONOFF
    end
    spike.ToSpikes = function()
        return spike
    end
    room.GetGridEntity = function(_, index)
        return index == 52 and spike or nil
    end
    local obs = observe.read(1, localInfo)
    assert(nav.passable(obs.map, 160, 160, 10))
    room.IsClear = function()
        return false
    end
    assert(not nav.passable(observe.read(2, localInfo).map, 160, 160, 10))
    room.IsClear = isClear
    spike.Timeout = 34
    assert(not nav.passable(observe.read(3, localInfo).map, 160, 160, 10))
    roomFlags = RoomDescriptor.FLAG_PRESSURE_PLATES_TRIGGERED
    assert(nav.passable(observe.read(3, localInfo).map, 160, 160, 10))
    spike.State = 0
    assert(not nav.passable(observe.read(3, localInfo).map, 160, 160, 10))
    roomFlags = 0
    assert(not nav.passable(observe.read(3, localInfo).map, 160, 160, 10))
    spike.GetType = function()
        return GridEntityType.GRID_SPIKES
    end
    obs = observe.read(4, localInfo)
    local memory = { task = "press_button", style = "balanced" }
    local p = obs.actor
    p.x, p.y, p.radius, p.vx, p.vy = 200, 160, 10, 0, 0
    assert(not combat.interrupt(obs, memory), "Avoided an adjacent spike while in a safe lane")
    obs.dangers[2] = { x = 240, y = 160, radius = 4, vx = -300 }
    assert(combat.interrupt(obs, memory).task == "evade", "Ignored incoming fire on a button route")
    room.GetGridEntity = getGrid
end)
test(
    "entity exits are protected before clear, during pickup wait and regardless of ownership",
    function()
        local isClear = room.IsClear
        local chest = fakeEntity(5)
        chest.Variant, chest.Wait = PickupVariant.PICKUP_BIGCHEST, 10
        entities = { chest }
        room.IsClear = function()
            return false
        end
        local obs = observe.read(1, localInfo)
        assert(not obs.exit and not nav.passable(obs.map, 300, 160, 10))
        room.IsClear = isClear
        assert(not observe.read(2, localInfo).exit)
        chest.Wait, chest.State = 0, 0
        obs = observe.read(3, localInfo)
        assert(obs.exit and obs.exit.contactWait and not nav.passable(obs.map, 300, 160, 10))
        local previous = roster[0].Position
        roster[0].Position = Vector(300, 160)
        obs = observe.read(4, localInfo)
        assert(obs.exit.contactBlocked, "A remote actor near the chest was omitted")
        roster[0].Position = previous
        local light = fakeEntity(EntityType.ENTITY_EFFECT, EntityFlag.FLAG_FRIENDLY)
        light.Variant = EffectVariant.HEAVEN_LIGHT_DOOR
        entities = { light }
        obs = observe.read(4, localInfo)
        assert(obs.exit and not nav.passable(obs.map, 300, 160, 10))
        entities = {}
    end
)
test("only the LAN chat offers lanbot; the automation entry still drives it", function()
    modules["runtime/challenges"] = dofile(root .. "/src/bridge/runtime/challenges.lua")
    modules["compat/routes/challenge_goal"] =
        dofile(root .. "/src/bridge/compat/routes/challenge_goal.lua")
    native.net_phases = function()
        return dofile(root .. "/tests/fixtures/net_phases.lua")
    end

    native.net_commands = function()
        return dofile(root .. "/tests/fixtures/net_commands.lua")
    end
    native.net_challenges = function()
        return {}
    end
    modules["runtime/session"] = dofile(root .. "/src/bridge/runtime/session.lua")
    modules["runtime/party"] = dofile(root .. "/src/bridge/runtime/party.lua")
    native.input_ready = function()
        return true
    end
    native.net_fail = function(reason)
        error(reason)
    end
    modules["compat/characters/keeper"] = dofile(root .. "/src/bridge/compat/characters/keeper.lua")
    _IsaacLanState = { actorPose = function() end }
    local source = { active = false, mask = 0 }
    native.api_info = function()
        return localInfo
    end
    native.input_bot = function(active, mask)
        source.active, source.mask = active == 1, mask
        return true
    end
    bridge.reset = function() end
    modules["api/public"], modules["compat/mods/registry"] = bridge, {}
    modules["compat/mods/observation"] = dofile(root .. "/src/bridge/compat/mods/observation.lua")
    _IsaacLan, _IsaacLanModules = native, modules
    RegisterMod = function()
        return {}
    end
    ModCallbacks = {
        MC_EXECUTE_CMD = 1,
        MC_POST_GAME_STARTED = 2,
        MC_POST_UPDATE = 3,
        MC_PRE_GAME_EXIT = 4,
        MC_PRE_PICKUP_COLLISION = 5,
        MC_POST_PICKUP_INIT = 6,
        MC_POST_PICKUP_UPDATE = 7,
        MC_POST_NEW_LEVEL = 8,
        MC_PRE_SPAWN_CLEAN_AWARD = 9,
        MC_POST_RENDER = 10,
    }
    dofile(root .. "/tests/fixtures/app_bridge.lua")(root, _IsaacLan, _IsaacLanModules)
    dofile(root .. "/src/bridge/app/main.lua")
    assert(callbacks[ModCallbacks.MC_EXECUTE_CMD] == nil, "Vanilla console entry registered")
    assert(_IsaacLanBotCommand("on") == nil and output[1]:find("running"))
    _IsaacLanBotFrame(1)
    assert(source.active)
    _IsaacLanBotCommand("pause")
    assert(not source.active and source.mask == 0)
    _IsaacLanBotCommand("resume")
    _IsaacLanBotFrame(2)
    assert(source.active)
    assert(_IsaacLanBotCommand("off") == nil and output[#output]:find("LANBOT off"))
    assert(not source.active)
    _IsaacLanBotCommand("on")
    _IsaacLanBotFrame(3)
    assert(source.active and output[#output]:find("running"))
    callbacks[4]()
    assert(not source.active)
end)
test("resting contact enemies retain pressure outside the collision radius", function()
    local obs = snapshot()
    local hazards = modules["lanbot/hazards"](nav)
    obs.controlDelay = 0.18
    obs.dangers = { { x = 280, y = 160, vx = 0, vy = 0, radius = 10 } }
    assert(hazards.risk(obs, obs.actor, obs.actor, 0, 0.1, combat.styles.balanced) == 0)
    obs.dangers[1].contact, obs.dangers[1].chaseSpeed = true, 300
    assert(hazards.risk(obs, obs.actor, obs.actor, 0, 0.1, combat.styles.balanced) > 0)
end)
test("a chase along the bottom wall turns before the dead end", function()
    local obs = snapshot()
    obs.actor.x, obs.actor.y, obs.clear = 370, 318, false
    for i = 1, 3 do
        obs.dangers[i] = { x = 266, y = 208 + 42 * i, radius = 11, vx = 0, vy = 0, contact = true }
    end
    local move = combat.move(obs, nil, "balanced", 2)
    assert(move & 4 ~= 0 and move & 1 == 0, "Chose the corner or reversed into the pack")
end)
test("crowd clears the arrival doorway before starting an orbit", function()
    local bot, source, obs = fixture()
    obs.actor.x, obs.actor.y, obs.clear = 430, 160, false
    obs.doors = { door(2, "0:2") }
    for i = 1, 3 do
        obs.enemies[i] = {
            id = "enemy:" .. i,
            x = 200,
            y = 160,
            vx = 0,
            vy = 0,
            radius = 10,
            contact = true,
            attackable = true,
        }
    end
    obs.dangers = obs.enemies
    bot.command("mode hold")
    bot.command("on")
    bot.step(1)
    bot.step(2)
    assert(bot.task == "leave_door" and not bot.kite and (source.mask & 1) ~= 0)
    obs.actor.x = 320
    bot.step(3)
    assert(bot.task == "kite" and bot.kite)
end)
test("two contacts flanking an entrance cannot send the bot back through the door", function()
    local bot, source, obs = fixture()
    obs.clear, obs.actor.x, obs.actor.y = false, 80, 160
    obs.doors = { door(0, "0:2", { x = 40, y = 160, dx = -1 }) }
    for i, y in ipairs({ 80, 240 }) do
        obs.enemies[i] = {
            id = "guard:" .. i,
            x = 120,
            y = y,
            vx = 0,
            vy = 0,
            radius = 16,
            contact = true,
            attackable = true,
            chaseSpeed = obs.actor.speed * 0.6,
        }
    end
    obs.dangers = obs.enemies
    bot.command("mode run")
    bot.command("on")
    bot.step(1)
    bot.step(2)
    assert(bot.task == "leave_door" and source.mask & 1 == 0, "Retreated through entry")
end)
test("arrival turns down a narrow aisle when rocks seal the forward tile", function()
    local bot, source, obs = fixture()
    obs.actor.x, obs.actor.y = 38, 160
    obs.doors = { door(0, "0:2", { x = 0, dx = -1 }) }
    for _, y in ipairs({ 120, 160, 200 }) do
        obs.map.walk[nav.cell(obs.map, 80, y)] = false
    end
    obs.map.walk[nav.cell(obs.map, 40, 80)] = false
    bot.command("mode hold")
    bot.command("on")
    for frame = 1, 80 do
        bot.step(frame)
        local p, mask = obs.actor, source.mask
        local dx = ((mask & 2) ~= 0 and 1 or 0) - ((mask & 1) ~= 0 and 1 or 0)
        local dy = ((mask & 8) ~= 0 and 1 or 0) - ((mask & 4) ~= 0 and 1 or 0)
        p.vx, p.vy = p.vx * 0.88 + dx * p.speed * 0.12, p.vy * 0.88 + dy * p.speed * 0.12
        p.x, p.y = p.x + p.vx / 60, p.y + p.vy / 60
        assert(nav.passable(obs.map, p.x, p.y, p.radius), "Crossed a rock")
    end
    assert(not bot.plan.entry and obs.actor.y >= 230 and bot.reason == "room_clear")
end)
test("sideways doorway departure releases a Boss exit spawned on the arrival goal", function()
    local obs, plan = snapshot(), planner.new()
    obs.actor.x, obs.actor.y = 320, 155
    obs.doors = { door(1, "0:2", { x = 320, y = 120, dx = 0, dy = -1 }) }
    plan:observe(obs)
    assert(plan:arrival(obs).task == "leave_door")
    obs.actor.x = 117
    obs.exit = { id = "trapdoor", x = 320, y = 200, kind = "trapdoor", radius = 20 }
    obs.exit.cell = nav.cell(obs.map, obs.exit.x, obs.exit.y)
    obs.map.walk[obs.exit.cell] = false
    obs.map.exitCells = { [obs.exit.cell] = true }
    plan:observe(obs)
    assert(plan:arrival(obs) == nil and plan:nextExit())
    assert(plan:choose(obs, "run", "balanced").task == "move_to_exit")
end)
test("crowd orbit keeps direction and advances before delayed arrival", function()
    local obs, memory = snapshot(), {}
    obs.actor.x, obs.actor.y, obs.controlDelay = 80, 180, 0.18
    for i = 1, 9 do
        obs.dangers[i] = { x = 240, y = 180, radius = 10, contact = true, chaseSpeed = 200 }
    end
    local goal = assert(combat.kite(obs, "balanced", memory))
    assert(goal.task == "kite" and nav.line(obs.map, obs.actor, goal, obs.actor.radius))
    local sign, index = memory.kite.sign, memory.kite.index
    -- Reordering moving enemies cannot reverse the established route.
    obs.dangers[1].x, obs.dangers[2].y = 270, 150
    assert(combat.kite(obs, "balanced", memory).id == goal.id)
    assert(memory.kite.sign == sign)
    obs.actor.x, obs.actor.y = goal.x, goal.y
    assert(combat.kite(obs, "balanced", memory).id ~= goal.id)
    assert(memory.kite.index ~= index and memory.kite.sign == sign)
end)
test("crowd route drops blocked segments and disappears with contact enemies", function()
    local obs, memory = snapshot(), {}
    obs.actor.x, obs.actor.y = 80, 180
    for i = 1, 3 do
        obs.dangers[i] = { x = 240, y = 180, radius = 10, contact = true }
    end
    local goal = assert(combat.kite(obs, "balanced", memory))
    obs.map.zones = { { id = "protected", x = goal.x, y = goal.y, radius = 30, exit = true } }
    assert(not combat.kite(obs, "balanced", memory) and not memory.kite)
    obs.map.zones, obs.dangers = {}, {}
    assert(not combat.kite(obs, "balanced", memory) and not memory.kite)
end)
test("crowd routing respects planner cooldowns", function()
    local obs, memory = snapshot(), {}
    obs.actor.x, obs.actor.y = 80, 180
    for i = 1, 3 do
        obs.dangers[i] = { x = 240, y = 180, radius = 10, contact = true }
    end
    local goal = assert(combat.kite(obs, "balanced", memory))
    local function available(id)
        return id ~= goal.id
    end
    assert(not combat.kite(obs, "balanced", memory, available) and not memory.kite)
    assert(combat.kite(obs, "balanced", memory, available).id ~= goal.id)
end)
test("latency forecast replays controls rather than extending the latest key", function()
    local obs, first = snapshot(), nil
    local measured = modules["lanbot/combat"](nav, {
        risk = function(_, from)
            first = first or from.x
            return 0
        end,
    }, modules["lanbot/items"], modules["lanbot/pvp"])
    obs.now, obs.controlDelay = 1, 0.18
    obs.inputHistory = { { at = 0.8, buttons = 1 }, { at = 0.95, buttons = 2 } }
    measured.move(obs, nil, "balanced", 2)
    assert(first < obs.actor.x, "Pending left input was replaced by the latest right key")
    first, obs.inputHistory = nil, nil
    measured.move(obs, nil, "balanced", 2)
    assert(first > obs.actor.x)
end)
test("input history remains bounded at high FPS and clears at boundaries", function()
    local bot, _, obs, info = fixture()
    bot.command("mode hold")
    bot.command("on")
    for frame = 1, 1000 do
        info.nowMs = frame * 1.25
        bot.step(frame)
    end
    assert(#bot.inputs <= 32 and bot.inputs[1].at <= info.nowMs / 1000 - 0.25)
    bot.kite = { index = 1, sign = 1 }
    obs.room = "next"
    bot.step(1001)
    assert(#bot.inputs == 0 and not bot.kite)
    bot.command("off")
    assert(#bot.inputs == 0)
end)
test("observer preserves contact mobility through stops and resets on room change", function()
    local npc = fakeEntity(20)
    npc.CollisionDamage, npc.EntityCollisionClass, npc.Velocity = 1, 0, Vector(10, 0)
    entities = { npc }
    local watched = modules["lanbot/observe"](
        native,
        bridge,
        nav,
        modules["lanbot/terrain"],
        modules["lanbot/items"],
        nil,
        function()
            return { ping1 = 150 }
        end
    )
    local obs = assert(watched.read(1, localInfo))
    assert(obs.dangers[1].contact and obs.dangers[1].chaseSpeed == 300)
    assert(math.abs(obs.controlDelay - (0.15 + 1 / 30)) < 0.001)
    npc.Velocity = Vector(0, 0)
    assert(watched.read(2, localInfo).dangers[1].chaseSpeed == 300)
    positions["1"].index = 3
    assert(watched.read(3, localInfo).dangers[1].chaseSpeed < 300)
    npc.CollisionDamage = 0
    local harmless = assert(watched.read(4, localInfo))
    assert(not harmless.enemies[1].contact and #harmless.dangers == 0)
    positions["1"].index, entities = 2, {}
end)
test("large-room aliases share one exploration node and one party room", function()
    local getDoor, first, second = room.GetDoor, positions["0"].index, positions["1"].index
    aliases[71], aliases[85] = 70, 84
    room.GetDoor = function(_, slot)
        if slot == 1 then
            return {
                Position = Vector(240, 0),
                TargetRoomIndex = 71,
                TargetRoomType = RoomType.ROOM_SHOP,
                IsOpen = function()
                    return true
                end,
                IsLocked = function()
                    return false
                end,
            }
        end
    end
    positions["0"].index, positions["1"].index = 84, 85
    local obs = assert(observe.read(20, localInfo))
    assert(obs.room == "0:84" and obs.partyReady and obs.doors[1].to == "0:70")
    local plan = planner.new()
    plan:observe(obs)
    positions["1"].index = 70
    plan:observe(assert(observe.read(21, localInfo)))
    positions["1"].index = 85
    obs = assert(observe.read(22, localInfo))
    plan:observe(obs)
    assert(
        not plan:choose(obs, "run", "balanced"),
        "An already visited shop was treated as unexplored"
    )
    room.GetDoor, positions["0"].index, positions["1"].index = getDoor, first, second
    aliases = {}
end)
test("Greed workflow supplies once, gathers at its exit and resets on the next floor", function()
    local plan, obs = planner.new(), snapshot()
    obs.greed = { stage = 1, wave = 5, bossWave = 10 }
    obs.actor.keys, obs.actor.coins, obs.actor.needsHeal = 0, 27, true
    obs.doors = { door(0, "0:shop", { shop = true }), door(2, "0:exit", { greedExit = true }) }
    plan:observe(obs)
    plan:choose(obs, "run", "balanced")
    assert(plan.flow.phase == "fight")
    obs.greed.wave = 10
    assert(plan:choose(obs, "run", "balanced").door.to == "0:shop" and plan.flow.phase == "supply")
    obs.room, obs.shop, obs.doors = "0:shop", true, { door(0, "0:1") }
    obs.pickups = { { id = "key", paid = true, key = true, price = 5, x = 240, y = 160 } }
    plan:observe(obs)
    assert(plan:choose(obs, "run", "balanced").id == "key")
    obs.actor.keys, obs.actor.needsHeal, obs.pickups = 1, false, {}
    plan:choose(obs, "run", "balanced")
    assert(plan.flow.phase == "gather")
    obs.room, obs.shop, obs.doors =
        "0:1",
        false,
        { door(0, "0:shop", { shop = true }), door(2, "0:exit", { greedExit = true }) }
    obs.actor.needsHeal = true -- Damage cannot undo the completed floor phase.
    plan:observe(obs)
    assert(plan:choose(obs, "run", "balanced").door.to == "0:exit")
    obs.room, obs.doors, obs.exit, obs.partyReady =
        "0:exit", {}, { id = "stairs", x = 280, y = 160 }, false
    plan:observe(obs)
    local goal, reason = plan:choose(obs, "run", "balanced")
    assert(not goal and reason == "wait_for_party" and plan.flow.phase == "gather")
    obs.partyReady = true
    assert(plan:choose(obs, "run", "balanced").exit and plan.flow.phase == "leave")
    obs.greed.stage, obs.greed.wave, obs.exit = 2, 0, nil
    plan:choose(obs, "run", "balanced")
    assert(plan.flow.phase == "fight" and not plan.flow.enteredShop)
end)
test("Greed supply has a bounded wait for an unreachable paid pickup", function()
    local flow, obs = modules["lanbot/greed"].new(), snapshot()
    obs.greed, obs.shop = { stage = 1, wave = 10, bossWave = 10 }, true
    obs.pickups = { { paid = true } }
    flow:update(obs, "run")
    assert(flow.phase == "supply")
    obs.frame = 1201
    flow:update(obs, "run")
    assert(flow.phase == "loot" and flow.reason == "supply_unreachable")
    flow:update(obs, "hold")
    assert(not flow.phase)
end)
test("a direct poop blocker is chosen immediately even when a detour exists", function()
    local bot, source, obs = fixture()
    obs.doors = { door(2, "0:2") }
    obs.map.walk[54] = false
    obs.breakables = {
        {
            id = "poop",
            x = 200,
            y = 160,
            cell = 54,
            radius = 20,
            breakable = true,
            attackable = true,
        },
    }
    assert(nav.path(obs.map, obs.actor, { x = 400, y = 160 }, obs.actor.radius))
    bot.command("on")
    bot.step(1)
    bot.step(2)
    assert(bot.task == "clear_obstacle" and source.mask & 240 ~= 0)
end)
test("fireplaces are avoided; only brown and red live flames can be shot clear", function()
    local fires = {}
    for variant = 0, 3 do
        local fire = fakeEntity(20)
        fire.Type, fire.Variant, fire.HitPoints = EntityType.ENTITY_FIREPLACE, variant, 10
        fire.IsActiveEnemy = function()
            return false
        end
        fire.Position = Vector(200 + variant * 40, 160)
        fires[#fires + 1] = fire
    end
    entities = fires
    local obs = assert(observe.read(30, localInfo))
    assert(#obs.enemies == 0 and #obs.breakables == 2 and #obs.map.zones == 4)
    assert(obs.breakables[1].attackable and obs.breakables[2].attackable)
    assert(not nav.passable(obs.map, 280, 160, 10))
    fires[1].HitPoints = 1 -- Native ash survives with positive HP and no target.
    obs = assert(observe.read(31, localInfo))
    assert(#obs.breakables == 1 and #obs.map.zones == 3)
    entities = {}
end)
test("a stalled fireplace releases the route even when firing lanes keep changing", function()
    local bot, _, obs = fixture()
    local fire = {
        id = "fire",
        x = 210,
        y = 160,
        radius = 18,
        clearable = true,
        attackable = true,
        health = 5,
    }
    obs.breakables, obs.map.zones, obs.dangers = { fire }, { fire }, { fire }
    obs.doors = { door(2, "0:2"), door(3, "0:3", { x = 160, y = 360, dx = 0, dy = 1 }) }
    bot.command("on")
    bot.step(1)
    local plan = bot.plan
    local goal = { x = 320, y = 160 }
    assert(plan:obstacle(obs, goal, true) == fire)
    fire.health, obs.frame = 3, 200
    assert(plan:obstacle(obs) == fire)
    bot.step(300)
    assert(bot.task == "clear_obstacle")
    bot.step(450)
    assert(not plan.breaking and bot.task == "move_to_door")
    assert(not plan:obstacle(obs, goal, true) and not plan:obstacle(obs, goal))
    assert(not nav.passable(obs.map, fire.x, fire.y, 10))
    obs.frame = 1000
    assert(plan:obstacle(obs, goal, true) == fire)
end)
test("a blocking fireplace is cleared with ordinary input without granting zone access", function()
    local bot, source, obs = fixture()
    obs.pickups = { { id = "heart", x = 320, y = 160, heal = true } }
    local fire = { id = "fire", x = 200, y = 160, radius = 18, clearable = true, attackable = true }
    obs.breakables, obs.map.zones = { fire }, { fire }
    bot.command("mode hold")
    bot.command("on")
    bot.step(1)
    bot.step(2)
    assert(bot.task == "clear_obstacle" and source.mask & 240 ~= 0)
    assert(not nav.passable(obs.map, fire.x, fire.y, 10))
    obs.breakables, obs.map.zones = {}, {}
    bot.step(3)
    assert(bot.task == "pickup")
end)
test("distant contact enemies do not monopolize combat with an orbit", function()
    local obs, memory = snapshot(), {}
    obs.actor.x, obs.actor.y, obs.actor.range = 80, 80, 100
    for i = 1, 3 do
        obs.dangers[i] = { x = 400, y = 300, radius = 10, contact = true }
    end
    assert(not combat.kite(obs, "balanced", memory))
end)
test("unproductive orbit seeks a firing lane and resumes after a real opportunity", function()
    local obs, memory = snapshot(), {}
    local enemy = { id = "a", x = 360, y = 260, radius = 10, attackable = true }
    assert(combat.engagement(obs, enemy, memory))
    obs.frame = 100
    assert(not combat.engagement(obs, enemy, memory) and memory.engagement.phase == "seek")
    enemy.y = 160
    assert(combat.engagement(obs, enemy, memory) and memory.engagement.phase == "orbit")
end)
test("homing tears fire off axis but retain range, walls and precise obstacle aim", function()
    local obs = snapshot()
    local enemy = { x = 320, y = 260, radius = 10, attackable = true }
    assert(combat.shoot(obs, enemy, {}) == 0)
    obs.actor.homing = true
    assert(combat.shoot(obs, enemy, {}) == 32)
    enemy.breakable = true
    assert(combat.shoot(obs, enemy, {}) == 0)
    enemy.breakable, enemy.x = nil, 600
    assert(combat.shoot(obs, enemy, {}) == 0)
    enemy.x, obs.shotLine = 320, function()
        return false
    end
    assert(combat.shoot(obs, enemy, {}) == 0)
end)
test("target selection favors an actual firing opportunity", function()
    local obs = snapshot()
    obs.enemies = {
        { id = "near", x = 230, y = 230, radius = 10, attackable = true },
        { id = "lane", x = 350, y = 160, radius = 10, attackable = true },
    }
    assert(combat.target(obs, "balanced").id == "lane")
end)
test("stationary distant crowd is approached and fired on through normal inputs", function()
    local bot, source, obs = fixture()
    obs.clear, obs.actor.range = false, 140
    for i = 1, 3 do
        obs.enemies[i] = {
            id = "stationary:" .. i,
            x = 380,
            y = 250 + i * 15,
            radius = 10,
            attackable = true,
            contact = true,
            health = 30,
        }
    end
    obs.dangers = obs.enemies
    bot.command("on")
    local fired = false
    for frame = 1, 600 do
        bot.step(frame)
        fired = fired or source.mask & 240 ~= 0
        local dx = ((source.mask & 2) ~= 0 and 1 or 0) - ((source.mask & 1) ~= 0 and 1 or 0)
        local dy = ((source.mask & 8) ~= 0 and 1 or 0) - ((source.mask & 4) ~= 0 and 1 or 0)
        local scale = dx ~= 0 and dy ~= 0 and 0.7071 or 1
        local p = obs.actor
        p.vx, p.vy = p.vx * 0.88 + dx * scale * 260 * 0.12, p.vy * 0.88 + dy * scale * 260 * 0.12
        local x, y = p.x + p.vx / 60, p.y + p.vy / 60
        if x > 30 and x < 420 and y > 30 and y < 350 then
            p.x, p.y = x, y
        end
        if fired then
            break
        end
    end
    assert(fired, "The bot moved indefinitely without approaching a firing lane")
end)
test("wall-mounted enemy bodies are shootable while a fully hidden enemy stays blocked", function()
    local original = room.CheckLine
    room.CheckLine = function(_, from, to)
        return to.X >= 80
    end
    local obs = assert(observe.read(200, localInfo))
    local target = { x = 65, y = 160, radius = 12, attackable = true }
    assert(obs.shotLine({ x = 200, y = 160 }, target), "The body protrudes in front of the wall")
    target.x = 20
    assert(not obs.shotLine({ x = 200, y = 160 }, target), "A hidden body must not bypass a wall")
    target.x, target.clearable = 65, true
    assert(
        not obs.shotLine({ x = 200, y = 160 }, target),
        "Fire/grid targets keep their own clearance"
    )
    room.CheckLine = original
end)
test("native bombs without a readable countdown stay dangerous without a decision error", function()
    local bomb = fakeEntity(4)
    bomb.ToNPC = function() end
    bomb.ToBomb = function()
        return { RadiusMultiplier = 1.5 }
    end
    entities = { bomb }
    local obs = assert(observe.read(201, localInfo))
    assert(#obs.dangers == 1 and obs.dangers[1].at == 0 and obs.dangers[1].radius == 127.5)
    entities = {}
end)
test("clear room and native ending ignore positive-health replica boss statues", function()
    local statue, chest = fakeEntity(20), fakeEntity(5)
    statue.HitPoints = 4025
    chest.Variant, chest.State, chest.Wait = PickupVariant.PICKUP_BIGCHEST, 1, 0
    entities = { statue, chest }
    local obs = assert(observe.read(202, localInfo))
    assert(obs.clear and obs.exit and not obs.enemies[1].attackable)
    assert(
        obs.dangers[1].contact and obs.dangers[1].chaseSpeed == 0,
        "Inert bodies retain contact avoidance without a fictitious charge"
    )
    local original = room.IsClear
    room.IsClear = function()
        return false
    end
    obs = assert(observe.read(203, localInfo))
    assert(not obs.exit and obs.enemies[1].attackable, "An unfinished fight must remain active")
    room.IsClear, entities = original, {}
end)
test(
    "hidden Wizoobs allow a safe shift after waiting, never a shot at an invisible target",
    function()
        local ghost = fakeEntity(20)
        ghost.Type, ghost.Visible = EntityType.ENTITY_WIZOOB, false
        local old = room.IsClear
        room.IsClear = function()
            return false
        end
        entities = { ghost }
        for _, authority in ipairs({ 0, 1 }) do
            localInfo.authority = authority
            ghost.Visible = false
            ghost.IsVulnerableEnemy = function()
                return ghost.Visible
            end
            local hidden = observe.read(201, localInfo)
            assert(hidden.hiddenAmbush and not hidden.enemies[1].attackable)
            ghost.Visible = true
            local shown = observe.read(202, localInfo)
            assert(not shown.hiddenAmbush and shown.enemies[1].attackable)
        end
        localInfo.authority, room.IsClear, entities = 0, old, {}
        local bot, source, obs = fixture()
        obs.clear, obs.hiddenAmbush = false, true
        bot.command("mode run")
        bot.command("on")
        bot.step(1)
        bot.step(100)
        assert(source.mask == 0)
        bot.step(330)
        assert(bot.task == "reposition" and source.mask & 15 ~= 0)
        obs.hiddenAmbush = nil
        bot.step(331)
        assert(bot.task == "wait" and source.mask == 0)
        obs.hiddenAmbush = true
        bot.step(332)
        obs.room = "0:3"
        bot.step(650)
        bot.step(651)
        assert(source.mask == 0, "A previous room started a premature move")
        obs.map.zones = {}
        for i = 0, 7 do
            local a = math.pi / 4 * i
            obs.map.zones[i + 1] = {
                id = "shop:" .. i,
                x = obs.actor.x + 40 * math.cos(a),
                y = obs.actor.y + 40 * math.sin(a),
                radius = 16,
                purchase = true,
            }
        end
        bot.step(1000)
        assert(source.mask == 0, "Waiting must not authorize a purchase")
        obs.map.zones = {}
        bot.command("mode hold")
        bot.step(1400)
        assert(source.mask == 0)
    end
)
test("invulnerable mechanisms do not distract from vulnerable targets", function()
    local mechanism, enemy = fakeEntity(20), fakeEntity(20)
    local old = room.IsClear
    room.IsClear = function()
        return false
    end
    mechanism.Position, mechanism.CollisionDamage = Vector(240, 160), 0
    enemy.Position = Vector(200, 300)
    for _, kind in ipairs({
        EntityType.ENTITY_STONEY,
        EntityType.ENTITY_GAPING_MAW,
        EntityType.ENTITY_BROKEN_GAPING_MAW,
    }) do
        mechanism.Type = kind
        for _, authority in ipairs({ 0, 1 }) do
            localInfo.authority = authority
            enemy.IsVulnerableEnemy = function()
                return authority == 1
            end
            entities = { mechanism, enemy }
            local view = assert(observe.read(201, localInfo))
            local memory = { style = "balanced", targetId = view.enemies[1].id }
            local target = assert(combat.focus(view, memory))
            assert(target.y == 300 and #view.dangers == 1)
            entities = { mechanism }
            assert(not combat.focus(observe.read(202, localInfo), memory))
        end
    end
    localInfo.authority, room.IsClear, entities = 0, old, {}
end)
test("both seats route past a constant stone shooter before and after clearing", function()
    local head = fakeEntity(EntityType.ENTITY_CONSTANT_STONE_SHOOTER)
    head.Position, head.Size, head.CollisionDamage = Vector(200, 160), 20, 0
    head.ToNPC = function()
        return head
    end
    head.Variant, head.EntityCollisionClass = 10, 0
    local old = room.IsClear
    entities = { head }
    for _, authority in ipairs({ 0, 1 }) do
        localInfo.authority = authority
        for _, clear in ipairs({ false, true }) do
            room.IsClear = function()
                return clear
            end
            local view = assert(observe.read(204, localInfo))
            assert(not combat.target(view, "balanced"))
            assert(not nav.passable(view.map, 200, 160, view.actor.radius))
        end
    end
    localInfo.authority, room.IsClear, entities = 0, old, {}
end)
test("both seats route past a dormant Stonehead after clearing the room", function()
    local head = fakeEntity(EntityType.ENTITY_STONEHEAD)
    head.Position, head.Size, head.CollisionDamage = Vector(200, 160), 20, 0
    head.ToNPC = function()
        return head
    end
    head.EntityCollisionClass = 0
    entities = { head }
    for _, authority in ipairs({ 0, 1 }) do
        localInfo.authority = authority
        local view = assert(observe.read(204, localInfo))
        assert(not combat.target(view, "balanced"), "Kept shooting a cleared-room Stonehead")
        local bot, source, obs = fixture()
        obs.map.zones, obs.enemies, obs.dangers = view.map.zones, view.enemies, view.dangers
        local p = obs.actor
        p.x = authority == 1 and 223 or 385
        obs.doors = { door(0, "boss", { x = 0, dx = -1, boss = true }) }
        bot.command("on")
        local crossed = false
        for tick = 1, 480 do
            bot.step(tick)
            local mask = source.mask
            assert(mask & 240 == 0 and bot.state == "running")
            local dx = ((mask & 2) ~= 0 and 1 or 0) - ((mask & 1) ~= 0 and 1 or 0)
            local dy = ((mask & 8) ~= 0 and 1 or 0) - ((mask & 4) ~= 0 and 1 or 0)
            local scale = dx ~= 0 and dy ~= 0 and 0.7071 or 1
            p.vx, p.vy =
                p.vx * 0.88 + dx * scale * 260 * 0.12, p.vy * 0.88 + dy * scale * 260 * 0.12
            local x, y = p.x + p.vx / 60, p.y + p.vy / 60
            if (x - 200) ^ 2 + (y - 160) ^ 2 >= 23 ^ 2 then
                p.x, p.y = x, y
            end
            if p.x <= 0 and math.abs(p.y - 160) < 20 then
                crossed = true
                break
            end
        end
        assert(crossed, "Stalled against the solid body on the way to the boss")
    end
    localInfo.authority = 0
    head.CollisionDamage = 1
    local view = assert(observe.read(205, localInfo))
    assert(#view.dangers == 1 and view.dangers[1].contact)
    local old = room.IsClear
    room.IsClear = function()
        return false
    end
    assert(observe.read(206, localInfo).enemies[1].attackable)
    room.IsClear, entities = old, {}
    assert(#observe.read(207, localInfo).map.zones == 0)
end)
test("machines are obstacles even when replica entity collisions are disabled", function()
    local machine = fakeEntity(6)
    machine.EntityCollisionClass = 0
    entities = { machine }
    local obs = assert(observe.read(204, localInfo))
    assert(#obs.map.zones == 1 and obs.map.zones[1].id:find("machine:", 1, true))
    assert(not nav.passable(obs.map, machine.Position.X, machine.Position.Y, obs.actor.radius))
    entities = {}
end)
test("ending chest routes around a machine blocking the nearest contact side", function()
    local bot, source, obs = fixture()
    local chest = { id = "chest", kind = "bigchest", x = 200, y = 160, radius = 24, exit = true }
    local machine = { id = "machine", x = 240, y = 160, radius = 32 }
    obs.exit, obs.map.zones = chest, { chest, machine }
    obs.actor.x, obs.actor.y = 320, 160
    bot.command("on")
    local opened, contact = false, false
    for frame = 1, 600 do
        bot.step(frame)
        local p, buttons = obs.actor, source.mask
        local dx = ((buttons & 2) ~= 0 and 1 or 0) - ((buttons & 1) ~= 0 and 1 or 0)
        local dy = ((buttons & 8) ~= 0 and 1 or 0) - ((buttons & 4) ~= 0 and 1 or 0)
        local scale = dx ~= 0 and dy ~= 0 and 0.7071 or 1
        p.vx, p.vy = p.vx * 0.88 + dx * scale * 260 * 0.12, p.vy * 0.88 + dy * scale * 260 * 0.12
        local x, y = p.x + p.vx / 60, p.y + p.vy / 60
        if nav.distance({ x = x, y = y }, machine) < 28 + p.radius then
            contact = true
        else
            p.x, p.y = x, y
        end
        opened = ((p.x - 200) / 55) ^ 2 + ((p.y - 160) / 30) ^ 2 < 1
        if opened then
            break
        end
    end
    assert(opened and not contact, "BOT stalled against a machine before reaching the ending chest")
end)
test("zero-damage native statues do not prevent normal ending chest contact", function()
    local statue, chest = fakeEntity(20), fakeEntity(5)
    statue.HitPoints, statue.CollisionDamage, statue.Size = 4025, 0, 25
    statue.Position = Vector(292, 346.6)
    chest.Position, chest.Size = Vector(292, 386.6), 18
    chest.Variant, chest.State, chest.Wait = PickupVariant.PICKUP_BIGCHEST, 1, 0
    entities = { statue, chest }
    local observed = assert(observe.read(205, localInfo))
    assert(#observed.dangers == 0, "A zero-damage statue creates fictitious collision damage")
    local bot, source, obs = fixture()
    obs.enemies, obs.dangers, obs.exit = observed.enemies, observed.dangers, observed.exit
    obs.map.height, obs.map.zones = 20, { observed.exit }
    for i = 1, obs.map.width * obs.map.height do
        obs.map.walk[i] = true
    end
    obs.actor.x, obs.actor.y, obs.actor.radius = 367.2, 404.9, 12
    bot.command("on")
    local opened, bodyContact = false, false
    for frame = 1, 600 do
        bot.step(frame)
        local p, buttons = obs.actor, source.mask
        local dx = ((buttons & 2) ~= 0 and 1 or 0) - ((buttons & 1) ~= 0 and 1 or 0)
        local dy = ((buttons & 8) ~= 0 and 1 or 0) - ((buttons & 4) ~= 0 and 1 or 0)
        local scale = dx ~= 0 and dy ~= 0 and 0.7071 or 1
        p.vx, p.vy = p.vx * 0.88 + dx * scale * 260 * 0.12, p.vy * 0.88 + dy * scale * 260 * 0.12
        local x, y = p.x + p.vx / 60, p.y + p.vy / 60
        if nav.distance({ x = x, y = y }, observed.enemies[1]) < 25 + p.radius then
            bodyContact = true
        else
            p.x, p.y = x, y
        end
        opened = ((p.x - 292) / 48) ^ 2 + ((p.y - 386.6) / 27) ^ 2 < 1
        if opened then
            break
        end
    end
    assert(
        opened and not bodyContact,
        "BOT never touched the ending chest beside a harmless statue"
    )
    entities = {}
end)
test(
    "normal inputs recover from conservative grid overlap without entering another wall",
    function()
        local bot, source, obs = fixture()
        obs.actor.x, obs.actor.y, obs.actor.radius = 212.1, 174.1, 12
        local rock = nav.cell(obs.map, 200, 160)
        obs.map.walk[rock] = false
        assert(not nav.passable(obs.map, obs.actor.x, obs.actor.y, obs.actor.radius))
        assert(not nav.line(obs.map, obs.actor, { x = 240, y = 200 }, 12))
        obs.map.gridRecovery = true
        assert(nav.line(obs.map, obs.actor, { x = 240, y = 200 }, 12))
        assert(not nav.line(obs.map, obs.actor, { x = 160, y = 160 }, 12))
        local nextWall = nav.cell(obs.map, 240, 200)
        obs.map.walk[nextWall] = false
        assert(not nav.line(obs.map, obs.actor, { x = 240, y = 200 }, 12))
        obs.map.walk[nextWall] = true
        obs.map.zones = { { id = "closed-exit", x = 240, y = 200, radius = 20, exit = true } }
        assert(not nav.line(obs.map, obs.actor, { x = 240, y = 200 }, 12))
        obs.map.zones = {}
        obs.pickups = { { id = "coin", x = 320, y = 240, radius = 10 } }
        bot.command("on")
        local picked, moved = false, false
        for frame = 1, 600 do
            bot.step(frame)
            local p, buttons = obs.actor, source.mask
            moved = moved or buttons & 15 ~= 0
            local dx = ((buttons & 2) ~= 0 and 1 or 0) - ((buttons & 1) ~= 0 and 1 or 0)
            local dy = ((buttons & 8) ~= 0 and 1 or 0) - ((buttons & 4) ~= 0 and 1 or 0)
            local scale = dx ~= 0 and dy ~= 0 and 0.7071 or 1
            p.vx, p.vy =
                p.vx * 0.88 + dx * scale * 260 * 0.12, p.vy * 0.88 + dy * scale * 260 * 0.12
            local x, y = p.x + p.vx / 60, p.y + p.vy / 60
            assert(nav.distance({ x = x, y = y }, { x = 200, y = 160 }) >= 18)
            p.x, p.y = x, y
            picked = nav.distance(p, obs.pickups[1]) < 20
            if picked then
                break
            end
        end
        assert(
            moved and picked,
            "All movement candidates stayed rejected at a legal native position"
        )
    end
)
test("restocked shop circles can be escaped without buying the new item", function()
    local bot, source, obs = fixture()
    local p = obs.actor
    p.x, p.y, p.radius = 235.9, 160.3, 12
    obs.map.zones = { { id = "restock", x = 240, y = 160, radius = 32, purchase = true } }
    for i, delta in ipairs({ { -80, 0 }, { 80, 0 }, { 0, -80 }, { 0, 80 } }) do
        obs.map.zones[#obs.map.zones + 1] = {
            id = "neighbor:" .. i,
            x = 240 + delta[1],
            y = 160 + delta[2],
            radius = 32,
            purchase = true,
        }
    end
    obs.doors = { door(2, "0:exit") }
    local zone = obs.map.zones[1]
    for _, delta in ipairs({ { -40, 0 }, { 40, 0 }, { 0, -40 }, { 0, 40 } }) do
        assert(not nav.passable(obs.map, zone.x + delta[1], zone.y + delta[2], p.radius))
    end
    assert(not nav.path(obs.map, p, { x = 400, y = 160 }, p.radius))
    bot.command("on")
    bot.step(1)
    local departed, closest = false, nav.distance(p, zone)
    for frame = 2, 600 do
        bot.step(frame)
        assert(bot.state == "running" and not obs.map.allowedPickup)
        local dt, retain = 1 / 60, math.sqrt(0.775)
        local dx = ((source.mask & 2) ~= 0 and 1 or 0) - ((source.mask & 1) ~= 0 and 1 or 0)
        local dy = ((source.mask & 8) ~= 0 and 1 or 0) - ((source.mask & 4) ~= 0 and 1 or 0)
        local scale = dx ~= 0 and dy ~= 0 and 0.7071 or 1
        p.vx, p.vy =
            p.vx * retain + dx * scale * p.speed * (1 - retain),
            p.vy * retain + dy * scale * p.speed * (1 - retain)
        p.x, p.y = p.x + p.vx * dt, p.y + p.vy * dt
        local distance = nav.distance(p, zone)
        assert(distance >= closest - 0.01, "Recovery steered back into a protected purchase")
        closest = math.min(distance, zone.radius + p.radius)
        if p.x > 420 then
            departed = true
            break
        end
    end
    assert(departed, "Shop restock left every movement input neutral")
end)
test("native shop boundary permits a turn before the predictive wall contact", function()
    for _, speed in ipairs({ 260, 340, 400 }) do
        local bot, source, obs = fixture()
        local p = obs.actor
        p.x, p.y, p.radius, p.speed = 397.943, 361.972, 10, speed
        obs.map = {
            x = 40,
            y = 120,
            width = 28,
            height = 9,
            step = 40,
            walk = {},
            zones = {},
            speed = 185,
        }
        for row = 0, 8 do
            for col = 0, 27 do
                obs.map.walk[row * 28 + col + 1] = row > 0 and row < 8 and col > 0 and col < 27
            end
        end
        for i, point in ipairs({
            { 400, 320 },
            { 280, 320 },
            { 520, 320 },
            { 640, 320 },
            { 760, 320 },
            { 880, 320 },
        }) do
            obs.map.zones[i] =
                { id = "shop:" .. i, x = point[1], y = point[2], radius = 32, purchase = true }
        end
        local exit = door(7, "0:84", { x = 840, y = 440, dx = 0, dy = 1 })
        obs.doors = { exit }
        assert(
            nav.path(obs.map, p, { x = 840, y = 408 }, p.radius, 640, exit),
            "Native route itself is reachable"
        )
        bot.command("on")
        bot.step(1)
        local departed = false
        for frame = 2, 900 do
            bot.step(frame)
            assert(bot.state == "running" and not obs.map.allowedPickup)
            local retain, dt = math.sqrt(0.775), 1 / 60
            local dx = ((source.mask & 2) ~= 0 and 1 or 0) - ((source.mask & 1) ~= 0 and 1 or 0)
            local dy = ((source.mask & 8) ~= 0 and 1 or 0) - ((source.mask & 4) ~= 0 and 1 or 0)
            local scale = dx ~= 0 and dy ~= 0 and 0.7071 or 1
            p.vx, p.vy =
                p.vx * retain + dx * scale * p.speed * (1 - retain),
                p.vy * retain + dy * scale * p.speed * (1 - retain)
            local x, y = p.x + p.vx * dt, p.y + p.vy * dt
            if not nav.line(obs.map, p, { x = x, y = p.y }, p.radius, exit) then
                x, p.vx = p.x, 0
            end
            if not nav.line(obs.map, { x = x, y = p.y }, { x = x, y = y }, p.radius, exit) then
                y, p.vy = p.y, 0
            end
            p.x, p.y = x, y
            for _, zone in ipairs(obs.map.zones) do
                assert(
                    nav.distance(p, zone) >= zone.radius + p.radius - 0.01,
                    "Recovery crossed an unselected product"
                )
            end
            if p.y > exit.y then
                departed = true
                break
            end
        end
        assert(
            departed,
            "Long predictions discarded every safe short step out of the shop at speed " .. speed
        )
    end
end)
test("fast client leaves the shop doorway without coasting into adjacent products", function()
    for _, delayedFrames in ipairs({ 0, 2 }) do
        local bot, source, obs, info = fixture()
        local p = obs.actor
        p.x, p.y, p.radius, p.speed = 840, 395.3, 10, 264.705882 * 1.3
        obs.controlDelay = 1 / 30 + delayedFrames / 60
        obs.map = {
            x = 40,
            y = 120,
            width = 28,
            height = 9,
            step = 40,
            walk = {},
            zones = {},
            speed = p.speed * 0.7,
        }
        for row = 0, 8 do
            for col = 0, 27 do
                obs.map.walk[row * 28 + col + 1] = row > 0 and row < 8 and col > 0 and col < 27
            end
        end
        for i, x in ipairs({ 760, 880 }) do
            obs.map.zones[i] =
                { id = "product:" .. i, x = x, y = 320, radius = 32, purchase = true }
        end
        local entry = door(7, "0:84", { x = 840, y = 440, dx = 0, dy = 1 })
        obs.doors = { entry }
        local physical = {}
        for key, value in pairs(obs.map) do
            physical[key] = value
        end
        physical.zones = {} -- Native physics has no invisible purchase-protection wall.
        local inputs, arrived = {}, false
        bot.command("mode hold")
        bot.command("on")
        bot.step(1)
        for frame = 2, 240 do
            info.nowMs = frame * 1000 / 60
            bot.step(frame)
            inputs[frame] = source.mask
            local mask = inputs[frame - delayedFrames] or 0
            local dx = ((mask & 2) ~= 0 and 1 or 0) - ((mask & 1) ~= 0 and 1 or 0)
            local dy = ((mask & 8) ~= 0 and 1 or 0) - ((mask & 4) ~= 0 and 1 or 0)
            local retain, dt = math.sqrt(0.775), 1 / 60
            local scale = dx ~= 0 and dy ~= 0 and 0.7071 or 1
            p.vx, p.vy =
                p.vx * retain + dx * scale * p.speed * (1 - retain),
                p.vy * retain + dy * scale * p.speed * (1 - retain)
            local x, y = p.x + p.vx * dt, p.y + p.vy * dt
            if not nav.line(physical, p, { x = x, y = p.y }, p.radius, entry) then
                x, p.vx = p.x, 0
            end
            if not nav.line(physical, { x = x, y = p.y }, { x = x, y = y }, p.radius, entry) then
                y, p.vy = p.y, 0
            end
            p.x, p.y = x, y
            for _, zone in ipairs(obs.map.zones) do
                assert(
                    nav.distance(p, zone) >= zone.radius + p.radius - 0.01,
                    "Delayed coast crossed an ignored product"
                )
            end
            arrived = arrived or not bot.plan.entry
        end
        assert(arrived and p.y <= 370, "Arrival kept rejecting all moves near the shop products")
    end
end)
test("item value preserves key and recovery budgets and discounts redundant purchases", function()
    local items = modules["lanbot/items"]
    local actor = { keys = 0, coins = 25, needsHeal = true, redDeficit = 4 }
    local value = items.score(
        { quality = 3, damage = true, maxHearts = 0, hearts = 0, soulHearts = 0 },
        actor
    )
    assert(value == 90 and items.reserve(actor) == 11)
    assert(not items.affordable(value, 15, actor))
    actor.coins = 26
    assert(items.affordable(value, 15, actor))
    assert(not items.affordable(value, -1, actor))
    local duplicate =
        items.score({ quality = 3, owned = true, maxHearts = 0, hearts = 0, soulHearts = 0 }, actor)
    assert(not items.affordable(duplicate, 15, actor))
    assert(not items.score({ quality = 4, active = true, maxHearts = 0 }, actor))
    assert(not items.score({ quality = 4, maxHearts = -2 }, actor))
end)
test("team items balance equipment, benefit and budgets with stable ownership", function()
    local items = modules["lanbot/items"]
    local meta = { quality = 3, maxHearts = 0, hearts = 2, soulHearts = 0 }
    local host = { id = "1:0", items = 8, keys = 1, coins = 20 }
    local client = { id = "2:1", items = 5, keys = 1, coins = 20 }
    assert(items.recipient(meta, { host, client }, 0) == client)
    assert(items.recipient(meta, { client, host }, 0) == client)
    host.items = 5
    assert(items.recipient(meta, { client, host }, 0) == host)
    client.needsHeal = true
    assert(items.recipient(meta, { host, client }, 0) == client)
    client.needsHeal, client.owned = false, true
    assert(items.recipient(meta, { host, client }, 0) == host)
    client.owned, client.items, client.coins = false, 3, 0
    assert(items.recipient(meta, { host, client }, 15) == host)
    client.coins, client.available = 20, false
    assert(items.recipient(meta, { host, client }, 0) == host)
    assert(not items.recipient({ active = true }, { host, client }, 0))
end)
test("ordinary pedestal yields to one eligible seat in the same room and expires", function()
    local host, guest = roster[0], roster[2]
    local oldHost, oldGuest = host.GetCollectibleCount, guest.GetCollectibleCount
    local oldActors, oldRoom = native.api_actors, positions["0"].index
    local hostItems, guestItems = 9, 2
    host.GetCollectibleCount = function()
        return hostItems
    end
    guest.GetCollectibleCount = function()
        return guestItems
    end
    native.api_actors = function()
        return { { owner = 2, index = 2 }, { owner = 1, index = 0 } }
    end
    local function seat(slot)
        local reader = modules["lanbot/observe"](
            native,
            bridge,
            nav,
            modules["lanbot/terrain"],
            modules["lanbot/items"]
        )
        local info = {
            slot = slot,
            authority = 1 - slot,
            connected = 3,
            ready = 1,
            runId = "loot",
            worldEpoch = 1,
            tick = 1,
            nowMs = 0,
        }
        local function read(tick)
            info.tick = tick
            return assert(reader.read(tick * 2, info))
        end
        return read, info
    end
    local first, info = seat(0)
    local second = seat(1)
    local item = fakeEntity(5)
    item.Variant, item.SubType, item.Price, item.Wait = PickupVariant.PICKUP_COLLECTIBLE, 1, 0, 0
    item.Position = Vector(155, 160)
    entities = { item }
    -- Alias cells of the same large room must agree on the winner.
    positions["0"].index = 3
    aliases[3] = positions["1"].index
    local function goal(plan, obs)
        plan:observe(obs)
        return plan:choose(obs, "run", "balanced")
    end
    local a, b, p, q = first(100), second(100), planner.new(), planner.new()
    assert(#a.pickups == 0 and #b.pickups == 1, "Host rushed a less equipped seat")
    assert(not nav.line(a.map, a.actor, b.actor, a.actor.radius), "Route crossed the reserved item")
    assert(select(2, goal(p, a)) == "wait_for_party")
    assert(goal(q, b).task == "pickup")
    assert(#first(100).pickups == 0 and #first(219).pickups == 0)
    a = first(220)
    assert(#a.map.zones == 0 and goal(p, a).task == "pickup", "Idle peer blocked the pedestal")
    item.SubType = 2
    assert(#first(221).pickups == 1, "Cycling items should not renew the reservation")
    item.InitSeed = item.InitSeed + 1
    assert(#first(222).pickups == 0, "A new pedestal retained another's expiry")
    assert(#first(342).pickups == 1)
    info.worldEpoch = 2
    assert(#first(342).pickups == 0)
    aliases[3] = nil
    assert(#first(343).pickups == 1 and #second(343).pickups == 1, "Waited for another room")
    positions["0"].index = positions["1"].index
    assert(#first(344).pickups == 0)
    guest.CanPickupItem = function()
        return false
    end
    assert(#first(345).pickups == 1)
    guest.CanPickupItem = nil
    info.connected = 1
    assert(#first(346).pickups == 1)
    info.connected, info.bots = 3, 2
    assert(#first(347).pickups == 1, "Reserved an item for a follower")
    local battleRoyale = 1003
    info.bots, info.challenge = 0, battleRoyale
    assert(#first(348).pickups == 1, "An opponent received a reservation")
    info.challenge = 0
    hostItems, guestItems = 2, 2
    assert(#first(349).pickups == 1 and #second(349).pickups == 0)
    guestItems = 1
    assert(#first(350).pickups == 0 and #second(350).pickups == 1)
    roster[3] = fakePlayer(170)
    native.api_actors = function()
        return { { owner = 2, index = 2 }, { owner = 1, index = 0 }, { owner = 1, index = 3 } }
    end
    assert(
        #first(351).pickups == 0 and #second(351).pickups == 1,
        "Both seats waited for the uncontrolled twin"
    )
    roster[3], native.api_actors = nil, oldActors
    entities = {}
    assert(#first(352).map.zones == 0)
    positions["0"].index = oldRoom
    host.GetCollectibleCount, guest.GetCollectibleCount = oldHost, oldGuest
end)
test("Boss refills allow another seat to collect before departing", function()
    local oldRoom, oldType, oldCount =
        positions["0"].index, room.GetType, roster[2].GetCollectibleCount
    positions["0"].index = positions["1"].index
    room.GetType = function()
        return RoomType.ROOM_BOSS
    end
    local count = 1
    roster[2].GetCollectibleCount = function()
        return count
    end
    local item = fakeEntity(5)
    item.Variant, item.SubType, item.Price, item.Wait = PickupVariant.PICKUP_COLLECTIBLE, 1, 0, 0
    item.Position = Vector(200, 160)
    entities = { item }
    local info = {
        slot = 1,
        authority = 0,
        connected = 3,
        ready = 1,
        runId = "boss",
        worldEpoch = 1,
        nowMs = 0,
    }
    local function choose(plan, tick)
        info.tick = tick
        local obs = assert(observe.read(tick * 2, info))
        obs.exit = { id = "exit", x = 320, y = 160 }
        plan:observe(obs)
        return plan:choose(obs, "run", "balanced")
    end
    local claimed, nearby = planner.new(), planner.new()
    assert(choose(nearby, 1).task == "pickup")
    assert(choose(claimed, 1).task == "pickup")
    item.SubType, item.Wait = 2, 12
    assert(select(2, choose(nearby, 2)) == "wait_for_party")
    item.Wait = 0
    assert(choose(nearby, 14).task == "pickup", "A teammate's pickup counted as our own")
    count = 2
    assert(select(2, choose(claimed, 14)) == "wait_for_party", "Took the exit during a refill")
    assert(select(2, choose(claimed, 120)) == "wait_for_party")
    assert(choose(claimed, 121).task == "move_to_exit", "Stalled on an unclaimed reward")
    info.worldEpoch = 2
    assert(choose(claimed, 122).task == "pickup")
    count = 3
    assert(select(2, choose(claimed, 123)) == "wait_for_party")
    assert(claimed:nextExit() and choose(claimed, 124).task == "move_to_exit")
    entities = {}
    positions["0"].index, room.GetType, roster[2].GetCollectibleCount = oldRoom, oldType, oldCount
end)
test("Greed reserves a free item across rooms and releases stale or departed claims", function()
    local host, client = roster[0], roster[2]
    local hostCount, clientCount, dead =
        host.GetCollectibleCount, client.GetCollectibleCount, host.IsDead
    host.GetCollectibleCount, client.GetCollectibleCount =
        function()
            return 5
        end, function()
            return 8
        end
    local item = fakeEntity(5)
    item.Variant, item.SubType, item.Price, item.Wait = PickupVariant.PICKUP_COLLECTIBLE, 1, 0, 0
    local oldTick = localInfo.tick
    localInfo.tick, entities, greed = 100, { item }, true
    local reader = modules["lanbot/observe"](
        native,
        bridge,
        nav,
        modules["lanbot/terrain"],
        modules["lanbot/items"]
    )
    local obs = assert(reader.read(1, localInfo))
    assert(#obs.pickups == 0 and #obs.map.zones == 1)
    assert(not nav.passable(obs.map, item.Position.X, item.Position.Y, obs.actor.radius))
    -- Both owners independently choose the same actor even from different rooms.
    local hostInfo = {
        slot = 0,
        authority = 1,
        connected = 3,
        ready = 1,
        runId = "run",
        worldEpoch = 1,
        tick = 100,
    }
    local hostView = modules["lanbot/observe"](
        native,
        bridge,
        nav,
        modules["lanbot/terrain"],
        modules["lanbot/items"]
    )
    local offered = assert(hostView.read(1, hostInfo))
    assert(#offered.pickups == 1 and offered.pickups[1].recipient == "1:0")
    localInfo.tick = 700
    assert(#reader.read(2, localInfo).pickups == 1, "Unreachable reservation never expired")
    entities = {}
    reader.read(3, localInfo)
    entities = { item }
    assert(#reader.read(4, localInfo).pickups == 0, "Removed pickup retained expired ownership")
    host.IsDead = function()
        return true
    end
    assert(#reader.read(5, localInfo).pickups == 1)
    host.IsDead = dead
    localInfo.worldEpoch = localInfo.worldEpoch + 1
    assert(#reader.read(6, localInfo).pickups == 0, "New floor retained reservation expiry")
    localInfo.worldEpoch = localInfo.worldEpoch - 1
    host.GetCollectibleCount, client.GetCollectibleCount, localInfo.tick =
        hostCount, clientCount, oldTick
    entities, greed = {}, false
end)
test("an affordable Greed damage item is selected through native pickup planning", function()
    local player = roster[2]
    local getConfig, getCoins, getKeys, getType =
        Isaac.GetItemConfig, player.GetNumCoins, player.GetNumKeys, room.GetType
    local wallet = 30
    Isaac.GetItemConfig = function()
        return {
            GetCollectible = function()
                return {
                    Type = ItemType.ITEM_PASSIVE,
                    Quality = 3,
                    CacheFlags = CacheFlag.CACHE_DAMAGE,
                }
            end,
        }
    end
    player.GetNumCoins, player.GetNumKeys =
        function()
            return wallet
        end, function()
            return 0
        end
    room.GetType = function()
        return RoomType.ROOM_SHOP
    end
    local item = fakeEntity(5)
    item.Variant, item.SubType, item.Price, item.Wait = PickupVariant.PICKUP_COLLECTIBLE, 1, 15, 0
    entities, greed = { item }, true
    local obs = assert(observe.read(206, localInfo))
    assert(#obs.pickups == 1 and obs.pickups[1].paid and obs.pickups[1].itemScore == 90)
    local plan = planner.new()
    plan:observe(obs)
    local goal = assert(plan:choose(obs, "run", "balanced"))
    assert(goal.id == obs.pickups[1].id and goal.paid)
    wallet = 19 -- Reserve the missing key rather than spend all remaining coins.
    obs = assert(observe.read(207, localInfo))
    assert(#obs.pickups == 0 and obs.map.zones[1].purchase)
    Isaac.GetItemConfig, player.GetNumCoins, player.GetNumKeys, room.GetType =
        getConfig, getCoins, getKeys, getType
    entities, greed = {}, false
end)
test("Greed visits a keyed treasure room before gathering at the exit", function()
    local plan, obs = planner.new(), snapshot()
    obs.greed = { stage = 1, wave = 10, bossWave = 10 }
    obs.actor.keys, obs.actor.coins = 1, 0
    obs.doors = {
        door(0, "0:gold", { treasure = true, locked = true, open = false }),
        door(3, "0:exit", { greedExit = true }),
    }
    plan:observe(obs)
    assert(plan:choose(obs, "run", "balanced").door.to == "0:gold" and plan.flow.phase == "loot")
    obs.room, obs.doors = "0:gold", { door(0, "0:1") }
    obs.pickups = { { id = "free-item", x = 240, y = 160, collectible = true, itemScore = 90 } }
    plan:observe(obs)
    assert(plan:choose(obs, "run", "balanced").id == "free-item")
    obs.pickups, obs.actor.keys, obs.actor.items = {}, 0, 1
    local goal = assert(plan:choose(obs, "run", "balanced"))
    assert(plan.flow.phase == "gather" and goal.door.to == "0:1")
    obs.room, obs.doors =
        "0:1", { door(0, "0:gold", { treasure = true }), door(3, "0:exit", { greedExit = true }) }
    plan:observe(obs)
    local exitGoal, reason = plan:choose(obs, "run", "balanced")
    assert(exitGoal.door.to == "0:exit" and not reason, "A valid route was reported unreachable")
end)
test("Greed bounds a shop that cannot be reached and its following loot phase", function()
    local flow, obs = modules["lanbot/greed"].new(), snapshot()
    obs.greed, obs.actor.keys, obs.actor.coins = { stage = 1, wave = 10, bossWave = 10 }, 0, 27
    flow:update(obs, "run")
    assert(flow.phase == "supply")
    obs.frame = 1201
    flow:update(obs, "run")
    assert(flow.phase == "loot" and flow.reason == "shop_unreachable")
    obs.frame = 3001
    flow:update(obs, "run")
    assert(flow.phase == "gather" and flow.reason == "loot_unreachable")
end)
test("companions divide targets, share a lone threat and reset claims each frame", function()
    local left = { id = "left", x = 30, y = 160, radius = 10, attackable = true }
    local right = { id = "right", x = 290, y = 160, radius = 10, attackable = true }
    local views, brains = {}, {}
    local service = dofile(root .. "/src/bridge/lanbot/takeover.lua")({
        enabled = false,
        info = function()
            return { active = 1, authority = 1, runId = "run" }
        end,
        create = function(slot, input)
            local _, _, obs, _, env = fixture()
            obs.clear, obs.enemies, obs.squad = false, { left, right }, { allies = {} }
            env.input = input
            views[slot], brains[slot] = obs, modules.lanbot(env, modules)
            return brains[slot]
        end,
    })
    local function step(tick)
        local bytes, mask = service.step(tick, 1, 3, 6)
        assert(mask == 6 and brains[1].state == "running" and brains[2].state == "running")
        return bytes:byte(1) & 240, bytes:byte(2) & 240
    end
    step(0)
    local a, b = step(1)
    assert(a == 16 and b == 32, "Two companions overcommitted to one enemy")
    views[2].enemies = { left }
    a, b = step(2)
    assert(a == 16 and b == 16, "Lone target lost fire support")
    views[2].enemies = { left, right }
    left.vx = 100
    views[2].actor.x = 100
    a, b = step(3)
    assert(a == 16 and b == 16, "Coverage overrode an imminent threat")
    left.vx, views[2].actor.x = 0, 160
    views[2].room = "0:2"
    step(4)
    a, b = step(5)
    assert(a == 16 and b == 16, "Targets from another room leaked into scoring")
    views[1].enemies = { right }
    views[2].room = "0:1"
    step(6)
    a, b = step(7)
    assert(a == 32 and b == 16, "A stale assignment survived a room change")
    service.reset()
end)
test("two companions can finish an exposed boss while the third covers the adds", function()
    local obs = snapshot()
    local boss =
        { id = "boss", x = 320, y = 160, radius = 20, attackable = true, boss = true, health = 6 }
    local add = { id = "add", x = 20, y = 160, radius = 8, attackable = true }
    obs.actor.damage = 3
    obs.enemies, obs.clear = { add, boss }, false
    obs.assignments = { targets = { boss = 1 }, lanes = {} }
    assert(combat.target(obs, "balanced") == boss)
    obs.assignments.targets.boss = 2
    assert(combat.target(obs, "balanced") == add)
    obs.assignments.targets.boss, boss.health = 1, 2
    assert(combat.target(obs, "balanced") == add)
end)
test("companions spread on arrival and stay still at their positions", function()
    local leader = { owner = 1, room = "0:1", x = 180, y = 160 }
    local first, second = snapshot(), snapshot()
    local planA, planB = planner.new(), planner.new()
    first.leader, second.leader = leader, leader
    first.squad = { count = 2, rank = 0, allies = { second.actor } }
    second.squad = { count = 2, rank = 1, allies = { first.actor } }
    planA:observe(first)
    planB:observe(second)
    local a, b = planA:choose(first, "follow"), planB:choose(second, "follow")
    assert(a and b and nav.distance(a, b) > 80)
    assert(nav.line(first.map, first.actor, a, first.actor.radius))
    first.map.zones = { { x = a.x, y = a.y, radius = 20, purchase = true, id = "shop" } }
    assert(not planA:choose(first, "follow"), "Formation pushed a bot onto a shop item")
    first.map.zones = {}
    first.actor.x, first.actor.y = a.x, a.y
    second.actor.x, second.actor.y = b.x, b.y
    assert(not planA:choose(first, "follow") and not planB:choose(second, "follow"))
    first.clear = false
    local target = { id = "target", x = 320, y = 160, radius = 12, attackable = true }
    local initial = combat.goal(first, target, "balanced")
    first.assignments = { targets = {}, lanes = { initial } }
    local support = combat.goal(first, target, "balanced")
    assert(nav.distance(initial, support) > 40, "A companion occupied the same firing lane")
end)
test("a full party assigns seven separate, reachable positions around the human", function()
    local obs = snapshot()
    obs.leader = { owner = 1, room = obs.room, x = 160, y = 160 }
    local spots = {}
    for rank = 0, 6 do
        obs.squad = { count = 7, rank = rank, allies = { obs.leader } }
        local plan = planner.new()
        plan:observe(obs)
        local spot = assert(plan:choose(obs, "follow"))
        assert(nav.line(obs.map, obs.actor, spot, obs.actor.radius))
        for _, other in ipairs(spots) do
            assert(nav.distance(spot, other) > obs.map.step)
        end
        spots[#spots + 1] = spot
    end
end)
test("companion recovers after clearing but interrupts for an incoming shot", function()
    local bot, source, obs = fixture()
    obs.actor.health = 1
    obs.squad = { count = 1, rank = 0, allies = {} }
    obs.leader = { owner = 1, room = obs.room, x = 100, y = 160 }
    obs.pickups = { { id = "heart", heal = true, x = 222, y = 160 } }
    bot.command("mode follow")
    bot.command("on")
    bot.step(1)
    bot.step(2)
    assert(bot.task == "recover" and (source.mask & 2) ~= 0)
    obs.dangers = { { x = 160, y = 125, vx = 0, vy = 240, radius = 8 } }
    bot.step(3)
    assert(bot.task == "evade" and (source.mask & 15) ~= 0)
end)
test("only a host with no living humans can designate a living companion", function()
    local info = { active = 1, ready = 1, authority = 1, bots = 6, players = 3, runId = "run" }
    local living, modes = 7, {}
    local service = dofile(root .. "/src/bridge/lanbot/takeover.lua")({
        info = function()
            return info
        end,
        living = function()
            return living
        end,
        create = function(slot)
            return {
                runId = info.runId,
                command = function(c)
                    if c ~= "on" then
                        modes[slot] = c
                    end
                end,
                reset = function() end,
                step = function() end,
            }
        end,
    })
    assert(not service.command("2p"):find("带队"))
    living = 2
    info.authority = 0
    assert(not service.command("2p"):find("带队"))
    info.authority, info.challenge = 1, 1
    assert(not service.command("2p"):find("带队"))
    info.challenge = 0
    assert(not service.command("3p"):find("带队"))
    assert(service.command("2P"):find("带队"))
    service.step(1, 1, 3, 6)
    assert(modes[1] == "mode run" and modes[2] == "mode follow")
    living = 3
    service.step(2, 1, 3, 6)
    assert(modes[1] == "mode follow")
    living = 2
    service.step(3, 1, 3, 6)
    assert(modes[1] == "mode follow")
    service.command("2p")
    service.command("off")
    service.step(4, 1, 3, 6)
    assert(modes[1] == "mode follow")
end)
test("takeover uses independent seats, releases on reconnect and respects disable", function()
    local active, created, modes = {}, 0, {}
    local info = { active = 1, authority = 1, runId = "one" }
    local service = dofile(root .. "/src/bridge/lanbot/takeover.lua")({
        info = function()
            return info
        end,
        create = function(slot, input)
            created = created + 1
            return {
                command = function(command)
                    if command ~= "on" then
                        modes[slot] = command
                    end
                    active[slot] = true
                end,
                step = function(frame)
                    input(true, slot * 2, true)
                end,
                reset = function()
                    active[slot] = nil
                end,
                runId = info.runId,
            }
        end,
    })
    assert(service.step(0, 1, 8) == "" and created == 0)
    service.configure(true)
    local buttons = service.step(1, 0x7d, 8)
    assert(buttons:byte(1) == 2 and buttons:byte(7) == 14 and created == 2)
    buttons = service.step(2, 0x7f, 8)
    assert(buttons:byte(1) == 0 and buttons:byte(7) == 14 and not active[1] and created == 2)
    service.step(3, 0xff, 8)
    assert(not next(active))
    service.step(4, 1, 2)
    info.runId = "two"
    service.step(5, 1, 2)
    assert(created == 4)
    service.configure(false)
    assert(not next(active) and service.step(6, 1, 2) == "")
    local keys, mask = service.step(7, 1, 3, 4)
    assert(mask == 4 and keys:byte(1) == 0 and keys:byte(2) == 4 and modes[2] == "mode follow")
    local previous = created
    service.configure(true)
    local bombs
    keys, mask, bombs = service.step(8, 1, 3, 4)
    assert(mask == 6 and modes[1] == "mode hold" and modes[2] == "mode follow")
    assert(bombs == 4, "A disconnected player's bomb action escaped the hold controller")
    assert(created == previous + 1, "Toggling standby replaced a companion")
    service.configure(false)
    assert(not active[1] and active[2])
    service.configure(true)
    info.challenge = 1
    keys, mask = service.step(9, 1, 3, 4)
    assert(mask == 4 and not active[1] and active[2])
    service.step(10, 1, 3, 0)
    assert(not next(active))
end)
print("lanbot: " .. count .. " checks passed")
