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
-- v2.87: two-phase (strict sort -> line clustering -> per-line x merge). The old tolerance
-- comparator was non-transitive, which could interleave lines and split ONE visual line
-- into several pieces (= broken underlines & extra circle pieces).
local function mergeLineBoxes(boxes, sw)
    if not boxes or #boxes <= 1 then return boxes end
    local sorted = {}
    for i = 1, #boxes do sorted[i] = boxes[i] end
    table.sort(sorted, function(a, b)
        local cya = a.y + a.h * 0.5
        local cyb = b.y + b.h * 0.5
        if cya ~= cyb then return cya < cyb end
        return a.x < b.x
    end)
    -- Phase 1: cluster into visual lines (anchored on the line's FIRST box => stable bands)
    local lines = {}
    local cur = nil
    for _, b in ipairs(sorted) do
        local cyb = b.y + b.h * 0.5
        if cur and abs(cyb - cur.cy) <= min(cur.h, b.h) * 0.55 then
            cur.items[#cur.items + 1] = b
        else
            cur = { cy = cyb, h = b.h, items = { b } }
            lines[#lines + 1] = cur
        end
    end
    -- Phase 2: inside each line, sort by x and merge neighbours
    local max_gap = max(120, (sw or 1000) * 0.45)
    local merged = {}
    for _, ln in ipairs(lines) do
        table.sort(ln.items, function(a, b) return a.x < b.x end)
        local last = nil
        for _, b in ipairs(ln.items) do
            if last and (b.x - (last.x + last.w)) <= max_gap then
                local nx0 = min(last.x, b.x)
                local ny0 = min(last.y, b.y)
                local nx1 = max(last.x + last.w, b.x + b.w)
                local ny1 = max(last.y + last.h, b.y + b.h)
                last.x, last.y, last.w, last.h = nx0, ny0, nx1 - nx0, ny1 - ny0
            else
                last = { x = b.x, y = b.y, w = b.w, h = b.h }
                merged[#merged + 1] = last
            end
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
local function queryWordForSpanSample(doc, sx, sy, stroke_x0, stroke_x1, is_hl)
    -- Step 1: Direct interior hit (highlighter / strikethrough)
    -- Real Kobo data: CREngine line boxes touch with 0px gap, so a pen underline drawn 2px
    -- below Line N lands inside the TOP 22% of Line N+1's box. For non-highlighters in that
    -- top band, probe UPWARD first so underlines never lock onto the line below as below=false!
    local direct = queryWordAt(doc, sx, sy, 2)
    if direct and direct.box and distPointToBox(sx, sy, direct.box) <= 1.5
            and horizOverlap(stroke_x0, stroke_x1, direct.box) > 0 then
        local in_top_edge = (not is_hl) and ((sy - direct.box.y) < direct.box.h * 0.22)
        if not in_top_edge then
            return direct
        end
    end

    -- Step 2: Upward probes first (human underlines sit BELOW text!)
    -- Use max_dist=14 so wide justified inter-word spaces NEVER fall through to the line below!
    local up_offsets = { -4, -8, -12, -16, -22, -28, -36, -44 }
    for _, dy in ipairs(up_offsets) do
        local c = queryWordAt(doc, sx, sy + dy, 14)
        if c and c.box then
            local b = c.box
            -- Accept if word sits above (or spans) sy and overlaps the stroke horizontally
            if (b.y + b.h <= sy + 8) and sx >= b.x - 10 and sx <= b.x + b.w + 10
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

-- Multi-sample span word discovery: finds the true dominant line and exact leftmost,
-- midpoint, and rightmost covered words for any short or full-line underline/highlighter.
local function discoverSpanWords(doc, pts, bbox, is_hl)
    local n = #pts
    if n < 2 then return nil, nil, nil end

    -- Dynamic dense sampling (~every 22px, 11..44 samples) so long 900px underlines
    -- NEVER skip short 2-letter words at the start, middle, or end!
    local bw = max(1, bbox.x1 - bbox.x0)
    local sample_count = max(11, min(44, floor(bw / 22) + 2))
    local seen = {}
    local found = {}

    for si = 0, sample_count - 1 do
        local t = 0.02 + 0.96 * (si / max(1, sample_count - 1))
        local idx = max(1, min(n, floor(1 + (n - 1) * t + 0.5)))
        local p = pts[idx]
        if p then
            local c = queryWordForSpanSample(doc, p.x, p.y, bbox.x0, bbox.x1, is_hl)
            if c and c.box then
                local key = tostring(c.xp0) .. "|" .. tostring(c.seg)
                if not seen[key] then
                    seen[key] = true
                    found[#found + 1] = c
                end
            end
        end
    end

    -- Also interpolate along chord if stroke had very few points (e.g. straightened 2-point line)
    if #found == 0 or n <= 4 then
        local p1, p2 = pts[1], pts[n]
        for si = 0, sample_count - 1 do
            local t = 0.02 + 0.96 * (si / max(1, sample_count - 1))
            local sx = p1.x + (p2.x - p1.x) * t
            local sy = p1.y + (p2.y - p1.y) * t
            local c = queryWordForSpanSample(doc, sx, sy, bbox.x0, bbox.x1, is_hl)
            if c and c.box then
                local key = tostring(c.xp0) .. "|" .. tostring(c.seg)
                if not seen[key] then
                    seen[key] = true
                    found[#found + 1] = c
                end
            end
        end
    end

    if #found == 0 then return nil, nil, nil end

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
        local above_bonus = (ln.cy <= stroke_cy + 2) and 14 or 0
        local score = ln.overlap + above_bonus
        if score > best_score then
            best_score = score
            best_line = ln
        end
    end
    if not (best_line and #best_line.words >= 1) then return nil, nil, nil end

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

    -- v2.87 edge probes: short words at the very START/END of the stroke ("ve", "da", "bu")
    -- can fall between the sampling points. Probe both stroke ends on the dominant line so the
    -- underline is anchored to the REAL last word, never to empty space.
    local kseen = {}
    for _, c in ipairs(kept) do kseen[tostring(c.xp0)] = true end
    for _, ex in ipairs({ bbox.x0 + 3, bbox.x1 - 3 }) do
        local c = queryWordAt(doc, ex, best_line.cy, 3)
        if c and c.box and not kseen[tostring(c.xp0)]
                and abs((c.box.y + c.box.h * 0.5) - best_line.cy) <= best_line.h * 0.5 then
            local ov = horizOverlap(bbox.x0, bbox.x1, c.box)
            if ov >= min(8, c.box.w * 0.25) then
                kseen[tostring(c.xp0)] = true
                kept[#kept + 1] = c
            end
        end
    end

    -- Sort kept words left-to-right so we get exact leftmost, midpoint checkpoint, and rightmost!
    table.sort(kept, function(a, b) return a.box.x < b.box.x end)
    local w_first = kept[1]
    local w_last = kept[#kept]
    local w_mid = (#kept >= 3) and kept[floor((#kept + 1) * 0.5)] or nil
    return w_first, w_last, w_mid
end

-- Find the word (or same-line multi-word enclosure!) that BEST matches a stroke's bounding box.
-- Returns: best_word, multi_left_word, multi_right_word, is_enclosing
local function findBestWordsForBbox(doc, bbox)
    local cx = (bbox.x0 + bbox.x1) * 0.5
    local cy = (bbox.y0 + bbox.y1) * 0.5
    local bw = max(10, bbox.x1 - bbox.x0)
    local bh = max(10, bbox.y1 - bbox.y0)
    local bbox_area = bw * bh

    -- Collect candidates from a dynamic dense interior grid (9..32 cols x 3 rows)
    -- so wide 5-6 word circles/boxes NEVER skip a short word in the middle or edges!
    local col_n = max(9, min(32, floor(bw / 24) + 2))
    local xs = {}
    for ci = 0, col_n - 1 do
        local frac = 0.06 + 0.88 * (ci / max(1, col_n - 1))
        xs[#xs + 1] = bbox.x0 + bw * frac
    end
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
        if center_inside and cand.word_cov >= 0.45 and abs(wcy - best_cy) <= max(best.box.h, b.h) * 0.65 then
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
    local end_to_end_y = abs(p_end.y - p_start.y)
    local chord = sqrt(end_to_end_x * end_to_end_x + end_to_end_y * end_to_end_y)
    local path_len = 0
    for i = 2, #stroke.points do
        local dxp = stroke.points[i].x - stroke.points[i - 1].x
        local dyp = stroke.points[i].y - stroke.points[i - 1].y
        path_len = path_len + sqrt(dxp * dxp + dyp * dyp)
    end
    local is_highlighter = (stroke.tool == "highlighter" or stroke.tool == "accent")
    local is_open_line = (end_to_end_x >= bw * 0.58) and (path_len <= 1 or chord >= path_len * 0.70)
    local is_flat_horizontal = (bw >= 20) and (is_highlighter or bw >= bh * 2.6)

    -- 0. Rigid multi-stroke handwriting cohesion (ONLY for whitespace/margin notes!):
    -- NEVER hijack highlighters, underlines/spans, or strokes sitting directly on/under a different word!
    if not is_highlighter and not (is_open_line and is_flat_horizontal)
            and prev_stroke and prev_stroke.anchor and prev_stroke.page == stroke.page then
        local pa = prev_stroke.anchor
        local dt = abs((stroke.datetime or 0) - (prev_stroke.datetime or 0))
        if (pa.kind == "margin" or (pa.kind == "word" and not pa.enclosing))
                and pa.xp0 and pa.xp1 and dt <= 8 then
            local pbbox = computeBbox(prev_stroke.points)
            local near_limit = max(90, (Screen and Screen.scaleBySize and Screen:scaleBySize(96)) or 96)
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

    -- 1. Dual-anchor (plus midpoint checkpoint) horizontal span for underlines / strikethroughs / highlighters!
    -- Allow natural hand slant on long 500-900px underlines (`bh <= max(box_h * 1.45, bw * 0.16)`)
    -- since `is_open_line` already strictly excludes closed circles & boxes!
    if is_open_line and is_flat_horizontal then
        local w0, w1, w_mid = discoverSpanWords(doc, stroke.points, bbox, is_highlighter)
        if w0 and w1 and w0.box and w1.box then
            local box_y0 = min(w0.box.y, w1.box.y)
            local box_y1 = max(w0.box.y + w0.box.h, w1.box.y + w1.box.h)
            local box_h = max(1, box_y1 - box_y0)
            local not_enclosing_height = is_highlighter or (bh <= max(box_h * 0.55, bw * 0.12))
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
                    mid_xp0 = w_mid and w_mid.xp0 or nil,
                    mid_xp1 = w_mid and w_mid.xp1 or nil,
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

    -- Tall freehand strokes/handwriting (>1.5x line height) or open curves are NEVER single-line enclosures!
    local strict_enclosing = (not margin) and (is_enclosing == true)
        and (bh <= w.box.h * 1.50)
        and (not is_open_line)

    return {
        v = 5,
        kind = margin and "margin" or "word",
        enclosing = strict_enclosing,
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
    local font_face = ""
    local line_sp = ""
    if ui then
        if ui.document and ui.document.configurable then
            font_face = tostring(ui.document.configurable.font_face or "")
            line_sp = tostring(ui.document.configurable.line_spacing or "")
        elseif ui.doc_settings then
            font_face = tostring(ui.doc_settings:readSetting("font_face") or "")
            line_sp = tostring(ui.doc_settings:readSetting("copt_line_spacing") or "")
        end
    end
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
        font_face,
        line_sp,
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

--- Compute proportional scale factor from font size (authoritative) or measured box height.
-- Prefer `cur_fs / orig_font_size` whenever available so switching to a tall-metric font
-- family at the SAME font size (e.g. Literata -> Noto Naskh Arabic) does NOT artificially
-- inflate stroke widths or outer padding!
local function computeScale(a, cur_box, cur_fs)
    if a.orig_font_size and cur_fs and a.orig_font_size > 0 and cur_fs > 0 then
        return clampScale(cur_fs / a.orig_font_size)
    end
    if a.orig_h and a.orig_h > 4 and cur_box and cur_box.h and cur_box.h > 4 then
        return clampScale(cur_box.h / a.orig_h)
    end
    return 1.0
end

-- Asymmetric tall-metric font guard (e.g. Literata -> Noto Naskh Arabic):
-- v2.87: only trigger when CREngine box height is > 1.30x expected (genuine Arabic/tall-descent
-- fonts with huge empty bottom padding). Normal Latin fonts (Literata, Arial, Calibri, Georgia)
-- vary by 5-20% naturally and MUST use their own CREngine box so underlines & circles never
-- cut through descenders or misalign across fonts!
local function getEffectiveBoxY(a, c0_y, c1_y, scale)
    local ch = c1_y - c0_y
    if a and a.orig_h and a.orig_h > 4 and scale and scale > 0 then
        local expected_h = a.orig_h * scale
        if ch > expected_h * 1.30 then
            local eff_h = min(ch, expected_h * 1.18)
            return c0_y, c0_y + eff_h
        end
    end
    return c0_y, c1_y
end

-- Clamp vertical exterior padding of enclosing circles/boxes so shapes NEVER bleed into
-- adjacent lines above or below!
local function mapEnclosingY(py, o0_y, o1_y, c0_y, c1_y, scale)
    local eff_h = max(1, c1_y - c0_y)
    local max_ext = max(4, min(11, eff_h * 0.20))
    if py < o0_y then
        local ext = min(max_ext, (o0_y - py) * scale)
        return c0_y - ext
    elseif py > o1_y then
        local ext = min(max_ext, (py - o1_y) * scale)
        return c1_y + ext
    else
        local oh = o1_y - o0_y
        if oh <= 0.5 then
            return (c0_y + c1_y) * 0.5
        end
        return c0_y + ((py - o0_y) / oh) * eff_h
    end
end

--- Compute scaled stroke width strictly proportional to text size.
local function computeScaledWidth(orig_width, a, cur_box, cur_fs, fallback_scale)
    local w = orig_width or 3
    local ws = fallback_scale or computeScale(a, cur_box, cur_fs)
    return max(1, floor(w * ws + 0.5))
end

-- Unified underline / highlighter Y position for BOTH wrapped and single-line spans.
-- Guarantees 0px vertical step when consecutive sentences merge onto the same line
-- after dramatic font-family changes (e.g. Literata -> Noto Naskh Arabic)!
local function computeSpanLineY(nb, a, scale, is_hl)
    local eff_y0, eff_y1 = getEffectiveBoxY(a, nb.y, nb.y + nb.h, scale)
    local eff_h = max(1, eff_y1 - eff_y0)
    if is_hl then
        -- Lock transformed highlighters strictly to the visual vertical center of the letters
        -- so two consecutive lines that merge onto one line join with 0px vertical step!
        return floor(eff_y0 + eff_h * 0.50 + 0.5)
    end
    if a.below then
        -- Real Kobo data: CREngine box bottom (eff_y1) touches the top of the next line with
        -- 0px gap! Place underlines 2-4px INSIDE the bottom of the line cell (below letters,
        -- cleanly above the next line) so they never bleed into the line below.
        local inset = max(2, min(4, floor(eff_h * 0.06 + 0.5)))
        return floor(eff_y1 - inset + 0.5)
    end
    local rel_y = a.orig_cy_rel or 0.5
    rel_y = max(-0.20, min(1.15, rel_y))
    return floor(eff_y0 + eff_h * rel_y + 0.5)
end

-- Helper to build clean per-line wrapped segments for a multi-line or cross-page span
local function buildWrappedSpanResult(stroke, a, page, multi_boxes, scale, scaled_width)
    if not (multi_boxes and #multi_boxes >= 1) then return nil end
    local is_hl = (stroke.tool == "highlighter" or stroke.tool == "accent")
    local segs = {}
    local meta = {}
    local flat = is_hl or a.below
    for _, nb in ipairs(multi_boxes) do
        if nb.w > 2 then
            local ly = computeSpanLineY(nb, a, scale, is_hl)
            segs[#segs + 1] = {
                { x = floor(nb.x + 0.5), y = ly },
                { x = floor(nb.x + nb.w + 0.5), y = ly },
            }
            meta[#segs] = flat and { box_y = nb.y, h = nb.h, hl = is_hl } or false
        end
    end
    if #segs == 0 then return nil end
    return {
        _line_meta = meta,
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

-- v2.87 "sliced" enclosure: when a multi-word circle/box (`word_span`) wraps across 2+ lines
-- (or a page boundary) after a font-family / font-size change, draw the pieces of ONE circle:
--   first line  -> left cap, open on the right   `(‾‾‾‾`
--   middle line -> only top & bottom lines        ` ‾‾‾‾ `
--   last line   -> open on the left, right cap    ` ‾‾‾‾)`
-- The eye reads this as one continuous enclosure instead of 2 separate circles.
-- `starts_here` / `ends_here` = false when the true start/end is on another page.
local function buildWrappedEnclosureResult(stroke, a, page, multi_boxes, scale, scaled_width, starts_here, ends_here)
    if not (multi_boxes and #multi_boxes >= 1) then return nil end
    local valid = {}
    for _, nb in ipairs(multi_boxes) do
        if nb.w > 2 and nb.h > 2 then valid[#valid + 1] = nb end
    end
    local n = #valid
    if n == 0 then return nil end
    local segs = {}
    local steps = 20
    local half_steps = 10
    local pi = math.pi
    local cos, sin = math.cos, math.sin
    local function P(x, y) return { x = floor(x + 0.5), y = floor(y + 0.5) } end
    for i, nb in ipairs(valid) do
        local eff_y0, eff_y1 = getEffectiveBoxY(a, nb.y, nb.y + nb.h, scale)
        local eff_h = max(1, eff_y1 - eff_y0)
        local pad_x = max(4, min(12, eff_h * 0.20))
        -- Real Kobo data: CREngine line boxes touch with 0px gap (line_spacing is already inside
        -- eff_h). Keep wrapped pieces 1px INSIDE [eff_y0..eff_y1] so consecutive lines NEVER collide!
        local y0 = eff_y0 + 1
        local y1 = max(y0 + 8, eff_y1 - 1)
        local cy = (y0 + y1) * 0.5
        local ry = (y1 - y0) * 0.5
        local x0 = nb.x - pad_x
        local x1 = nb.x + nb.w + pad_x
        local open_l = (i > 1) or (starts_here == false)
        local open_r = (i < n) or (ends_here == false)
        if not open_l and not open_r then
            local cx = (x0 + x1) * 0.5
            local rx = (x1 - x0) * 0.5
            local loop = {}
            for k = 0, steps do
                local ang = (k / steps) * pi * 2
                loop[#loop + 1] = P(cx + rx * cos(ang), cy + ry * sin(ang))
            end
            segs[#segs + 1] = loop
        elseif open_l and open_r then
            segs[#segs + 1] = { P(x0, y0), P(x1, y0) }
            segs[#segs + 1] = { P(x0, y1), P(x1, y1) }
        else
            local rc = min(ry, (x1 - x0) * 0.5)
            local loop = {}
            if not open_l then
                -- Left cap, open right: top edge -> left half-ellipse -> bottom edge
                local ccx = x0 + rc
                loop[#loop + 1] = P(x1, y0)
                for k = 0, half_steps do
                    local ang = -pi * 0.5 - (k / half_steps) * pi
                    loop[#loop + 1] = P(ccx + rc * cos(ang), cy + ry * sin(ang))
                end
                loop[#loop + 1] = P(x1, y1)
            else
                -- Open left, right cap: top edge -> right half-ellipse -> bottom edge
                local ccx = x1 - rc
                loop[#loop + 1] = P(x0, y0)
                for k = 0, half_steps do
                    local ang = -pi * 0.5 + (k / half_steps) * pi
                    loop[#loop + 1] = P(ccx + rc * cos(ang), cy + ry * sin(ang))
                end
                loop[#loop + 1] = P(x0, y1)
            end
            segs[#segs + 1] = loop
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
local function resolveStrokeImpl(ui, stroke, page, view_key, layout_key, skip_page_check)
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
    local cur_box, cur_boxes = getBoxForXPointers(doc, a.xp0, a.xp1, a.seg)

    -- Cross-page continuation for BOTH `span` (underlines/highlighters) AND `word_span` (multi-word circles):
    -- Start word is on an earlier page, visible portion is on THIS page!
    if not cur_box and (a.kind == "span" or a.kind == "word_span") and (a.end_xp1 or a.end_xp0) then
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
            local end_visible = getBoxForXPointers(doc, a.end_xp0 or end_xp, a.end_xp1 or end_xp, a.end_seg) ~= nil
            local res = (a.kind == "word_span")
                and buildWrappedEnclosureResult(stroke, a, page, multi_boxes, scale, scaled_width, false, end_visible)
                or buildWrappedSpanResult(stroke, a, page, multi_boxes, scale, scaled_width)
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
            local end_box, end_boxes = getBoxForXPointers(doc, a.end_xp0, a.end_xp1, a.end_seg)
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
        local end_box, end_boxes = getBoxForXPointers(doc, a.end_xp0, a.end_xp1, a.end_seg)
        -- If EITHER start word or end word hyphenated/split across 2 lines (e.g. "şive-" / "siydi"),
        -- NEVER treat as single-line — route to wrapped multi-line builder so the 2nd line piece is included!
        local word_split = (cur_boxes and #cur_boxes > 1) or (end_boxes and #end_boxes > 1)
        local same_line = (not word_split) and end_box
            and abs((end_box.y + end_box.h * 0.5) - (cur_box.y + cur_box.h * 0.5)) <= max(cur_box.h, end_box.h) * 0.75
            and (end_box.x + end_box.w) > cur_box.x + 2
        if same_line then
            local c0_x = cur_box.x
            local c1_x = end_box.x + end_box.w
            local c0_y = min(cur_box.y, end_box.y)
            local c1_y = max(cur_box.y + cur_box.h, end_box.y + end_box.h)
            local o0_x = a.orig_x or c0_x
            local o1_x = a.orig_end_x or (o0_x + max(1, a.orig_w or (c1_x - c0_x)))
            local is_hl = (stroke.tool == "highlighter" or stroke.tool == "accent")
            local new_pts = {}
            local line_meta = nil
            if is_hl or a.below then
                line_meta = { { box_y = c0_y, h = max(1, c1_y - c0_y), hl = is_hl } }
                -- v2.87 unified rule: single-line transformed underlines/highlighters use the
                -- EXACT same [c0_x..c1_x] + computeSpanLineY rule as wrapped spans, eliminating
                -- margin overshoot and edge gaps when pieces merge onto one line!
                local line_box = { x = c0_x, y = c0_y, w = max(1, c1_x - c0_x), h = max(1, c1_y - c0_y) }
                local target_y = computeSpanLineY(line_box, a, scale, is_hl)
                new_pts = {
                    { x = floor(c0_x + 0.5), y = target_y },
                    { x = floor(c1_x + 0.5), y = target_y },
                }
            else
                for i, p in ipairs(stroke.points) do
                    new_pts[i] = {
                        x = floor(mapCoordPiecewise(p.x, o0_x, o1_x, c0_x, c1_x, scale) + 0.5),
                        y = floor(mapCoordPiecewise(p.y, o0_y, o1_y, c0_y, c1_y, scale) + 0.5),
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
                _line_meta = line_meta,
                _source_stroke = stroke,
            }
            stroke._reflow_key = view_key
            stroke._reflow_resolved = res
            stroke._reflow_status = "transformed"
            return res, "transformed"
        else
            -- Wrapped onto multiple lines (or across page boundary): draw one continuous line per wrapped line!
            local _, multi_boxes = getBoxForXPointers(doc, a.xp0, a.end_xp1 or a.end_xp0, 1)
            -- Real Kobo data: if this stroke started on the 2nd half of a hyphenated word (`seg > 1`),
            -- strip any line box ABOVE `cur_box` so it never spills backwards onto the previous line!
            if multi_boxes and #multi_boxes > 1 and (a.seg or 1) > 1 and cur_box then
                local trimmed = {}
                for _, mb in ipairs(multi_boxes) do
                    if (mb.y + mb.h * 0.5) >= cur_box.y then
                        trimmed[#trimmed + 1] = mb
                    end
                end
                if #trimmed > 0 then multi_boxes = trimmed end
            end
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
        local end_box, end_boxes = getBoxForXPointers(doc, a.end_xp0, a.end_xp1, a.end_seg)
        -- CRITICAL: If start OR end word hyphenates across 2 lines (e.g. "şive-" / "siydi,"),
        -- treat as multi-line so BOTH line pieces get cleanly enclosed!
        local word_split = (cur_boxes and #cur_boxes > 1) or (end_boxes and #end_boxes > 1)
        local same_line = (not word_split) and end_box
            and abs((end_box.y + end_box.h * 0.5) - (cur_box.y + cur_box.h * 0.5)) <= max(cur_box.h, end_box.h) * 0.75
            and (end_box.x + end_box.w) > cur_box.x + 2
        if same_line then
            local c0_x = cur_box.x
            local c1_x = end_box.x + end_box.w
            local raw_c0_y = min(cur_box.y, end_box.y)
            local raw_c1_y = max(cur_box.y + cur_box.h, end_box.y + end_box.h)
            local c0_y, c1_y = getEffectiveBoxY(a, raw_c0_y, raw_c1_y, scale)
            local o0_x = a.orig_x or c0_x
            local o1_x = a.orig_end_x or (o0_x + max(1, a.orig_w or (c1_x - c0_x)))
            local new_pts = {}
            for i, p in ipairs(stroke.points) do
                new_pts[i] = {
                    x = floor(mapCoordPiecewise(p.x, o0_x, o1_x, c0_x, c1_x, scale) + 0.5),
                    y = floor(mapEnclosingY(p.y, o0_y, o1_y, c0_y, c1_y, scale) + 0.5),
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
            -- Words wrapped onto 2+ lines (or across page boundary) after font-family/size change:
            -- NEVER collapse a 3-word circle onto 1 word! Wrap each visible line segment cleanly!
            local _, multi_boxes = getBoxForXPointers(doc, a.xp0, a.end_xp1 or a.end_xp0, 1)
            if not multi_boxes or #multi_boxes == 0 then
                multi_boxes = { cur_box }
            end
            local res = buildWrappedEnclosureResult(stroke, a, page, multi_boxes, scale, scaled_width, true, end_box ~= nil)
            if res then
                stroke._reflow_key = view_key
                stroke._reflow_resolved = res
                stroke._reflow_status = "transformed"
                return res, "transformed"
            end
        end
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
    if use_piecewise and a.orig_h and a.orig_h > 0 then
        local sb_chk = computeBbox(stroke.points or {})
        if sb_chk and (sb_chk.y1 - sb_chk.y0) > a.orig_h * 1.55 then
            use_piecewise = false
        end
    end
    if a.enclosing == nil and a.orig_bbox_x0 and a.orig_bbox_x1 then
        local ov_x = min(a.orig_bbox_x1, o1_x) - max(a.orig_bbox_x0, o0_x)
        if ov_x >= max(6, (o1_x - o0_x) * 0.35) then
            use_piecewise = true
        end
    end

    local new_pts = {}
    if use_piecewise then
        local ec0_y, ec1_y = getEffectiveBoxY(a, c0_y, c1_y, scale)
        for i, p in ipairs(stroke.points) do
            new_pts[i] = {
                x = floor(mapCoordPiecewise(p.x, o0_x, o1_x, c0_x, c1_x, scale) + 0.5),
                y = floor(mapEnclosingY(p.y, o0_y, o1_y, ec0_y, ec1_y, scale) + 0.5),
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

-- ============================================================================
-- v2.87 EPUB Tracking Report (opt-in debug log)
-- Writes what the engine SAW (word boxes) and what it DREW for every stroke after a
-- layout change, so font-change bugs can be fixed from real data instead of guesses.
-- ============================================================================
local DBG = { enabled = false, path = nil, max_bytes = 1024 * 1024, last_header = nil }

function ReflowAnchor.setDebug(enabled, path)
    DBG.enabled = (enabled == true) and path ~= nil
    DBG.path = path
    DBG.last_header = nil
    if DBG.enabled and DBG.path then
        local f = io.open(DBG.path, "a")
        if f then
            f:write(string.format("\n=== KOPencil EPUB Tracking Report (v10.00-Android) enabled %s | screen=%dx%d ===\n",
                os.date("%Y-%m-%d %H:%M:%S"), Screen:getWidth(), Screen:getHeight()))
            f:close()
        end
    end
end

function ReflowAnchor.isDebugEnabled()
    return DBG.enabled
end

local function dbgWrite(line)
    if not (DBG.enabled and DBG.path) then return end
    local f = io.open(DBG.path, "a")
    if not f then return end
    local sz = f:seek("end")
    if sz and sz > DBG.max_bytes then
        f:close()
        local old = DBG.path .. ".old"
        pcall(os.remove, old)
        pcall(os.rename, DBG.path, old)
        f = io.open(DBG.path, "a")
        if not f then return end
    end
    f:write(line, "\n")
    f:close()
end

local function fmtBox(b)
    if not b then return "-" end
    return string.format("%d,%d %dx%d", floor(b.x or 0), floor(b.y or 0), floor(b.w or 0), floor(b.h or 0))
end

local function fmtNum(v)
    if v == nil then return "-" end
    return string.format("%.1f", v)
end

local function logResolve(ui, stroke, page, res, status, layout_key)
    local doc = ui.document
    local a = stroke.anchor
    local header = tostring(layout_key or "")
    if DBG.last_header ~= header then
        DBG.last_header = header
        local cfg = doc and doc.configurable or {}
        dbgWrite(string.format("\n=== %s | font=%s size=%s line_spacing=%s screen=%dx%d rot=%s page=%s",
            os.date("%Y-%m-%d %H:%M:%S"), tostring(cfg.font_face or (ui.font and ui.font.font_face) or "?"),
            tostring(getFontSize(ui) or "?"), tostring(cfg.line_spacing or "?"),
            Screen:getWidth(), Screen:getHeight(), tostring(Screen:getRotationMode()), tostring(page)))
    end
    local parts = {}
    parts[#parts + 1] = string.format("#%s kind=%s tool=%s status=%s below=%s enc=%s",
        tostring(stroke.datetime or "?"), tostring(a.kind), tostring(stroke.tool),
        tostring(status), tostring(a.below), tostring(a.enclosing))
    parts[#parts + 1] = string.format(" orig: x=%s end_x=%s box_y=%s h=%s fs=%s",
        fmtNum(a.orig_x), fmtNum(a.orig_end_x), fmtNum(a.orig_box_y), fmtNum(a.orig_h), tostring(a.orig_font_size))
    local sb = computeBbox(stroke.points or {})
    if sb then
        parts[#parts + 1] = string.format(" stroke=%d,%d-%d,%d n=%d", floor(sb.x0), floor(sb.y0), floor(sb.x1), floor(sb.y1), #stroke.points)
    end
    if a.xp0 and a.xp1 and doc then
        local b0, bs0 = getBoxForXPointers(doc, a.xp0, a.xp1, a.seg)
        parts[#parts + 1] = string.format(" | cur start=%s(%d)", fmtBox(b0), bs0 and #bs0 or 0)
        if a.end_xp0 and a.end_xp1 then
            local b1, bs1 = getBoxForXPointers(doc, a.end_xp0, a.end_xp1, a.end_seg)
            parts[#parts + 1] = string.format(" end=%s(%d)", fmtBox(b1), bs1 and #bs1 or 0)
            local _, lines = getBoxForXPointers(doc, a.xp0, a.end_xp1, 1)
            if lines then
                local ls = {}
                for i, lb in ipairs(lines) do ls[i] = fmtBox(lb) end
                parts[#parts + 1] = " lines=[" .. table.concat(ls, "; ") .. "]"
            end
        end
    end
    if res then
        local segs = res.extra_segments or { res.points }
        local ss = {}
        for i, sp in ipairs(segs) do
            local bb = computeBbox(sp or {})
            if bb then
                ss[#ss + 1] = string.format("%d:%d,%d-%d,%d", i, floor(bb.x0), floor(bb.y0), floor(bb.x1), floor(bb.y1))
            end
        end
        parts[#parts + 1] = string.format(" | out w=%s segs={%s}", tostring(res.width), table.concat(ss, " "))
    end
    dbgWrite(table.concat(parts))
end

--- Resolve a stroke's points and width for the CURRENT EPUB or PDF layout on `page`.
-- @param layout_key Optional precomputed ReflowAnchor.getLayoutKey(ui)
-- @param skip_page_check Optional boolean true when caller already verified isStrokeOnPage
function ReflowAnchor.resolveStroke(ui, stroke, page, view_key, layout_key, skip_page_check)
    if not DBG.enabled then
        return resolveStrokeImpl(ui, stroke, page, view_key, layout_key, skip_page_check)
    end
    local was_cached = stroke and stroke._reflow_key == view_key and stroke._reflow_resolved ~= nil
    local res, status = resolveStrokeImpl(ui, stroke, page, view_key, layout_key, skip_page_check)
    if not was_cached and stroke and ui and ui.rolling then
        if stroke.anchor then
            pcall(logResolve, ui, stroke, page, res, status, layout_key)
        else
            local sb = computeBbox(stroke.points or {})
            dbgWrite(string.format("#%s NO_ANCHOR tool=%s status=%s page=%s stroke=%s",
                tostring(stroke.datetime or "?"), tostring(stroke.tool), tostring(status), tostring(page),
                sb and string.format("%d,%d-%d,%d", floor(sb.x0), floor(sb.y0), floor(sb.x1), floor(sb.y1)) or "-"))
        end
    end
    return res, status
end

-- ============================================================================
-- v2.87 Final line-harmonizing pass ("son rötuş")
-- After every stroke on the page is resolved, underlines / highlighters of the SAME tool
-- and colour that now sit on the SAME visual line are:
--   1. snapped to ONE common height (0px step between pieces), and
--   2. bridged across the small word-space gap between them, but ONLY when they were
--      drawn as one continuous mark originally (e.g. an underline drawn in 2 moves across
--      a line break, which now lands on one line after a font change).
-- Idempotent: running it again on cached results changes nothing.
-- ============================================================================
local function bridgeAllowed(sa, sb)
    local a, b = sa and sa.anchor, sb and sb.anchor
    if not (a and b) then return false, false end
    local oh = max(1, min(a.orig_h or 20, b.orig_h or 20))
    local ay = a.orig_box_y or a.orig_y or 0
    local by = b.orig_box_y or b.orig_y or 0
    if abs(ay - by) > oh * 0.5 then
        -- Originally on DIFFERENT lines and now touching on one line = one continuous mark
        return true, true
    end
    -- Originally on the same line: bridge only if they already (almost) touched
    local ab, bb = computeBbox(sa.points or {}), computeBbox(sb.points or {})
    if not (ab and bb) then return false, false end
    local og
    if ab.x1 <= bb.x0 then
        og = bb.x0 - ab.x1
    elseif bb.x1 <= ab.x0 then
        og = ab.x0 - bb.x1
    else
        og = 0
    end
    return og <= max(6, oh * 0.8), false
end

function ReflowAnchor.harmonize(list)
    if not list or #list < 2 then return list end
    local huge = math.huge
    local items = {}
    for _, res in ipairs(list) do
        local src = res._source_stroke
        local meta = res._line_meta
        if src and meta and src.anchor and src.anchor.kind == "span" then
            local segs = res.extra_segments or { res.points }
            for si, seg in ipairs(segs) do
                local m = meta[si]
                if m and seg and #seg >= 2 then
                    local x0, x1 = huge, -huge
                    for _, p in ipairs(seg) do
                        if p.x < x0 then x0 = p.x end
                        if p.x > x1 then x1 = p.x end
                    end
                    items[#items + 1] = {
                        res = res, seg = seg, m = m, x0 = x0, x1 = x1,
                        cy = m.box_y + m.h * 0.5,
                        key = tostring(res.tool) .. "|" .. tostring(res.color_name or res.color) .. "|" .. tostring(m.hl),
                    }
                end
            end
        end
    end
    if #items < 2 then return list end
    table.sort(items, function(p, q)
        if p.key ~= q.key then return p.key < q.key end
        if p.cy ~= q.cy then return p.cy < q.cy end
        return p.x0 < q.x0
    end)
    local groups, cur = {}, nil
    for _, it in ipairs(items) do
        if cur and cur.key == it.key and abs(it.cy - cur.cy) <= min(cur.h, it.m.h) * 0.5 then
            cur.items[#cur.items + 1] = it
        else
            cur = { key = it.key, cy = it.cy, h = it.m.h, items = { it } }
            groups[#groups + 1] = cur
        end
    end
    local snapped, bridged = 0, 0
    for _, g in ipairs(groups) do
        if #g.items >= 2 then
            -- 1. One common height (median)
            local ys = {}
            for i, it in ipairs(g.items) do ys[i] = it.seg[1].y end
            table.sort(ys)
            local ty = ys[floor((#ys + 1) * 0.5)]
            local snap_tol = max(3, g.h * 0.35)
            for _, it in ipairs(g.items) do
                local y = it.seg[1].y
                if y ~= ty and abs(y - ty) <= snap_tol then
                    for _, p in ipairs(it.seg) do p.y = ty end
                    snapped = snapped + 1
                end
            end
            -- 2. Bridge the word-space gap (or trim hyphenation overlap!) between consecutive pieces
            table.sort(g.items, function(p, q) return p.x0 < q.x0 end)
            for i = 2, #g.items do
                local A, B = g.items[i - 1], g.items[i]
                local gap = B.x0 - A.x1
                if A.res ~= B.res and A.seg[1].y == B.seg[1].y then
                    if gap < 0 then
                        -- Trim overlapping portion on same line (e.g. hyphenated word shared by 2 strokes)
                        -- so highlighters never double-darken!
                        local pi_, px = 1, huge
                        for k, p in ipairs(B.seg) do
                            if p.x < px then px = p.x; pi_ = k end
                        end
                        if B.x1 > A.x1 then
                            B.seg[pi_].x = A.x1
                            B.x0 = A.x1
                        else
                            -- B is fully covered by A: collapse to A.x1
                            for _, p in ipairs(B.seg) do p.x = A.x1 end
                            B.x0, B.x1 = A.x1, A.x1
                        end
                    elseif gap > 0 then
                        local ok_bridge, was_diff_line = bridgeAllowed(A.res._source_stroke, B.res._source_stroke)
                        local max_bridge = was_diff_line and max(12, g.h * 1.6) or max(6, g.h * 0.8)
                        if ok_bridge and gap <= max_bridge then
                            local pi_, px = 1, -huge
                            for k, p in ipairs(A.seg) do
                                if p.x > px then px = p.x; pi_ = k end
                            end
                            A.seg[pi_].x = B.x0
                            A.x1 = B.x0
                            bridged = bridged + 1
                        end
                    end
                end
            end
        end
    end
    if DBG.enabled and (snapped > 0 or bridged > 0) then
        dbgWrite(string.format("  harmonize: snapped=%d bridged=%d", snapped, bridged))
    end
    return list
end

return ReflowAnchor
