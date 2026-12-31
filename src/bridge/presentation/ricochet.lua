-- Only predict one unambiguous outer wall. Capture runs halfway through
-- the native movement step. Check collision from the preceding tick edge,
-- then place the turnaround back on the capture timeline. The tangent
-- advances one extra step in the first reflected sample.
return function(vector, collision)
    local function crossing(position, step, low, high, radius)
        if step > 0 then
            return math.floor((high - position - radius) / step) + 1
        elseif step < 0 then
            return math.floor((low - position + radius) / step) + 1
        end
        return math.huge
    end
    return function(room, x, y, vx, vy, radius, rate, limit)
        local a, b = room:GetTopLeftPos(), room:GetBottomRightPos()
        local dx, dy = vx / rate, vy / rate
        x, y = x - dx / 2, y - dy / 2
        local tx = crossing(x, dx, a.X, b.X, radius)
        local ty = crossing(y, dy, a.Y, b.Y, radius)
        local first = math.min(tx, ty)
        if first < 1 or first > rate * limit or math.max(tx, ty) <= rate * limit then
            return
        end
        local horizontal = tx < ty
        for i = 1, first do
            local px, py = x + dx * i, y + dy * i
            if i == first then
                if horizontal then
                    px = px + (dx > 0 and radius or -radius)
                else
                    py = py + (dy > 0 and radius or -radius)
                end
            end
            local cell = room:GetGridCollisionAtPos(vector(px, py))
            if i == first then
                if cell == collision.COLLISION_WALL then
                    return { at = (i - 1) / rate, horizontal = horizontal }
                end
            elseif cell ~= collision.COLLISION_NONE and cell ~= collision.COLLISION_PIT then
                return
            end
        end
    end
end
