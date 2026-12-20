--[[--
Eraser Ring Cursor for KOPencil (kopencil.koplugin) — Author: yanllsama.
Draws a crisp black-and-white ring under the stylus tip while erasing so the user
sees the exact eraser footprint. Throttled for smooth e-ink performance and
restores underlying pixels cleanly without leaving ghost rings.

LuaJIT / Lua 5.1 compatible.
@module kopencil.lib.eraser_ring
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local time = require("ui/time")
local Screen = Device.screen

local floor, ceil, sqrt, max, min = math.floor, math.ceil, math.sqrt, math.max, math.min
local BLACK = Blitbuffer.COLOR_BLACK
local WHITE = Blitbuffer.COLOR_WHITE

local EraserRing = {}
local RING_MIN_INTERVAL_MS = 35 -- Throttle ring updates so stylus input never stalls

local function lineThickness()
    return max(3, floor(Screen:scaleBySize(2.0) + 0.5))
end

local function paintBand(bb, cx, cy, outer, inner, color)
    if outer <= 0 then return end
    local bw, bh = bb:getWidth(), bb:getHeight()
    local y0 = max(0, floor(cy - outer))
    local y1 = min(bh, ceil(cy + outer))
    local o_sq = outer * outer
    local i_sq = inner and (inner * inner) or -1
    for y = y0, y1 - 1 do
        local dy = y + 0.5 - cy
        local o2 = o_sq - dy * dy
        if o2 > 0 then
            local xo = sqrt(o2)
            local l0 = max(0, floor(cx - xo + 0.5))
            local r1 = min(bw, floor(cx + xo + 0.5))
            local i2 = i_sq - dy * dy
            if i2 > 0 then
                local xi = sqrt(i2)
                local l1 = max(l0, floor(cx - xi + 0.5))
                local r0 = min(r1, floor(cx + xi + 0.5))
                if l1 > l0 then bb:paintRect(l0, y, l1 - l0, 1, color) end
                if r1 > r0 then bb:paintRect(r0, y, r1 - r0, 1, color) end
            elseif r1 > l0 then
                bb:paintRect(l0, y, r1 - l0, 1, color)
            end
        end
    end
end

function EraserRing.new()
    return {
        saved_bb = nil,
        saved_bb_w = 0,
        saved_bb_h = 0,
        saved_bb_type = nil,
        saved_x = 0,
        saved_y = 0,
        saved_w = 0,
        saved_h = 0,
        visible = false,
        last_update = nil,
    }
end

function EraserRing.hide(state, refresh)
    if not state then return nil end
    state.last_update = nil
    if not state.visible then return nil end
    local rx, ry, rw, rh = state.saved_x, state.saved_y, state.saved_w, state.saved_h
    if state.saved_bb and Screen.bb then
        Screen.bb:blitFrom(state.saved_bb, rx, ry, 0, 0, rw, rh)
    end
    state.visible = false
    if refresh and rw > 0 and rh > 0 then
        Screen:refreshFast(rx, ry, rw, rh)
    end
    return { x = rx, y = ry, w = rw, h = rh }
end

function EraserRing.moveTo(state, cx, cy, radius, force)
    if not (state and Screen.bb) then return end
    local now = time.now()
    if not force and state.last_update and time.to_ms(now - state.last_update) < RING_MIN_INTERVAL_MS then
        return
    end
    state.last_update = now

    local r = max(6, floor(radius or 20))
    local sw, sh = Screen:getWidth(), Screen:getHeight()

    local old_box = nil
    if state.visible and state.saved_bb then
        Screen.bb:blitFrom(state.saved_bb, state.saved_x, state.saved_y, 0, 0, state.saved_w, state.saved_h)
        old_box = { x = state.saved_x, y = state.saved_y, w = state.saved_w, h = state.saved_h }
        state.visible = false
    end

    local pad = 3
    local x0 = max(0, floor(cx - r - pad))
    local y0 = max(0, floor(cy - r - pad))
    local x1 = min(sw, ceil(cx + r + pad))
    local y1 = min(sh, ceil(cy + r + pad))
    local w = x1 - x0
    local h = y1 - y0
    if w <= 0 or h <= 0 then return end

    -- Reuse existing Blitbuffer whenever it is large enough & matches type (zero alloc/free churn while erasing!)
    local bb_type = Screen.bb:getType()
    if not state.saved_bb or state.saved_bb_w < w or state.saved_bb_h < h or state.saved_bb_type ~= bb_type then
        if state.saved_bb then
            state.saved_bb:free()
            state.saved_bb = nil
        end
        local alloc_w = max(w, r * 2 + pad * 2 + 2)
        local alloc_h = max(h, r * 2 + pad * 2 + 2)
        local ok, snap = pcall(Blitbuffer.new, alloc_w, alloc_h, bb_type)
        if ok and snap then
            state.saved_bb = snap
            state.saved_bb_w = alloc_w
            state.saved_bb_h = alloc_h
            state.saved_bb_type = bb_type
        end
    end
    if state.saved_bb then
        state.saved_bb:blitFrom(Screen.bb, 0, 0, x0, y0, w, h)
        state.saved_x = x0
        state.saved_y = y0
        state.saved_w = w
        state.saved_h = h
        state.visible = true
    end

    local line = lineThickness()
    paintBand(Screen.bb, cx, cy, r, r - line, BLACK)
    paintBand(Screen.bb, cx, cy, r - line, r - line - 1, WHITE)

    local rx0, ry0, rx1, ry1 = x0, y0, x1, y1
    if old_box then
        rx0 = min(rx0, old_box.x)
        ry0 = min(ry0, old_box.y)
        rx1 = max(rx1, old_box.x + old_box.w)
        ry1 = max(ry1, old_box.y + old_box.h)
    end
    Screen:refreshFast(rx0, ry0, rx1 - rx0, ry1 - ry0)
end

function EraserRing.discard(state)
    if not state then return end
    state.visible = false
    state.last_update = nil
end

function EraserRing.free(state)
    if not state then return end
    if state.saved_bb then
        state.saved_bb:free()
        state.saved_bb = nil
    end
    state.saved_bb_w = 0
    state.saved_bb_h = 0
    state.visible = false
    state.last_update = nil
end

return EraserRing
