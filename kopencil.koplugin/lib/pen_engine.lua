--[[--
Expressive High-Performance Pen Engine for KOPencil (kopencil.koplugin) — Author: yanllsama.

Provides 6 distinct pen styles sharing one fast scanline/disc rasterizer so live
drawing, saved page repaints, and live toolbar S-curve previews look identical:
  1. fineliner   - Crisp uniform round nib
  2. ballpoint   - Speed-sensitive width + tapered ends
  3. fountain    - 45-degree expressive nib (thick downstrokes, fine hairlines)
  4. calligraphy - Wide flat angled nib
  5. pencil      - Subtle graphite grain texture
  6. marker      - Clean uniform highlighter (delegates to Wash on full repaint)

Also provides HEX <-> Blitbuffer ColorRGB32 helpers for custom spectrum colors.

LuaJIT / Lua 5.1 compatible.
@module kopencil.lib.pen_engine
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local bit = require("bit")

local floor, ceil, max, min, abs, sqrt = math.floor, math.ceil, math.max, math.min, math.abs, math.sqrt
local sin, cos, atan2, pi = math.sin, math.cos, math.atan2, math.pi
local bxor = bit.bxor

local PenEngine = {}

PenEngine.STYLE_FINELINER   = "fineliner"
PenEngine.STYLE_BALLPOINT   = "ballpoint"
PenEngine.STYLE_FOUNTAIN    = "fountain"
PenEngine.STYLE_CALLIGRAPHY = "calligraphy"
PenEngine.STYLE_PENCIL      = "pencil"
PenEngine.STYLE_MARKER      = "marker"

PenEngine.STYLES_ORDER = {
    { id = "fineliner",   label_key = "Fineliner" },
    { id = "ballpoint",   label_key = "Ballpoint" },
    { id = "fountain",    label_key = "Fountain" },
    { id = "calligraphy", label_key = "Calligraphy" },
    { id = "pencil",      label_key = "Graphite" },
}

local NIB_ANGLE = -pi / 4 -- 45 deg right-handed nib ("/")

-- Cached disc half-widths per integer radius (avoids repeated sqrt in hot loops)
local disc_cache = {}
local function getDiscSpans(r)
    if r <= 0 then return nil end
    local sp = disc_cache[r]
    if sp then return sp end
    sp = {}
    local r2 = (r + 0.35) * (r + 0.35)
    for dy = -r, r do
        local dx2 = r2 - dy * dy
        if dx2 >= 0 then
            sp[dy] = floor(sqrt(dx2))
        end
    end
    disc_cache[r] = sp
    return sp
end

--- Parse "#RRGGBB" into r, g, b (0..255) and a Blitbuffer ColorRGB32.
function PenEngine.hexToColor(hex)
    if type(hex) ~= "string" then return nil end
    local r, g, b = hex:match("^#?(%x%x)(%x%x)(%x%x)$")
    if not r then return nil end
    local rn, gn, bn = tonumber(r, 16), tonumber(g, 16), tonumber(b, 16)
    return Blitbuffer.ColorRGB32(rn, gn, bn, 0xFF), rn, gn, bn
end

function PenEngine.rgbToHex(r, g, b)
    r = max(0, min(255, floor((r or 0) + 0.5)))
    g = max(0, min(255, floor((g or 0) + 0.5)))
    b = max(0, min(255, floor((b or 0) + 0.5)))
    return string.format("#%02X%02X%02X", r, g, b)
end

function PenEngine.colorToRGB(color)
    if not color then return 0, 0, 0 end
    local ok, r, g, b = pcall(function()
        local c32 = color:getColorRGB32()
        return c32.r, c32.g, c32.b
    end)
    if ok and r and g and b then
        return r, g, b
    end
    return 0, 0, 0
end

local function _checkChromaticInner(color)
    local c32 = color:getColorRGB32()
    return (c32.r ~= c32.g) or (c32.g ~= c32.b)
end

-- Zero-allocation chromatic check (avoids per-segment closure + pcall GC churn)
function PenEngine.isChromatic(color)
    if not color then return false end
    local ok, res = pcall(_checkChromaticInner, color)
    return ok and res or false
end

local function isChromaticColor(color)
    return PenEngine.isChromatic(color)
end

local function paintSpan(bb, x, y, w, h, color, chromatic)
    if w <= 0 or h <= 0 then return end
    if chromatic then
        bb:paintRectRGB32(x, y, w, h, color)
    else
        bb:paintRect(x, y, w, h, color)
    end
end

-- Fast rounded disc stamp
local function stampDisc(bb, cx, cy, width, color, chromatic)
    local w = max(1, floor(width + 0.5))
    if w <= 2 then
        paintSpan(bb, floor(cx), floor(cy), w, w, color, chromatic)
        return
    end
    local r = floor(w * 0.5)
    local spans = getDiscSpans(r)
    local icx, icy = floor(cx + 0.5), floor(cy + 0.5)
    for dy = -r, r do
        local hw = spans[dy]
        if hw then
            paintSpan(bb, icx - hw, icy + dy, hw * 2 + 1, 1, color, chromatic)
        end
    end
end

-- Flat angled calligraphy nib stamp (45 deg ribbon)
local function stampCalligraphyNib(bb, cx, cy, width, color, chromatic)
    local half = max(1, floor(width * 0.65))
    local thick = max(1, floor(width * 0.22))
    local icx, icy = floor(cx + 0.5), floor(cy + 0.5)
    for k = -half, half do
        -- Diagonal "/" ribbon: x increases as y decreases
        paintSpan(bb, icx + k, icy - k, thick, thick, color, chromatic)
    end
end

-- Textured graphite pencil stamp (deterministic fine grain, never flickers on repaint)
local function stampGraphite(bb, cx, cy, width, color, chromatic)
    local r = max(1, floor(width * 0.55))
    local icx, icy = floor(cx + 0.5), floor(cy + 0.5)
    local r2 = r * r
    for dy = -r, r do
        for dx = -r, r do
            local d2 = dx * dx + dy * dy
            if d2 <= r2 then
                local px, py = icx + dx, icy + dy
                -- Fast deterministic hash for natural paper grain
                local h = bxor(px * 73856093, py * 19349663)
                local edge_factor = (d2 > r2 * 0.55) and 2 or 3
                if (h % 4) < edge_factor then
                    paintSpan(bb, px, py, 1, 1, color, chromatic)
                end
            end
        end
    end
end

-- Direction-sensitive fountain nib factor (0.28..1.0)
local function fountainFactor(dx, dy)
    if dx == 0 and dy == 0 then return 0.75 end
    return 0.28 + 0.72 * abs(sin(atan2(dy, dx) - NIB_ANGLE))
end

-- Speed-sensitive ballpoint factor (faster strokes slightly thinner, natural feel)
local function ballpointFactor(seg_dist)
    if seg_dist <= 3 then return 1.0 end
    if seg_dist >= 32 then return 0.62 end
    return 1.0 - 0.38 * ((seg_dist - 3) / 29)
end

--- Draw a single segment between (x1, y1) and (x2, y2) in the chosen pen style.
-- Used for BOTH live drawing and full stroke rendering so they match seamlessly!
-- Optional `chromatic` boolean skips per-segment color probing in hot drawing loops.
function PenEngine.drawSegment(bb, x1, y1, x2, y2, width, color, style, taper_mult, chromatic)
    local st = style or PenEngine.STYLE_FINELINER
    if chromatic == nil then
        chromatic = isChromaticColor(color)
    end
    local dx = x2 - x1
    local dy = y2 - y1
    local dist = sqrt(dx * dx + dy * dy)
    local base_w = max(1, (width or 3) * (taper_mult or 1.0))

    if st == PenEngine.STYLE_FOUNTAIN then
        base_w = max(1, base_w * fountainFactor(dx, dy) * 1.15)
    elseif st == PenEngine.STYLE_BALLPOINT then
        base_w = max(1, base_w * ballpointFactor(dist))
    end

    if dist < 1 then
        if st == PenEngine.STYLE_CALLIGRAPHY then
            stampCalligraphyNib(bb, x1, y1, base_w, color, chromatic)
        elseif st == PenEngine.STYLE_PENCIL then
            stampGraphite(bb, x1, y1, base_w, color, chromatic)
        else
            stampDisc(bb, x1, y1, base_w, color, chromatic)
        end
        return
    end

    local step_size
    if st == PenEngine.STYLE_CALLIGRAPHY or st == PenEngine.STYLE_PENCIL then
        step_size = max(1, floor(base_w * 0.28))
    else
        step_size = max(1, floor(base_w * 0.38))
    end
    local steps = ceil(dist / step_size)

    for i = 0, steps do
        local t = i / steps
        local x = x1 + dx * t
        local y = y1 + dy * t
        if st == PenEngine.STYLE_CALLIGRAPHY then
            stampCalligraphyNib(bb, x, y, base_w, color, chromatic)
        elseif st == PenEngine.STYLE_PENCIL then
            stampGraphite(bb, x, y, base_w, color, chromatic)
        else
            stampDisc(bb, x, y, base_w, color, chromatic)
        end
    end
end

--- Render a complete point array in the chosen pen style (with smooth end tapers for ballpoint/fountain).
function PenEngine.renderPoints(bb, pts, width, color, style)
    if not (bb and pts and #pts >= 1) then return end
    local st = style or PenEngine.STYLE_FINELINER
    local chromatic = isChromaticColor(color)
    local n = #pts
    if n == 1 then
        PenEngine.drawSegment(bb, pts[1].x, pts[1].y, pts[1].x, pts[1].y, width, color, st, 1.0, chromatic)
        return
    end
    local use_taper = (st == PenEngine.STYLE_BALLPOINT or st == PenEngine.STYLE_FOUNTAIN)
    local taper_len = min(4, floor(n * 0.2))
    for i = 2, n do
        local mult = 1.0
        if use_taper and taper_len >= 1 then
            if i <= taper_len + 1 then
                mult = 0.55 + 0.45 * ((i - 1) / (taper_len + 1))
            elseif i >= n - taper_len then
                mult = 0.45 + 0.55 * ((n - i + 1) / (taper_len + 1))
            end
        end
        PenEngine.drawSegment(bb, pts[i - 1].x, pts[i - 1].y, pts[i].x, pts[i].y, width, color, st, mult, chromatic)
    end
end

--- Draw a crisp live S-curve preview of any pen style, thickness & color inside rect (x, y, w, h).
function PenEngine.drawPreviewWave(bb, x, y, w, h, style, width, color, is_marker)
    if not (bb and w > 8 and h > 8) then return end
    local pad_x = max(10, floor(w * 0.12))
    local amp = max(4, floor(h * 0.28))
    local cy = y + floor(h * 0.5)
    local steps = 28
    local pts = {}
    for i = 0, steps do
        local u = i / steps
        pts[#pts + 1] = {
            x = x + pad_x + u * (w - pad_x * 2),
            y = cy + sin(u * pi * 2) * amp,
        }
    end
    local preview_w = max(1, min(floor(h * 0.48), width or 3))
    if is_marker or style == PenEngine.STYLE_MARKER then
        local Wash = require("lib/wash")
        Wash.renderHighlighterStroke(bb, pts, max(10, min(floor(h * 0.55), (width or 3) * 3)), color)
    else
        PenEngine.renderPoints(bb, pts, preview_w, color, style)
    end
end

return PenEngine
