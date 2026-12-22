--[[--
Hold-to-Straighten Shape & Line Recognizer for KOPencil (kopencil.koplugin) — Author: yanllsama.
Inspired by ink-away's hold-to-straighten workflow, adapted cleanly for Pencil's
`{ {x=..., y=...}, ... }` stroke point format.

Recognizes:
  - Straight lines (snaps to exact horizontal/vertical within ~8 degrees)
  - Closed rectangles (axis-aligned)
  - Closed ellipses / circles
  - Closed triangles
Leaves normal handwriting, curves, and scribbles untouched (returns nil).

LuaJIT / Lua 5.1 compatible.
@module kopencil.lib.recognize
--]]--

local sqrt, abs, min, max, floor = math.sqrt, math.abs, math.min, math.max, math.floor
local cos, sin, pi = math.cos, math.sin, math.pi

local Recognize = {}

local function dist(ax, ay, bx, by)
    local dx, dy = bx - ax, by - ay
    return sqrt(dx * dx + dy * dy)
end

local function pathLength(pts)
    local L = 0
    for i = 2, #pts do
        L = L + dist(pts[i - 1].x, pts[i - 1].y, pts[i].x, pts[i].y)
    end
    return L
end

local function maxPerpDist(pts, ax, ay, bx, by)
    local vx, vy = bx - ax, by - ay
    local len = sqrt(vx * vx + vy * vy)
    if len < 1e-6 then return 0 end
    local inv = 1 / len
    local m = 0
    for i = 1, #pts do
        local d = abs((pts[i].y - ay) * vx - (pts[i].x - ax) * vy) * inv
        if d > m then m = d end
    end
    return m
end

local function bounds(pts)
    local x0, y0, x1, y1 = pts[1].x, pts[1].y, pts[1].x, pts[1].y
    for i = 2, #pts do
        local p = pts[i]
        if p.x < x0 then x0 = p.x end
        if p.y < y0 then y0 = p.y end
        if p.x > x1 then x1 = p.x end
        if p.y > y1 then y1 = p.y end
    end
    return x0, y0, x1, y1
end

local function snapLineEnds(x0, y0, x1, y1)
    local adx, ady = abs(x1 - x0), abs(y1 - y0)
    -- Snap within ~12 degrees (tan(12 deg) ~= 0.21) for crisp horizontal/vertical lines & highlights
    if ady <= 0.21 * adx then
        local my = floor((y0 + y1) * 0.5 + 0.5)
        y0, y1 = my, my
    elseif adx <= 0.21 * ady then
        local mx = floor((x0 + x1) * 0.5 + 0.5)
        x0, x1 = mx, mx
    end
    return floor(x0 + 0.5), floor(y0 + 0.5), floor(x1 + 0.5), floor(y1 + 0.5)
end

-- Build clean line points (densified slightly for eraser hit-testing)
local function makeLinePoints(x0, y0, x1, y1)
    local d = dist(x0, y0, x1, y1)
    local steps = max(2, floor(d / 16))
    local out = {}
    for i = 0, steps do
        local t = i / steps
        out[#out + 1] = {
            x = floor(x0 + (x1 - x0) * t + 0.5),
            y = floor(y0 + (y1 - y0) * t + 0.5),
        }
    end
    return out
end

