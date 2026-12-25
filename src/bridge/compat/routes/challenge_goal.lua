-- Authority-only route and reward policy. State lives in the native room and
-- pickup, so checkpoints and hourglass restores carry the same objective.
return function(deps, goal)
    local game, enums = deps.game, deps.enums
    local pickup = enums.pickup
    local goals = {
        lamb = {
            floor = function(level)
                return level:GetStage() == enums.stage.STAGE6
                    and level:GetStageType() == enums.stageType.STAGETYPE_ORIGINAL
            end,
            boss = enums.entity.ENTITY_THE_LAMB,
        },
        blue_baby = {
            floor = function(level)
                return level:GetStage() == enums.stage.STAGE6
                    and level:GetStageType() == enums.stageType.STAGETYPE_WOTL
            end,
            boss = enums.entity.ENTITY_ISAAC,
            variant = 1,
        },
        christmas = {
            floor = function(level)
                return level:GetStage() == enums.stage.STAGE5
                    and level:GetStageType() == enums.stageType.STAGETYPE_WOTL
            end,
            boss = enums.entity.ENTITY_ISAAC,
            variant = 0,
            recipient = 99,
        },
        mom = {
            floor = function(level)
                return level:GetStage() == enums.stage.STAGE3_2
                    or (
                        level:GetStage() == enums.stage.STAGE4_2
                        and level:GetStageType() >= enums.stageType.STAGETYPE_REPENTANCE
                    )
            end,
            boss = enums.entity.ENTITY_MOM,
            spawn = true,
        },
        heart = {
            floor = function(level)
                return level:GetStage() == enums.stage.STAGE4_2
                    and level:GetStageType() < enums.stageType.STAGETYPE_REPENTANCE
            end,
            boss = enums.entity.ENTITY_MOMS_HEART,
            spawn = true,
        },
    }
    goal = assert(goals[goal])
    local function goalRoom()
        local level = game():GetLevel()
        if not goal.floor(level) then
            return false
        end
        local data = level:GetCurrentRoomDesc().Data
        if not data or data.Type ~= enums.room.ROOM_BOSS then
            return false
        end
        for i = 0, data.SpawnCount - 1 do
            local spawn = data.Spawns:Get(i)
            for j = 0, spawn.EntryCount - 1 do
                local entry = spawn.Entries:Get(j)
                if
                    entry.Type == goal.boss and (not goal.variant or entry.Variant == goal.variant)
                then
                    return true
                end
            end
        end
        return false
    end
    local function eligible()
        return not goal.recipient and goalRoom() and game():GetRoom():IsClear()
    end
    local function delivery(npc)
        -- The room can clear with the present still on the floor. Only after
        -- delivery does Isaac count down below zero and finish appearing.
        if
            npc.Type == goal.boss
            and npc.Variant == goal.variant
            and npc.SubType == goal.recipient
            and npc.StateFrame < 0
            and npc:GetSprite():IsFinished("Appear")
            and goalRoom()
        then
            -- Keep the native countdown from ending one peer independently
            -- while the host publishes the reliable challenge completion.
            deps.finish()
            return true
        end
    end
    local function reward(p)
        if
            (p.Variant ~= pickup.PICKUP_BIGCHEST and p.Variant ~= pickup.PICKUP_TROPHY)
            or not eligible()
        then
            return
        end
        if p.Variant == pickup.PICKUP_BIGCHEST then
            p:Morph(enums.entity.ENTITY_PICKUP, pickup.PICKUP_TROPHY, 0, true, true, false)
            p.Wait = 30
        end
        -- A native Void portal can appear after the reward is initialized.
        -- Pickup updates run in this reward's room, including remote rooms and
        -- restored trophies. Keep only the trophy as the endpoint's floor exit.
        local room = game():GetRoom()
        for index = 0, room:GetGridSize() - 1 do
            local grid = room:GetGridEntity(index)
            if
                grid
                and (
                    grid:GetType() == enums.grid.GRID_TRAPDOOR
                    or grid:GetType() == enums.grid.GRID_STAIRS
                )
            then
                room:RemoveGridEntity(index, 0, false)
            end
        end
        for _, entity in ipairs(deps.entities()) do
            if
                entity:Exists()
                and entity.Type == enums.entity.ENTITY_EFFECT
                and entity.Variant == enums.effect.HEAVEN_LIGHT_DOOR
            then
                entity:Remove()
            end
        end
    end
    local function clearAward()
        if not goal.spawn or not goalRoom() then
            return
        end
        for _, entity in ipairs(deps.entities()) do
            if
                entity:Exists()
                and entity.Type == enums.entity.ENTITY_PICKUP
                and entity.Variant == pickup.PICKUP_TROPHY
            then
                return
            end
        end
        local room = game():GetRoom()
        local position = room:FindFreePickupSpawnPosition(room:GetCenterPos(), 0, true)
        local trophy = deps.spawn(
            enums.entity.ENTITY_PICKUP,
            pickup.PICKUP_TROPHY,
            0,
            position,
            deps.zero(),
            nil
        ):ToPickup()
        trophy.Wait = 30
    end
    return {
        clearAward = clearAward,
        preNpcUpdate = goal.recipient and delivery,
        handles = function(p)
            return p.Variant == pickup.PICKUP_TROPHY or p.Variant == pickup.PICKUP_BIGCHEST
        end,
        pickup = reward,
        collide = function(p, player)
            if p.Variant == pickup.PICKUP_TROPHY then
                if
                    eligible()
                    and p.Wait <= 0
                    and not player:IsCoopGhost()
                    and not player:IsDead()
                then
                    assert(deps.finish(), "Challenge completion was rejected")
                end
                -- Never execute native trophy code with an unregistered Challenge ID.
                return true
            end
            if p.Variant ~= pickup.PICKUP_BIGCHEST then
                return
            end
            if goalRoom() then
                reward(p)
                return true
            end
            -- Keep native floor progression, but stop terminal chests before
            -- their collector animation changes the room/session lifecycle.
            if deps.chestEnding() ~= 0 then
                return true
            end
        end,
    }
end
