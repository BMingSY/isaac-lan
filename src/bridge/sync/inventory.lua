return function(fields)
    local Inventory, Item, Active = fields.inventory, fields.item, fields.active
    local Resource, Heart = fields.resources, fields.hearts
    local Subplayer = fields.subplayer
    local LAST_ACTIVE_SLOT, FIRST_POCKET_ACTIVE_SLOT, LAST_POCKET_SLOT = 3, 2, 1
    -- Inventory reconciliation, using only the supplied player/config interface.
    return function(env)
        local count = env.collectibleCount
            or function(p, item)
                return p:GetCollectibleNum(item, true)
            end
        local function reader(p)
            if env.collectibleReader then
                return env.collectibleReader(p)
            end
            if env.collectibleCount then
                return function(item)
                    return count(p, item)
                end
            end
            local get = p.GetCollectibleNum
            return function(item)
                return get(p, item, true)
            end
        end
        local function eachCollectible(config, visit)
            local get = config.GetCollectible
            for item = 1, config:GetCollectibles().Size - 1 do
                local value = get(config, item)
                if value then
                    visit(item, value)
                end
            end
            for _, item in ipairs(env.extraCollectibles and env.extraCollectibles(config) or {}) do
                visit(item, assert(get(config, item)))
            end
        end
        local function catalogItems(catalog, passive)
            local key = passive and "passive" or "items"
            if not catalog[key] then
                local items = {}
                eachCollectible(env.config(), function(item, value)
                    if not passive or value.Type ~= env.activeType then
                        items[#items + 1] = item
                    end
                end)
                catalog[key] = items
            end
            return catalog[key]
        end
        local heartTypes = {
            { field = Heart.broken, name = "BrokenHearts" },
            { field = Heart.max, name = "MaxHearts" },
            { field = Heart.bone, name = "BoneHearts" },
            { field = Heart.red, name = "Hearts" },
            { field = Heart.rotten, name = "RottenHearts" },
            { field = Heart.eternal, name = "EternalHearts" },
            { field = Heart.golden, name = "GoldenHearts" },
        }
        local sharedResources = {
            { name = "Coins", field = Resource.coins },
            { name = "Bombs", field = Resource.bombs },
            { name = "Keys", field = Resource.keys },
        }
        local sharedFlags = {
            { name = "GoldenBomb", field = Resource.goldenBomb },
            { name = "GoldenKey", field = Resource.goldenKey },
        }
        local function captureHearts(p)
            local hearts = {}
            for _, heart in ipairs(heartTypes) do
                hearts[heart.field] = p["Get" .. heart.name](p)
            end
            hearts[Heart.soul] = p:GetSoulHearts()
            hearts[Heart.black] = p:GetBlackHearts()
            return hearts
        end
        -- Both presentation paths need the same comparison for knockback.
        -- This aggregate never replaces the authoritative heart inventory.
        local function motionHealth(inventory, player)
            local h = inventory and inventory[Inventory.hearts]
            if not h and not player then
                return
            end
            local red = h and (h[Heart.red] or 0) or player:GetHearts()
            local soul = h and (h[Heart.soul] or 0) or player:GetSoulHearts()
            local bone = h and (h[Heart.bone] or 0) or player:GetBoneHearts()
            return math.min(0xffff, math.max(0, red + soul + bone * 2))
        end
        local function applyHearts(p, hearts)
            for _, heart in ipairs(heartTypes) do
                local delta = hearts[heart.field] - p["Get" .. heart.name](p)
                if delta ~= 0 then
                    p["Add" .. heart.name](p, delta)
                end
            end
            local souls, black = hearts[Heart.soul], hearts[Heart.black]
            if p:GetSoulHearts() ~= souls or p:GetBlackHearts() ~= black then
                p:AddSoulHearts(-p:GetSoulHearts())
                for offset = 0, souls - 1, 2 do
                    local count = math.min(2, souls - offset)
                    if (black & (1 << (offset // 2))) ~= 0 then
                        p:AddBlackHearts(count)
                    else
                        p:AddSoulHearts(count)
                    end
                end
            end
        end
        local function inventory(p, catalog, previous)
            local before = previous and previous[Inventory.items]
            local items, used = nil, 0
            local function copyPrefix(count)
                local result = {}
                for index = 1, count do
                    result[index] = before[index]
                end
                return result
            end
            local ownedCount = reader(p)
            local function ownedItem(item)
                local owned = ownedCount(item)
                if owned > 0 then
                    used = used + 1
                    local prior = before and before[used]
                    if
                        not items
                        and prior
                        and prior[Item.id] == item
                        and prior[Item.count] == owned
                    then
                        return
                    end
                    items = items or copyPrefix(used - 1)
                    items[used] = { item, owned } -- Item.id, Item.count
                end
            end
            if catalog then
                -- Capture owns this cache for one immutable tick/floor generation.
                -- Share only IDs, never native config objects or player counts;
                -- Mod and generated definitions are enumerated again next tick.
                for _, item in ipairs(catalogItems(catalog)) do
                    ownedItem(item)
                end
            else
                eachCollectible(env.config(), ownedItem)
            end
            -- Counts and definitions are still read live, including Mod changes.
            -- Unchanged value tuples remain immutable across capture generations.
            items = items or (before and used == #before and before) or copyPrefix(used)
            local active = {}
            for slot = 0, LAST_ACTIVE_SLOT do
                active[#active + 1] = {
                    p:GetActiveItem(slot), -- Active.id
                    p:GetActiveCharge(slot) + p:GetBatteryCharge(slot), -- Active.charge
                }
            end
            local sub = env.subplayer and env.subplayer(p)
            return {
                [Inventory.type] = p:GetPlayerType(),
                [Inventory.items] = items,
                [Inventory.active] = active,
                [Inventory.hearts] = captureHearts(p),
                [Inventory.resources] = {
                    p:GetNumCoins(), -- Resource.coins
                    p:GetNumBombs(), -- Resource.bombs
                    p:GetNumKeys(), -- Resource.keys
                    p:GetSoulCharge(), -- Resource.soulCharge
                    p:GetBloodCharge(), -- Resource.bloodCharge
                    p:HasGoldenBomb(), -- Resource.goldenBomb
                    p:HasGoldenKey(), -- Resource.goldenKey
                },
                [Inventory.trinkets] = { p:GetTrinket(0), p:GetTrinket(1) },
                [Inventory.cards] = { p:GetCard(0), p:GetCard(1) },
                [Inventory.pills] = { p:GetPill(0), p:GetPill(1) },
                [Inventory.ghost] = p:IsCoopGhost(),
                [Inventory.curse] = p:GetEffects():GetNullEffectNum(env.curse),
                [Inventory.pockets] = env.pockets and env.pockets(p) or false,
                [Inventory.subplayer] = sub and {
                    [Subplayer.type] = sub:GetPlayerType(),
                    [Subplayer.hearts] = captureHearts(sub),
                } or false,
                [Inventory.activeData] = env.activeData and env.activeData(p) or false,
                [Inventory.order] = env.order and env.order(p) or false,
                [Inventory.smeltedTrinkets] = env.smeltedTrinkets and env.smeltedTrinkets(p)
                    or false,
            }
        end
        local function applyResources(p, v)
            -- Resources are shared by native co-op, including its hidden ghost
            -- inventory. Conversion alone cannot restore a newer authority value.
            for _, pair in ipairs(sharedResources) do
                local delta = v[Inventory.resources][pair.field] - p["GetNum" .. pair.name](p)
                if delta ~= 0 then
                    p["Add" .. pair.name](p, delta)
                end
            end
            for _, flag in ipairs(sharedFlags) do
                local desired = v[Inventory.resources][flag.field]
                if p["Has" .. flag.name](p) ~= desired then
                    p[(desired and "Add" or "Remove") .. flag.name](p)
                end
            end
        end
        local function applyInventory(p, v, refreshItems, catalog)
            if v[Inventory.ghost] then
                applyResources(p, v)
                return
            end -- Native ghost conversion owns its hidden inventory.
            if p:GetPlayerType() ~= v[Inventory.type] then
                if not (env.restoreForm and env.restoreForm(p, v[Inventory.type])) then
                    p:ChangePlayerType(v[Inventory.type])
                end
            end
            local effects = p:GetEffects()
            local delta = v[Inventory.curse] - effects:GetNullEffectNum(env.curse)
            if delta ~= 0 then
                if delta > 0 then
                    effects:AddNullEffect(env.curse, true, delta)
                else
                    effects:RemoveNullEffect(env.curse, -delta)
                end
            end
            if refreshItems then
                local desired = {}
                for _, entry in ipairs(v[Inventory.items]) do
                    desired[entry[Item.id]] = entry[Item.count]
                end
                local ownedCount = reader(p)
                local passive = catalogItems(catalog or {}, true)
                for _, item in ipairs(passive) do
                    local difference = (desired[item] or 0) - ownedCount(item)
                    for _ = 1, math.abs(difference) do
                        if difference > 0 then
                            p:AddCollectible(item, 0, false)
                        else
                            p:RemoveCollectible(item, true)
                        end
                    end
                end
            end
            for i, active in ipairs(v[Inventory.active]) do
                local slot = i - 1
                if p:GetActiveItem(slot) ~= active[Active.id] then
                    if p:GetActiveItem(slot) ~= 0 then
                        p:RemoveCollectible(p:GetActiveItem(slot), true, slot)
                    end
                    if active[Active.id] ~= 0 then
                        if slot >= FIRST_POCKET_ACTIVE_SLOT then
                            p:SetPocketActiveItem(active[Active.id], slot, true)
                        else
                            p:AddCollectible(active[Active.id], 0, false, slot)
                        end
                    end
                end
            end
            if v[Inventory.activeData] then
                assert(
                    env.activeData and env.activeData(p, v[Inventory.activeData]),
                    "Cannot restore active item data"
                )
            end
            if v[Inventory.order] then
                assert(
                    env.order and env.order(p, v[Inventory.order]),
                    "Cannot restore inventory order"
                )
            end
            for i, active in ipairs(v[Inventory.active]) do
                local slot = i - 1
                if p:GetActiveCharge(slot) + p:GetBatteryCharge(slot) ~= active[Active.charge] then
                    p:SetActiveCharge(active[Active.charge], slot)
                end
            end
            for slot = 0, LAST_POCKET_SLOT do
                if p:GetTrinket(slot) ~= v[Inventory.trinkets][slot + 1] then
                    for i = 0, LAST_POCKET_SLOT do
                        local t = p:GetTrinket(i)
                        if t ~= 0 then
                            p:TryRemoveTrinket(t)
                        end
                    end
                    -- AddTrinket puts the newest trinket in the first slot.
                    for i = LAST_POCKET_SLOT + 1, 1, -1 do
                        if v[Inventory.trinkets][i] ~= 0 then
                            p:AddTrinket(v[Inventory.trinkets][i], false)
                        end
                    end
                    break
                end
            end
            if v[Inventory.smeltedTrinkets] then
                local changed = assert(
                    env.smeltedTrinkets and env.smeltedTrinkets(p, v[Inventory.smeltedTrinkets]),
                    "Cannot restore smelted trinkets"
                )
                if changed ~= 0 then
                    p:AddCacheFlags(env.allCacheFlags)
                    p:EvaluateItems()
                end
            end
            applyResources(p, v)
            local soul = v[Inventory.resources][Resource.soulCharge] - p:GetSoulCharge()
            local blood = v[Inventory.resources][Resource.bloodCharge] - p:GetBloodCharge()
            if soul ~= 0 then
                p:AddSoulCharge(soul)
            end
            if blood ~= 0 then
                p:AddBloodCharge(blood)
            end
            applyHearts(p, v[Inventory.hearts])
            local sub = v[Inventory.subplayer]
            if sub then
                local target = env.subplayer and env.subplayer(p)
                assert(
                    target and target:GetPlayerType() == sub[Subplayer.type],
                    "Cannot restore the other character form's health"
                )
                applyHearts(target, sub[Subplayer.hearts])
            end
            for slot = 0, LAST_POCKET_SLOT do
                if p:GetCard(slot) ~= v[Inventory.cards][slot + 1] then
                    p:SetCard(slot, v[Inventory.cards][slot + 1])
                end
                if
                    v[Inventory.cards][slot + 1] == 0
                    and p:GetPill(slot) ~= v[Inventory.pills][slot + 1]
                then
                    p:SetPill(slot, v[Inventory.pills][slot + 1])
                end
            end
            if v[Inventory.pockets] then
                assert(
                    env.pockets and env.pockets(p, v[Inventory.pockets]),
                    "Cannot restore ordered pocket items"
                )
            end
        end
        local function sameItems(a, b)
            if not a or a[Inventory.type] ~= b[Inventory.type] then
                return false
            end
            local before, after = a[Inventory.items], b[Inventory.items]
            if #before ~= #after then
                return false
            end
            for i, entry in ipairs(after) do
                if
                    before[i][Item.id] ~= entry[Item.id]
                    or before[i][Item.count] ~= entry[Item.count]
                then
                    return false
                end
            end
            for i, trinket in ipairs(b[Inventory.trinkets]) do
                if a[Inventory.trinkets][i] ~= trinket then
                    return false
                end
            end
            return #a[Inventory.trinkets] == #b[Inventory.trinkets]
        end
        local function passiveItems(player, catalog)
            local result, owned = {}, reader(player)
            for _, id in ipairs(catalogItems(catalog, true)) do
                local amount = owned(id)
                if amount > 0 then
                    result[#result + 1] = { id = id, count = amount }
                end
            end
            return result
        end
        return {
            capture = inventory,
            motionHealth = motionHealth,
            apply = applyInventory,
            sameItems = sameItems,
            passiveItems = passiveItems,
        }
    end
end