-- Build clean rectangle or square points (snaps near-squares to exact squares!)
local function makeRectPoints(x0, y0, x1, y1)
    local bw, bh = x1 - x0, y1 - y0
    if abs(bw - bh) <= max(bw, bh) * 0.18 then
        local side = floor((bw + bh) * 0.5 + 0.5)
        local cx = (x0 + x1) * 0.5
        local cy = (y0 + y1) * 0.5
        x0 = floor(cx - side * 0.5 + 0.5)
        y0 = floor(cy - side * 0.5 + 0.5)
        x1 = x0 + side
        y1 = y0 + side
    end
    local out = {}
    local corners = {
        { x = x0, y = y0 },
        { x = x1, y = y0 },
        { x = x1, y = y1 },
        { x = x0, y = y1 },
        { x = x0, y = y0 },
    }
    for c = 1, 4 do
        local seg = makeLinePoints(corners[c].x, corners[c].y, corners[c + 1].x, corners[c + 1].y)
        for i = (c == 1 and 1 or 2), #seg do
            out[#out + 1] = seg[i]
        end
    end
    return out
end

-- Build clean closed triangle points
local function makeTrianglePoints(v1, v2, v3)
    local out = {}
    local verts = { v1, v2, v3, v1 }
    for c = 1, 3 do
        local seg = makeLinePoints(verts[c].x, verts[c].y, verts[c + 1].x, verts[c + 1].y)
        for i = (c == 1 and 1 or 2), #seg do
            out[#out + 1] = seg[i]
        end
    end
    return out
end

-- Distance from point (px, py) to segment (ax, ay)-(bx, by)
local function distPointToSeg(px, py, ax, ay, bx, by)
    local vx, vy = bx - ax, by - ay
    local l2 = vx * vx + vy * vy
    if l2 <= 1e-6 then return dist(px, py, ax, ay) end
    local t = ((px - ax) * vx + (py - ay) * vy) / l2
    if t < 0 then t = 0 elseif t > 1 then t = 1 end
    return dist(px, py, ax + vx * t, ay + vy * t)
end

-- Build clean ellipse / circle points
local function makeEllipsePoints(cx, cy, rx, ry)
    -- If almost circular, snap to exact circle
    if abs(rx - ry) <= max(rx, ry) * 0.18 then
        local r = (rx + ry) * 0.5
        rx, ry = r, r
    end
    local steps = max(28, min(72, floor((rx + ry) * 0.6)))
    local out = {}
    for i = 0, steps do
        local a = (i / steps) * 2 * pi
        out[#out + 1] = {
            x = floor(cx + rx * cos(a) + 0.5),
            y = floor(cy + ry * sin(a) + 0.5),
        }
    end
    return out
end

-- Distance from point (px, py) to nearest edge of rectangle [x0, y0, x1, y1]
local function distToRectEdge(px, py, x0, y0, x1, y1)
    local dx = min(abs(px - x0), abs(px - x1))
    local dy = min(abs(py - y0), abs(py - y1))
    return min(dx, dy)
end

--- Detect whether a stroke should be straightened into a clean line, rectangle, or ellipse.
-- @param pts array of {x=..., y=...}
-- @return new_pts, shape_kind  (or nil if it looks like freehand writing/scribble)
function Recognize.detect(pts)
    if not pts or #pts < 4 then return nil end

    local L = pathLength(pts)
    if L < 24 then return nil end

    local p0 = pts[1]
    local p1 = pts[#pts]
    local chord = dist(p0.x, p0.y, p1.x, p1.y)
    local x0, y0, x1, y1 = bounds(pts)
    local bw, bh = x1 - x0, y1 - y0
    local diag = sqrt(bw * bw + bh * bh)
    if diag < 20 then return nil end

    -- 1. STRAIGHT LINE check
    -- Chord is close to total length and perpendicular deviation is small.
    if chord >= 24 and chord >= L * 0.86 then
        local dev = maxPerpDist(pts, p0.x, p0.y, p1.x, p1.y)
        local tol = max(10, chord * 0.08)
        if dev <= tol then
            local sx0, sy0, sx1, sy1 = snapLineEnds(p0.x, p0.y, p1.x, p1.y)
            return makeLinePoints(sx0, sy0, sx1, sy1), "line"
        end
    end

    -- 2. CLOSED SHAPE checks (start and end meet within 36% of diagonal — natural hand tolerance!)
    local closed_gap = max(36, diag * 0.36)
    if chord <= closed_gap and bw >= 22 and bh >= 22 and L >= 2 * (bw + bh) * 0.58 then
        local cx = (x0 + x1) * 0.5
        local cy = (y0 + y1) * 0.5
        local rx = bw * 0.5
        local ry = bh * 0.5

        -- 2a. ELLIPSE / CIRCLE check: measure normalized radial error
        local rad_err_sum = 0
        local rad_err_max = 0
        for i = 1, #pts do
            local nx = (pts[i].x - cx) / max(1, rx)
            local ny = (pts[i].y - cy) / max(1, ry)
            local r = sqrt(nx * nx + ny * ny)
            local err = abs(r - 1.0)
            rad_err_sum = rad_err_sum + err
            if err > rad_err_max then rad_err_max = err end
        end
        local mean_rad_err = rad_err_sum / #pts

        -- 2b. RECTANGLE / SQUARE check: measure average distance to bounding box edges
        local rect_err_sum = 0
        for i = 1, #pts do
            rect_err_sum = rect_err_sum + distToRectEdge(pts[i].x, pts[i].y, x0, y0, x1, y1)
        end
        local mean_rect_err = (rect_err_sum / #pts) / max(1, min(bw, bh))

        -- 2c. TRIANGLE check: find 3 extreme vertices (v1 farthest from center, v2 farthest from v1, v3 farthest from v1-v2)
        local v1, d1 = pts[1], -1
        for i = 1, #pts do
            local d = dist(pts[i].x, pts[i].y, cx, cy)
            if d > d1 then d1 = d; v1 = pts[i] end
        end
        local v2, d2 = pts[1], -1
        for i = 1, #pts do
            local d = dist(pts[i].x, pts[i].y, v1.x, v1.y)
            if d > d2 then d2 = d; v2 = pts[i] end
        end
        local v3, d3 = pts[1], -1
        for i = 1, #pts do
            local d = distPointToSeg(pts[i].x, pts[i].y, v1.x, v1.y, v2.x, v2.y)
            if d > d3 then d3 = d; v3 = pts[i] end
        end
        local tri_err = math.huge
        if d2 >= diag * 0.45 and d3 >= min(bw, bh) * 0.35 then
            local tsum = 0
            for i = 1, #pts do
                local p = pts[i]
                local e1 = distPointToSeg(p.x, p.y, v1.x, v1.y, v2.x, v2.y)
                local e2 = distPointToSeg(p.x, p.y, v2.x, v2.y, v3.x, v3.y)
                local e3 = distPointToSeg(p.x, p.y, v3.x, v3.y, v1.x, v1.y)
                tsum = tsum + min(e1, min(e2, e3))
            end
            tri_err = (tsum / #pts) / max(1, min(bw, bh))
        end

        if tri_err < 0.11 and tri_err < mean_rect_err * 0.85 and tri_err < mean_rad_err * 0.85 then
            return makeTrianglePoints(
                { x = floor(v1.x + 0.5), y = floor(v1.y + 0.5) },
                { x = floor(v2.x + 0.5), y = floor(v2.y + 0.5) },
                { x = floor(v3.x + 0.5), y = floor(v3.y + 0.5) }
            ), "triangle"
        end
        if mean_rad_err < 0.22 and rad_err_max < 0.48 and mean_rad_err < mean_rect_err * 1.15 then
            return makeEllipsePoints(cx, cy, rx, ry), "ellipse"
        end
        if mean_rect_err < 0.16 then
            return makeRectPoints(floor(x0 + 0.5), floor(y0 + 0.5), floor(x1 + 0.5), floor(y1 + 0.5)), "rect"
        end
    end

    return nil
end

return Recognize
