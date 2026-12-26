-- Set up a real, affordable soul heart for an injured player. Verify that
-- native shop collision can charge for it only after control is returned.
return function(native, report)
    local transferTick, setupTick = 160, 210
    local price, balance = 3, 12
    local heart, origin, closest, contactAt
    local function moveToShop()
        local rooms = Game():GetLevel():GetRooms()
        for i = 0, rooms.Size - 1 do
            local d = rooms:Get(i)
            if d.Data and d.Data.Type == RoomType.ROOM_SHOP and d.SafeGridIndex >= 0 then
                assert(native.rooms_move(1, d.SafeGridIndex, 0, -1))
                return
            end
        end
        error("Missing Greed shop")
    end
    local function setup(p)
        for _, entity in ipairs(Isaac.GetRoomEntities()) do
            if entity:ToPickup() then
                entity:Remove()
            end
        end
        p:AddHearts(2 - p:GetHearts())
        p:AddCoins(balance - p:GetNumCoins())
        p.Position, p.Velocity = Vector(240, 280), Vector.Zero
        local h = Isaac.Spawn(
            EntityType.ENTITY_PICKUP,
            PickupVariant.PICKUP_HEART,
            HeartSubType.HEART_SOUL,
            Vector(336, 280),
            Vector.Zero,
            nil
        ):ToPickup()
        h.AutoUpdatePrice, h.ShopItemId, h.Price = false, 3, price
        heart = EntityPtr(h)
    end
    return function(t, assisted, released)
        if t == transferTick then
            assert(Game():IsGreedMode())
            moveToShop()
        end
        if t < setupTick then
            return false
        end
        local purchased = false
        assert(native.rooms_with_player(1, function()
            local p = Isaac.GetPlayer(assert(native.rooms_heads()["1"]))
            assert(Game():GetRoom():GetType() == RoomType.ROOM_SHOP, "Left the shop")
            if t == setupTick then
                setup(p)
            end
            if contactAt then
                if t - contactAt >= 10 then
                    assert(p:GetNumCoins() == balance - price, "Control purchase failed")
                    report("SHOP_POSITIVE_CONTROL after=" .. p:GetNumCoins())
                    purchased = true
                end
            elseif assisted > 0 then
                local h = assert(heart.Ref, "Paid heart was consumed"):ToPickup()
                assert(h and h:Exists() and h.Price == price and h.Wait <= 0)
                assert(p:CanPickRedHearts() and p:CanPickSoulHearts())
                assert(p:GetNumCoins() == balance, "Stand-in spent coins")
                origin = origin or p.Position
                closest = math.min(closest or math.huge, p.Position:Distance(h.Position))
                assert(
                    p.Position:Distance(origin) < 10 and closest > 70,
                    "Stand-in approached shop heart"
                )
                if released > 0 then
                    assert(assisted >= 12, "Insufficient time to approach the heart")
                    report(
                        ("SHOP_STANDIN frames=%d nearest=%.1f before=%d after=%d"):format(
                            assisted,
                            closest,
                            balance,
                            p:GetNumCoins()
                        )
                    )
                    p.Position, p.Velocity = h.Position, Vector.Zero
                    contactAt = t
                end
            end
        end))
        return purchased
    end
end
