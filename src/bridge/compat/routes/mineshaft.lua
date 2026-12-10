-- A split party can enter an escape room while its original Shadow is still
-- chasing the people behind. Room entry runs after the native follower transfer.
return function(game, door, entities, spawn, shadowType, escapeFlag, vector)
    local level = game:GetLevel()
    if not level:GetStateFlag(escapeFlag) then
        return
    end
    local current = level:GetCurrentRoomDesc()
    if current.SafeGridIndex < 0 then
        return
    end
    local shaft = level:GetRoomByIdx(current.SafeGridIndex, 1)
    if not shaft or not shaft.Data or shaft.ListIndex ~= current.ListIndex then
        return
    end
    for _, entity in ipairs(entities()) do
        if entity.Type == shadowType and entity:Exists() and not entity:IsDead() then
            return
        end
    end
    local room = game:GetRoom()
    local entrance = door >= 0 and room:GetDoorSlotPosition(door) or room:GetTopLeftPos()
    spawn(shadowType, 0, 0, entrance, vector.Zero, nil)
end
