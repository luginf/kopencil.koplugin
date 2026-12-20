--[[--
Interactive HSV Color Spectrum Picker for KOPencil (kopencil.koplugin) — Author: yanllsama.

E-ink optimized design:
- Pre-renders the 2D Hue x Saturation/Lightness spectrum ONCE into a cached Blitbuffer
  so dragging/tapping across the spectrum is instantaneous (~1ms blit, zero lag).
- Includes a Brightness/Value bar below the spectrum, a live color preview with HEX code,
  and both "Apply" and "Save to Palette" actions.
- Uses `flashui` on open/close to prevent ghosting.

LuaJIT / Lua 5.1 compatible.
@module kopencil.lib.color_spectrum
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local ButtonTable = require("ui/widget/buttontable")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InputContainer = require("ui/widget/container/inputcontainer")
local PenEngine = require("lib/pen_engine")
local Size = require("ui/size")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local Screen = Device.screen

local floor, max, min = math.floor, math.max, math.min

local ColorSpectrum = {}

local function hsv2rgb(h, s, v)
    local i = floor(h * 6)
    local f = h * 6 - i
    local p, q, t = v * (1 - s), v * (1 - f * s), v * (1 - (1 - f) * s)
    local r, g, b
    i = i % 6
    if     i == 0 then r, g, b = v, t, p
    elseif i == 1 then r, g, b = q, v, p
    elseif i == 2 then r, g, b = p, v, t
    elseif i == 3 then r, g, b = p, q, v
    elseif i == 4 then r, g, b = t, p, v
    else               r, g, b = v, p, q end
    return floor(r * 255 + 0.5), floor(g * 255 + 0.5), floor(b * 255 + 0.5)
end

local function rgb2hsv(r, g, b)
    r, g, b = (r or 0) / 255, (g or 0) / 255, (b or 0) / 255
    local mx, mn = max(r, g, b), min(r, g, b)
    local d = mx - mn
    local h = 0
    if d > 0 then
        if mx == r then h = ((g - b) / d) % 6
        elseif mx == g then h = (b - r) / d + 2
        else h = (r - g) / d + 4 end
        h = h / 6
    end
    return h, (mx == 0 and 0 or d / mx), mx
end

-- Interactive 2D Spectrum Area (X = Hue 0..1, Y = Saturation 1..0.05)
local SpectrumCanvas = InputContainer:extend{
    width = 300,
    height = 170,
    h = 0,
    s = 1,
    v = 0.9,
    on_change = nil,
}

function SpectrumCanvas:init()
    self.dimen = Geom:new{ w = self.width, h = self.height }
    self._cache_bb = nil
    self._cache_v = nil
    self.ges_events = {
        Tap = { GestureRange:new{ ges = "tap", range = function() return self.dimen end } },
        Pan = { GestureRange:new{ ges = "pan", range = function() return self.dimen end } },
    }
end

function SpectrumCanvas:getSize()
    return Geom:new{ w = self.width, h = self.height }
end

function SpectrumCanvas:buildCache()
    if self._cache_bb and self._cache_v == self.v then return end
    if self._cache_bb then
        self._cache_bb:free()
        self._cache_bb = nil
    end
    local w, h = self.width, self.height
    local bb = Blitbuffer.new(w, h, Screen.bb:getType())
    if not bb then return end
    -- Render in crisp 4x4 tiles for ultra-fast generation (< 3ms on e-reader CPU)
    local step = 4
    for py = 0, h - 1, step do
        local sat = 1.0 - (py / max(1, h - 1)) * 0.95
        local bh = min(step, h - py)
        for px = 0, w - 1, step do
            local hue = px / max(1, w - 1)
            local bw = min(step, w - px)
            local r, g, b = hsv2rgb(hue, sat, self.v)
            bb:paintRectRGB32(px, py, bw, bh, Blitbuffer.ColorRGB32(r, g, b, 0xFF))
        end
    end
    self._cache_bb = bb
    self._cache_v = self.v
end

function SpectrumCanvas:handleXY(sx, sy)
    local lx = max(0, min(self.width - 1, sx - self.dimen.x))
    local ly = max(0, min(self.height - 1, sy - self.dimen.y))
    self.h = lx / max(1, self.width - 1)
    self.s = 1.0 - (ly / max(1, self.height - 1)) * 0.95
    if self.on_change then self.on_change(self.h, self.s, self.v) end
    UIManager:setDirty(self, function() return "ui", self.dimen end)
end

function SpectrumCanvas:onTap(_, ges) self:handleXY(ges.pos.x, ges.pos.y); return true end
function SpectrumCanvas:onPan(_, ges) self:handleXY(ges.pos.x, ges.pos.y); return true end

function SpectrumCanvas:paintTo(bb, x, y)
    self.dimen = Geom:new{ x = x, y = y, w = self.width, h = self.height }
    self:buildCache()
    if self._cache_bb then
        bb:blitFrom(self._cache_bb, x, y, 0, 0, self.width, self.height)
    end
    -- Draw crisp crosshair marker at selected (h, s)
    local cx = x + floor(self.h * (self.width - 1))
    local cy = y + floor(((1.0 - self.s) / 0.95) * (self.height - 1))
    local r = Screen:scaleBySize(7)
    bb:paintRect(cx - r, cy - 2, r * 2 + 1, 5, Blitbuffer.COLOR_WHITE)
    bb:paintRect(cx - 2, cy - r, 5, r * 2 + 1, Blitbuffer.COLOR_WHITE)
    bb:paintRect(cx - r + 1, cy - 1, r * 2 - 1, 3, Blitbuffer.COLOR_BLACK)
    bb:paintRect(cx - 1, cy - r + 1, 3, r * 2 - 1, Blitbuffer.COLOR_BLACK)
end

function SpectrumCanvas:freeCache()
    if self._cache_bb then
        self._cache_bb:free()
        self._cache_bb = nil
    end
end

-- Value (Brightness) gradient bar
local ValueBar = InputContainer:extend{
    width = 300,
    height = 28,
    h = 0,
    s = 1,
    v = 0.9,
    on_change = nil,
}

function ValueBar:init()
    self.dimen = Geom:new{ w = self.width, h = self.height }
    self.ges_events = {
        Tap = { GestureRange:new{ ges = "tap", range = function() return self.dimen end } },
        Pan = { GestureRange:new{ ges = "pan", range = function() return self.dimen end } },
    }
end

function ValueBar:getSize() return Geom:new{ w = self.width, h = self.height } end

function ValueBar:handleX(sx)
    local lx = max(0, min(self.width - 1, sx - self.dimen.x))
    self.v = max(0.0, min(1.0, lx / max(1, self.width - 1)))
    if self.on_change then self.on_change(self.v) end
    UIManager:setDirty(self, function() return "ui", self.dimen end)
end

function ValueBar:onTap(_, ges) self:handleX(ges.pos.x); return true end
function ValueBar:onPan(_, ges) self:handleX(ges.pos.x); return true end

function ValueBar:paintTo(bb, x, y)
    self.dimen = Geom:new{ x = x, y = y, w = self.width, h = self.height }
    local step = 4
    for px = 0, self.width - 1, step do
        local v = px / max(1, self.width - 1)
        local r, g, b = hsv2rgb(self.h, self.s, v)
        bb:paintRectRGB32(x + px, y, min(step, self.width - px), self.height, Blitbuffer.ColorRGB32(r, g, b, 0xFF))
    end
    local kx = x + floor(self.v * (self.width - 1))
    bb:paintRect(kx - 3, y, 7, self.height, Blitbuffer.COLOR_WHITE)
    bb:paintRect(kx - 2, y + 1, 5, self.height - 2, Blitbuffer.COLOR_BLACK)
end

--- Show the interactive Color Spectrum picker dialog.
-- @param opts { title, initial_color, tr, on_pick(color, hex), on_save(color, hex) }
function ColorSpectrum.show(opts)
    local _ = opts.tr or function(s) return s end
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    local sc = function(v) return Screen:scaleBySize(v) end
    local dlg_w = math.min(sw - sc(32), sc(390))
    local pad = sc(16)
    local inner_w = dlg_w - pad * 2
    local r0, g0, b0 = PenEngine.colorToRGB(opts.initial_color)
    local h, s, v = rgb2hsv(r0, g0, b0)
    if v < 0.05 then v = 0.85 end

    local dialog, spectrum, vbar, preview_swatch, hex_label

    local function currentColor()
        local r, g, b = hsv2rgb(h, s, v)
        local hex = PenEngine.rgbToHex(r, g, b)
        return Blitbuffer.ColorRGB32(r, g, b, 0xFF), hex
    end

    local function refreshPreview()
        local col, hex = currentColor()
        if preview_swatch then preview_swatch.background = col end
        if hex_label then hex_label:setText(hex) end
        if dialog then
            UIManager:setDirty(dialog, function() return "ui", dialog._card.dimen end)
        end
    end

    spectrum = SpectrumCanvas:new{
        width = inner_w,
        height = sc(170),
        h = h, s = s, v = v,
        on_change = function(nh, ns, nv)
            h, s, v = nh, ns, nv
            vbar.h, vbar.s, vbar.v = h, s, v
            refreshPreview()
        end,
    }

    vbar = ValueBar:new{
        width = inner_w,
        height = sc(28),
        h = h, s = s, v = v,
        on_change = function(nv)
            v = nv
            spectrum.v = v
            refreshPreview()
        end,
    }

    local init_col, init_hex = currentColor()
    preview_swatch = FrameContainer:new{
        width = sc(56),
        height = sc(34),
        bordersize = Size.border.thin,
        color = Blitbuffer.COLOR_BLACK,
        background = init_col,
        radius = sc(8),
        padding = 0, margin = 0,
        [1] = WidgetContainer:new{ dimen = Geom:new{ w = sc(54), h = sc(32) } },
    }
    hex_label = TextWidget:new{
        text = init_hex,
        face = Font:getFace("cfont", 17),
        bold = true,
        fgcolor = Blitbuffer.COLOR_BLACK,
    }

    local preview_row = HorizontalGroup:new{
        align = "center",
        preview_swatch,
        HorizontalSpan:new{ width = sc(12) },
        hex_label,
    }

    local btn_row = {
        {
            text = _("Cancel"),
            callback = function() UIManager:close(dialog) end,
        },
    }
    if opts.on_save then
        table.insert(btn_row, {
            text = _("Save Color"),
            callback = function()
                local col, hex = currentColor()
                UIManager:close(dialog)
                opts.on_save(col, hex)
            end,
        })
    end
    table.insert(btn_row, {
        text = _("Apply"),
        is_enter_default = true,
        callback = function()
            local col, hex = currentColor()
            UIManager:close(dialog)
            if opts.on_pick then opts.on_pick(col, hex) end
        end,
    })

    local body = VerticalGroup:new{ align = "left" }
    table.insert(body, TextWidget:new{
        text = opts.title or _("Color Spectrum"),
        face = Font:getFace("cfont", 19),
        bold = true,
        fgcolor = Blitbuffer.COLOR_BLACK,
    })
    table.insert(body, VerticalSpan:new{ width = sc(10) })
    table.insert(body, FrameContainer:new{
        bordersize = Size.border.thin,
        color = Blitbuffer.COLOR_BLACK,
        padding = 0, margin = 0,
        [1] = spectrum,
    })
    table.insert(body, VerticalSpan:new{ width = sc(10) })
    table.insert(body, TextWidget:new{
        text = _("Brightness"),
        face = Font:getFace("infofont", 12),
        bold = true,
        fgcolor = Blitbuffer.COLOR_DARK_GRAY,
    })
    table.insert(body, VerticalSpan:new{ width = sc(4) })
    table.insert(body, FrameContainer:new{
        bordersize = Size.border.thin,
        color = Blitbuffer.COLOR_BLACK,
        padding = 0, margin = 0,
        [1] = vbar,
    })
    table.insert(body, VerticalSpan:new{ width = sc(12) })
    table.insert(body, preview_row)
    table.insert(body, VerticalSpan:new{ width = sc(12) })
    table.insert(body, ButtonTable:new{
        width = inner_w,
        shrink_unneeded_width = false,
        buttons = { btn_row },
    })

    local card = FrameContainer:new{
        bordersize = Size.border.window,
        color = Blitbuffer.COLOR_BLACK,
        background = Blitbuffer.COLOR_WHITE,
        radius = sc(16),
        padding = pad,
        [1] = body,
    }

    dialog = InputContainer:new{
        modal = true,
        dimen = Geom:new{ x = 0, y = 0, w = sw, h = sh },
        [1] = CenterContainer:new{
            dimen = Geom:new{ w = sw, h = sh },
            [1] = card,
        },
    }
    dialog._card = card
    dialog.ges_events = {
        TapClose = { GestureRange:new{ ges = "tap", range = function() return dialog.dimen end } },
    }
    function dialog:onShow()
        UIManager:setDirty(self, function() return "flashui", card.dimen or self.dimen end)
        return true
    end
    function dialog:onCloseWidget()
        spectrum:freeCache()
        UIManager:setDirty("all", function() return "ui", card.dimen or self.dimen end)
    end
    function dialog:onTapClose(_, ges)
        if ges and ges.pos and card.dimen then
            local x, y = ges.pos.x, ges.pos.y
            if x >= card.dimen.x and x < card.dimen.x + card.dimen.w
                    and y >= card.dimen.y and y < card.dimen.y + card.dimen.h then
                return false
            end
        end
        UIManager:close(self)
        return true
    end

    UIManager:show(dialog)
    return dialog
end

return ColorSpectrum
