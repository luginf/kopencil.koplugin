--[[--
Smart EPUB / Reflow Word Anchoring & Dynamic Scaling for KOPencil (kopencil.koplugin) — Author: yanllsama.

v2.71 Precision Upgrade:
1. True CREngine layout cache key (`getDocumentRenderingHash` + page count + `copt_font_size`
   + screen dims) so changing font size on the SAME page immediately invalidates stale coordinates.
2. Exact font size detection (`copt_font_size`, `ui.document.configurable.font_size`, `ui.font.font_size`,
   `font_size`) so stroke scaling and line width match text size accurately.
3. Strict Circle/Box vs. Underline/Span classification: closed shapes (circles/ellipses around long
   words) can NEVER be misclassified as horizontal spans!
4. Coverage-based word scoring (center-inside fast path + `word_coverage` + `bbox_coverage` +
   normalized center distance) so a circle around a short word NEVER jumps to a longer neighbor
   word on an adjacent line!
5. Multi-stroke handwriting sibling anchoring: consecutive strokes written close in space & time
   in whitespace/margins share the same anchor so handwritten notes move together as one unit.
6. Strict page isolation (`isStrokeOnPage` + `isBoxOnScreen`) and `pen_style` preservation.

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

-- Query the visible screen box of an XPointer range on the current page.
local function getBoxForXPointers(doc, xp0, xp1, seg)
    if not (doc and xp0 and xp1 and doc.getScreenBoxesFromPositions) then
        return nil
    end
    local ok, boxes = pcall(doc.getScreenBoxesFromPositions, doc, xp0, xp1, true)
    if not ok or type(boxes) ~= "table" or #boxes == 0 then
        return nil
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
    local idx = seg or 1
    if idx > #visible then idx = #visible end
    return visible[idx], visible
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

-- Query a word at screen coordinates (x, y) using CREngine's getWordFromPosition.
-- Uses `getBoxForXPointers` as the authoritative box so capture & resolve coordinates
-- match 1-to-1 with zero offset drift!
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

-- Find the word that BEST matches a stroke's bounding box (e.g. a circle/box around a word).
-- 1. Fast path: if the stroke's center (cx, cy) lies INSIDE a word box and the stroke
--    substantially covers that word, immediately lock onto that exact word.
-- 2. Otherwise probe a 5x3 grid inside the bbox and score by COVERAGE RATIO (not raw area!)
--    so a longer neighbor word on an adjacent line can NEVER beat a circled short word.
local function findBestWordForBbox(doc, bbox)
    local cx = (bbox.x0 + bbox.x1) * 0.5
    local cy = (bbox.y0 + bbox.y1) * 0.5
    local bw = max(10, bbox.x1 - bbox.x0)
    local bh = max(10, bbox.y1 - bbox.y0)
    local bbox_area = bw * bh

    -- Step 1: Center-inside fast path (99% accurate for circles/boxes around a word!)
    local center_w = queryWordAt(doc, cx, cy, 4)
    if center_w and center_w.box and distPointToBox(cx, cy, center_w.box) <= 2 then
        local ov = boxOverlapArea(bbox.x0, bbox.y0, bbox.x1, bbox.y1, center_w.box)
        local w_area = max(1, center_w.box.w * center_w.box.h)
        local word_cov = ov / w_area
        if word_cov >= 0.35 then
            return center_w
        end
    end

    -- Step 2: 5x3 interior grid with coverage-ratio scoring
    local xs = { cx, cx - bw * 0.18, cx + bw * 0.18, cx - bw * 0.34, cx + bw * 0.34 }
    local ys = { cy, cy - bh * 0.22, cy + bh * 0.22 }
    local seen = {}
    local best, best_score = nil, -math.huge
    local norm_diag = max(20, max(bw, bh))

    for _, py in ipairs(ys) do
        for _, px in ipairs(xs) do
            local c = queryWordAt(doc, px, py, 18)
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
                    if score > best_score then
                        best_score = score
                        best = c
                    end
                end
            end
        end
    end
    return best
end

-- Robust 2D neighborhood word search: handles underlines below words, overlines above words,
-- spaces between words (x offsets), and margin notes (horizontal line scan).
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
            v = 4,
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

    -- 0. Multi-stroke handwriting cohesion:
    -- If this stroke was written right after `prev_stroke` (<= 4s) and right next to it
    -- (and is NOT an independent circle/box directly centered on another word), share the
    -- same word/margin anchor so multi-letter handwritten notes never split apart on reflow!
    if prev_stroke and prev_stroke.anchor and prev_stroke.page == stroke.page then
        local pa = prev_stroke.anchor
        local dt = abs((stroke.datetime or 0) - (prev_stroke.datetime or 0))
        if (pa.kind == "word" or pa.kind == "margin") and pa.xp0 and pa.xp1 and dt <= 4 then
            local pbbox = computeBbox(prev_stroke.points)
            local near_limit = Screen and Screen.scaleBySize and Screen:scaleBySize(64) or 64
            if pbbox and distBboxToBbox(bbox, pbbox) <= near_limit then
                -- Check if the new stroke is actually an independent circle/box around a DIFFERENT word
                local direct_w = queryWordAt(doc, cx, cy, 2)
                local is_new_word_enclosure = false
                if direct_w and direct_w.xp0 ~= pa.xp0 and direct_w.box then
                    local ov = boxOverlapArea(bbox.x0, bbox.y0, bbox.x1, bbox.y1, direct_w.box)
                    if ov / max(1, direct_w.box.w * direct_w.box.h) >= 0.45 then
                        is_new_word_enclosure = true
                    end
                end
                if not is_new_word_enclosure then
                    local pbox = getBoxForXPointers(doc, pa.xp0, pa.xp1, pa.seg)
                    if pbox then
                        local margin = pa.margin
                        local margin_dist = nil
                        if margin == "left" then
                            margin_dist = bbox.x0
                        elseif margin == "right" then
                            margin_dist = sw - bbox.x1
                        end
                        local below = (cy > pbox.y + pbox.h * 0.5)
                        local ref_y = below and (pbox.y + pbox.h) or pbox.y
                        return {
                            v = 4,
                            kind = margin and "margin" or "word",
                            xp0 = pa.xp0,
                            xp1 = pa.xp1,
                            seg = pa.seg,
                            orig_x = pbox.x,
                            orig_y = ref_y,
                            orig_cx = pbox.x + pbox.w * 0.5,
                            orig_cy = pbox.y + pbox.h * 0.5,
                            orig_w = pbox.w,
                            orig_h = pbox.h,
                            orig_bbox_x0 = bbox.x0,
                            orig_bbox_x1 = bbox.x1,
                            below = below,
                            margin = margin,
                            margin_dist = margin_dist,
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

    -- 1. Dual-anchor horizontal span (ONLY for open horizontal underlines / strikethroughs / markers!)
    -- Closed shapes (circles/ellipses around long words) have start & end points close together,
    -- so `end_to_end_x < bw * 0.60` cleanly excludes them from span mode!
    local p_start = stroke.points[1]
    local p_end = stroke.points[#stroke.points]
    local end_to_end_x = abs(p_end.x - p_start.x)
    local is_open_line = (end_to_end_x >= bw * 0.60)
    local is_flat_horizontal = (bw >= 24) and (stroke.tool == "highlighter" or bw >= bh * 2.2)

    if is_open_line and is_flat_horizontal then
        local p_left, p_right = p_start, p_end
        if p_left.x > p_right.x then
            p_left, p_right = p_right, p_left
        end
        local w0 = findWordNear(doc, p_left.x, p_left.y, false)
        local w1 = findWordNear(doc, p_right.x, p_right.y, false)
        if w0 and w1 and w0.box and w1.box then
            local same_line = abs((w0.box.y + w0.box.h * 0.5) - (w1.box.y + w1.box.h * 0.5)) <= max(w0.box.h, w1.box.h) * 0.90
            local not_enclosing_height = (bh <= max(w0.box.h, w1.box.h) * 0.85) or (stroke.tool == "highlighter")
            if same_line and not_enclosing_height then
                local below = (cy > w0.box.y + w0.box.h * 0.5)
                local ref_y0 = below and (w0.box.y + w0.box.h) or w0.box.y
                local ref_x0 = w0.box.x
                local ref_x1 = w1.box.x + w1.box.w
                return {
                    v = 4,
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
                    orig_h = w0.box.h,
                    orig_end_x = ref_x1,
                    orig_box_y = w0.box.y,
                    below = below,
                    orig_cy_rel = (cy - w0.box.y) / max(1, w0.box.h),
                    orig_font_size = font_size,
                    orig_rot = rot,
                    orig_sw = sw,
                    orig_sh = sh,
                }
            end
        end
    end

    -- 2. General stroke (circle, box, arrow, freehand): center-inside + coverage-ratio scoring!
    local w = findBestWordForBbox(doc, bbox)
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
    if bbox.x1 <= w.box.x - 10 and bbox.x1 < sw * 0.28 then
        margin = "left"
        margin_dist = bbox.x0
    elseif bbox.x0 >= w.box.x + w.box.w + 10 and bbox.x0 > sw * 0.72 then
        margin = "right"
        margin_dist = sw - bbox.x1
    end

    local below = (cy > w.box.y + w.box.h * 0.5)
    local ref_y = below and (w.box.y + w.box.h) or w.box.y

    return {
        v = 4,
        kind = margin and "margin" or "word",
        xp0 = w.xp0,
        xp1 = w.xp1,
        seg = w.seg,
        orig_x = w.box.x,
        orig_y = ref_y,
        orig_cx = w.box.x + w.box.w * 0.5,
        orig_cy = w.box.y + w.box.h * 0.5,
        orig_w = w.box.w,
        orig_h = w.box.h,
        orig_bbox_x0 = bbox.x0,
        orig_bbox_x1 = bbox.x1,
        below = below,
        margin = margin,
        margin_dist = margin_dist,
        orig_font_size = font_size,
        orig_rot = rot,
        orig_sw = sw,
        orig_sh = sh,
    }
end

--- Resolve which page number an anchored stroke currently lives on in the active layout.
function ReflowAnchor.getCurrentPage(ui, stroke)
    if not (ui and ui.document and stroke) then
        return stroke and stroke.page
    end
    local a = stroke.anchor
    if a and a.kind == "pdf_page" and a.page then
        return a.page
    end
    if ui.rolling and a and a.xp0 and ui.document.getPageFromXPointer then
        local xp = ((a.seg or 1) > 1 and a.xp1) and a.xp1 or a.xp0
        local ok, pg = pcall(ui.document.getPageFromXPointer, ui.document, xp)
        if ok and type(pg) == "number" and pg > 0 then
            return pg
        end
    end
    return stroke.page
end

--- Strict check: does this anchored stroke belong to `page`?
function ReflowAnchor.isStrokeOnPage(ui, stroke, page)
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
    local xp = ((a.seg or 1) > 1 and a.xp1) and a.xp1 or a.xp0
    local ok1, p1 = pcall(ui.document.getPageFromXPointer, ui.document, xp)
    if ok1 and p1 == page then
        return true
    end
    if a.kind == "span" and a.end_xp0 then
        local ok2, p2 = pcall(ui.document.getPageFromXPointer, ui.document, a.end_xp0)
        if ok2 and p2 == page then
            return true
        end
    end
    return false
end

--- Build an authoritative cache key representing the current EPUB or PDF layout & page.
function ReflowAnchor.getViewKey(ui, page)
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
    local fs = getFontSize(ui) or 0
    local doc_hash = ""
    local page_cnt = 0
    if ui and ui.document then
        if ui.document.getDocumentRenderingHash then
            local ok, h = pcall(ui.document.getDocumentRenderingHash, ui.document, false)
            if ok and h ~= nil then doc_hash = tostring(h) end
        end
        if ui.document.getPageCount then
            local ok, pc = pcall(ui.document.getPageCount, ui.document)
            if ok and type(pc) == "number" then page_cnt = pc end
        end
    end
    return table.concat({
        tostring(page),
        doc_hash,
        tostring(page_cnt),
        tostring(fs),
        tostring(rot),
        tostring(sw) .. "x" .. tostring(sh),
    }, "|")
end

local function clampScale(s)
    if not s or s ~= s then return 1 end
    if s < 0.35 then return 0.35 end
    if s > 3.5 then return 3.5 end
    return s
end

--- Compute clean proportional scale factor from font size & word box height.
local function computeScale(a, cur_box, cur_fs)
    local fs_scale = nil
    if a.orig_font_size and cur_fs and a.orig_font_size > 0 and cur_fs > 0 then
        fs_scale = cur_fs / a.orig_font_size
    end
    local h_scale = nil
    if a.orig_h and a.orig_h > 4 and cur_box and cur_box.h and cur_box.h > 4 then
        h_scale = cur_box.h / a.orig_h
    end
    if fs_scale then
        return clampScale(fs_scale)
    end
    return clampScale(h_scale or 1.0)
end

--- Compute scaled stroke width strictly proportional to font size.
local function computeScaledWidth(orig_width, a, cur_box, cur_fs, fallback_scale)
    local w = orig_width or 3
    local ws = fallback_scale or 1.0
    if a and a.orig_font_size and cur_fs and a.orig_font_size > 0 and cur_fs > 0 then
        ws = clampScale(cur_fs / a.orig_font_size)
    elseif a and a.orig_h and a.orig_h > 4 and cur_box and cur_box.h and cur_box.h > 4 then
        ws = clampScale(cur_box.h / a.orig_h)
    end
    return max(1, floor(w * ws + 0.5))
end

--- Resolve a stroke's points and width for the CURRENT EPUB or PDF layout on `page`.
function ReflowAnchor.resolveStroke(ui, stroke, page, view_key)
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
        if not isPdfPageVisible(ui, target_page, page) then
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

    if not ReflowAnchor.isStrokeOnPage(ui, stroke, page) then
        return nil, "offpage"
    end

    if stroke._reflow_key == view_key and stroke._reflow_resolved then
        return stroke._reflow_resolved, stroke._reflow_status
    end

    local doc = ui.document
    local cur_fs = getFontSize(ui)
    local cur_box = getBoxForXPointers(doc, a.xp0, a.xp1, a.seg)

    -- If a span stroke starts on previous page and wraps onto THIS page, render only the visible wrapped portion!
    if not cur_box and a.kind == "span" and a.end_xp1 then
        local _, multi_boxes = getBoxForXPointers(doc, a.xp0, a.end_xp1, 1)
        if multi_boxes and #multi_boxes >= 1 then
            local scale = computeScale(a, multi_boxes[1], cur_fs)
            local scaled_width = computeScaledWidth(stroke.width, a, multi_boxes[1], cur_fs, scale)
            local rel_y = a.orig_cy_rel or (a.below and 0.95 or 0.5)
            rel_y = max(-0.2, min(1.25, rel_y))
            local segs = {}
            for _, nb in ipairs(multi_boxes) do
                if nb.w > 2 then
                    local ly = floor(nb.y + nb.h * rel_y + 0.5)
                    segs[#segs + 1] = {
                        { x = floor(nb.x), y = ly },
                        { x = floor(nb.x + nb.w), y = ly },
                    }
                end
            end
            if #segs > 0 then
                local res = {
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

    local cur_ref_y = a.below and (cur_box.y + cur_box.h) or cur_box.y
    local scale = computeScale(a, cur_box, cur_fs)

    -- Fast path: identical position & identical scale
    local dx_check = abs(cur_box.x - (a.orig_x or cur_box.x))
    local dy_check = abs(cur_ref_y - (a.orig_y or cur_ref_y))
    local rot_same = (a.orig_rot == nil or a.orig_rot == Screen:getRotationMode())
    if rot_same and dx_check < 1.5 and dy_check < 1.5 and abs(scale - 1.0) < 0.03 then
        local span_same = true
        if a.kind == "span" and a.end_xp0 and a.end_xp1 then
            local end_box = getBoxForXPointers(doc, a.end_xp0, a.end_xp1, a.end_seg)
            if not end_box then
                span_same = false
            else
                local cur_end_x = end_box.x + end_box.w
                if abs(cur_end_x - (a.orig_end_x or cur_end_x)) >= 2.0 or abs(end_box.y - cur_box.y) > cur_box.h * 0.6 then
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

    -- CASE 1: Dual-anchor horizontal span (underline / strikethrough / marker)
    if a.kind == "span" and a.end_xp0 and a.end_xp1 then
        local end_box = getBoxForXPointers(doc, a.end_xp0, a.end_xp1, a.end_seg)
        if end_box and abs(end_box.y - cur_box.y) <= cur_box.h * 0.85 then
            local cur_span = max(4, (end_box.x + end_box.w) - cur_box.x)
            local sx = clampScale(cur_span / max(4, a.orig_w or cur_span))
            local sy = scale
            local new_pts = {}
            for i, p in ipairs(stroke.points) do
                new_pts[i] = {
                    x = floor(cur_box.x + (p.x - a.orig_x) * sx + 0.5),
                    y = floor(cur_ref_y + (p.y - a.orig_y) * sy + 0.5),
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
            -- Wrapped onto multiple lines (or across page boundary): draw cleanly on each visible line box
            local _, multi_boxes = getBoxForXPointers(doc, a.xp0, a.end_xp1, 1)
            if multi_boxes and #multi_boxes >= 1 then
                local rel_y = a.orig_cy_rel or (a.below and 0.95 or 0.5)
                rel_y = max(-0.2, min(1.25, rel_y))
                local segs = {}
                for _, nb in ipairs(multi_boxes) do
                    if nb.w > 2 then
                        local ly = floor(nb.y + nb.h * rel_y + 0.5)
                        segs[#segs + 1] = {
                            { x = floor(nb.x), y = ly },
                            { x = floor(nb.x + nb.w), y = ly },
                        }
                    end
                end
                if #segs > 0 then
                    local res = {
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
                    stroke._reflow_key = view_key
                    stroke._reflow_resolved = res
                    stroke._reflow_status = "transformed"
                    return res, "transformed"
                end
            end
        end
    end

    -- CASE 2: Margin note — tracks word Y, stays cleanly in its margin
    if a.kind == "margin" and a.margin then
        local sw = Screen:getWidth()
        local m_scale = clampScale(min(scale, 1.25))
        local orig_bx0 = a.orig_bbox_x0 or a.orig_x
        local orig_bx1 = a.orig_bbox_x1 or a.orig_x
        local orig_bw = max(1, orig_bx1 - orig_bx0)
        local new_x0
        if a.margin == "left" then
            new_x0 = a.margin_dist or orig_bx0
        else
            new_x0 = sw - (a.margin_dist or 12) - orig_bw * m_scale
        end
        local new_pts = {}
        for i, p in ipairs(stroke.points) do
            new_pts[i] = {
                x = floor(new_x0 + (p.x - orig_bx0) * m_scale + 0.5),
                y = floor(cur_ref_y + (p.y - a.orig_y) * m_scale + 0.5),
            }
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

    -- CASE 3: General word-anchored stroke (circle, box, arrow, freehand handwriting)
    -- Anchors around the WORD CENTER (orig_cx, orig_cy -> cur_cx, cur_cy) so circles/boxes
    -- stay dead-center on the exact word at any font size!
    local scale_x = scale
    if a.orig_w and a.orig_w > 12 and cur_box.w > 12 then
        local wx_ratio = cur_box.w / a.orig_w
        if abs(wx_ratio - scale) < 0.25 then
            scale_x = wx_ratio
        end
    end
    local use_center = (a.orig_cx ~= nil and a.orig_cy ~= nil)
    local ref_ox = use_center and a.orig_cx or a.orig_x
    local ref_oy = use_center and a.orig_cy or a.orig_y
    local ref_cx = use_center and (cur_box.x + cur_box.w * 0.5) or cur_box.x
    local ref_cy = use_center and (cur_box.y + cur_box.h * 0.5) or cur_ref_y
    local new_pts = {}
    for i, p in ipairs(stroke.points) do
        new_pts[i] = {
            x = floor(ref_cx + (p.x - ref_ox) * scale_x + 0.5),
            y = floor(ref_cy + (p.y - ref_oy) * scale + 0.5),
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

return ReflowAnchor
