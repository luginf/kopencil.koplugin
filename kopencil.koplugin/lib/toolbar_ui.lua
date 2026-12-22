--[[--
Soft, Modern, Clean Drawing Palette & Floating Pill Dock for KOPencil (kopencil.koplugin) — Author: yanllsama.

v2.71 Upgrades:
- Smooth Ink-Away style dragging for PopupPanel (InputContainer wrapping MovableContainer).
- Pen Type picker opens directly over the PopupPanel with a top-right Close (×) button.
- Preset 10 colors are strictly immutable; saved colors from the Color Spectrum appear in a
  dedicated "My Saved Colors" section (tap to apply, hold to delete).
- DockedStrip (Right/Left/Top):
  * Built-in `<` and `>` page turn buttons (guaranteed GotoViewRel page turns) + outer touch forwarding.
  * Tap on the color swatch opens a parallel quick color palette (vertical beside Left/Right strip,
    horizontal under Top strip) showing preset + saved colors.
  * Long-press (hold) on the color swatch opens the full Color Spectrum.

LuaJIT / Lua 5.1 compatible.
@module kopencil.lib.toolbar_ui
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local ColorSpectrum = require("lib/color_spectrum")
local Device = require("device")
local Event = require("ui/event")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local IconWidget = require("ui/widget/iconwidget")
local ImageWidget = require("ui/widget/imagewidget")
local InfoMessage = require("ui/widget/infomessage")
local InputContainer = require("ui/widget/container/inputcontainer")
local LineWidget = require("ui/widget/linewidget")
local MovableContainer = require("ui/widget/container/movablecontainer")
local PenCase = require("lib/pen_case")
local PenEngine = require("lib/pen_engine")
local SliderWidget = require("lib/slider")
local TextWidget = require("ui/widget/textwidget")
local ToggleSwitch = require("lib/toggle_switch")
local TopContainer = require("ui/widget/container/topcontainer")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local time = require("ui/time")
local Screen = Device.screen

local ToolbarUI = {}

local TOOL_PEN         = "pen"
local TOOL_HIGHLIGHTER = "highlighter"
local TOOL_ACCENT      = "accent"
local TOOL_ERASER      = "eraser"

local TOOL_DEFS = {
    { tool = TOOL_PEN,         icon = "pencil.svg",      label_key = "Pencil" },
    { tool = TOOL_HIGHLIGHTER, icon = "marker.svg",      label_key = "Marker" },
    { tool = TOOL_ACCENT,      icon = "highlighter.svg", label_key = "Highlight" },
    { tool = TOOL_ERASER,      icon = "eraser.svg",      label_key = "Eraser" },
}

-- Soft e-ink palette tones
local SURFACE_BG   = Blitbuffer.Color8(0xF3)
local ACTIVE_BG    = Blitbuffer.Color8(0xE6)
local SOFT_BORDER  = Blitbuffer.Color8(0x88)
local LIGHT_BORDER = Blitbuffer.Color8(0xD4)
local HAIRLINE     = Blitbuffer.Color8(0xE0)
local MUTED_TXT    = Blitbuffer.Color8(0x5A)
local CHARCOAL     = Blitbuffer.Color8(0x2A)

-- Active-color theme state (updated whenever toolbar/strip rebuilds so every active button,
-- toggle, and tool ring dynamically follows the currently selected pen color!)
local ACTIVE_ACCENT    = CHARCOAL
local ACTIVE_ACCENT_FG = Blitbuffer.COLOR_WHITE
local ACTIVE_TINT      = ACTIVE_BG

local function setActiveAccent(col)
    local c = col or CHARCOAL
    local r, g, b = PenEngine.colorToRGB(c)
    r, g, b = r or 0, g or 0, b or 0
    local lum = 0.299 * r + 0.587 * g + 0.114 * b
    ACTIVE_ACCENT = c
    ACTIVE_ACCENT_FG = (lum > 165) and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_WHITE
    local tr = math.floor(255 - (255 - r) * 0.18 + 0.5)
    local tg = math.floor(255 - (255 - g) * 0.18 + 0.5)
    local tb = math.floor(255 - (255 - b) * 0.18 + 0.5)
    ACTIVE_TINT = Blitbuffer.ColorRGB32(tr, tg, tb, 0xFF)
end

local function makeSoftPill(label, w, h, face, selected, on_tap, on_hold)
    local bw = 1
    local fr = FrameContainer:new{
        width = w, height = h,
        bordersize = bw,
        color = selected and Blitbuffer.COLOR_DARK_GRAY or LIGHT_BORDER,
        background = selected and ACTIVE_ACCENT or SURFACE_BG,
        radius = math.max(0, math.floor(math.min(w, h) / 2) - bw - 1),
        padding = 0, margin = 0,
        [1] = CenterContainer:new{
            dimen = Geom:new{ w = w - bw * 2, h = h - bw * 2 },
            [1] = TextWidget:new{
                text = label,
                face = face,
                bold = selected,
                fgcolor = selected and ACTIVE_ACCENT_FG or CHARCOAL,
                max_width = math.max(10, w - 10),
            },
        },
    }
    local cont = InputContainer:new{ dimen = Geom:new{ w = w, h = h }, [1] = fr }
    cont.ges_events = {
        Tap = { GestureRange:new{ ges = "tap", range = function() return cont.dimen end } },
    }
    function cont:onTap()
        if on_tap then on_tap() end
        return true
    end
    if on_hold then
        cont.ges_events.Hold = { GestureRange:new{ ges = "hold", range = function() return cont.dimen end } }
        function cont:onHold()
            on_hold()
            return true
        end
    end
    return cont
end

-- Soft rounded-rectangle color swatch (clean thin 2px border + 2px inner gap when selected)
local function makeColorSwatch(w, h, fill_color, selected, radius_px, on_tap, on_hold)
    local outer_bw = selected and 2 or 1
    local inner_pad = selected and 2 or 0
    local in_w = math.max(8, w - outer_bw * 2 - inner_pad * 2)
    local in_h = math.max(8, h - outer_bw * 2 - inner_pad * 2)
    local r_out = math.max(2, math.min(radius_px, math.floor(math.min(w, h) / 2) - outer_bw - 1))
    local r_in  = math.max(1, r_out - outer_bw - inner_pad)

    local inner_rect = FrameContainer:new{
        width = in_w, height = in_h,
        padding = 0, margin = 0, bordersize = 0,
        radius = r_in,
        background = fill_color,
        [1] = WidgetContainer:new{ dimen = Geom:new{ w = in_w, h = in_h } },
    }
    local outer = FrameContainer:new{
        width = w, height = h,
        padding = 0, margin = 0,
        bordersize = outer_bw,
        color = selected and CHARCOAL or LIGHT_BORDER,
        background = Blitbuffer.COLOR_WHITE,
        radius = r_out,
        [1] = CenterContainer:new{
            dimen = Geom:new{ w = w - outer_bw * 2, h = h - outer_bw * 2 },
            [1] = inner_rect,
        },
    }
    local cont = InputContainer:new{ dimen = Geom:new{ w = w, h = h }, [1] = outer }
    cont.ges_events = {
        Tap = { GestureRange:new{ ges = "tap", range = function() return cont.dimen end } },
    }
    function cont:onTap()
        if on_tap then on_tap() end
        return true
    end
    if on_hold then
        cont.ges_events.Hold = { GestureRange:new{ ges = "hold", range = function() return cont.dimen end } }
        function cont:onHold()
            on_hold()
            return true
        end
    end
    return cont
end

local function makeSvgIcon(plugin_dir, icon_name, sz, fallback_face)
    local icon_file = plugin_dir .. "/icons/" .. icon_name
    local f = io.open(icon_file, "r")
    if f then
        f:close()
        return ImageWidget:new{
            file = icon_file,
            width = sz, height = sz,
            scale_factor = 0,
            alpha = true,
        }
    end
    return TextWidget:new{ text = "•", face = fallback_face, fgcolor = CHARCOAL }
end

local function makeCircleToolButton(plugin_dir, icon_name, diameter, selected, fallback_face, on_tap)
    local bw = selected and 2 or 1
    local icon_sz = math.max(14, math.floor(diameter * 0.54))
    local fr = FrameContainer:new{
        width = diameter, height = diameter,
        bordersize = bw,
        color = selected and ACTIVE_ACCENT or HAIRLINE,
        background = selected and ACTIVE_TINT or Blitbuffer.COLOR_WHITE,
        radius = math.max(0, math.floor(diameter / 2) - bw - 1),
        padding = 0, margin = 0,
        [1] = CenterContainer:new{
            dimen = Geom:new{ w = diameter - bw * 2, h = diameter - bw * 2 },
            [1] = makeSvgIcon(plugin_dir, icon_name, icon_sz, fallback_face),
        },
    }
    local cont = InputContainer:new{ dimen = Geom:new{ w = diameter, h = diameter }, [1] = fr }
    cont.ges_events = { Tap = { GestureRange:new{ ges = "tap", range = function() return cont.dimen end } } }
    function cont:onTap() on_tap(); return true end
    return cont
end

-- ============================================================================
-- Soft Pen Type Picker Popup (opens OVER the PopupPanel, with top-right ×)
-- ============================================================================
local function showPenTypePicker(plugin, tr, anchor_dimen, on_picked)
    local _ = tr
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    local sc = function(v) return Screen:scaleBySize(v) end
    local target_w = (anchor_dimen and anchor_dimen.w) and math.max(sc(250), anchor_dimen.w) or sc(320)
    local dlg_w = math.min(sw - sc(24), target_w)
    local pad = sc(16)
    local inner_w = dlg_w - pad * 2
    local cur_style = plugin.current_pen_style or PenEngine.STYLE_FINELINER
    local cur_col = plugin.tool_settings[TOOL_PEN] and plugin.tool_settings[TOOL_PEN].color or Blitbuffer.COLOR_BLACK
    local cur_w = plugin.tool_settings[TOOL_PEN] and plugin.tool_settings[TOOL_PEN].width or 3
    local dialog

    local body = VerticalGroup:new{ align = "left" }

    -- Header row with title on left and Close (×) button on top-right
    local close_sz = sc(30)
    local title_w = TextWidget:new{
        text = _("PEN TYPE"),
        face = Font:getFace("cfont", 16),
        bold = true,
        fgcolor = CHARCOAL,
        max_width = math.max(80, inner_w - close_sz - sc(8)),
    }
    local close_btn = makeSoftPill("×", close_sz, close_sz, Font:getFace("infofont", 15), false, function()
        if dialog then UIManager:close(dialog) end
    end)
    table.insert(body, HorizontalGroup:new{
        align = "center",
        title_w,
        HorizontalSpan:new{ width = math.max(sc(6), inner_w - title_w:getSize().w - close_sz) },
        close_btn,
    })
    table.insert(body, VerticalSpan:new{ width = sc(10) })

    local full_names = {
        fineliner   = _("Fineliner"),
        ballpoint   = _("Ballpoint"),
        fountain    = _("Fountain"),
        calligraphy = _("Calligraphy"),
        pencil      = _("Graphite"),
    }

    for i, st in ipairs(PenEngine.STYLES_ORDER) do
        local sid = st.id
        local sel = (cur_style == sid)
        local row_h = sc(44)
        local sample_w = sc(74)
        local name_w = TextWidget:new{
            text = (sel and "✓  " or "    ") .. (full_names[sid] or _(st.label_key)),
            face = Font:getFace("cfont", 15),
            bold = sel,
            fgcolor = CHARCOAL,
            max_width = math.max(60, inner_w - sample_w - sc(24)),
        }
        local sample = PenCase.PenPreviewWidget:new{
            width = sample_w,
            height = sc(28),
            style = sid,
            stroke_width = math.min(6, cur_w),
            color = cur_col,
            is_marker = false,
        }
        local sp = math.max(sc(6), inner_w - sc(18) - name_w:getSize().w - sample_w)
        local row_inner = HorizontalGroup:new{
            align = "center",
            name_w,
            HorizontalSpan:new{ width = sp },
            sample,
        }
        local row_card = InputContainer:new{
            dimen = Geom:new{ w = inner_w, h = row_h },
            [1] = FrameContainer:new{
                width = inner_w, height = row_h,
                bordersize = sel and 2 or 1,
                color = sel and CHARCOAL or HAIRLINE,
                background = sel and ACTIVE_BG or Blitbuffer.COLOR_WHITE,
                radius = sc(12),
                padding_left = sc(8),
                padding_right = sc(8),
                padding_top = 0,
                padding_bottom = 0,
                [1] = CenterContainer:new{
                    dimen = Geom:new{ w = inner_w - sc(18), h = row_h - 4 },
                    [1] = row_inner,
                },
            },
        }
        row_card.ges_events = { Tap = { GestureRange:new{ ges = "tap", range = function() return row_card.dimen end } } }
        function row_card:onTap()
            plugin:setPenStyle(sid)
            UIManager:close(dialog)
            if on_picked then on_picked(sid) end
            return true
        end
        table.insert(body, row_card)
        if i < #PenEngine.STYLES_ORDER then
            table.insert(body, VerticalSpan:new{ width = sc(7) })
        end
    end

    local card = FrameContainer:new{
        bordersize = 1,
        color = SOFT_BORDER,
        background = Blitbuffer.COLOR_WHITE,
        radius = sc(18),
        padding = pad,
        [1] = body,
    }

    dialog = InputContainer:new{
        modal = true,
        dimen = Geom:new{ x = 0, y = 0, w = sw, h = sh },
        [1] = card,
    }
    dialog._card = card
    dialog._anchor = anchor_dimen
    dialog.ges_events = {
        TapClose = { GestureRange:new{ ges = "tap", range = function() return dialog.dimen end } },
    }
    function dialog:paintTo(bb, _x, _y)
        local sz = self._card:getSize()
        local margin = sc(10)
        local px, py
        if self._anchor then
            px = math.floor(self._anchor.x + (self._anchor.w - sz.w) / 2)
            py = math.floor(self._anchor.y + (self._anchor.h - sz.h) / 2)
        else
            px = math.floor((sw - sz.w) / 2)
            py = math.floor((sh - sz.h) / 2)
        end
        px = math.max(margin, math.min(sw - sz.w - margin, px))
        py = math.max(margin, math.min(sh - sz.h - margin, py))
        self._card:paintTo(bb, px, py)
        self._card.dimen = Geom:new{ x = px, y = py, w = sz.w, h = sz.h }
    end
    function dialog:onShow()
        UIManager:setDirty(self, function() return "flashui", self._card.dimen or self.dimen end)
        return true
    end
    function dialog:onCloseWidget()
        UIManager:setDirty("all", function() return "ui", self._card.dimen or self.dimen end)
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
end

-- ============================================================================
-- Parallel Quick Color Popover for DockedStrip
-- Opens vertically beside Left/Right strip, horizontally below Top strip.
-- ============================================================================
local function showDockedColorPopover(plugin, tr, dock_ref)
    local _ = tr
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    local sc = function(v) return Screen:scaleBySize(v) end
    local is_top = (dock_ref.position == "top")
    local active_tool = plugin.current_tool or TOOL_PEN
    local cur_cname = plugin.tool_settings[active_tool] and plugin.tool_settings[active_tool].color_name
    local cur_col = plugin.tool_settings[active_tool] and plugin.tool_settings[active_tool].color or Blitbuffer.COLOR_BLACK
    local theme_col = (not is_eraser and cur_col) or (plugin.tool_settings[TOOL_PEN] and plugin.tool_settings[TOOL_PEN].color) or Blitbuffer.COLOR_BLACK
    setActiveAccent(theme_col)
    local popover

    local sw_w = is_top and sc(34) or sc(32)
    local sw_h = is_top and sc(26) or sc(26)
    local gap = sc(6)
    local pad = sc(8)
    local rad = sc(7)

    -- Build preset colors (strictly immutable 10 colors)
    local preset_list = {}
    for i = 1, math.min(#plugin.available_colors, 10) do
        preset_list[#preset_list + 1] = plugin.available_colors[i]
    end

    -- Build saved custom colors (separate section)
    local saved_list = {}
    for _, hx in ipairs(plugin.custom_colors or {}) do
        local col = PenEngine.hexToColor(hx)
        if col then
            saved_list[#saved_list + 1] = { name = hx, color = col }
        end
    end

    local function makeGrid(items, is_custom)
        if is_top then
            -- Horizontal layout: rows of 5
            local box = VerticalGroup:new{ align = "center" }
            local row = HorizontalGroup:new{ align = "center" }
            for i, c_info in ipairs(items) do
                if i > 1 and (i - 1) % 5 == 0 then
                    table.insert(box, row)
                    table.insert(box, VerticalSpan:new{ width = gap })
                    row = HorizontalGroup:new{ align = "center" }
                end
                if (i - 1) % 5 > 0 then table.insert(row, HorizontalSpan:new{ width = gap }) end
                local ci = c_info
                local on_hold = is_custom and function()
                    plugin:removeCustomColor(ci.name)
                    UIManager:close(popover)
                    UIManager:nextTick(function() showDockedColorPopover(plugin, _, dock_ref) end)
                end or nil
                table.insert(row, makeColorSwatch(sw_w, sw_h, ci.color, cur_cname == ci.name, rad, function()
                    plugin:setPenColor(ci.color, ci.name)
                    UIManager:close(popover)
                    dock_ref:rebuildInPlace()
                end, on_hold))
            end
            table.insert(box, row)
            return box
        else
            -- Vertical layout: 2 columns x N rows (parallel to vertical side strip)
            local box = VerticalGroup:new{ align = "center" }
            local row = HorizontalGroup:new{ align = "center" }
            for i, c_info in ipairs(items) do
                if i > 1 and (i - 1) % 2 == 0 then
                    table.insert(box, row)
                    table.insert(box, VerticalSpan:new{ width = gap })
                    row = HorizontalGroup:new{ align = "center" }
                end
                if (i - 1) % 2 > 0 then table.insert(row, HorizontalSpan:new{ width = gap }) end
                local ci = c_info
                local on_hold = is_custom and function()
                    plugin:removeCustomColor(ci.name)
                    UIManager:close(popover)
                    UIManager:nextTick(function() showDockedColorPopover(plugin, _, dock_ref) end)
                end or nil
                table.insert(row, makeColorSwatch(sw_w, sw_h, ci.color, cur_cname == ci.name, rad, function()
                    plugin:setPenColor(ci.color, ci.name)
                    UIManager:close(popover)
                    dock_ref:rebuildInPlace()
                end, on_hold))
            end
            table.insert(box, row)
            return box
        end
    end

    local content = is_top and HorizontalGroup:new{ align = "center" } or VerticalGroup:new{ align = "center" }
    table.insert(content, makeGrid(preset_list, false))

    if #saved_list > 0 then
        if is_top then
            table.insert(content, HorizontalSpan:new{ width = sc(8) })
            table.insert(content, LineWidget:new{ dimen = Geom:new{ w = 1, h = sw_h * 2 + gap }, background = HAIRLINE })
            table.insert(content, HorizontalSpan:new{ width = sc(8) })
        else
            table.insert(content, VerticalSpan:new{ width = sc(8) })
            table.insert(content, LineWidget:new{ dimen = Geom:new{ w = sw_w * 2 + gap, h = 1 }, background = HAIRLINE })
            table.insert(content, VerticalSpan:new{ width = sc(8) })
        end
        table.insert(content, makeGrid(saved_list, true))
    end

    -- Small Spectrum shortcut button at the end
    local spec_face = Font:getFace("infofont", 11)
    if is_top then
        table.insert(content, HorizontalSpan:new{ width = sc(8) })
        table.insert(content, makeSoftPill(_("Spectrum"), sc(52), sw_h, spec_face, false, function()
            UIManager:close(popover)
            UIManager:nextTick(function()
                ColorSpectrum.show{
                    title = _("Color Spectrum"),
                    initial_color = cur_col,
                    tr = _,
                    on_pick = function(col, hex) plugin:setPenColor(col, hex); dock_ref:rebuildInPlace() end,
                    on_save = function(col, hex) plugin:saveCustomColor(hex); plugin:setPenColor(col, hex); dock_ref:rebuildInPlace() end,
                }
            end)
        end))
    else
        table.insert(content, VerticalSpan:new{ width = sc(8) })
        table.insert(content, makeSoftPill(_("Spectrum"), sw_w * 2 + gap, sc(26), spec_face, false, function()
            UIManager:close(popover)
            UIManager:nextTick(function()
                ColorSpectrum.show{
                    title = _("Color Spectrum"),
                    initial_color = cur_col,
                    tr = _,
                    on_pick = function(col, hex) plugin:setPenColor(col, hex); dock_ref:rebuildInPlace() end,
                    on_save = function(col, hex) plugin:saveCustomColor(hex); plugin:setPenColor(col, hex); dock_ref:rebuildInPlace() end,
                }
            end)
        end))
    end

    local card = FrameContainer:new{
        bordersize = 1,
        color = SOFT_BORDER,
        background = Blitbuffer.COLOR_WHITE,
        radius = sc(16),
        padding = pad,
        [1] = content,
    }

    popover = InputContainer:new{
        modal = true,
        dimen = Geom:new{ x = 0, y = 0, w = sw, h = sh },
        [1] = card,
    }
    popover._card = card
    popover.ges_events = {
        TapClose = { GestureRange:new{ ges = "tap", range = function() return popover.dimen end } },
    }
    function popover:paintTo(bb, _x, _y)
        local sz = self._card:getSize()
        local dd = dock_ref.dimen
        local margin = sc(8)
        local px, py
        if dd then
            if dock_ref.position == "right" then
                px = dd.x - sz.w - margin
                py = math.floor(dd.y + (dd.h - sz.h) / 2)
            elseif dock_ref.position == "left" then
                px = dd.x + dd.w + margin
                py = math.floor(dd.y + (dd.h - sz.h) / 2)
            else -- "top"
                px = math.floor(dd.x + (dd.w - sz.w) / 2)
                py = dd.y + dd.h + margin
            end
        else
            px = math.floor((sw - sz.w) / 2)
            py = math.floor((sh - sz.h) / 2)
        end
        px = math.max(margin, math.min(sw - sz.w - margin, px))
        py = math.max(margin, math.min(sh - sz.h - margin, py))
        self._card:paintTo(bb, px, py)
        self._card.dimen = Geom:new{ x = px, y = py, w = sz.w, h = sz.h }
    end
    function popover:onShow()
        UIManager:setDirty(self, function() return "flashui", self._card.dimen or self.dimen end)
        return true
    end
    function popover:onCloseWidget()
        UIManager:setDirty("all", function() return "ui", self._card.dimen or self.dimen end)
    end
    function popover:onTapClose(_, ges)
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
    UIManager:show(popover)
end

-- ============================================================================
-- 1. Soft Modern Floating Palette (Ink-Away style smooth MovableContainer!)
-- ============================================================================

local PopupPanel = InputContainer:extend{
    modal = true,
    pencil = nil,
    plugin_dir = nil,
    tr = nil,
    close_callback = nil,
    is_docked_strip = false,
    active_view = "tools", -- "tools" | "pencase"
}

function PopupPanel:buildFrame()
    if self.pencil and self.pencil.modern_ui_enabled then
        return self:buildModernFrame()
    end
    return self:buildClassicFrame()
end

-- ============================================================================
-- 1A. Modern Side-Tabbed Floating Panel (Left vertical tab rail + Right card)
-- ============================================================================
function PopupPanel:buildModernFrame()
    local plugin        = self.pencil
    local _             = self.tr
    local sc            = function(v) return Screen:scaleBySize(v) end
    local sw            = Screen:getWidth()
    local toolbar_scale = G_reader_settings:readSetting("kopencil_toolbar_scale") or 0.55
    local s             = function(v) return math.max(1, math.floor(sc(v * toolbar_scale) + 0.5)) end

    local rail_w        = s(64)
    local content_w     = math.min(sw - rail_w - sc(48), s(370))
    local pad           = s(16)
    local inner_w       = content_w - pad * 2
    local panel_ref     = self

    local fs            = function(pt) return math.max(9, math.floor(pt * toolbar_scale + 0.5)) end
    local title_face    = Font:getFace("cfont", fs(20))
    local sec_face      = Font:getFace("infofont", fs(16))
    local chip_face     = Font:getFace("infofont", fs(18))
    local tiny_face     = Font:getFace("infofont", fs(15))
    local icon_fb       = Font:getFace("cfont", fs(20))

    local active_tool   = plugin.current_tool or TOOL_PEN
    local is_pencase    = (self.active_view == "pencase")
    local is_eraser     = (not is_pencase and active_tool == TOOL_ERASER)
    local active_style  = plugin.current_pen_style or PenEngine.STYLE_FINELINER
    local cur_width     = plugin.tool_settings[active_tool] and plugin.tool_settings[active_tool].width or (is_eraser and 20 or 3)
    local cur_col       = plugin.tool_settings[active_tool] and plugin.tool_settings[active_tool].color or Blitbuffer.COLOR_BLACK
    local theme_col     = (not is_eraser and cur_col) or (plugin.tool_settings[TOOL_PEN] and plugin.tool_settings[TOOL_PEN].color) or Blitbuffer.COLOR_BLACK
    setActiveAccent(theme_col)

    local style_labels = {
        fineliner   = _("Fineliner"),
        ballpoint   = _("Ballpoint"),
        fountain    = _("Fountain"),
        calligraphy = _("Calligraphy"),
        pencil      = _("Graphite"),
    }
    local tool_titles = {
        pen         = _("Pencil"),
        highlighter = _("Marker"),
        accent      = _("Highlight"),
        eraser      = _("Eraser"),
    }

    -- LEFT VERTICAL RAIL (Soft tinted vertical tab sidebar, Samsung Notes / GoodNotes style)
    local rail_btn = s(44)
    local rail_gap = s(8)
    local rail_col = VerticalGroup:new{ align = "center" }

    for i, td in ipairs(TOOL_DEFS) do
        if i > 1 then table.insert(rail_col, VerticalSpan:new{ width = rail_gap }) end
        local tref = td.tool
        local is_sel = (not is_pencase and active_tool == tref)
        table.insert(rail_col, makeCircleToolButton(self.plugin_dir, td.icon, rail_btn, is_sel, icon_fb, function()
            self.active_view = "tools"
            if plugin.current_tool ~= tref then
                plugin:setTool(tref)
            end
            panel_ref:rebuildInPlace()
        end))
    end

    table.insert(rail_col, VerticalSpan:new{ width = rail_gap })
    table.insert(rail_col, makeSoftPill("★", rail_btn, rail_btn, chip_face, is_pencase, function()
        self.active_view = "pencase"
        panel_ref:rebuildInPlace()
    end))

    table.insert(rail_col, VerticalSpan:new{ width = rail_gap })
    table.insert(rail_col, makeSoftPill("☝", rail_btn, rail_btn, chip_face, plugin.finger_mode, function()
        plugin:setFingerMode(not plugin.finger_mode)
        panel_ref:rebuildInPlace()
    end))

    table.insert(rail_col, VerticalSpan:new{ width = s(10) })
    table.insert(rail_col, LineWidget:new{ dimen = Geom:new{ w = rail_btn - s(8), h = 1 }, background = LIGHT_BORDER })
    table.insert(rail_col, VerticalSpan:new{ width = s(10) })

    if plugin.toolbar_show_undo then
        table.insert(rail_col, makeSoftPill("↩", rail_btn, s(34), chip_face, false, function()
            if plugin.undo_stack and #plugin.undo_stack > 0 then
                plugin:undoLastStroke()
            else
                UIManager:show(InfoMessage:new{ text = _("Nothing to undo."), timeout = 1.2 })
            end
        end))
        table.insert(rail_col, VerticalSpan:new{ width = s(6) })
    end

    local gear = InputContainer:new{
        dimen = Geom:new{ w = rail_btn, h = s(34) },
        [1] = FrameContainer:new{
            width = rail_btn, height = s(34),
            bordersize = 1, color = LIGHT_BORDER, background = Blitbuffer.COLOR_WHITE,
            radius = s(12), padding = 0, margin = 0,
            [1] = CenterContainer:new{
                dimen = Geom:new{ w = rail_btn - 2, h = s(34) - 2 },
                [1] = IconWidget:new{ icon = "appbar.settings", width = math.max(12, s(18)), height = math.max(12, s(18)) },
            },
        },
    }
    gear.ges_events = { Tap = { GestureRange:new{ ges = "tap", range = function() return gear.dimen end } } }
    function gear:onTap()
        UIManager:close(plugin._toolbar_widget)
        plugin._toolbar_widget = nil
        UIManager:nextTick(function() plugin:showSettingsDialog() end)
        return true
    end
    table.insert(rail_col, gear)

    -- RIGHT CONTENT PANEL
    local right_inner = VerticalGroup:new{ align = "left" }

    -- Soft drag grip + Header (Active Tab Title + Close ×)
    table.insert(right_inner, CenterContainer:new{
        dimen = Geom:new{ w = inner_w, h = s(7) },
        [1] = FrameContainer:new{
            width = s(44), height = math.max(3, s(4)),
            bordersize = 0, background = LIGHT_BORDER,
            radius = 2, padding = 0, margin = 0,
            [1] = WidgetContainer:new{ dimen = Geom:new{ w = s(44), h = math.max(3, s(4)) } },
        },
    })
    table.insert(right_inner, VerticalSpan:new{ width = s(8) })

    local close_sz = s(34)
    local hdr_title = is_pencase and _("My Pens") or (tool_titles[active_tool] or _("Pencil"))
    local title_w = TextWidget:new{
        text = hdr_title,
        face = title_face,
        bold = true,
        fgcolor = CHARCOAL,
        max_width = math.max(60, inner_w - close_sz - s(8)),
    }
    local close_btn = makeSoftPill("×", close_sz, close_sz, chip_face, false, function()
        UIManager:close(plugin._toolbar_widget)
        plugin._toolbar_widget = nil
    end)
    table.insert(right_inner, HorizontalGroup:new{
        align = "center",
        title_w,
        HorizontalSpan:new{ width = math.max(s(6), inner_w - title_w:getSize().w - close_sz) },
        close_btn,
    })
    table.insert(right_inner, VerticalSpan:new{ width = s(10) })
    table.insert(right_inner, LineWidget:new{ dimen = Geom:new{ w = inner_w, h = 1 }, background = HAIRLINE })
    table.insert(right_inner, VerticalSpan:new{ width = s(12) })

    if not is_pencase then
        -- Pen Type dropdown (only on Pencil tab)
        if active_tool == TOOL_PEN then
            local dd_h = s(38)
            local dd_left = TextWidget:new{
                text = _("PEN TYPE") .. ":  " .. (style_labels[active_style] or _("Fineliner")),
                face = chip_face,
                fgcolor = CHARCOAL,
                max_width = math.max(80, inner_w - s(40)),
            }
            local dd_arrow = TextWidget:new{ text = "▾", face = chip_face, fgcolor = MUTED_TXT }
            local dd_sp = math.max(s(6), inner_w - s(24) - dd_left:getSize().w - dd_arrow:getSize().w)
            local dd_btn = InputContainer:new{
                dimen = Geom:new{ w = inner_w, h = dd_h },
                [1] = FrameContainer:new{
                    width = inner_w, height = dd_h,
                    bordersize = 1, color = LIGHT_BORDER, background = SURFACE_BG,
                    radius = s(12), padding_left = s(12), padding_right = s(12),
                    padding_top = 0, padding_bottom = 0,
                    [1] = CenterContainer:new{
                        dimen = Geom:new{ w = inner_w - s(24), h = dd_h - 2 },
                        [1] = HorizontalGroup:new{
                            align = "center", dd_left, HorizontalSpan:new{ width = dd_sp }, dd_arrow,
                        },
                    },
                },
            }
            dd_btn.ges_events = { Tap = { GestureRange:new{ ges = "tap", range = function() return dd_btn.dimen end } } }
            function dd_btn:onTap()
                showPenTypePicker(plugin, _, panel_ref.dimen, function() panel_ref:rebuildInPlace() end)
                return true
            end
            table.insert(right_inner, dd_btn)
            table.insert(right_inner, VerticalSpan:new{ width = s(12) })
        end

        -- Width slider
        local min_w = is_eraser and 8 or 1
        local max_w = is_eraser and 60 or 15
        local size_lbl = TextWidget:new{
            text = is_eraser and _("ERASER SIZE") or _("PEN SIZE"),
            face = sec_face, bold = true, fgcolor = MUTED_TXT,
        }
        local size_val = TextWidget:new{
            text = tostring(cur_width) .. " px",
            face = sec_face, bold = true, fgcolor = CHARCOAL,
        }
        table.insert(right_inner, HorizontalGroup:new{
            align = "center",
            size_lbl,
            HorizontalSpan:new{ width = math.max(0, inner_w - size_lbl:getSize().w - size_val:getSize().w) },
            size_val,
        })
        table.insert(right_inner, VerticalSpan:new{ width = s(8) })
        local step_sz = s(36)
        local slider
        slider = SliderWidget:new{
            width = math.max(60, inner_w - step_sz * 2 - s(14)),
            height = s(26),
            min_val = min_w, max_val = max_w, value = cur_width,
            callback = function(val)
                plugin:setPenWidth(val)
                size_val:setText(tostring(val) .. " px")
                UIManager:setDirty(panel_ref, function() return "ui", panel_ref.dimen end)
            end,
        }
        local step_d = is_eraser and 4 or 1
        table.insert(right_inner, HorizontalGroup:new{
            align = "center",
            makeSoftPill("−", step_sz, step_sz, chip_face, false, function() slider:setValue(slider.value - step_d, false) end),
            HorizontalSpan:new{ width = s(7) },
            slider,
            HorizontalSpan:new{ width = s(7) },
            makeSoftPill("+", step_sz, step_sz, chip_face, false, function() slider:setValue(slider.value + step_d, false) end),
        })

        -- Quick contextual iOS toggles below width slider (themed with active pen color!)
        if active_tool == TOOL_PEN then
            table.insert(right_inner, VerticalSpan:new{ width = s(10) })
            table.insert(right_inner, ToggleSwitch.buildRow({
                width = inner_w,
                title = _("Straight line"),
                title_size = fs(19),
                checked = plugin.pen_straight_line,
                accent_color = ACTIVE_ACCENT,
                callback = function(v)
                    plugin.pen_straight_line = v
                    plugin:saveSettings()
                end,
            }))
        elseif active_tool == TOOL_HIGHLIGHTER then
            table.insert(right_inner, VerticalSpan:new{ width = s(10) })
            table.insert(right_inner, ToggleSwitch.buildRow({
                width = inner_w,
                title = _("Auto straight line"),
                title_size = fs(19),
                checked = plugin.highlighter_straight_line,
                accent_color = ACTIVE_ACCENT,
                callback = function(v)
                    plugin.highlighter_straight_line = v
                    plugin:saveSettings()
                end,
            }))
            table.insert(right_inner, ToggleSwitch.buildRow({
                width = inner_w,
                title = _("Clean highlighter wash"),
                title_size = fs(19),
                checked = plugin.clean_highlighter_wash,
                accent_color = ACTIVE_ACCENT,
                callback = function(v)
                    plugin.clean_highlighter_wash = v
                    plugin:saveSettings()
                    UIManager:setDirty(plugin.view, "ui")
                end,
            }))
        elseif is_eraser then
            table.insert(right_inner, VerticalSpan:new{ width = s(12) })
            table.insert(right_inner, ToggleSwitch.buildRow({
                width = inner_w,
                title = _("Eraser ring cursor"),
                title_size = fs(19),
                checked = plugin.eraser_ring_enabled,
                accent_color = ACTIVE_ACCENT,
                callback = function(v)
                    plugin.eraser_ring_enabled = v
                    plugin:saveSettings()
                end,
            }))
        end

        -- Colors (5+5 immutable presets + My Saved Colors + Spectrum)
        if not is_eraser then
            table.insert(right_inner, VerticalSpan:new{ width = s(12) })
            local spec_text = _("Color Spectrum") .. " ›"
            local spec_measure = TextWidget:new{ text = spec_text, face = tiny_face }
            local spec_w = math.min(math.floor(inner_w * 0.58), spec_measure:getSize().w + s(20))
            local spec_btn = makeSoftPill(spec_text, spec_w, s(30), tiny_face, false, function()
                UIManager:close(plugin._toolbar_widget)
                plugin._toolbar_widget = nil
                UIManager:nextTick(function()
                    ColorSpectrum.show{
                        title = _("Color Spectrum"),
                        initial_color = cur_col,
                        tr = _,
                        on_pick = function(col, hex)
                            plugin:setPenColor(col, hex)
                            UIManager:nextTick(function() plugin:showToolbarPanel() end)
                        end,
                        on_save = function(col, hex)
                            plugin:saveCustomColor(hex)
                            plugin:setPenColor(col, hex)
                            UIManager:nextTick(function() plugin:showToolbarPanel() end)
                        end,
                    }
                end)
            end)
            local clbl = TextWidget:new{ text = _("PEN COLOR"), face = sec_face, bold = true, fgcolor = MUTED_TXT }
            table.insert(right_inner, HorizontalGroup:new{
                align = "center",
                clbl,
                HorizontalSpan:new{ width = math.max(s(6), inner_w - clbl:getSize().w - spec_w) },
                spec_btn,
            })
            table.insert(right_inner, VerticalSpan:new{ width = s(10) })

            local cur_cname = plugin.tool_settings[active_tool].color_name
            local cols = 5
            local cgap = s(8)
            local sw_w = math.floor((inner_w - cgap * (cols - 1)) / cols)
            local sw_h = math.max(s(26), math.floor(sw_w * 0.62))
            local sw_r = s(9)
            local row = HorizontalGroup:new{ align = "center" }
            local preset_count = math.min(#plugin.available_colors, 10)
            for i = 1, preset_count do
                local c_info = plugin.available_colors[i]
                if i > 1 and (i - 1) % cols == 0 then
                    table.insert(right_inner, row)
                    table.insert(right_inner, VerticalSpan:new{ width = s(8) })
                    row = HorizontalGroup:new{ align = "center" }
                end
                if (i - 1) % cols > 0 then table.insert(row, HorizontalSpan:new{ width = cgap }) end
                table.insert(row, makeColorSwatch(sw_w, sw_h, c_info.color, cur_cname == c_info.name, sw_r, function()
                    plugin:setPenColor(c_info.color, c_info.name)
                    panel_ref:rebuildInPlace()
                end))
            end
            table.insert(right_inner, row)

            local saved_colors = plugin.custom_colors or {}
            if #saved_colors > 0 then
                table.insert(right_inner, VerticalSpan:new{ width = s(10) })
                local saved_lbl = TextWidget:new{ text = _("MY SAVED COLORS"), face = sec_face, bold = true, fgcolor = MUTED_TXT }
                local del_hint = TextWidget:new{ text = _("Hold to delete"), face = tiny_face, fgcolor = MUTED_TXT }
                table.insert(right_inner, HorizontalGroup:new{
                    align = "center",
                    saved_lbl,
                    HorizontalSpan:new{ width = math.max(s(6), inner_w - saved_lbl:getSize().w - del_hint:getSize().w) },
                    del_hint,
                })
                table.insert(right_inner, VerticalSpan:new{ width = s(6) })
                local srow = HorizontalGroup:new{ align = "center" }
                local shown = 0
                for _, hx in ipairs(saved_colors) do
                    local col = PenEngine.hexToColor(hx)
                    if col and shown < 5 then
                        if shown > 0 then table.insert(srow, HorizontalSpan:new{ width = cgap }) end
                        local hex_ref = hx
                        table.insert(srow, makeColorSwatch(sw_w, sw_h, col, cur_cname == hex_ref, sw_r, function()
                            plugin:setPenColor(col, hex_ref)
                            panel_ref:rebuildInPlace()
                        end, function()
                            plugin:removeCustomColor(hex_ref)
                            panel_ref:rebuildInPlace()
                        end))
                        shown = shown + 1
                    end
                end
                table.insert(right_inner, srow)
            end
        end
    else
        -- MY PENS tab inside Modern Layout
        local saved_pens = PenCase.load(_)
        local card_gap = s(10)
        local card_w = math.floor((inner_w - card_gap) / 2)
        local card_h = s(84)
        table.insert(right_inner, TextWidget:new{
            text = _("Tap a pen to use · Hold to edit or delete"),
            face = tiny_face, fgcolor = MUTED_TXT, max_width = inner_w,
        })
        table.insert(right_inner, VerticalSpan:new{ width = s(8) })
        local items = {}
        for i, p in ipairs(saved_pens) do items[#items + 1] = { kind = "pen", pen = p, idx = i } end
        items[#items + 1] = { kind = "add" }
        local max_cards = math.min(#items, 6)
        for row_start = 1, max_cards, 2 do
            local row = HorizontalGroup:new{ align = "center" }
            for col = 0, 1 do
                local item = items[row_start + col]
                if item then
                    if col == 1 then table.insert(row, HorizontalSpan:new{ width = card_gap }) end
                    if item.kind == "pen" then
                        local p, p_idx = item.pen, item.idx
                        local sel = (plugin.active_custom_pen_id == p.id)
                        local pcol = PenEngine.hexToColor(p.color_hex) or Blitbuffer.COLOR_BLACK
                        local bw = sel and 2 or 1
                        local cw_in = card_w - bw * 2 - s(12)
                        local tile = InputContainer:new{
                            dimen = Geom:new{ w = card_w, h = card_h },
                            [1] = FrameContainer:new{
                                width = card_w, height = card_h, bordersize = bw,
                                color = sel and CHARCOAL or HAIRLINE,
                                background = sel and Blitbuffer.COLOR_WHITE or SURFACE_BG,
                                radius = s(12), padding = 0, margin = 0,
                                [1] = CenterContainer:new{
                                    dimen = Geom:new{ w = card_w - bw * 2, h = card_h - bw * 2 },
                                    [1] = VerticalGroup:new{
                                        align = "center",
                                        PenCase.PenPreviewWidget:new{
                                            width = cw_in, height = s(36),
                                            style = p.style or "fineliner",
                                            stroke_width = math.min(8, p.width or 3),
                                            color = pcol, is_marker = (p.tool == TOOL_HIGHLIGHTER),
                                        },
                                        VerticalSpan:new{ width = s(4) },
                                        TextWidget:new{
                                            text = p.name or ("Pen " .. p_idx),
                                            face = chip_face, bold = sel, fgcolor = CHARCOAL, max_width = cw_in,
                                        },
                                    },
                                },
                            },
                        }
                        tile.ges_events = {
                            Tap = { GestureRange:new{ ges = "tap", range = function() return tile.dimen end } },
                            Hold = { GestureRange:new{ ges = "hold", range = function() return tile.dimen end } },
                        }
                        function tile:onTap() plugin:applyCustomPen(p); panel_ref:rebuildInPlace(); return true end
                        function tile:onHold()
                            UIManager:close(plugin._toolbar_widget); plugin._toolbar_widget = nil
                            UIManager:nextTick(function()
                                PenCase.showEditor(plugin, _, p_idx, function(updated)
                                    if updated then plugin:applyCustomPen(updated) end
                                    plugin:showToolbarPanel()
                                end)
                            end)
                            return true
                        end
                        table.insert(row, tile)
                    else
                        local add_card = InputContainer:new{
                            dimen = Geom:new{ w = card_w, h = card_h },
                            [1] = FrameContainer:new{
                                width = card_w, height = card_h, bordersize = 1,
                                color = LIGHT_BORDER, background = SURFACE_BG,
                                radius = s(12), padding = 0, margin = 0,
                                [1] = CenterContainer:new{
                                    dimen = Geom:new{ w = card_w - 2, h = card_h - 2 },
                                    [1] = VerticalGroup:new{
                                        align = "center",
                                        TextWidget:new{ text = "+", face = Font:getFace("cfont", fs(24)), bold = true, fgcolor = CHARCOAL },
                                        TextWidget:new{ text = _("Add Pen"), face = chip_face, fgcolor = CHARCOAL },
                                    },
                                },
                            },
                        }
                        add_card.ges_events = { Tap = { GestureRange:new{ ges = "tap", range = function() return add_card.dimen end } } }
                        function add_card:onTap()
                            UIManager:close(plugin._toolbar_widget); plugin._toolbar_widget = nil
                            UIManager:nextTick(function()
                                PenCase.showEditor(plugin, _, nil, function(new_pen)
                                    if new_pen then plugin:applyCustomPen(new_pen) end
                                    plugin:showToolbarPanel()
                                end)
                            end)
                            return true
                        end
                        table.insert(row, add_card)
                    end
                end
            end
            table.insert(right_inner, row)
            if row_start + 2 <= max_cards then table.insert(right_inner, VerticalSpan:new{ width = card_gap }) end
        end
    end

    local rail_sz = rail_col:getSize()
    local right_sz = right_inner:getSize()
    local body_h = math.max(self._fixed_body_h or 0, rail_sz.h + s(20), right_sz.h + s(24))

    local rail_box = FrameContainer:new{
        width = rail_w,
        height = body_h,
        bordersize = 0,
        background = SURFACE_BG,
        radius = s(18),
        padding_top = s(10),
        padding_bottom = s(10),
        padding_left = 0,
        padding_right = 0,
        [1] = CenterContainer:new{
            dimen = Geom:new{ w = rail_w, h = body_h - s(20) },
            [1] = rail_col,
        },
    }

    local right_box = FrameContainer:new{
        width = content_w,
        height = body_h,
        bordersize = 0,
        background = Blitbuffer.COLOR_WHITE,
        padding_left = pad,
        padding_right = pad,
        padding_top = s(10),
        padding_bottom = s(12),
        [1] = TopContainer:new{
            dimen = Geom:new{ w = inner_w, h = body_h - s(22) },
            [1] = right_inner,
        },
    }

    return FrameContainer:new{
        bordersize = 1,
        color = SOFT_BORDER,
        background = Blitbuffer.COLOR_WHITE,
        radius = s(22),
        padding = s(4),
        [1] = HorizontalGroup:new{
            align = "top",
            rail_box,
            LineWidget:new{ dimen = Geom:new{ w = 1, h = body_h }, background = HAIRLINE },
            right_box,
        },
    }
end

function PopupPanel:buildClassicFrame()
    local plugin        = self.pencil
    local _             = self.tr
    local sc            = function(v) return Screen:scaleBySize(v) end
    local sw            = Screen:getWidth()
    local toolbar_scale = G_reader_settings:readSetting("kopencil_toolbar_scale") or 0.55
    local s             = function(v) return math.max(1, math.floor(sc(v * toolbar_scale) + 0.5)) end

    local panel_w     = math.min(sw - sc(24), s(420))
    local pad         = s(18)
    local inner_w     = panel_w - pad * 2
    local panel_ref   = self

    -- Font:getFace() already applies Screen:scaleBySize internally!
    local fs          = function(pt) return math.max(9, math.floor(pt * toolbar_scale + 0.5)) end
    local tab_face    = Font:getFace("cfont", fs(20))
    local sec_face    = Font:getFace("infofont", fs(17))
    local chip_face   = Font:getFace("infofont", fs(19))
    local tiny_face   = Font:getFace("infofont", fs(16))
    local icon_fb     = Font:getFace("cfont", fs(22))

    local active_tool  = plugin.current_tool or TOOL_PEN
    local is_eraser    = (active_tool == TOOL_ERASER)
    local active_style = plugin.current_pen_style or PenEngine.STYLE_FINELINER
    local cur_width    = plugin.tool_settings[active_tool] and plugin.tool_settings[active_tool].width or (is_eraser and 20 or 3)
    local cur_col      = plugin.tool_settings[active_tool] and plugin.tool_settings[active_tool].color or Blitbuffer.COLOR_BLACK
    local theme_col    = (not is_eraser and cur_col) or (plugin.tool_settings[TOOL_PEN] and plugin.tool_settings[TOOL_PEN].color) or Blitbuffer.COLOR_BLACK
    setActiveAccent(theme_col)

    local style_labels = {
        fineliner   = _("Fineliner"),
        ballpoint   = _("Ballpoint"),
        fountain    = _("Fountain"),
        calligraphy = _("Calligraphy"),
        pencil      = _("Graphite"),
    }

    local inner = VerticalGroup:new{ align = "left" }

    -- Soft drag grip
    table.insert(inner, CenterContainer:new{
        dimen = Geom:new{ w = inner_w, h = s(8) },
        [1] = FrameContainer:new{
            width = s(48), height = math.max(3, s(4)),
            bordersize = 0, background = LIGHT_BORDER,
            radius = 2, padding = 0, margin = 0,
            [1] = WidgetContainer:new{ dimen = Geom:new{ w = s(48), h = math.max(3, s(4)) } },
        },
    })
    table.insert(inner, VerticalSpan:new{ width = s(10) })

    -- Top soft bar: [Tools | My Pens] + [Undo] [Settings] [Close]
    local hdr_h = s(38)
    local act_sz = hdr_h
    local actions = HorizontalGroup:new{ align = "center" }
    local actions_w = 0

    table.insert(actions, makeSoftPill("☝", act_sz, hdr_h, chip_face, plugin.finger_mode, function()
        plugin:setFingerMode(not plugin.finger_mode)
        panel_ref:rebuildInPlace()
    end))
    table.insert(actions, HorizontalSpan:new{ width = s(6) })
    actions_w = actions_w + act_sz + s(6)

    if plugin.toolbar_show_undo then
        table.insert(actions, makeSoftPill("↩", act_sz, hdr_h, chip_face, false, function()
            if plugin.undo_stack and #plugin.undo_stack > 0 then
                plugin:undoLastStroke()
            else
                UIManager:show(InfoMessage:new{ text = _("Nothing to undo."), timeout = 1.2 })
            end
        end))
        table.insert(actions, HorizontalSpan:new{ width = s(6) })
        actions_w = actions_w + act_sz + s(6)
    end

    local gear = InputContainer:new{
        dimen = Geom:new{ w = act_sz, h = hdr_h },
        [1] = FrameContainer:new{
            width = act_sz, height = hdr_h,
            bordersize = 1, color = LIGHT_BORDER, background = SURFACE_BG,
            radius = math.max(0, math.floor(hdr_h / 2) - 2), padding = 0, margin = 0,
            [1] = CenterContainer:new{
                dimen = Geom:new{ w = act_sz - 2, h = hdr_h - 2 },
                [1] = IconWidget:new{ icon = "appbar.settings", width = math.max(12, s(20)), height = math.max(12, s(20)) },
            },
        },
    }
    gear.ges_events = { Tap = { GestureRange:new{ ges = "tap", range = function() return gear.dimen end } } }
    function gear:onTap()
        UIManager:close(plugin._toolbar_widget)
        plugin._toolbar_widget = nil
        UIManager:nextTick(function() plugin:showSettingsDialog() end)
        return true
    end
    table.insert(actions, gear)
    table.insert(actions, HorizontalSpan:new{ width = s(6) })
    actions_w = actions_w + act_sz + s(6)

    table.insert(actions, makeSoftPill("×", act_sz, hdr_h, chip_face, false, function()
        UIManager:close(plugin._toolbar_widget)
        plugin._toolbar_widget = nil
    end))
    actions_w = actions_w + act_sz

    local switch_avail = math.max(80, inner_w - actions_w - s(10))
    local tab_w = math.floor((switch_avail - s(6)) / 2)
    local tabs = HorizontalGroup:new{
        align = "center",
        makeSoftPill(_("Tools"), tab_w, hdr_h, tab_face, self.active_view == "tools", function()
            if self.active_view ~= "tools" then
                self.active_view = "tools"
                panel_ref:rebuildInPlace()
            end
        end),
        HorizontalSpan:new{ width = s(6) },
        makeSoftPill(_("My Pens"), tab_w, hdr_h, tab_face, self.active_view == "pencase", function()
            if self.active_view ~= "pencase" then
                self.active_view = "pencase"
                panel_ref:rebuildInPlace()
            end
        end),
    }

    table.insert(inner, HorizontalGroup:new{
        align = "center",
        tabs,
        HorizontalSpan:new{ width = math.max(0, inner_w - (tab_w * 2 + s(6)) - actions_w) },
        actions,
    })
    table.insert(inner, VerticalSpan:new{ width = s(12) })
    table.insert(inner, LineWidget:new{ dimen = Geom:new{ w = inner_w, h = 1 }, background = HAIRLINE })
    table.insert(inner, VerticalSpan:new{ width = s(14) })

    -- ========================================================================
    -- VIEW A: TOOLS
    -- ========================================================================
    if self.active_view == "tools" then
        -- 1. User's 4 SVG tool icons
        local tool_d = s(60)
        local tool_gap = math.max(s(8), math.floor((inner_w - tool_d * 4) / 3))
        local tool_row = HorizontalGroup:new{ align = "center" }
        for i, td in ipairs(TOOL_DEFS) do
            if i > 1 then table.insert(tool_row, HorizontalSpan:new{ width = tool_gap }) end
            local tref = td.tool
            table.insert(tool_row, makeCircleToolButton(self.plugin_dir, td.icon, tool_d, active_tool == tref, icon_fb, function()
                if plugin.current_tool ~= tref then
                    plugin:setTool(tref)
                    panel_ref:rebuildInPlace()
                end
            end))
        end
        table.insert(inner, CenterContainer:new{
            dimen = Geom:new{ w = inner_w, h = tool_d },
            [1] = tool_row,
        })

        -- 2. Clean Dropdown Row for Pen Type (opens OVER this panel)
        if active_tool == TOOL_PEN then
            table.insert(inner, VerticalSpan:new{ width = s(14) })
            local dd_h = s(40)
            local dd_left = TextWidget:new{
                text = _("PEN TYPE") .. ":  " .. (style_labels[active_style] or _("Fineliner")),
                face = chip_face,
                bold = false,
                fgcolor = CHARCOAL,
                max_width = math.max(80, inner_w - s(44)),
            }
            local dd_arrow = TextWidget:new{
                text = "▾",
                face = chip_face,
                fgcolor = MUTED_TXT,
            }
            local dd_sp = math.max(s(6), inner_w - s(24) - dd_left:getSize().w - dd_arrow:getSize().w)
            local dd_row = HorizontalGroup:new{
                align = "center",
                dd_left,
                HorizontalSpan:new{ width = dd_sp },
                dd_arrow,
            }
            local dd_btn = InputContainer:new{
                dimen = Geom:new{ w = inner_w, h = dd_h },
                [1] = FrameContainer:new{
                    width = inner_w, height = dd_h,
                    bordersize = 1,
                    color = LIGHT_BORDER,
                    background = SURFACE_BG,
                    radius = s(12),
                    padding_left = s(12),
                    padding_right = s(12),
                    padding_top = 0,
                    padding_bottom = 0,
                    [1] = CenterContainer:new{
                        dimen = Geom:new{ w = inner_w - s(24), h = dd_h - 2 },
                        [1] = dd_row,
                    },
                },
            }
            dd_btn.ges_events = { Tap = { GestureRange:new{ ges = "tap", range = function() return dd_btn.dimen end } } }
            function dd_btn:onTap()
                showPenTypePicker(plugin, _, panel_ref.dimen, function()
                    panel_ref:rebuildInPlace()
                end)
                return true
            end
            table.insert(inner, dd_btn)
        end

        -- 3. Width Slider
        table.insert(inner, VerticalSpan:new{ width = s(14) })
        local min_w = is_eraser and 8 or 1
        local max_w = is_eraser and 60 or 15
        local size_lbl = TextWidget:new{
            text = is_eraser and _("ERASER SIZE") or _("PEN SIZE"),
            face = sec_face, bold = true, fgcolor = MUTED_TXT,
        }
        local size_val = TextWidget:new{
            text = tostring(cur_width) .. " px",
            face = sec_face, bold = true, fgcolor = CHARCOAL,
        }
        table.insert(inner, HorizontalGroup:new{
            align = "center",
            size_lbl,
            HorizontalSpan:new{ width = math.max(0, inner_w - size_lbl:getSize().w - size_val:getSize().w) },
            size_val,
        })
        table.insert(inner, VerticalSpan:new{ width = s(8) })

        local step_sz = s(38)
        local slider
        slider = SliderWidget:new{
            width = math.max(60, inner_w - step_sz * 2 - s(16)),
            height = s(28),
            min_val = min_w, max_val = max_w, value = cur_width,
            callback = function(val)
                plugin:setPenWidth(val)
                size_val:setText(tostring(val) .. " px")
                UIManager:setDirty(panel_ref, function() return "ui", panel_ref.dimen end)
            end,
        }
        local step_d = is_eraser and 4 or 1
        table.insert(inner, HorizontalGroup:new{
            align = "center",
            makeSoftPill("−", step_sz, step_sz, chip_face, false, function() slider:setValue(slider.value - step_d, false) end),
            HorizontalSpan:new{ width = s(8) },
            slider,
            HorizontalSpan:new{ width = s(8) },
            makeSoftPill("+", step_sz, step_sz, chip_face, false, function() slider:setValue(slider.value + step_d, false) end),
        })

        -- Contextual iOS toggles below width slider (themed with active pen color!)
        if active_tool == TOOL_PEN then
            table.insert(inner, VerticalSpan:new{ width = s(10) })
            table.insert(inner, ToggleSwitch.buildRow({
                width = inner_w,
                title = _("Straight line"),
                title_size = fs(19),
                checked = plugin.pen_straight_line,
                accent_color = ACTIVE_ACCENT,
                callback = function(v)
                    plugin.pen_straight_line = v
                    plugin:saveSettings()
                end,
            }))
        elseif active_tool == TOOL_HIGHLIGHTER then
            table.insert(inner, VerticalSpan:new{ width = s(10) })
            table.insert(inner, ToggleSwitch.buildRow({
                width = inner_w,
                title = _("Auto straight line"),
                title_size = fs(19),
                checked = plugin.highlighter_straight_line,
                accent_color = ACTIVE_ACCENT,
                callback = function(v)
                    plugin.highlighter_straight_line = v
                    plugin:saveSettings()
                end,
            }))
            table.insert(inner, ToggleSwitch.buildRow({
                width = inner_w,
                title = _("Clean highlighter wash"),
                title_size = fs(19),
                checked = plugin.clean_highlighter_wash,
                accent_color = ACTIVE_ACCENT,
                callback = function(v)
                    plugin.clean_highlighter_wash = v
                    plugin:saveSettings()
                    UIManager:setDirty(plugin.view, "ui")
                end,
            }))
        elseif is_eraser then
            table.insert(inner, VerticalSpan:new{ width = s(12) })
            table.insert(inner, ToggleSwitch.buildRow({
                width = inner_w,
                title = _("Eraser ring cursor"),
                title_size = fs(19),
                checked = plugin.eraser_ring_enabled,
                accent_color = ACTIVE_ACCENT,
                callback = function(v)
                    plugin.eraser_ring_enabled = v
                    plugin:saveSettings()
                end,
            }))
        end

        -- 4. Strictly Immutable 5 + 5 Preset Colors + Dedicated "My Saved Colors" Section
        if not is_eraser then
            table.insert(inner, VerticalSpan:new{ width = s(16) })

            local spec_text = _("Color Spectrum") .. " ›"
            local spec_measure = TextWidget:new{ text = spec_text, face = tiny_face }
            local spec_w = math.min(math.floor(inner_w * 0.58), spec_measure:getSize().w + s(24))
            local spec_btn = makeSoftPill(spec_text, spec_w, s(32), tiny_face, false, function()
                UIManager:close(plugin._toolbar_widget)
                plugin._toolbar_widget = nil
                UIManager:nextTick(function()
                    ColorSpectrum.show{
                        title = _("Color Spectrum"),
                        initial_color = cur_col,
                        tr = _,
                        on_pick = function(col, hex)
                            plugin:setPenColor(col, hex)
                            UIManager:nextTick(function() plugin:showToolbarPanel() end)
                        end,
                        on_save = function(col, hex)
                            plugin:saveCustomColor(hex)
                            plugin:setPenColor(col, hex)
                            UIManager:nextTick(function() plugin:showToolbarPanel() end)
                        end,
                    }
                end)
            end)
            local clbl = TextWidget:new{ text = _("PEN COLOR"), face = sec_face, bold = true, fgcolor = MUTED_TXT }
            table.insert(inner, HorizontalGroup:new{
                align = "center",
                clbl,
                HorizontalSpan:new{ width = math.max(s(6), inner_w - clbl:getSize().w - spec_w) },
                spec_btn,
            })
            table.insert(inner, VerticalSpan:new{ width = s(12) })

            -- Immutable 5 + 5 preset color swatches
            local cur_cname = plugin.tool_settings[active_tool].color_name
            local cols = 5
            local cgap = s(10)
            local sw_w = math.floor((inner_w - cgap * (cols - 1)) / cols)
            local sw_h = math.max(s(28), math.floor(sw_w * 0.62))
            local sw_r = s(10)
            local row = HorizontalGroup:new{ align = "center" }
            local preset_count = math.min(#plugin.available_colors, 10)
            for i = 1, preset_count do
                local c_info = plugin.available_colors[i]
                if i > 1 and (i - 1) % cols == 0 then
                    table.insert(inner, row)
                    table.insert(inner, VerticalSpan:new{ width = s(10) })
                    row = HorizontalGroup:new{ align = "center" }
                end
                if (i - 1) % cols > 0 then table.insert(row, HorizontalSpan:new{ width = cgap }) end
                table.insert(row, makeColorSwatch(sw_w, sw_h, c_info.color, cur_cname == c_info.name, sw_r, function()
                    plugin:setPenColor(c_info.color, c_info.name)
                    panel_ref:rebuildInPlace()
                end))
            end
            table.insert(inner, row)

            -- Dedicated "My Saved Colors" row (never overwrites presets!)
            local saved_colors = plugin.custom_colors or {}
            if #saved_colors > 0 then
                table.insert(inner, VerticalSpan:new{ width = s(12) })
                local saved_lbl = TextWidget:new{ text = _("MY SAVED COLORS"), face = sec_face, bold = true, fgcolor = MUTED_TXT }
                local del_hint = TextWidget:new{ text = _("Hold to delete"), face = tiny_face, fgcolor = MUTED_TXT }
                table.insert(inner, HorizontalGroup:new{
                    align = "center",
                    saved_lbl,
                    HorizontalSpan:new{ width = math.max(s(6), inner_w - saved_lbl:getSize().w - del_hint:getSize().w) },
                    del_hint,
                })
                table.insert(inner, VerticalSpan:new{ width = s(8) })
                local srow = HorizontalGroup:new{ align = "center" }
                local shown = 0
                for _, hx in ipairs(saved_colors) do
                    local col = PenEngine.hexToColor(hx)
                    if col and shown < 5 then
                        if shown > 0 then table.insert(srow, HorizontalSpan:new{ width = cgap }) end
                        local hex_ref = hx
                        table.insert(srow, makeColorSwatch(sw_w, sw_h, col, cur_cname == hex_ref, sw_r, function()
                            plugin:setPenColor(col, hex_ref)
                            panel_ref:rebuildInPlace()
                        end, function()
                            plugin:removeCustomColor(hex_ref)
                            panel_ref:rebuildInPlace()
                        end))
                        shown = shown + 1
                    end
                end
                table.insert(inner, srow)
            end
        end

    -- ========================================================================
    -- VIEW B: MY PENS / PEN CASE
    -- ========================================================================
    else
        local saved_pens = PenCase.load(_)
        local card_gap = s(12)
        local card_w = math.floor((inner_w - card_gap) / 2)
        local card_h = s(90)

        local hint = TextWidget:new{
            text = _("Tap a pen to use · Hold to edit or delete"),
            face = tiny_face,
            fgcolor = MUTED_TXT,
            max_width = inner_w,
        }
        table.insert(inner, hint)
        table.insert(inner, VerticalSpan:new{ width = s(10) })

        local items = {}
        for i, p in ipairs(saved_pens) do
            items[#items + 1] = { kind = "pen", pen = p, idx = i }
        end
        items[#items + 1] = { kind = "add" }

        local max_cards = math.min(#items, 8)
        for row_start = 1, max_cards, 2 do
            local row = HorizontalGroup:new{ align = "center" }
            for col = 0, 1 do
                local item = items[row_start + col]
                if item then
                    if col == 1 then table.insert(row, HorizontalSpan:new{ width = card_gap }) end
                    if item.kind == "pen" then
                        local p = item.pen
                        local p_idx = item.idx
                        local sel = (plugin.active_custom_pen_id == p.id)
                        local pcol = PenEngine.hexToColor(p.color_hex) or Blitbuffer.COLOR_BLACK
                        local bw = sel and 2 or 1
                        local cw_in = card_w - bw * 2 - s(14)
                        local col_box = VerticalGroup:new{
                            align = "center",
                            PenCase.PenPreviewWidget:new{
                                width = cw_in,
                                height = s(40),
                                style = p.style or "fineliner",
                                stroke_width = math.min(8, p.width or 3),
                                color = pcol,
                                is_marker = (p.tool == TOOL_HIGHLIGHTER),
                            },
                            VerticalSpan:new{ width = s(4) },
                            TextWidget:new{
                                text = p.name or ("Pen " .. p_idx),
                                face = chip_face,
                                bold = sel,
                                fgcolor = CHARCOAL,
                                max_width = cw_in,
                            },
                        }
                        local tile = InputContainer:new{
                            dimen = Geom:new{ w = card_w, h = card_h },
                            [1] = FrameContainer:new{
                                width = card_w, height = card_h,
                                bordersize = bw,
                                color = sel and CHARCOAL or HAIRLINE,
                                background = sel and Blitbuffer.COLOR_WHITE or SURFACE_BG,
                                radius = s(14),
                                padding = 0, margin = 0,
                                [1] = CenterContainer:new{
                                    dimen = Geom:new{ w = card_w - bw * 2, h = card_h - bw * 2 },
                                    [1] = col_box,
                                },
                            },
                        }
                        tile.ges_events = {
                            Tap = { GestureRange:new{ ges = "tap", range = function() return tile.dimen end } },
                            Hold = { GestureRange:new{ ges = "hold", range = function() return tile.dimen end } },
                        }
                        function tile:onTap()
                            plugin:applyCustomPen(p)
                            panel_ref:rebuildInPlace()
                            return true
                        end
                        function tile:onHold()
                            UIManager:close(plugin._toolbar_widget)
                            plugin._toolbar_widget = nil
                            UIManager:nextTick(function()
                                PenCase.showEditor(plugin, _, p_idx, function(updated)
                                    if updated then plugin:applyCustomPen(updated) end
                                    plugin:showToolbarPanel()
                                end)
                            end)
                            return true
                        end
                        table.insert(row, tile)
                    else
                        local add_card = InputContainer:new{
                            dimen = Geom:new{ w = card_w, h = card_h },
                            [1] = FrameContainer:new{
                                width = card_w, height = card_h,
                                bordersize = 1,
                                color = LIGHT_BORDER,
                                background = SURFACE_BG,
                                radius = s(14),
                                padding = 0, margin = 0,
                                [1] = CenterContainer:new{
                                    dimen = Geom:new{ w = card_w - 2, h = card_h - 2 },
                                    [1] = VerticalGroup:new{
                                        align = "center",
                                        TextWidget:new{ text = "+", face = Font:getFace("cfont", fs(26)), bold = true, fgcolor = CHARCOAL },
                                        TextWidget:new{ text = _("Add Pen"), face = chip_face, bold = false, fgcolor = CHARCOAL },
                                    },
                                },
                            },
                        }
                        add_card.ges_events = { Tap = { GestureRange:new{ ges = "tap", range = function() return add_card.dimen end } } }
                        function add_card:onTap()
                            UIManager:close(plugin._toolbar_widget)
                            plugin._toolbar_widget = nil
                            UIManager:nextTick(function()
                                PenCase.showEditor(plugin, _, nil, function(new_pen)
                                    if new_pen then plugin:applyCustomPen(new_pen) end
                                    plugin:showToolbarPanel()
                                end)
                            end)
                            return true
                        end
                        table.insert(row, add_card)
                    end
                end
            end
            table.insert(inner, row)
            if row_start + 2 <= max_cards then
                table.insert(inner, VerticalSpan:new{ width = card_gap })
            end
        end
    end

    local inner_h = math.max(self._fixed_inner_h or 0, inner:getSize().h)
    return FrameContainer:new{
        bordersize = 1,
        color = SOFT_BORDER,
        background = Blitbuffer.COLOR_WHITE,
        radius = s(22),
        padding = pad,
        padding_top = s(12),
        padding_bottom = s(18),
        [1] = TopContainer:new{
            dimen = Geom:new{ w = inner_w, h = inner_h },
            [1] = inner,
        },
    }
end

function PopupPanel:measureStandardHeight()
    local plugin = self.pencil
    if not plugin then return end
    local orig_tool = plugin.current_tool
    local orig_view = self.active_view
    local is_modern = (plugin.modern_ui_enabled ~= false)
    local max_h = 0
    local probes = {
        { view = "tools", tool = TOOL_PEN },
        { view = "tools", tool = TOOL_HIGHLIGHTER },
        { view = "tools", tool = TOOL_ACCENT },
        { view = "tools", tool = TOOL_ERASER },
        { view = "pencase", tool = orig_tool },
    }
    self._fixed_body_h = 0
    self._fixed_inner_h = 0
    for _, pr in ipairs(probes) do
        self.active_view = pr.view
        plugin.current_tool = pr.tool
        local fr = self:buildFrame()
        if fr then
            local sz = fr:getSize()
            if sz and sz.h > max_h then max_h = sz.h end
            if fr.free then fr:free() end
        end
    end
    plugin.current_tool = orig_tool
    self.active_view = orig_view
    if max_h > 0 then
        local sc = function(v) return Screen:scaleBySize(v) end
        local toolbar_scale = G_reader_settings:readSetting("kopencil_toolbar_scale") or 0.55
        local s = function(v) return math.max(1, math.floor(sc(v * toolbar_scale) + 0.5)) end
        if is_modern then
            -- FrameContainer has 2px border + s(4)*2 padding around body_h
            self._fixed_body_h = math.max(1, max_h - 2 - s(4) * 2)
        else
            -- Classic FrameContainer has 2px border + s(12) top + s(18) bottom padding around inner_h
            self._fixed_inner_h = math.max(1, max_h - 2 - s(12) - s(18))
        end
    end
end

function PopupPanel:init()
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    self._open_time = time.now()
    self:measureStandardHeight()
    self.frame = self:buildFrame()
    self.movable = MovableContainer:new{ self.frame }
    self[1] = self.movable

    local sz = self.movable:getSize()
    self._base_x = math.floor((sw - sz.w) / 2)
    self._base_y = math.floor(sh * 0.14)

    local saved_x = G_reader_settings:readSetting("kopencil_toolbar_x")
    local saved_y = G_reader_settings:readSetting("kopencil_toolbar_y")
    if saved_x and saved_y and self.movable.setMovedOffset then
        local px = math.max(0, math.min(sw - sz.w, saved_x))
        local py = math.max(0, math.min(sh - sz.h, saved_y))
        self.movable:setMovedOffset({ x = px - self._base_x, y = py - self._base_y })
    end

    if Device:isTouchDevice() then
        self.ges_events = {
            TapCloseOutside = { GestureRange:new{
                ges = "tap",
                range = function() return Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() } end,
            }},
        }
    end
end

function PopupPanel:paintTo(bb, _x, _y)
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    local sz = self.movable:getSize()
    local px = self._base_x or math.floor((sw - sz.w) / 2)
    local py = self._base_y or math.floor(sh * 0.14)
    local o = self.movable.getMovedOffset and self.movable:getMovedOffset()
    if o and (o.x ~= 0 or o.y ~= 0) then
        local ox = math.max(-px, math.min(o.x, sw - sz.w - px))
        local oy = math.max(-py, math.min(o.y, sh - sz.h - py))
        if ox ~= o.x or oy ~= o.y then
            self.movable:setMovedOffset({ x = ox, y = oy })
        end
    end
    self.movable:paintTo(bb, px, py)
    self.dimen = self.movable.dimen
end

function PopupPanel:rebuildInPlace()
    if not self.movable then return end
    local old = self.movable.dimen and self.movable.dimen:copy()
    local moved = self.movable.getMovedOffset and self.movable:getMovedOffset()
    if self.movable.free then self.movable:free() end
    self.frame = self:buildFrame()
    self.movable = MovableContainer:new{ self.frame }
    if moved and self.movable.setMovedOffset then
        self.movable:setMovedOffset(moved)
    end
    self[1] = self.movable
    UIManager:widgetRepaint(self, 0, 0)
    local new = self.movable.dimen
    if old and new and old.x == new.x and old.y == new.y and old.w == new.w and old.h == new.h then
        UIManager:setDirty(self, function() return "ui", new end)
    else
        local region = (old and new) and old:combine(new) or new
        UIManager:setDirty("all", function() return "ui", region end)
    end
end

function PopupPanel:onShow()
    UIManager:setDirty(self, function() return "flashui", self.movable and self.movable.dimen or self.dimen end)
    return true
end

function PopupPanel:onTapCloseOutside(_, ges)
    if self._open_time and time.to_ms(time.now() - self._open_time) < 350 then
        return true
    end
    local d = (self.movable and self.movable.dimen) or self.dimen
    if ges and ges.pos and d then
        local x, y = ges.pos.x, ges.pos.y
        if x >= d.x and x < d.x + d.w and y >= d.y and y < d.y + d.h then
            return false
        end
    end
    UIManager:close(self)
    if self.pencil then self.pencil._toolbar_widget = nil end
    return true
end

function PopupPanel:onCloseWidget()
    local region = (self.movable and self.movable.dimen) or self.dimen
    if region then
        G_reader_settings:saveSetting("kopencil_toolbar_x", region.x)
        G_reader_settings:saveSetting("kopencil_toolbar_y", region.y)
    end
    if self.pencil and self.pencil._toolbar_widget == self then
        self.pencil._toolbar_widget = nil
    end
    UIManager:setDirty("all", function() return "ui", region end)
    if self.movable and self.movable.free then self.movable:free() end
    if self.pencil and self.pencil.refreshQuickTrigger then
        local p = self.pencil
        UIManager:nextTick(function() p:refreshQuickTrigger() end)
    end
    if self.close_callback then self.close_callback() end
end

-- ============================================================================
-- Parallel Quick Pen Case Popover for DockedStrip (★ button)
-- ============================================================================
local function showDockedPenCasePopover(plugin, tr, dock_ref)
    local _ = tr
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    local sc = function(v) return Screen:scaleBySize(v) end
    local saved_pens = PenCase.load(_)
    local pad = sc(12)
    local card_w = sc(126)
    local card_h = sc(62)
    local gap = sc(8)
    local chip_face = Font:getFace("infofont", 13)
    local popover

    local body = VerticalGroup:new{ align = "left" }
    local close_sz = sc(26)
    local title_w = TextWidget:new{
        text = _("My Pens"),
        face = Font:getFace("cfont", 15),
        bold = true,
        fgcolor = CHARCOAL,
    }
    local inner_w = card_w * 2 + gap
    table.insert(body, HorizontalGroup:new{
        align = "center",
        title_w,
        HorizontalSpan:new{ width = math.max(sc(6), inner_w - title_w:getSize().w - close_sz) },
        makeSoftPill("×", close_sz, close_sz, chip_face, false, function()
            if popover then UIManager:close(popover) end
        end),
    })
    table.insert(body, VerticalSpan:new{ width = sc(8) })

    local items = {}
    for i, p in ipairs(saved_pens) do items[#items + 1] = { kind = "pen", pen = p, idx = i } end
    items[#items + 1] = { kind = "add" }

    local max_items = math.min(#items, 6)
    for row_start = 1, max_items, 2 do
        local row = HorizontalGroup:new{ align = "center" }
        for col = 0, 1 do
            local item = items[row_start + col]
            if item then
                if col == 1 then table.insert(row, HorizontalSpan:new{ width = gap }) end
                if item.kind == "pen" then
                    local p, p_idx = item.pen, item.idx
                    local sel = (plugin.active_custom_pen_id == p.id)
                    local pcol = PenEngine.hexToColor(p.color_hex) or Blitbuffer.COLOR_BLACK
                    local bw = sel and 2 or 1
                    local cw_in = card_w - bw * 2 - sc(10)
                    local tile = InputContainer:new{
                        dimen = Geom:new{ w = card_w, h = card_h },
                        [1] = FrameContainer:new{
                            width = card_w, height = card_h, bordersize = bw,
                            color = sel and CHARCOAL or HAIRLINE,
                            background = sel and Blitbuffer.COLOR_WHITE or SURFACE_BG,
                            radius = sc(10), padding = 0, margin = 0,
                            [1] = CenterContainer:new{
                                dimen = Geom:new{ w = card_w - bw * 2, h = card_h - bw * 2 },
                                [1] = VerticalGroup:new{
                                    align = "center",
                                    PenCase.PenPreviewWidget:new{
                                        width = cw_in, height = sc(26),
                                        style = p.style or "fineliner",
                                        stroke_width = math.min(6, p.width or 3),
                                        color = pcol, is_marker = (p.tool == TOOL_HIGHLIGHTER),
                                    },
                                    VerticalSpan:new{ width = sc(2) },
                                    TextWidget:new{
                                        text = p.name or ("Pen " .. p_idx),
                                        face = chip_face, bold = sel, fgcolor = CHARCOAL, max_width = cw_in,
                                    },
                                },
                            },
                        },
                    }
                    tile.ges_events = {
                        Tap = { GestureRange:new{ ges = "tap", range = function() return tile.dimen end } },
                        Hold = { GestureRange:new{ ges = "hold", range = function() return tile.dimen end } },
                    }
                    function tile:onTap()
                        plugin:applyCustomPen(p)
                        UIManager:close(popover)
                        dock_ref:rebuildInPlace()
                        return true
                    end
                    function tile:onHold()
                        UIManager:close(popover)
                        UIManager:nextTick(function()
                            PenCase.showEditor(plugin, _, p_idx, function(updated)
                                if updated then plugin:applyCustomPen(updated) end
                                dock_ref:rebuildInPlace()
                            end)
                        end)
                        return true
                    end
                    table.insert(row, tile)
                else
                    local add_card = InputContainer:new{
                        dimen = Geom:new{ w = card_w, h = card_h },
                        [1] = FrameContainer:new{
                            width = card_w, height = card_h, bordersize = 1,
                            color = LIGHT_BORDER, background = SURFACE_BG,
                            radius = sc(10), padding = 0, margin = 0,
                            [1] = CenterContainer:new{
                                dimen = Geom:new{ w = card_w - 2, h = card_h - 2 },
                                [1] = TextWidget:new{ text = "+ " .. _("Add Pen"), face = chip_face, bold = true, fgcolor = CHARCOAL },
                            },
                        },
                    }
                    add_card.ges_events = { Tap = { GestureRange:new{ ges = "tap", range = function() return add_card.dimen end } } }
                    function add_card:onTap()
                        UIManager:close(popover)
                        UIManager:nextTick(function()
                            PenCase.showEditor(plugin, _, nil, function(new_pen)
                                if new_pen then plugin:applyCustomPen(new_pen) end
                                dock_ref:rebuildInPlace()
                            end)
                        end)
                        return true
                    end
                    table.insert(row, add_card)
                end
            end
        end
        table.insert(body, row)
        if row_start + 2 <= max_items then table.insert(body, VerticalSpan:new{ width = gap }) end
    end

    local card = FrameContainer:new{
        bordersize = 1, color = SOFT_BORDER, background = Blitbuffer.COLOR_WHITE,
        radius = sc(16), padding = pad, [1] = body,
    }
    popover = InputContainer:new{
        modal = true, dimen = Geom:new{ x = 0, y = 0, w = sw, h = sh }, [1] = card,
    }
    popover._card = card
    popover.ges_events = { TapClose = { GestureRange:new{ ges = "tap", range = function() return popover.dimen end } } }
    function popover:paintTo(bb, _x, _y)
        local sz = self._card:getSize()
        local dd = dock_ref.dimen
        local margin = sc(8)
        local px, py
        if dd then
            if dock_ref.position == "right" then
                px = dd.x - sz.w - margin
                py = math.floor(dd.y + (dd.h - sz.h) / 2)
            elseif dock_ref.position == "left" then
                px = dd.x + dd.w + margin
                py = math.floor(dd.y + (dd.h - sz.h) / 2)
            else
                px = math.floor(dd.x + (dd.w - sz.w) / 2)
                py = dd.y + dd.h + margin
            end
        else
            px = math.floor((sw - sz.w) / 2)
            py = math.floor((sh - sz.h) / 2)
        end
        px = math.max(margin, math.min(sw - sz.w - margin, px))
        py = math.max(margin, math.min(sh - sz.h - margin, py))
        self._card:paintTo(bb, px, py)
        self._card.dimen = Geom:new{ x = px, y = py, w = sz.w, h = sz.h }
    end
    function popover:onShow()
        UIManager:setDirty(self, function() return "flashui", self._card.dimen or self.dimen end)
        return true
    end
    function popover:onCloseWidget()
        UIManager:setDirty("all", function() return "ui", self._card.dimen or self.dimen end)
    end
    function popover:onTapClose(_, ges)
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
    UIManager:show(popover)
end

-- ============================================================================
-- 2. Soft Floating Pill Dock (Right / Left / Top)
--    With Pen Type picker + ★ My Pens + `<` `>` Page Turns + Tap Color Palette!
-- ============================================================================

local DockedStrip = InputContainer:extend{
    pencil = nil,
    plugin_dir = nil,
    tr = nil,
    position = "right",
    modal = false,
    is_docked_strip = true,
}

function DockedStrip:buildFrame()
    local plugin = self.pencil
    local _ = self.tr
    local sc = function(v) return Screen:scaleBySize(v) end
    local is_top = (self.position == "top")
    local active_tool = plugin.current_tool or TOOL_PEN
    local is_eraser = (active_tool == TOOL_ERASER)
    local cur_col = plugin.tool_settings[active_tool] and plugin.tool_settings[active_tool].color or Blitbuffer.COLOR_BLACK
    local theme_col = (not is_eraser and cur_col) or (plugin.tool_settings[TOOL_PEN] and plugin.tool_settings[TOOL_PEN].color) or Blitbuffer.COLOR_BLACK
    setActiveAccent(theme_col)

    local btn_sz = sc(38)
    local gap = sc(5)
    local pad = sc(7)
    local chip_face = Font:getFace("infofont", 12)
    local icon_fb = Font:getFace("cfont", 14)

    local group = is_top and HorizontalGroup:new{ align = "center" } or VerticalGroup:new{ align = "center" }
    local function addGap(px)
        table.insert(group, is_top and HorizontalSpan:new{ width = px or gap } or VerticalSpan:new{ width = px or gap })
    end
    local function addDiv()
        table.insert(group, LineWidget:new{
            dimen = is_top and Geom:new{ w = 1, h = btn_sz - sc(10) } or Geom:new{ w = btn_sz - sc(10), h = 1 },
            background = HAIRLINE,
        })
    end

    local dock_ref = self

    -- 4 SVG Tool Buttons
    for i, td in ipairs(TOOL_DEFS) do
        if i > 1 then addGap(sc(4)) end
        local tref = td.tool
        table.insert(group, makeCircleToolButton(self.plugin_dir, td.icon, btn_sz, active_tool == tref, icon_fb, function()
            if plugin.current_tool ~= tref then
                plugin:setTool(tref)
                dock_ref:rebuildInPlace()
            end
        end))
    end

    -- Contextual quick toggles on the strip (themed with active pen color!) + ★ My Pens
    if active_tool == TOOL_PEN then
        addGap(sc(4))
        table.insert(group, makeSoftPill("✎▾", btn_sz, sc(26), chip_face, false, function()
            UIManager:nextTick(function()
                showPenTypePicker(plugin, _, dock_ref.dimen, function()
                    dock_ref:rebuildInPlace()
                end)
            end)
        end))
        addGap(sc(4))
        table.insert(group, makeSoftPill("━", btn_sz, sc(26), chip_face, plugin.pen_straight_line == true, function()
            plugin.pen_straight_line = not plugin.pen_straight_line
            plugin:saveSettings()
            dock_ref:rebuildInPlace()
        end))
    elseif active_tool == TOOL_HIGHLIGHTER then
        addGap(sc(4))
        table.insert(group, makeSoftPill("━", btn_sz, sc(26), chip_face, plugin.highlighter_straight_line == true, function()
            plugin.highlighter_straight_line = not plugin.highlighter_straight_line
            plugin:saveSettings()
            dock_ref:rebuildInPlace()
        end))
        addGap(sc(4))
        table.insert(group, makeSoftPill("✦", btn_sz, sc(26), chip_face, plugin.clean_highlighter_wash == true, function()
            plugin.clean_highlighter_wash = not plugin.clean_highlighter_wash
            plugin:saveSettings()
            UIManager:setDirty(plugin.view, "ui")
            dock_ref:rebuildInPlace()
        end))
    elseif is_eraser then
        addGap(sc(4))
        table.insert(group, makeSoftPill("○", btn_sz, sc(26), chip_face, plugin.eraser_ring_enabled == true, function()
            plugin.eraser_ring_enabled = not plugin.eraser_ring_enabled
            plugin:saveSettings()
            dock_ref:rebuildInPlace()
        end))
    end
    addGap(sc(4))
    table.insert(group, makeSoftPill("★", btn_sz, sc(28), chip_face, false, function()
        UIManager:nextTick(function()
            showDockedPenCasePopover(plugin, _, dock_ref)
        end)
    end))

    addGap(); addDiv(); addGap()

    -- Color Swatch: Tap = parallel preset+saved palette, Hold = full Color Spectrum
    if not is_eraser then
        local orb_sz = sc(30)
        table.insert(group, makeColorSwatch(orb_sz, sc(24), cur_col, true, sc(7), function()
            UIManager:nextTick(function()
                showDockedColorPopover(plugin, _, dock_ref)
            end)
        end, function()
            UIManager:nextTick(function()
                ColorSpectrum.show{
                    title = _("Color Spectrum"),
                    initial_color = cur_col,
                    tr = _,
                    on_pick = function(col, hex) plugin:setPenColor(col, hex); dock_ref:rebuildInPlace() end,
                    on_save = function(col, hex) plugin:saveCustomColor(hex); plugin:setPenColor(col, hex); dock_ref:rebuildInPlace() end,
                }
            end)
        end))
        addGap(sc(5))
    end

    -- Width Controls
    local min_w = is_eraser and 8 or 1
    local max_w = is_eraser and 60 or 15
    local step_d = is_eraser and 4 or 1
    local cur_w = plugin.tool_settings[active_tool] and plugin.tool_settings[active_tool].width or (is_eraser and 20 or 3)
    local sm = sc(25)

    table.insert(group, makeSoftPill("+", sm, sm, chip_face, false, function()
        local nw = math.min(max_w, cur_w + step_d)
        if nw ~= cur_w then plugin:setPenWidth(nw); dock_ref:rebuildInPlace() end
    end))
    addGap(sc(2))
    table.insert(group, TextWidget:new{ text = tostring(cur_w), face = chip_face, bold = true, fgcolor = CHARCOAL })
    addGap(sc(2))
    table.insert(group, makeSoftPill("−", sm, sm, chip_face, false, function()
        local nw = math.max(min_w, cur_w - step_d)
        if nw ~= cur_w then plugin:setPenWidth(nw); dock_ref:rebuildInPlace() end
    end))

    addGap(); addDiv(); addGap()

    -- Built-in Page Turn Buttons (< and >) so page turning ALWAYS works
    local nav_h = sc(26)
    local nav_w = is_top and sc(28) or btn_sz
    local function turnPage(delta)
        if plugin and plugin.ui and plugin.ui.handleEvent then
            plugin.ui:handleEvent(Event:new("GotoViewRel", delta))
            UIManager:setDirty("all", "ui")
        end
    end
    table.insert(group, makeSoftPill("<", nav_w, nav_h, chip_face, false, function() turnPage(-1) end))
    addGap(sc(3))
    table.insert(group, makeSoftPill(">", nav_w, nav_h, chip_face, false, function() turnPage(1) end))

    addGap(); addDiv(); addGap()

    -- Finger drawing on/off
    table.insert(group, makeSoftPill("☝", btn_sz, sc(28), chip_face, plugin.finger_mode, function()
        plugin:setFingerMode(not plugin.finger_mode)
        dock_ref:rebuildInPlace()
    end))
    addGap(sc(4))

    -- Undo, Full Panel, Settings, Close
    if plugin.toolbar_show_undo then
        table.insert(group, makeSoftPill("↩", btn_sz, sc(28), chip_face, false, function()
            if plugin.undo_stack and #plugin.undo_stack > 0 then plugin:undoLastStroke() end
        end))
        addGap(sc(4))
    end

    table.insert(group, makeSoftPill("⤢", btn_sz, sc(26), chip_face, false, function()
        local saved_pos = plugin.toolbar_position
        if plugin._toolbar_widget then
            UIManager:close(plugin._toolbar_widget)
            plugin._toolbar_widget = nil
        end
        plugin.toolbar_position = "popup"
        UIManager:nextTick(function()
            plugin:showToolbarPanel()
            plugin.toolbar_position = saved_pos
        end)
    end))
    addGap(sc(4))

    local gear_cont = InputContainer:new{
        dimen = Geom:new{ w = btn_sz, h = sc(28) },
        [1] = FrameContainer:new{
            width = btn_sz, height = sc(28),
            bordersize = 1, color = LIGHT_BORDER, background = SURFACE_BG,
            radius = sc(10), padding = 0, margin = 0,
            [1] = CenterContainer:new{
                dimen = Geom:new{ w = btn_sz - 2, h = sc(28) - 2 },
                [1] = IconWidget:new{ icon = "appbar.settings", width = sc(16), height = sc(16) },
            },
        },
    }
    gear_cont.ges_events = { Tap = { GestureRange:new{ ges = "tap", range = function() return gear_cont.dimen end } } }
    function gear_cont:onTap()
        UIManager:nextTick(function() plugin:showSettingsDialog() end)
        return true
    end
    table.insert(group, gear_cont)
    addGap(sc(4))

    table.insert(group, makeSoftPill("×", btn_sz, sc(26), chip_face, false, function()
        UIManager:close(plugin._toolbar_widget)
        plugin._toolbar_widget = nil
    end))

    return FrameContainer:new{
        bordersize = 1,
        color = SOFT_BORDER,
        background = Blitbuffer.COLOR_WHITE,
        radius = sc(20),
        padding = pad,
        [1] = group,
    }
end

function DockedStrip:computePosition(fw, fh)
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    local edge = Screen:scaleBySize(8)
    if self.position == "left" then
        return edge, math.max(edge, math.floor((sh - fh) / 2))
    elseif self.position == "top" then
        return math.max(edge, math.floor((sw - fw) / 2)), edge
    else
        return math.max(edge, sw - fw - edge), math.max(edge, math.floor((sh - fh) / 2))
    end
end

function DockedStrip:init()
    local frame = self:buildFrame()
    local sz = frame:getSize()
    local px, py = self:computePosition(sz.w, sz.h)
    self.dimen = Geom:new{ x = px, y = py, w = sz.w, h = sz.h }
    self[1] = frame
end

function DockedStrip:paintTo(bb, x, y)
    if not self[1] then return end
    local sz = self[1]:getSize()
    local px, py = self:computePosition(sz.w, sz.h)
    self.dimen = Geom:new{ x = px, y = py, w = sz.w, h = sz.h }
    self[1]:paintTo(bb, px, py)
end

function DockedStrip:handleEvent(event)
    if not event then return false end
    if event.name == "Gesture" and event.args and event.args[1] then
        local ges = event.args[1]
        if ges.pos and self.dimen then
            local x, y = ges.pos.x, ges.pos.y
            local inside = x >= self.dimen.x and x < self.dimen.x + self.dimen.w
                       and y >= self.dimen.y and y < self.dimen.y + self.dimen.h
            if not inside then
                if self.pencil and self.pencil.ui and self.pencil.ui.handleEvent then
                    local handled = self.pencil.ui:handleEvent(event)
                    if handled then
                        UIManager:setDirty(self, function() return "ui", self.dimen end)
                    end
                    return handled
                end
                return false
            end
        end
    elseif event.name == "KeyPress" or event.name == "KeyRelease" then
        if self.pencil and self.pencil.ui and self.pencil.ui.handleEvent then
            local handled = self.pencil.ui:handleEvent(event)
            if handled then
                UIManager:setDirty(self, function() return "ui", self.dimen end)
            end
            return handled
        end
    end
    return InputContainer.handleEvent(self, event)
end

function DockedStrip:rebuildInPlace()
    local old_dimen = self.dimen and self.dimen:copy() or nil
    local frame = self:buildFrame()
    self[1] = frame
    local sz = frame:getSize()
    local px, py = self:computePosition(sz.w, sz.h)
    self.dimen = Geom:new{ x = px, y = py, w = sz.w, h = sz.h }
    local dirty_box = self.dimen
    if old_dimen then
        local x0 = math.min(old_dimen.x, self.dimen.x)
        local y0 = math.min(old_dimen.y, self.dimen.y)
        local x1 = math.max(old_dimen.x + old_dimen.w, self.dimen.x + self.dimen.w)
        local y1 = math.max(old_dimen.y + old_dimen.h, self.dimen.y + self.dimen.h)
        dirty_box = Geom:new{ x = x0, y = y0, w = x1 - x0, h = y1 - y0 }
    end
    UIManager:setDirty("all", function() return "ui", dirty_box end)
end

function DockedStrip:onShow()
    UIManager:setDirty(self, function() return "flashui", self.dimen end)
    return true
end

function DockedStrip:onCloseWidget()
    if self.pencil and self.pencil._toolbar_widget == self then
        self.pencil._toolbar_widget = nil
    end
    UIManager:setDirty("all", function() return "ui", self.dimen end)
    if self.pencil and self.pencil.refreshQuickTrigger then
        local p = self.pencil
        UIManager:nextTick(function() p:refreshQuickTrigger() end)
    end
end

function ToolbarUI.show(plugin, plugin_dir, tr)
    if plugin._toolbar_widget then
        UIManager:close(plugin._toolbar_widget)
        plugin._toolbar_widget = nil
    end
    local pos = plugin.toolbar_position or "popup"
    local widget
    if pos == "right" or pos == "left" or pos == "top" then
        widget = DockedStrip:new{
            pencil = plugin,
            plugin_dir = plugin_dir,
            tr = tr,
            position = pos,
        }
    else
        widget = PopupPanel:new{
            pencil = plugin,
            plugin_dir = plugin_dir,
            tr = tr,
            _open_time = time.now(),
        }
    end
    plugin._toolbar_widget = widget
    UIManager:show(widget)
    return widget
end

return ToolbarUI
