local api = assert(IsaacLAN)
local wrapping = _IsaacLanModules["compat/mods/wrapping"]
local definition = {
    id = "isaac-lan.compat.eid-online-plus",
    adapterVersion = 1,
    modName = "EID Online Plus",
    targets = { { workshopId = "3769073098" } },
}
function definition.probe(target)
    local eid = rawget(_G, "EID")
    if eid ~= target.mod then
        return "pending", "exports_not_ready"
    end
    for _, name in ipairs({ "getEntityData", "EntitySanityCheck", "IsGridEntity" }) do
        if type(eid[name]) ~= "function" then
            return "pending", "entry_points_not_ready"
        end
    end
    return "ready"
end
function definition.install(target, api)
    local cleanups = {}
    target.addCleanup(function()
        wrapping.cleanup(cleanups)
    end)
    local lan = api:Attach(target.mod, definition.id)
    cleanups[#cleanups + 1] = function()
        lan:Close()
    end
    wrapping.patch(cleanups, target.mod, "getEntityData", function(original)
        return function(self, entity, key, ...)
            if
                key == "EID_FlipItemID"
                and self.UseNativeFlipState
                and lan:IsActive()
                and self:EntitySanityCheck(entity)
                and not self:IsGridEntity(entity)
                and entity.Type == EntityType.ENTITY_PICKUP
                and entity.Variant == PickupVariant.PICKUP_COLLECTIBLE
            then
                local pickup = entity:ToPickup()
                if pickup and type(pickup.GetFlipCollectible) ~= "function" then
                    local data = pickup:GetData()
                    if type(data) == "table" then
                        return data[key]
                    end
                    return nil
                end
            end
            return original(self, entity, key, ...)
        end
    end)
end
api:RegisterAdapter(definition)
return definition
