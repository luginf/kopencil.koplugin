--[[--
Smart EPUB / Reflow Word Anchoring & Dynamic Scaling for KOPencil (kopencil.koplugin) — Author: yanllsama.

v2.83 Precision v5 Upgrade:
1. Same-line box merging in `getBoxForXPointers`: inline DOM splits (`<i>word</i>,`)
   merge into one exact full-word box, and multi-line wrapped spans merge into clean
   continuous per-line segments (zero broken word dashes!).
2. Underline-biased multi-sample span discovery (`discoverSpanWords`): probes 11 points
   along open horizontal strokes, checking direct word hits first and probing UPWARD
   first in inter-line gaps so underlines never jump to the line below, never grab
   adjacent words before/after spaces, and never fail on slightly slanted underlines.
3. Multi-word enclosure (`kind = "word_span"`): circles/boxes enclosing 2+ words on the
   same line anchor to BOTH leftmost and rightmost words so full-justification changes
   never misalign them.
4. Exact piecewise box-edge coordinate mapping (`mapCoordPiecewise`): maps interior
   coordinates linearly to `[cur_x0..cur_x1]` / `[cur_y0..cur_y1]` and exterior padding
   proportionally by `pad_scale` — zero drift across font size, font family, bold/italic,
   CSS em headings, line spacing, and full justification!
5. Rigid sibling handwriting cohesion: never hijacks highlighters, underlines, or strokes
   directly on another word; shares one rigid group anchor origin for multi-letter
   margin/whitespace notes so letters never collide or split vertically.
6. O(1) page-turn caching (`getLayoutKey` + per-stroke cached page numbers) and full
   EPUB scroll-mode + 3+ page cross-page span support.
7. PDF / fixed-page exact page-unit mapping (`kind = "pdf_page"`).

LuaJIT / Lua 5.1 compatible.
@module kopencil.lib.reflow_anchor
--]]--

local Device = require("device")
local Screen = Device.screen

local floor, abs, min, max, sqrt = math.floor, math.abs, math.min, math.max, math.sqrt

local ReflowAnchor = {}

-- ============================================================================
-- PDF / Fixed-Page (ui.paging) Exact Coordinate Mapping
-- Converts screen pixels <-> true PDF page units so zoom, crop, pan,
-- continuous scroll, and screen rotation keep every stroke 100% locked!
-- ============================================================================
local function pdfScreenToPage(ui, sx, sy)
    local view = ui and ui.view
    if not view then return nil end
    if view.screenToPageTransform then
        local ok, pos = pcall(view.screenToPageTransform, view, { x = sx, y = sy })
        if ok and pos and pos.page and pos.x and pos.y then
            local zoom = (not view.page_scroll and pos.zoom) or (view.state and view.state.zoom) or 1
            if zoom and zoom > 0 then
                return pos.page, pos.x, pos.y, zoom
            end
        end
    end
    -- Fallback for strokes drawn in outer page margins where screenToPageTransform returns nil
    if view.page_scroll and type(view.page_states) == "table" then
        local y_acc = 0
        local gap = (view.page_gap and view.page_gap.height) or 0
        for _, st in ipairs(view.page_states) do
            local va = st.visible_area
            local off = st.offset or { x = 0, y = 0 }
            local z = st.zoom or 1
            if va and z > 0 then
                local band_h = va.h + gap
                if sy >= y_acc and sy <= y_acc + band_h then
                    local px = (sx - off.x + va.x) / z
                    local py = (sy - y_acc - off.y + va.y) / z
                    return st.page, px, py, z
                end
                y_acc = y_acc + band_h
            end
        end
    end
    local st = view.state
    local va = view.visible_area
    if st and st.page and va and st.zoom and st.zoom > 0 then
        local off = st.offset or { x = 0, y = 0 }
        local px = (sx - off.x + va.x) / st.zoom
        local py = (sy - off.y + va.y) / st.zoom
        return st.page, px, py, st.zoom
    end
    return nil
end

local function pdfPageToScreen(ui, page, px, py)
    local view = ui and ui.view
    if not view then return nil end
    if view.page_scroll and type(view.page_states) == "table" then
        local y_acc = 0
        local gap = (view.page_gap and view.page_gap.height) or 0
        for _, st in ipairs(view.page_states) do
            local va = st.visible_area
            local off = st.offset or { x = 0, y = 0 }
            local z = st.zoom or 1
            if va and z > 0 then
                if st.page == page then
                    return off.x + px * z - va.x, y_acc + off.y + py * z - va.y, z
                end
                y_acc = y_acc + va.h + gap
            end
        end
        return nil
    end
    local st = view.state
    local va = view.visible_area
    if not (st and st.page == page and va and st.zoom and st.zoom > 0) then
        return nil
    end
    local off = st.offset or { x = 0, y = 0 }
    return off.x + px * st.zoom - va.x, off.y + py * st.zoom - va.y, st.zoom
end

local function isPdfPageVisible(ui, target_page, current_page)
    if not target_page then return false end
    local view = ui and ui.view
    if view and view.page_scroll and type(view.page_states) == "table" then
        for _, st in ipairs(view.page_states) do
            if st.page == target_page then return true end
        end
        return false
    end
    return target_page == current_page
end

-- ============================================================================
-- Common Helpers
-- ============================================================================
local function isScrollMode(ui)
    if not (ui and ui.rolling) then return false end
    if ui.document and ui.document.view_mode == "scroll" then return true end
    if ui.rolling.view_mode == "scroll" then return true end
    if ui.document and ui.document.configurable and ui.document.configurable.view_mode == 1 then
        return true
    end
    return false
end

local function getFontSize(ui)
    if not ui then return nil end
    if ui.document and ui.document.configurable and type(ui.document.configurable.font_size) == "number"
            and ui.document.configurable.font_size > 0 then
        return ui.document.configurable.font_size
    end
    if ui.font and type(ui.font.font_size) == "number" and ui.font.font_size > 0 then
        return ui.font.font_size
    end
    if ui.doc_settings then
        local copt = ui.doc_settings:readSetting("copt_font_size")
        if type(copt) == "number" and copt > 0 then
            return copt
        end
        local fs = ui.doc_settings:readSetting("font_size")
        if type(fs) == "number" and fs > 0 then
            return fs
        end
    end
    return nil
end

local function computeBbox(points)
    if not points or #points == 0 then return nil end
    local p = points[1]
    local x0, y0, x1, y1 = p.x, p.y, p.x, p.y
    for i = 2, #points do
        p = points[i]
        if p.x < x0 then x0 = p.x end
        if p.y < y0 then y0 = p.y end
        if p.x > x1 then x1 = p.x end
        if p.y > y1 then y1 = p.y end
    end
    return { x0 = x0, y0 = y0, x1 = x1, y1 = y1 }
end

local function normalizeBox(b)
    if not b then return nil end
    local x = b.x or b.x0
    local y = b.y or b.y0
    local w = b.w or (b.x1 and x and (b.x1 - x))
    local h = b.h or (b.y1 and y and (b.y1 - y))
    if not (x and y and w and h) or w <= 0 or h <= 0 then
        return nil
    end
    return { x = x, y = y, w = w, h = h }
end

local function isBoxOnScreen(b, sw, sh)
    if not b then return false end
    if b.y + b.h <= 0 or b.y >= sh then return false end
    if b.x + b.w <= 0 or b.x >= sw then return false end
    return true
end

