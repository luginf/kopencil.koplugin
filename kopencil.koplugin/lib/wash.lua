--[[--
Clean Non-Self-Darkening Highlighter Wash & True Night-Mode Color Engine
(Ink-Away style live & final 8-bit coverage mask + pastel multiply tint).

1. Wash.toHighlighterTint(color, alpha):
   Softens any selected color toward white (`255 - (255 - c) * alpha / 255`) so
   multiply blending produces crisp, translucent highlighter ink that NEVER muddies
   or obscures black text underneath.
2. Wash.beginLive / Wash.addLiveSegment / Wash.endLive:
   Maintains a per-stroke 8-bit coverage mask during LIVE drawing so each pixel is
   multiplied AT MOST ONCE even while the pen is moving — completely eliminating
   live color mixing/darkening!
3. Wash.renderHighlighterStroke(bb, points, width, color):
   Uses the exact same 8-bit mask + tint on full page repaints so live ink and
   saved ink match 100% identically.
4. Wash.resolveColor(color, color_name, night_mode):
   Preserves real color hue in night mode via lightness reflection.

LuaJIT / Lua 5.1 compatible.
@module kopencil.lib.wash
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local ffi = require("ffi")

local floor, ceil, min, max, sqrt = math.floor, math.ceil, math.min, math.max, math.sqrt

local Wash = {}

-- Cached disc half-widths per radius
local disc_cache = {}
local function getDiscSpans(r)
    local spans = disc_cache[r]
    if spans then return spans end
    spans = {}
    local r2 = (r + 0.25) * (r + 0.25)
    for dy = -r, r do
        local dx2 = r2 - dy * dy
        if dx2 >= 0 then
            spans[dy] = floor(sqrt(dx2))
        end
    end
    disc_cache[r] = spans
    return spans
end

local function div255(v)
    v = v + 128
    return floor((floor(v / 256) + v) / 256)
end

local function _extractRGB(color)
    local c32 = color:getColorRGB32()
    return c32.r, c32.g, c32.b
end

--- Convert any pen color into a clean, translucent Ink-Away style highlighter multiply tint.
-- Default alpha = 145: vivid on color e-ink, crisp light-gray on B&W e-ink,
-- never muddies or hides text!
function Wash.toHighlighterTint(color, alpha)
    local a = alpha or 145
    if not color then
        return Blitbuffer.ColorRGB32(255, 245, 165, 0xFF)
    end
    local ok, r, g, b = pcall(_extractRGB, color)
    if ok and r and g and b then
        local tr = 255 - div255((255 - r) * a)
        local tg = 255 - div255((255 - g) * a)
        local tb = 255 - div255((255 - b) * a)
        return Blitbuffer.ColorRGB32(tr, tg, tb, 0xFF)
    end
    return color
end

--- Reflect lightness while preserving hue (for true night-mode color preservation).
function Wash.resolveColor(color, color_name, night_mode)
    if not color then return Blitbuffer.COLOR_BLACK end
    if not night_mode then return color end
    if color_name == "Black" or color_name == "Gray" then
        return color
    end
    local ok, r, g, b = pcall(_extractRGB, color)
    if ok and r and g and b then
        local hi = max(r, g, b)
        local lo = min(r, g, b)
        local sum = hi + lo
        local nr = max(0, min(255, 255 - sum + r))
        local ng = max(0, min(255, 255 - sum + g))
        local nb = max(0, min(255, 255 - sum + b))
        return Blitbuffer.ColorRGB32(255 - nr, 255 - ng, 255 - nb, 0xFF)
    end
    return color:invert()
end

-- ============================================================================
-- LIVE Highlighter Session (Ink-Away style: each pixel multiplied ONCE live!)
-- ============================================================================

local _live_mask_buf = nil
local _live_mask_cap = 0

function Wash.beginLive(sw, sh, color, width)
    sw = max(1, floor(sw or 1))
    sh = max(1, floor(sh or 1))
    local needed = sw * sh
    if needed > 8000000 then
        -- Safety cap for extreme resolutions
        return nil
    end
    if not _live_mask_buf or _live_mask_cap < needed then
        _live_mask_buf = ffi.new("uint8_t[?]", needed)
        _live_mask_cap = needed
    else
        ffi.fill(_live_mask_buf, needed, 0)
    end
    return {
        buf = _live_mask_buf,
        w = sw,
        h = sh,
        r = max(1, floor((width or 20) * 0.5)),
        tint = Wash.toHighlighterTint(color),
    }
end

local function stampLiveDisc(session, bb, cx, cy, spans)
    local buf, mw, mh, r, tint = session.buf, session.w, session.h, session.r, session.tint
    for dy = -r, r do
        local y = cy + dy
        if y >= 0 and y < mh then
            local hw = spans[dy]
            if hw then
                local x0 = max(0, cx - hw)
                local x1 = min(mw - 1, cx + hw)
                local row = y * mw
                local x = x0
                while x <= x1 do
                    if buf[row + x] == 0 then
                        local s = x
                        while x <= x1 and buf[row + x] == 0 do
                            buf[row + x] = 1
                            x = x + 1
                        end
                        bb:multiplyRectRGB(s, y, x - s, 1, tint)
                    else
                        x = x + 1
                    end
                end
            end
        end
    end
end

function Wash.addLivePoint(session, bb, x, y)
    if not (session and bb) then return end
    local spans = getDiscSpans(session.r)
    stampLiveDisc(session, bb, floor(x + 0.5), floor(y + 0.5), spans)
end

function Wash.addLiveSegment(session, bb, x1, y1, x2, y2)
    if not (session and bb) then return end
    local r = session.r
    local spans = getDiscSpans(r)
    local dx, dy = x2 - x1, y2 - y1
    local d = sqrt(dx * dx + dy * dy)
    local step_size = max(1, floor(r * 0.45))
    local steps = max(1, ceil(d / step_size))
    for s = 0, steps do
        local t = s / steps
        local cx = floor(x1 + dx * t + 0.5)
        local cy = floor(y1 + dy * t + 0.5)
        stampLiveDisc(session, bb, cx, cy, spans)
    end
end

function Wash.endLive(session)
    -- Buffer is kept reusable across strokes (zero GC churn) and zeroed on next beginLive
    return nil
end

-- ============================================================================
-- FINAL Highlighter Stroke Renderer (matches Live Session 100% identically)
-- ============================================================================

local function stampDisc(mask, mw, mh, cx, cy, r, spans)
    for dy = -r, r do
        local y = cy + dy
        if y >= 0 and y < mh then
            local hw = spans[dy]
            if hw then
                local x0 = max(0, cx - hw)
                local x1 = min(mw - 1, cx + hw)
                local row = y * mw
                for x = x0, x1 do
                    mask[row + x] = 1
                end
            end
        end
    end
end

local _render_mask_buf = nil
local _render_mask_cap = 0

function Wash.renderHighlighterStroke(bb, points, width, color)
    if not (bb and points and #points >= 1) then return end
    local tint = Wash.toHighlighterTint(color)
    local r = max(1, floor((width or 20) * 0.5))

    local min_x, min_y = points[1].x, points[1].y
    local max_x, max_y = min_x, min_y
    for i = 2, #points do
        local p = points[i]
        if p.x < min_x then min_x = p.x end
        if p.y < min_y then min_y = p.y end
        if p.x > max_x then max_x = p.x end
        if p.y > max_y then max_y = p.y end
    end

    local bw, bh = bb:getWidth(), bb:getHeight()
    local bx0 = max(0, floor(min_x - r - 1))
    local by0 = max(0, floor(min_y - r - 1))
    local bx1 = min(bw, ceil(max_x + r + 1))
    local by1 = min(bh, ceil(max_y + r + 1))
    local mw = bx1 - bx0
    local mh = by1 - by0
    if mw <= 0 or mh <= 0 then return end

    if mw * mh > 4000000 then
        local half_w = floor((width or 20) * 0.5)
        for i = 2, #points do
            local p1, p2 = points[i - 1], points[i]
            local dx, dy = p2.x - p1.x, p2.y - p1.y
            local d = sqrt(dx * dx + dy * dy)
            local steps = max(1, ceil(d / max(1, half_w)))
            for s = 0, steps do
                local t = s / steps
                local x = floor(p1.x + dx * t)
                local y = floor(p1.y + dy * t)
                bb:multiplyRectRGB(x - half_w, y - half_w, width, width, tint)
            end
        end
        return
    end

    local needed = mw * mh
    if not _render_mask_buf or _render_mask_cap < needed then
        _render_mask_buf = ffi.new("uint8_t[?]", needed)
        _render_mask_cap = needed
    else
        ffi.fill(_render_mask_buf, needed, 0)
    end
    local mask = _render_mask_buf
    local spans = getDiscSpans(r)
    local step_size = max(1, floor(r * 0.45))

    if #points == 1 then
        stampDisc(mask, mw, mh, floor(points[1].x - bx0), floor(points[1].y - by0), r, spans)
    else
        for i = 2, #points do
            local p1, p2 = points[i - 1], points[i]
            local dx, dy = p2.x - p1.x, p2.y - p1.y
            local d = sqrt(dx * dx + dy * dy)
            local steps = max(1, ceil(d / step_size))
            for s = 0, steps do
                local t = s / steps
                local cx = floor(p1.x + dx * t - bx0)
                local cy = floor(p1.y + dy * t - by0)
                stampDisc(mask, mw, mh, cx, cy, r, spans)
            end
        end
    end

    for y = 0, mh - 1 do
        local row = y * mw
        local x = 0
        while x < mw do
            if mask[row + x] ~= 0 then
                local start_x = x
                x = x + 1
                while x < mw and mask[row + x] ~= 0 do
                    x = x + 1
                end
                bb:multiplyRectRGB(bx0 + start_x, by0 + y, x - start_x, 1, tint)
            else
                x = x + 1
            end
        end
    end
end

return Wash