-- Merge boxes that sit on the SAME visual line into one clean bounding box per line.
-- Fixes both inline DOM fragments (e.g. `<i>word</i>,`) and multi-word wrapped spans!
local function mergeLineBoxes(boxes, sw)
    if not boxes or #boxes <= 1 then return boxes end
    local sorted = {}
    for i = 1, #boxes do sorted[i] = boxes[i] end
    table.sort(sorted, function(a, b)
        local cya = a.y + a.h * 0.5
        local cyb = b.y + b.h * 0.5
        local tol = min(a.h, b.h) * 0.55
        if abs(cya - cyb) <= tol then
            return a.x < b.x
        end
        return cya < cyb
    end)
    local max_gap = max(120, (sw or 1000) * 0.45)
    local merged = {}
    for _, b in ipairs(sorted) do
        local last = merged[#merged]
        if last then
            local cya = last.y + last.h * 0.5
            local cyb = b.y + b.h * 0.5
            local tol = min(last.h, b.h) * 0.55
            local hgap = b.x - (last.x + last.w)
            if abs(cya - cyb) <= tol and hgap <= max_gap then
                local nx0 = min(last.x, b.x)
                local ny0 = min(last.y, b.y)
                local nx1 = max(last.x + last.w, b.x + b.w)
                local ny1 = max(last.y + last.h, b.y + b.h)
                last.x = nx0
                last.y = ny0
                last.w = nx1 - nx0
                last.h = ny1 - ny0
            else
                merged[#merged + 1] = { x = b.x, y = b.y, w = b.w, h = b.h }
            end
        else
            merged[#merged + 1] = { x = b.x, y = b.y, w = b.w, h = b.h }
        end
    end
    return merged
end

-- Query the visible screen box(es) of an XPointer range on the current screen.
-- Automatically merges same-line inline fragments so every line yields one clean box.
local function getBoxForXPointers(doc, xp0, xp1, seg)
    if not (doc and xp0 and xp1 and doc.getScreenBoxesFromPositions) then
        return nil
    end
    local ok, boxes = pcall(doc.getScreenBoxesFromPositions, doc, xp0, xp1, true)
    if not ok or type(boxes) ~= "table" or #boxes == 0 then
        ok, boxes = pcall(doc.getScreenBoxesFromPositions, doc, xp0, xp1, false)
        if not ok or type(boxes) ~= "table" or #boxes == 0 then
            return nil
        end
    end
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    local visible = {}
    for _, raw_b in ipairs(boxes) do
        local nb = normalizeBox(raw_b)
        if nb and isBoxOnScreen(nb, sw, sh) then
            visible[#visible + 1] = nb
        end
    end
    if #visible == 0 then
        return nil
    end
    local merged = mergeLineBoxes(visible, sw)
    local idx = seg or 1
    if idx > #merged then idx = #merged end
    return merged[idx], merged
end

local function distPointToBox(px, py, b)
    local dx = 0
    if px < b.x then dx = b.x - px
    elseif px > b.x + b.w then dx = px - (b.x + b.w) end
    local dy = 0
    if py < b.y then dy = b.y - py
    elseif py > b.y + b.h then dy = py - (b.y + b.h) end
    return sqrt(dx * dx + dy * dy)
end

local function distBboxToBbox(a, b)
    local dx = 0
    if a.x1 < b.x0 then dx = b.x0 - a.x1
    elseif b.x1 < a.x0 then dx = a.x0 - b.x1 end
    local dy = 0
    if a.y1 < b.y0 then dy = b.y0 - a.y1
    elseif b.y1 < a.y0 then dy = a.y0 - b.y1 end
    return sqrt(dx * dx + dy * dy)
end

local function boxOverlapArea(ax0, ay0, ax1, ay1, b)
    local ox = min(ax1, b.x + b.w) - max(ax0, b.x)
    local oy = min(ay1, b.y + b.h) - max(ay0, b.y)
    if ox <= 0 or oy <= 0 then return 0 end
    return ox * oy
end

local function horizOverlap(ax0, ax1, b)
    local ox = min(ax1, b.x + b.w) - max(ax0, b.x)
    return ox > 0 and ox or 0
end

-- Exact C0-continuous piecewise coordinate mapping:
--   - Interior [o0..o1] maps linearly to [c0..c1] (0px drift across font family/justification!)
--   - Exterior (< o0 or > o1) scales proportionally by `pad_scale` (preserves padding & underline gaps!)
local function mapCoordPiecewise(v, o0, o1, c0, c1, pad_scale)
    if v < o0 then
        return c0 + (v - o0) * pad_scale
    elseif v > o1 then
        return c1 + (v - o1) * pad_scale
    else
        local ow = o1 - o0
        if ow <= 0.5 then
            return (c0 + c1) * 0.5
        end
        return c0 + ((v - o0) / ow) * (c1 - c0)
    end
end

-- Query a word at screen coordinates (x, y) using CREngine's getWordFromPosition.
-- Uses `getBoxForXPointers` (with same-line merging) as the authoritative box so
-- capture & resolve coordinates match 1-to-1 with zero offset drift!
local function queryWordAt(doc, x, y, max_dist)
    if not (doc and doc.getWordFromPosition) then return nil end
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    local qx = max(0, min(sw - 1, floor(x + 0.5)))
    local qy = max(0, min(sh - 1, floor(y + 0.5)))
    local ok, w = pcall(doc.getWordFromPosition, doc, { x = qx, y = qy }, true)
    if not ok or type(w) ~= "table" then return nil end
    local xp0 = w.pos0 or w.xp0
    local xp1 = w.pos1 or w.xp1
    if not (xp0 and xp1) then return nil end
    local box, boxes = getBoxForXPointers(doc, xp0, xp1, 1)
    if not box and w.sbox then
        local nb = normalizeBox(w.sbox)
        if nb and isBoxOnScreen(nb, sw, sh) then
            box = nb
        end
    end
    if not box then return nil end
    local seg = 1
    if boxes and #boxes > 1 then
        local best_d = math.huge
        for i, nb in ipairs(boxes) do
            local d = distPointToBox(x, y, nb)
            if d < best_d then
                best_d = d
                box = nb
                seg = i
            end
        end
    end
    local limit = max_dist or 24
    if distPointToBox(x, y, box) > limit then
        return nil
    end
    return { xp0 = xp0, xp1 = xp1, seg = seg, box = box }
end

-- Underline-biased word lookup at a sample point (sx, sy) along an open horizontal stroke:
-- 1. If (sx, sy) is directly INSIDE a word box (highlighter/strikethrough), lock immediately.
-- 2. Otherwise (inter-line gap!), probe UPWARD first so underlines below Line N NEVER jump
--    onto Line N+1 even when closer to Line N+1's top edge!
-- 3. Fall back to downward probe only if no word sits directly above within line gap.
local function queryWordForSpanSample(doc, sx, sy, stroke_x0, stroke_x1)
    -- Step 1: Direct interior hit (highlighter / strikethrough)
    local direct = queryWordAt(doc, sx, sy, 2)
    if direct and direct.box and distPointToBox(sx, sy, direct.box) <= 1.5
            and horizOverlap(stroke_x0, stroke_x1, direct.box) > 0 then
        return direct
    end

    -- Step 2: Upward probes first (human underlines sit BELOW text!)
    local up_offsets = { -4, -8, -12, -16, -22, -28, -36 }
    for _, dy in ipairs(up_offsets) do
        local c = queryWordAt(doc, sx, sy + dy, 6)
        if c and c.box then
            local b = c.box
            -- Accept if word sits above (or spans) sy and overlaps the stroke horizontally
            if (b.y + b.h <= sy + 6) and sx >= b.x - 4 and sx <= b.x + b.w + 4
                    and horizOverlap(stroke_x0, stroke_x1, b) > 0 then
                return c
            end
        end
    end

    -- Step 3: Direct proximity hit if still above stroke center
    if direct and direct.box and (direct.box.y + direct.box.h * 0.5 <= sy + 2)
            and horizOverlap(stroke_x0, stroke_x1, direct.box) > 0 then
        return direct
    end

    -- Step 4: Downward fallback (genuine overline at top of page/paragraph)
    local down_offsets = { 4, 8, 14, 20, 28 }
    for _, dy in ipairs(down_offsets) do
        local c = queryWordAt(doc, sx, sy + dy, 6)
        if c and c.box and sx >= c.box.x - 4 and sx <= c.box.x + c.box.w + 4
                and horizOverlap(stroke_x0, stroke_x1, c.box) > 0 then
            return c
        end
    end

    return nil
end

-- Multi-sample span word discovery: finds the true dominant line and exact leftmost/rightmost
-- covered words for any underline, strikethrough, or highlighter stroke.
local function discoverSpanWords(doc, pts, bbox)
    local n = #pts
    if n < 2 then return nil, nil end

    -- Sample up to 11 evenly-spaced points along the stroke (avoiding extreme 0%/100% tails
    -- that might protrude 2-4px into inter-word spaces, while still checking near-ends).
    local frac_list = { 0.04, 0.12, 0.22, 0.32, 0.42, 0.50, 0.58, 0.68, 0.78, 0.88, 0.96 }
    local seen = {}
    local found = {}

    for _, t in ipairs(frac_list) do
        local idx = max(1, min(n, floor(1 + (n - 1) * t + 0.5)))
        local p = pts[idx]
        if p then
            local c = queryWordForSpanSample(doc, p.x, p.y, bbox.x0, bbox.x1)
            if c and c.box then
                local key = tostring(c.xp0) .. "|" .. tostring(c.seg)
                if not seen[key] then
                    seen[key] = true
                    found[#found + 1] = c
                end
            end
        end
    end

    -- Also check exact midpoint if stroke had very few points (e.g. straightened 2-point line)
    if #found == 0 then
        local p1, p2 = pts[1], pts[n]
        for _, t in ipairs(frac_list) do
            local sx = p1.x + (p2.x - p1.x) * t
            local sy = p1.y + (p2.y - p1.y) * t
            local c = queryWordForSpanSample(doc, sx, sy, bbox.x0, bbox.x1)
            if c and c.box then
                local key = tostring(c.xp0) .. "|" .. tostring(c.seg)
                if not seen[key] then
                    seen[key] = true
                    found[#found + 1] = c
                end
            end
        end
    end

    if #found == 0 then return nil, nil end

    -- Group discovered words by visual line band
    local lines = {}
    local stroke_cy = (bbox.y0 + bbox.y1) * 0.5
    for _, c in ipairs(found) do
        local wcy = c.box.y + c.box.h * 0.5
        local placed = false
        for _, ln in ipairs(lines) do
            if abs(wcy - ln.cy) <= max(ln.h, c.box.h) * 0.65 then
                ln.words[#ln.words + 1] = c
                ln.overlap = ln.overlap + horizOverlap(bbox.x0, bbox.x1, c.box)
                ln.cy = (ln.cy * (#ln.words - 1) + wcy) / #ln.words
                ln.h = max(ln.h, c.box.h)
                placed = true
                break
            end
        end
        if not placed then
            lines[#lines + 1] = {
                cy = wcy,
                h = c.box.h,
                overlap = horizOverlap(bbox.x0, bbox.x1, c.box),
                words = { c },
            }
        end
    end

    -- Pick dominant line (highest horizontal overlap; small tie-break bonus for line ABOVE stroke!)
    local best_line, best_score = nil, -math.huge
    for _, ln in ipairs(lines) do
        local above_bonus = (ln.cy <= stroke_cy + 2) and 12 or 0
        local score = ln.overlap + above_bonus
        if score > best_score then
            best_score = score
            best_line = ln
        end
    end
    if not (best_line and #best_line.words >= 1) then return nil, nil end

    -- Filter out words barely grazed (< 25% of word AND < 8px) so accidental space overshoot never attaches!
    local kept = {}
    for _, c in ipairs(best_line.words) do
        local ov = horizOverlap(bbox.x0, bbox.x1, c.box)
        local min_req = min(8, c.box.w * 0.25)
        if ov >= min_req then
            kept[#kept + 1] = c
        end
    end
    if #kept == 0 then kept = best_line.words end

    -- Pick leftmost and rightmost words on the dominant line
    local w_first, w_last = kept[1], kept[1]
    for i = 2, #kept do
        local c = kept[i]
        if c.box.x < w_first.box.x then w_first = c end
        if (c.box.x + c.box.w) > (w_last.box.x + w_last.box.w) then w_last = c end
    end
    return w_first, w_last
end

-- Find the word (or same-line multi-word enclosure!) that BEST matches a stroke's bounding box.
-- Returns: best_word, multi_left_word, multi_right_word, is_enclosing
local function findBestWordsForBbox(doc, bbox)
    local cx = (bbox.x0 + bbox.x1) * 0.5
    local cy = (bbox.y0 + bbox.y1) * 0.5
    local bw = max(10, bbox.x1 - bbox.x0)
    local bh = max(10, bbox.y1 - bbox.y0)
    local bbox_area = bw * bh

    -- Collect candidates from a 5x3 interior grid
    local xs = { cx, cx - bw * 0.18, cx + bw * 0.18, cx - bw * 0.34, cx + bw * 0.34 }
    local ys = { cy, cy - bh * 0.22, cy + bh * 0.22 }
    local seen = {}
    local candidates = {}
    local best, best_score, best_wcov = nil, -math.huge, 0
    local norm_diag = max(20, max(bw, bh))

    for _, py in ipairs(ys) do
        for _, px in ipairs(xs) do
            local c = queryWordAt(doc, px, py, 16)
            if c and c.box then
                local key = tostring(c.xp0) .. "|" .. tostring(c.seg)
                if not seen[key] then
                    seen[key] = true
                    local ov = boxOverlapArea(bbox.x0, bbox.y0, bbox.x1, bbox.y1, c.box)
                    local w_area = max(1, c.box.w * c.box.h)
                    local word_cov = ov / w_area
                    local bbox_cov = ov / bbox_area
                    local wcx = c.box.x + c.box.w * 0.5
                    local wcy = c.box.y + c.box.h * 0.5
                    local dc = sqrt((wcx - cx) * (wcx - cx) + (wcy - cy) * (wcy - cy))
                    local center_in = (distPointToBox(cx, cy, c.box) == 0) and 2.5 or 0.0
                    local score = word_cov * 3.2 + bbox_cov * 2.0 + center_in - (dc / norm_diag) * 1.8
                    candidates[#candidates + 1] = { w = c, word_cov = word_cov, score = score }
                    if score > best_score then
                        best_score = score
                        best = c
                        best_wcov = word_cov
                    end
                end
            end
        end
    end

    if not best then return nil, nil, nil, false end

    -- Check if the stroke genuinely encloses MULTIPLE words on the SAME line (e.g. circle around "ikinci beyin")
    -- Require BOTH >= 55% area coverage AND each word's center strictly inside the bbox so
    -- normal padding on a single-word circle NEVER accidentally grabs a tiny adjacent word like "ve"!
    local best_cy = best.box.y + best.box.h * 0.5
    local enclosed = {}
    for _, cand in ipairs(candidates) do
        local b = cand.w.box
        local wcx = b.x + b.w * 0.5
        local wcy = b.y + b.h * 0.5
        local center_inside = (wcx >= bbox.x0 + 2 and wcx <= bbox.x1 - 2
            and wcy >= bbox.y0 and wcy <= bbox.y1)
        if center_inside and cand.word_cov >= 0.55 and abs(wcy - best_cy) <= max(best.box.h, b.h) * 0.60 then
            enclosed[#enclosed + 1] = cand.w
        end
    end
    if #enclosed >= 2 then
        local w_left, w_right = enclosed[1], enclosed[1]
        for i = 2, #enclosed do
            if enclosed[i].box.x < w_left.box.x then w_left = enclosed[i] end
            if (enclosed[i].box.x + enclosed[i].box.w) > (w_right.box.x + w_right.box.w) then
                w_right = enclosed[i]
            end
        end
        if w_left.xp0 ~= w_right.xp0 then
            return best, w_left, w_right, true
        end
    end

    -- Single-word fast check: if center is strictly inside a well-covered word, prefer it
    local center_w = queryWordAt(doc, cx, cy, 4)
    if center_w and center_w.box and distPointToBox(cx, cy, center_w.box) <= 2 then
        local ov = boxOverlapArea(bbox.x0, bbox.y0, bbox.x1, bbox.y1, center_w.box)
        local word_cov = ov / max(1, center_w.box.w * center_w.box.h)
        if word_cov >= 0.35 then
            return center_w, nil, nil, true
        end
    end

    return best, nil, nil, (best_wcov >= 0.35)
end

-- Robust 2D neighborhood word search: handles spaces between words and margin notes.
local function findWordNear(doc, x, y, allow_horizontal_scan)
    local w = queryWordAt(doc, x, y, 22)
    if w then return w end

    local ring = {
        { 0, -10 }, { 0, 10 }, { -14, 0 }, { 14, 0 },
        { -14, -10 }, { 14, -10 }, { 0, -22 }, { 0, 22 },
        { -24, -10 }, { 24, -10 }, { 0, -34 }, { 0, 34 },
    }
    for _, off in ipairs(ring) do
        w = queryWordAt(doc, x + off[1], y + off[2], 22)
        if w then return w end
    end

    if allow_horizontal_scan then
        local sw = Screen:getWidth()
        local probes = { sw * 0.25, sw * 0.5, sw * 0.75, sw * 0.35, sw * 0.65, sw * 0.15, sw * 0.85 }
        local best, best_d = nil, math.huge
        for _, px in ipairs(probes) do
            local c = queryWordAt(doc, px, y, 28)
                or queryWordAt(doc, px, y - 16, 28)
                or queryWordAt(doc, px, y + 16, 28)
            if c and c.box then
                local dx = abs((c.box.x + c.box.w * 0.5) - x)
                if dx < best_d then
                    best_d = dx
                    best = c
                end
            end
        end
        return best
    end

    return nil
end

--- Capture a smart anchor for a newly finished stroke on EPUB (rolling) OR PDF (paging).
-- @param ui ReaderUI
-- @param stroke Newly completed stroke table
-- @param prev_stroke Optional previous stroke (used to keep multi-stroke handwriting together)
function ReflowAnchor.capture(ui, stroke, prev_stroke)
    if not (ui and ui.document and stroke and stroke.points and #stroke.points >= 1) then
        return nil
    end

    -- PDF / Fixed-Page (ui.paging): exact page-unit anchor
    if ui.paging then
        local bbox = computeBbox(stroke.points)
        if not bbox then return nil end
        local cx = (bbox.x0 + bbox.x1) * 0.5
        local cy = (bbox.y0 + bbox.y1) * 0.5
        local p_page, px, py, zoom = pdfScreenToPage(ui, cx, cy)
        if not p_page then
            p_page, px, py, zoom = pdfScreenToPage(ui, stroke.points[1].x, stroke.points[1].y)
        end
        if not (p_page and px and py and zoom and zoom > 0) then
            return nil
        end
        return {
            v = 5,
            kind = "pdf_page",
            page = p_page,
            orig_px = px,
            orig_py = py,
            orig_sx = cx,
            orig_sy = cy,
            orig_zoom = zoom,
            orig_rot = Screen:getRotationMode(),
        }
    end

    if not ui.rolling then
        return nil
    end
    local doc = ui.document
    if not (doc.getWordFromPosition and doc.getScreenBoxesFromPositions and doc.getPageFromXPointer) then
        return nil
    end

    local bbox = computeBbox(stroke.points)
    if not bbox then return nil end

    local sw = Screen:getWidth()
    local sh = Screen:getHeight()
    local bw = bbox.x1 - bbox.x0
    local bh = bbox.y1 - bbox.y0
    local cx = (bbox.x0 + bbox.x1) * 0.5
    local cy = (bbox.y0 + bbox.y1) * 0.5
    local font_size = getFontSize(ui)
    local rot = Screen:getRotationMode()

    local p_start = stroke.points[1]
    local p_end = stroke.points[#stroke.points]
    local end_to_end_x = abs(p_end.x - p_start.x)
    local is_highlighter = (stroke.tool == "highlighter" or stroke.tool == "accent")
    local is_open_line = (end_to_end_x >= bw * 0.58)
    local is_flat_horizontal = (bw >= 20) and (is_highlighter or bw >= bh * 1.8)

    -- 0. Rigid multi-stroke handwriting cohesion (ONLY for whitespace/margin notes!):
    -- NEVER hijack highlighters, underlines/spans, or strokes sitting directly on/under a different word!
    if not is_highlighter and not (is_open_line and is_flat_horizontal)
            and prev_stroke and prev_stroke.anchor and prev_stroke.page == stroke.page then
        local pa = prev_stroke.anchor
        local dt = abs((stroke.datetime or 0) - (prev_stroke.datetime or 0))
        if (pa.kind == "margin" or (pa.kind == "word" and not pa.enclosing))
                and pa.xp0 and pa.xp1 and dt <= 4 then
            local pbbox = computeBbox(prev_stroke.points)
            local near_limit = Screen and Screen.scaleBySize and Screen:scaleBySize(64) or 64
            if pbbox and distBboxToBbox(bbox, pbbox) <= near_limit then
                -- Check if the new stroke sits directly on or immediately under a DIFFERENT word
                local direct_c = queryWordAt(doc, cx, cy, 8)
                local direct_s = queryWordAt(doc, p_start.x, p_start.y, 4)
                local hits_different_word = (direct_c and direct_c.xp0 ~= pa.xp0)
                    or (direct_s and direct_s.xp0 ~= pa.xp0)
                if not hits_different_word then
                    local pbox = getBoxForXPointers(doc, pa.xp0, pa.xp1, pa.seg)
                    if pbox then
                        -- Share the EXACT same rigid group origin & `below` as `prev_stroke` so
                        -- multi-letter notes NEVER collide horizontally or split vertically!
                        local margin = pa.margin
                        return {
                            v = 5,
                            kind = margin and "margin" or "word",
                            enclosing = false,
                            xp0 = pa.xp0,
                            xp1 = pa.xp1,
                            seg = pa.seg,
                            orig_x = pbox.x,
                            orig_box_y = pbox.y,
                            orig_y = pa.orig_y or (pa.below and (pbox.y + pbox.h) or pbox.y),
                            orig_cx = pbox.x + pbox.w * 0.5,
                            orig_cy = pbox.y + pbox.h * 0.5,
                            orig_w = pbox.w,
                            orig_h = pbox.h,
                            orig_bbox_x0 = pa.group_origin_x or pa.orig_bbox_x0 or bbox.x0,
                            orig_bbox_x1 = pa.group_origin_x1 or pa.orig_bbox_x1 or bbox.x1,
                            group_origin_x = pa.group_origin_x or pa.orig_bbox_x0 or bbox.x0,
                            group_origin_x1 = pa.group_origin_x1 or pa.orig_bbox_x1 or bbox.x1,
                            below = pa.below,
                            margin = margin,
                            margin_dist = pa.margin_dist,
                            orig_font_size = font_size,
                            orig_rot = rot,
                            orig_sw = sw,
                            orig_sh = sh,
                        }
                    end
                end
            end
        end
    end

    -- 1. Dual-anchor horizontal span (ONLY for open horizontal underlines / strikethroughs / highlighters!)
    if is_open_line and is_flat_horizontal then
        local w0, w1 = discoverSpanWords(doc, stroke.points, bbox)
        if w0 and w1 and w0.box and w1.box then
            local box_y0 = min(w0.box.y, w1.box.y)
            local box_y1 = max(w0.box.y + w0.box.h, w1.box.y + w1.box.h)
            local box_h = max(1, box_y1 - box_y0)
            local not_enclosing_height = (bh <= box_h * 1.05) or is_highlighter
            if not_enclosing_height then
                local ref_x0 = w0.box.x
                local ref_x1 = max(ref_x0 + 1, w1.box.x + w1.box.w)
                local below = (cy > box_y0 + box_h * 0.5)
                local ref_y0 = below and box_y1 or box_y0
                return {
                    v = 5,
                    kind = "span",
                    xp0 = w0.xp0,
                    xp1 = w0.xp1,
                    seg = w0.seg,
                    end_xp0 = w1.xp0,
                    end_xp1 = w1.xp1,
                    end_seg = w1.seg,
                    orig_x = ref_x0,
                    orig_y = ref_y0,
                    orig_w = max(1, ref_x1 - ref_x0),
                    orig_h = box_h,
                    orig_end_x = ref_x1,
                    orig_box_y = box_y0,
                    below = below,
                    orig_cy_rel = (cy - box_y0) / box_h,
                    orig_under_gap = (cy > box_y1) and (cy - box_y1) or nil,
                    orig_font_size = font_size,
                    orig_rot = rot,
                    orig_sw = sw,
                    orig_sh = sh,
                }
            end
        end
    end

    -- 2. General stroke (circle, box, arrow, freehand, multi-word circle, margin note)
    local w, w_left, w_right, is_enclosing = findBestWordsForBbox(doc, bbox)

    -- 2a. Multi-word enclosure (e.g. circle/box wrapping 2+ words on the same line!)
    if w_left and w_right and w_left.box and w_right.box then
        local box_y0 = min(w_left.box.y, w_right.box.y)
        local box_y1 = max(w_left.box.y + w_left.box.h, w_right.box.y + w_right.box.h)
        local box_h = max(1, box_y1 - box_y0)
        local ref_x0 = w_left.box.x
        local ref_x1 = max(ref_x0 + 1, w_right.box.x + w_right.box.w)
        local below = (cy > box_y0 + box_h * 0.5)
        return {
            v = 5,
            kind = "word_span",
            enclosing = true,
            xp0 = w_left.xp0,
            xp1 = w_left.xp1,
            seg = w_left.seg,
            end_xp0 = w_right.xp0,
            end_xp1 = w_right.xp1,
            end_seg = w_right.seg,
            orig_x = ref_x0,
            orig_end_x = ref_x1,
            orig_box_y = box_y0,
            orig_y = below and box_y1 or box_y0,
            orig_cx = (ref_x0 + ref_x1) * 0.5,
            orig_cy = (box_y0 + box_y1) * 0.5,
            orig_w = max(1, ref_x1 - ref_x0),
            orig_h = box_h,
            below = below,
            orig_font_size = font_size,
            orig_rot = rot,
            orig_sw = sw,
            orig_sh = sh,
        }
    end

    if not w then
        w = findWordNear(doc, cx, cy, false)
    end
    if not w then
        local pts = stroke.points
        local sample_idxs = { 1, math.ceil(#pts * 0.5), #pts }
        for _, si in ipairs(sample_idxs) do
            local sp = pts[si]
            if sp then
                w = findWordNear(doc, sp.x, sp.y, false)
                if w then break end
            end
        end
    end
    if not w then
        w = findWordNear(doc, cx, cy, true)
    end
    if not (w and w.box) then
        return nil
    end

    local margin = nil
    local margin_dist = nil
    if bbox.x1 <= w.box.x - 4 and bbox.x1 < sw * 0.28 then
        margin = "left"
        margin_dist = bbox.x0
    elseif bbox.x0 >= w.box.x + w.box.w + 4 and bbox.x0 > sw * 0.72 then
        margin = "right"
        margin_dist = sw - bbox.x1
    end

    local below = (cy > w.box.y + w.box.h * 0.5)
    local ref_y = below and (w.box.y + w.box.h) or w.box.y

    return {
        v = 5,
        kind = margin and "margin" or "word",
        enclosing = (not margin) and (is_enclosing == true) or false,
        xp0 = w.xp0,
        xp1 = w.xp1,
        seg = w.seg,
        orig_x = w.box.x,
        orig_box_y = w.box.y,
        orig_y = ref_y,
        orig_cx = w.box.x + w.box.w * 0.5,
        orig_cy = w.box.y + w.box.h * 0.5,
        orig_w = w.box.w,
        orig_h = w.box.h,
        orig_bbox_x0 = bbox.x0,
        orig_bbox_x1 = bbox.x1,
        group_origin_x = bbox.x0,
        group_origin_x1 = bbox.x1,
        below = below,
        margin = margin,
        margin_dist = margin_dist,
        orig_font_size = font_size,
        orig_rot = rot,
        orig_sw = sw,
        orig_sh = sh,
    }
end

-- ============================================================================
-- Layout Key (page-independent, for O(1) page-number caching) & View Key
-- ============================================================================

--- Layout-only key (excludes current page & scroll offset). Changes ONLY when font size,
-- font family, margins, line spacing, page count, or screen rotation changes.
function ReflowAnchor.getLayoutKey(ui)
    local rot = Screen:getRotationMode()
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    if ui and ui.paging then
        return "pdf|" .. tostring(rot) .. "|" .. tostring(sw) .. "x" .. tostring(sh)
    end
    local fs = getFontSize(ui) or 0
    local doc_hash = ""
    local page_cnt = 0
    if ui and ui.document then
        if ui.document.getDocumentRenderingHash then
            local ok, h = pcall(ui.document.getDocumentRenderingHash, ui.document, true)
            if not ok or h == nil then
                ok, h = pcall(ui.document.getDocumentRenderingHash, ui.document, false)
            end
            if ok and h ~= nil then doc_hash = tostring(h) end
        end
        if ui.document.getPageCount then
            local ok, pc = pcall(ui.document.getPageCount, ui.document)
            if ok and type(pc) == "number" then page_cnt = pc end
        end
    end
    return table.concat({
        doc_hash,
        tostring(page_cnt),
        tostring(fs),
        tostring(rot),
        tostring(sw) .. "x" .. tostring(sh),
    }, "|")
end

--- Authoritative cache key representing the exact current EPUB or PDF viewport & page.
-- Includes scroll offset in EPUB scroll mode so scrolling immediately invalidates cached coords!
function ReflowAnchor.getViewKey(ui, page, layout_key)
    local rot = Screen:getRotationMode()
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    if ui and ui.paging and ui.view then
        local view = ui.view
        local parts = { "pdf", tostring(rot), tostring(sw) .. "x" .. tostring(sh) }
        if view.page_scroll and type(view.page_states) == "table" then
            for _, st in ipairs(view.page_states) do
                local va = st.visible_area or {}
                local off = st.offset or {}
                parts[#parts + 1] = table.concat({
                    st.page or 0,
                    string.format("%.4f", st.zoom or 1),
                    floor(va.x or 0), floor(va.y or 0),
                    floor(off.x or 0), floor(off.y or 0),
                }, ",")
            end
        else
            local st = view.state or {}
            local va = view.visible_area or {}
            local off = st.offset or {}
            parts[#parts + 1] = table.concat({
                st.page or page or 0,
                string.format("%.4f", st.zoom or 1),
                floor(va.x or 0), floor(va.y or 0),
                floor(off.x or 0), floor(off.y or 0),
            }, ",")
        end
        return table.concat(parts, "|")
    end
    local lk = layout_key or ReflowAnchor.getLayoutKey(ui)
    local scroll_sig = ""
    if ui and ui.rolling then
        local pos = ui.rolling.current_pos
        if pos == nil and ui.document and ui.document.getCurrentPos then
            local ok, cp = pcall(ui.document.getCurrentPos, ui.document)
            if ok and cp then pos = cp end
        end
        if pos ~= nil then
            scroll_sig = tostring(floor(tonumber(pos) or 0))
        elseif isScrollMode(ui) and ui.document and ui.document.getXPointer then
            local ok, xp = pcall(ui.document.getXPointer, ui.document)
            if ok and xp then scroll_sig = tostring(xp) end
        end
    end
    return tostring(page) .. "|" .. scroll_sig .. "|" .. lk
end

-- Resolve & cache [p1, p2] page range for an anchored EPUB stroke under `layout_key`.
-- Eliminates C++ getPageFromXPointer calls on every single page turn!
local function getStrokePageRange(ui, stroke, layout_key)
    local a = stroke.anchor
    if not (a and a.xp0 and ui and ui.document and ui.document.getPageFromXPointer) then
        return nil, nil
    end
    if layout_key and stroke._page_cache_key == layout_key and stroke._page_cache_p1 then
        return stroke._page_cache_p1, stroke._page_cache_p2
    end
    local xp_start = ((a.seg or 1) > 1 and a.xp1) and a.xp1 or a.xp0
    local ok1, p1 = pcall(ui.document.getPageFromXPointer, ui.document, xp_start)
    if not (ok1 and type(p1) == "number" and p1 > 0) then
        return nil, nil
    end
    local p2 = p1
    if (a.kind == "span" or a.kind == "word_span") and (a.end_xp1 or a.end_xp0) then
        local xp_end = a.end_xp1 or a.end_xp0
        local ok2, pe = pcall(ui.document.getPageFromXPointer, ui.document, xp_end)
        if ok2 and type(pe) == "number" and pe > 0 then
            p2 = pe
        elseif a.end_xp0 and a.end_xp0 ~= xp_end then
            local ok3, pe0 = pcall(ui.document.getPageFromXPointer, ui.document, a.end_xp0)
            if ok3 and type(pe0) == "number" and pe0 > 0 then
                p2 = pe0
            end
        end
        if p2 < p1 then
            p1, p2 = p2, p1
        end
    end
    if layout_key then
        stroke._page_cache_key = layout_key
        stroke._page_cache_p1 = p1
        stroke._page_cache_p2 = p2
    end
    return p1, p2
end

--- Resolve which page number an anchored stroke currently lives on in the active layout.
function ReflowAnchor.getCurrentPage(ui, stroke, layout_key)
    if not (ui and ui.document and stroke) then
        return stroke and stroke.page
    end
    local a = stroke.anchor
    if a and a.kind == "pdf_page" and a.page then
        return a.page
    end
    if ui.rolling and a and a.xp0 then
        local p1 = getStrokePageRange(ui, stroke, layout_key)
        if p1 then return p1 end
    end
    return stroke.page
end

--- Strict check: does this anchored stroke belong to `page`?
-- Supports 1-page, 2-page, and 3+ page spans as well as EPUB scroll mode!
function ReflowAnchor.isStrokeOnPage(ui, stroke, page, layout_key)
    if not (ui and ui.document and stroke and stroke.anchor) then
        return false
    end
    local a = stroke.anchor
    if a.kind == "pdf_page" then
        return isPdfPageVisible(ui, a.page or stroke.page, page)
    end
    if not (ui.rolling and a.xp0 and ui.document.getPageFromXPointer) then
        return false
    end
    local p1, p2 = getStrokePageRange(ui, stroke, layout_key)
    if not p1 then return false end
    if isScrollMode(ui) then
        -- In EPUB scroll mode, two adjacent pages can be visible on screen simultaneously;
        -- final visibility is gated strictly by `isBoxOnScreen` inside `getBoxForXPointers`.
        return (page >= p1 - 1 and page <= p2 + 1)
    end
    return (page >= p1 and page <= p2)
end

-- ============================================================================
-- Scaling & Resolution
-- ============================================================================
local function clampScale(s)
    if not s or s ~= s then return 1 end
    if s < 0.35 then return 0.35 end
    if s > 3.5 then return 3.5 end
    return s
end

--- Compute proportional scale factor from measured word box height & font size.
-- Prefers measured `cur_box.h / orig_h` when consistent with `cur_fs / orig_font_size`
-- so font-family changes and CSS `em` headings scale accurately!
local function computeScale(a, cur_box, cur_fs)
    local fs_scale = nil
    if a.orig_font_size and cur_fs and a.orig_font_size > 0 and cur_fs > 0 then
        fs_scale = cur_fs / a.orig_font_size
    end
    local h_scale = nil
    if a.orig_h and a.orig_h > 4 and cur_box and cur_box.h and cur_box.h > 4 then
        h_scale = cur_box.h / a.orig_h
    end
    if h_scale and fs_scale then
        local rel_diff = abs(h_scale - fs_scale) / max(0.1, fs_scale)
        if rel_diff <= 0.40 then
            return clampScale(h_scale)
        end
        return clampScale(fs_scale)
    end
    return clampScale(h_scale or fs_scale or 1.0)
end

--- Compute scaled stroke width strictly proportional to text size.
local function computeScaledWidth(orig_width, a, cur_box, cur_fs, fallback_scale)
    local w = orig_width or 3
    local ws = fallback_scale or computeScale(a, cur_box, cur_fs)
    return max(1, floor(w * ws + 0.5))
end

-- Helper to build clean per-line wrapped segments for a multi-line or cross-page span
local function buildWrappedSpanResult(stroke, a, page, multi_boxes, scale, scaled_width)
    if not (multi_boxes and #multi_boxes >= 1) then return nil end
    local is_hl = (stroke.tool == "highlighter" or stroke.tool == "accent")
    local rel_y = a.orig_cy_rel or (a.below and 0.95 or 0.5)
    if is_hl then
        rel_y = max(0.15, min(0.85, rel_y))
    else
        rel_y = max(-0.25, min(1.30, rel_y))
    end
    local segs = {}
    for _, nb in ipairs(multi_boxes) do
        if nb.w > 2 then
            local ly
            if not is_hl and a.orig_under_gap and a.orig_under_gap > 0 then
                ly = floor(nb.y + nb.h + a.orig_under_gap * scale + 0.5)
            else
                ly = floor(nb.y + nb.h * rel_y + 0.5)
            end
            segs[#segs + 1] = {
                { x = floor(nb.x + 0.5), y = ly },
                { x = floor(nb.x + nb.w + 0.5), y = ly },
            }
        end
    end
    if #segs == 0 then return nil end
    return {
        page = page,
        tool = stroke.tool,
        pen_style = stroke.pen_style,
        width = scaled_width,
        color = stroke.color,
        color_name = stroke.color_name,
        alpha = stroke.alpha,
        datetime = stroke.datetime,
        points = segs[1],
        extra_segments = #segs > 1 and segs or nil,
        _source_stroke = stroke,
    }
end

-- Derive original word box [o0_y, o1_y] safely for BOTH v5 and legacy v4 anchors
local function getOrigBoxY(a)
    local oh = (a.orig_h and a.orig_h > 0) and a.orig_h or 1
    if a.orig_box_y ~= nil then
        return a.orig_box_y, a.orig_box_y + oh
    end
    if a.orig_cy ~= nil then
        return a.orig_cy - oh * 0.5, a.orig_cy + oh * 0.5
    end
    if a.orig_y ~= nil then
        if a.below then
            return a.orig_y - oh, a.orig_y
        else
            return a.orig_y, a.orig_y + oh
        end
    end
    return 0, oh
end

--- Resolve a stroke's points and width for the CURRENT EPUB or PDF layout on `page`.
-- @param layout_key Optional precomputed ReflowAnchor.getLayoutKey(ui)
-- @param skip_page_check Optional boolean true when caller already verified isStrokeOnPage
function ReflowAnchor.resolveStroke(ui, stroke, page, view_key, layout_key, skip_page_check)
    if not (ui and ui.document and stroke) then
        return stroke, "native"
    end
    local a = stroke.anchor
    if not a then
        return stroke, "unresolved"
    end

    -- PDF / Fixed-Page (ui.paging) exact coordinate transform
    if a.kind == "pdf_page" and ui.paging then
        local target_page = a.page or stroke.page
        if not skip_page_check and not isPdfPageVisible(ui, target_page, page) then
            return nil, "offpage"
        end
        if stroke._reflow_key == view_key and stroke._reflow_resolved then
            return stroke._reflow_resolved, stroke._reflow_status
        end
        local sx0, sy0, cur_zoom = pdfPageToScreen(ui, target_page, a.orig_px, a.orig_py)
        if not (sx0 and sy0 and cur_zoom and a.orig_zoom and a.orig_zoom > 0) then
            return nil, "offpage"
        end
        local scale = cur_zoom / a.orig_zoom
        local rot_same = (a.orig_rot == nil or a.orig_rot == Screen:getRotationMode())
        if rot_same and abs(sx0 - a.orig_sx) < 1.0 and abs(sy0 - a.orig_sy) < 1.0 and abs(scale - 1.0) < 0.01 then
            stroke._reflow_key = view_key
            stroke._reflow_resolved = stroke
            stroke._reflow_status = "native"
            return stroke, "native"
        end
        local new_pts = {}
        for i, p in ipairs(stroke.points) do
            new_pts[i] = {
                x = floor(sx0 + (p.x - a.orig_sx) * scale + 0.5),
                y = floor(sy0 + (p.y - a.orig_sy) * scale + 0.5),
            }
        end
        local res = {
            page = target_page,
            tool = stroke.tool,
            pen_style = stroke.pen_style,
            width = max(1, floor((stroke.width or 3) * scale + 0.5)),
            color = stroke.color,
            color_name = stroke.color_name,
            alpha = stroke.alpha,
            datetime = stroke.datetime,
            points = new_pts,
            _source_stroke = stroke,
        }
        stroke._reflow_key = view_key
        stroke._reflow_resolved = res
        stroke._reflow_status = "transformed"
        return res, "transformed"
    end

    if not ui.rolling then
        return stroke, "native"
    end
    if not (a.xp0 and a.xp1) then
        return stroke, "unresolved"
    end

    if not skip_page_check and not ReflowAnchor.isStrokeOnPage(ui, stroke, page, layout_key) then
        return nil, "offpage"
    end

    if stroke._reflow_key == view_key and stroke._reflow_resolved then
        return stroke._reflow_resolved, stroke._reflow_status
    end

    local doc = ui.document
    local cur_fs = getFontSize(ui)
    local cur_box = getBoxForXPointers(doc, a.xp0, a.xp1, a.seg)

    -- Cross-page span continuation: start word is on an earlier page, visible portion is on THIS page!
    if not cur_box and a.kind == "span" and (a.end_xp1 or a.end_xp0) then
        local end_xp = a.end_xp1 or a.end_xp0
        local _, multi_boxes = getBoxForXPointers(doc, a.xp0, end_xp, 1)
        if (not multi_boxes or #multi_boxes == 0) and doc.getXPointer then
            -- Fallback if CREngine omitted boxes when xp0 is on a previous page
            local ok_top, page_top_xp = pcall(doc.getXPointer, doc)
            if ok_top and page_top_xp then
                _, multi_boxes = getBoxForXPointers(doc, page_top_xp, end_xp, 1)
            end
        end
        if multi_boxes and #multi_boxes >= 1 then
            local scale = computeScale(a, multi_boxes[1], cur_fs)
            local scaled_width = computeScaledWidth(stroke.width, a, multi_boxes[1], cur_fs, scale)
            local res = buildWrappedSpanResult(stroke, a, page, multi_boxes, scale, scaled_width)
            if res then
                stroke._reflow_key = view_key
                stroke._reflow_resolved = res
                stroke._reflow_status = "transformed"
                return res, "transformed"
            end
        end
        return nil, "offpage"
    end

    if not cur_box then
        return nil, "offpage"
    end

    local scale = computeScale(a, cur_box, cur_fs)
    local o0_y, o1_y = getOrigBoxY(a)

    -- Fast path: identical position, identical dimensions, identical scale & rotation
    local dx_check = abs(cur_box.x - (a.orig_x or cur_box.x))
    local dy_check = abs(cur_box.y - o0_y)
    local dw_check = (a.kind == "span" or a.kind == "word_span") and 0 or abs(cur_box.w - (a.orig_w or cur_box.w))
    local dh_check = abs(cur_box.h - (a.orig_h or cur_box.h))
    local rot_same = (a.orig_rot == nil or a.orig_rot == Screen:getRotationMode())
    if rot_same and dx_check < 1.5 and dy_check < 1.5 and dw_check < 1.5 and dh_check < 1.5 and abs(scale - 1.0) < 0.03 then
        local span_same = true
        if (a.kind == "span" or a.kind == "word_span") and a.end_xp0 and a.end_xp1 then
            local end_box = getBoxForXPointers(doc, a.end_xp0, a.end_xp1, a.end_seg)
            if not end_box then
                span_same = false
            else
                local cur_end_x = end_box.x + end_box.w
                if abs(cur_end_x - (a.orig_end_x or cur_end_x)) >= 1.5 or abs(end_box.y - cur_box.y) > cur_box.h * 0.6 then
                    span_same = false
                end
            end
        end
        if span_same then
            stroke._reflow_key = view_key
            stroke._reflow_resolved = stroke
            stroke._reflow_status = "native"
            return stroke, "native"
        end
    end

    local scaled_width = computeScaledWidth(stroke.width, a, cur_box, cur_fs, scale)

    -- CASE 1: Dual-anchor horizontal span (underline / strikethrough / highlighter)
    if a.kind == "span" and a.end_xp0 and a.end_xp1 then
        local end_box = getBoxForXPointers(doc, a.end_xp0, a.end_xp1, a.end_seg)
        local same_line = end_box
            and abs((end_box.y + end_box.h * 0.5) - (cur_box.y + cur_box.h * 0.5)) <= max(cur_box.h, end_box.h) * 0.75
            and (end_box.x + end_box.w) > cur_box.x + 2
        if same_line then
            local c0_x = cur_box.x
            local c1_x = end_box.x + end_box.w
            local c0_y = min(cur_box.y, end_box.y)
            local c1_y = max(cur_box.y + cur_box.h, end_box.y + end_box.h)
            local o0_x = a.orig_x or c0_x
            local o1_x = a.orig_end_x or (o0_x + max(1, a.orig_w or (c1_x - c0_x)))
            local new_pts = {}
            for i, p in ipairs(stroke.points) do
                new_pts[i] = {
                    x = floor(mapCoordPiecewise(p.x, o0_x, o1_x, c0_x, c1_x, scale) + 0.5),
                    y = floor(mapCoordPiecewise(p.y, o0_y, o1_y, c0_y, c1_y, scale) + 0.5),
                }
            end
            local res = {
                page = page,
                tool = stroke.tool,
                pen_style = stroke.pen_style,
                width = scaled_width,
                color = stroke.color,
                color_name = stroke.color_name,
                alpha = stroke.alpha,
                datetime = stroke.datetime,
                points = new_pts,
                _source_stroke = stroke,
            }
            stroke._reflow_key = view_key
            stroke._reflow_resolved = res
            stroke._reflow_status = "transformed"
            return res, "transformed"
        else
            -- Wrapped onto multiple lines (or across page boundary): draw one continuous line per wrapped line!
            local _, multi_boxes = getBoxForXPointers(doc, a.xp0, a.end_xp1 or a.end_xp0, 1)
            if not multi_boxes or #multi_boxes == 0 then
                multi_boxes = { cur_box }
            end
            local res = buildWrappedSpanResult(stroke, a, page, multi_boxes, scale, scaled_width)
            if res then
                stroke._reflow_key = view_key
                stroke._reflow_resolved = res
                stroke._reflow_status = "transformed"
                return res, "transformed"
            end
        end
    end

    -- CASE 1B: Multi-word enclosure (`word_span`: circle/box wrapping 2+ words on the same line)
    if a.kind == "word_span" and a.end_xp0 and a.end_xp1 then
        local end_box = getBoxForXPointers(doc, a.end_xp0, a.end_xp1, a.end_seg)
        local same_line = end_box
            and abs((end_box.y + end_box.h * 0.5) - (cur_box.y + cur_box.h * 0.5)) <= max(cur_box.h, end_box.h) * 0.75
            and (end_box.x + end_box.w) > cur_box.x + 2
        if same_line then
            local c0_x = cur_box.x
            local c1_x = end_box.x + end_box.w
            local c0_y = min(cur_box.y, end_box.y)
            local c1_y = max(cur_box.y + cur_box.h, end_box.y + end_box.h)
            local o0_x = a.orig_x or c0_x
            local o1_x = a.orig_end_x or (o0_x + max(1, a.orig_w or (c1_x - c0_x)))
            local new_pts = {}
            for i, p in ipairs(stroke.points) do
                new_pts[i] = {
                    x = floor(mapCoordPiecewise(p.x, o0_x, o1_x, c0_x, c1_x, scale) + 0.5),
                    y = floor(mapCoordPiecewise(p.y, o0_y, o1_y, c0_y, c1_y, scale) + 0.5),
                }
            end
            local res = {
                page = page,
                tool = stroke.tool,
                pen_style = stroke.pen_style,
                width = scaled_width,
                color = stroke.color,
                color_name = stroke.color_name,
                alpha = stroke.alpha,
                datetime = stroke.datetime,
                points = new_pts,
                _source_stroke = stroke,
            }
            stroke._reflow_key = view_key
            stroke._reflow_resolved = res
            stroke._reflow_status = "transformed"
            return res, "transformed"
        end
        -- If the 2 words split across lines, fall through to CASE 3 centered on first word
    end

    -- CASE 2: Margin note — tracks word Y center, stays cleanly in its margin as one rigid group
    if a.kind == "margin" and a.margin then
        local sw = Screen:getWidth()
        local m_scale = clampScale(min(scale, 1.25))
        local orig_cx_y = a.orig_cy or ((o0_y + o1_y) * 0.5)
        local cur_cy = cur_box.y + cur_box.h * 0.5
        local new_pts = {}
        if a.margin == "left" then
            local anchor_ox = a.group_origin_x or a.orig_bbox_x0 or a.orig_x
            local target_x0 = a.margin_dist or anchor_ox
            for i, p in ipairs(stroke.points) do
                new_pts[i] = {
                    x = floor(target_x0 + (p.x - anchor_ox) * m_scale + 0.5),
                    y = floor(cur_cy + (p.y - orig_cx_y) * m_scale + 0.5),
                }
            end
        else
            local anchor_ox1 = a.group_origin_x1 or a.orig_bbox_x1 or a.orig_x
            local target_x1 = sw - (a.margin_dist or 12)
            for i, p in ipairs(stroke.points) do
                new_pts[i] = {
                    x = floor(target_x1 + (p.x - anchor_ox1) * m_scale + 0.5),
                    y = floor(cur_cy + (p.y - orig_cx_y) * m_scale + 0.5),
                }
            end
        end
        local res = {
            page = page,
            tool = stroke.tool,
            pen_style = stroke.pen_style,
            width = max(1, floor((stroke.width or 3) * m_scale + 0.5)),
            color = stroke.color,
            color_name = stroke.color_name,
            alpha = stroke.alpha,
            datetime = stroke.datetime,
            points = new_pts,
            _source_stroke = stroke,
        }
        stroke._reflow_key = view_key
        stroke._reflow_resolved = res
        stroke._reflow_status = "transformed"
        return res, "transformed"
    end

    -- CASE 3: Single-word anchored stroke
    -- 3a. Enclosing / covering mark (circle, box, tick/mark directly on word):
    --     Use exact piecewise box-edge mapping so even wide/narrow font family changes
    --     or huge font jumps NEVER clip the letters or drift off-center!
    -- 3b. Freehand note/arrow outside the word box:
    --     Use uniform proportional scaling around word center so handwriting preserves 1:1 aspect ratio!
    local o0_x = a.orig_x or cur_box.x
    local o1_x = o0_x + max(1, a.orig_w or cur_box.w)
    local c0_x, c1_x = cur_box.x, cur_box.x + cur_box.w
    local c0_y, c1_y = cur_box.y, cur_box.y + cur_box.h

    -- Determine whether this stroke encloses/covers the anchor word (handles both v5 and legacy v4 anchors)
    local use_piecewise = (a.enclosing == true)
    if a.enclosing == nil and a.orig_bbox_x0 and a.orig_bbox_x1 then
        local ov_x = min(a.orig_bbox_x1, o1_x) - max(a.orig_bbox_x0, o0_x)
        if ov_x >= max(6, (o1_x - o0_x) * 0.35) then
            use_piecewise = true
        end
    end

    local new_pts = {}
    if use_piecewise then
        for i, p in ipairs(stroke.points) do
            new_pts[i] = {
                x = floor(mapCoordPiecewise(p.x, o0_x, o1_x, c0_x, c1_x, scale) + 0.5),
                y = floor(mapCoordPiecewise(p.y, o0_y, o1_y, c0_y, c1_y, scale) + 0.5),
            }
        end
    else
        local ref_ox = a.orig_cx or ((o0_x + o1_x) * 0.5)
        local ref_oy = a.orig_cy or ((o0_y + o1_y) * 0.5)
        local ref_cx = (c0_x + c1_x) * 0.5
        local ref_cy = (c0_y + c1_y) * 0.5
        for i, p in ipairs(stroke.points) do
            new_pts[i] = {
                x = floor(ref_cx + (p.x - ref_ox) * scale + 0.5),
                y = floor(ref_cy + (p.y - ref_oy) * scale + 0.5),
            }
        end
    end

    local res = {
        page = page,
        tool = stroke.tool,
        pen_style = stroke.pen_style,
        width = scaled_width,
        color = stroke.color,
        color_name = stroke.color_name,
        alpha = stroke.alpha,
        datetime = stroke.datetime,
        points = new_pts,
        _source_stroke = stroke,
    }
    stroke._reflow_key = view_key
    stroke._reflow_resolved = res
    stroke._reflow_status = "transformed"
    return res, "transformed"
end

return ReflowAnchor
