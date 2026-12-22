--[[--
Modern Pill Toggle Switch Widget & Settings Row Helper for KOPencil (kopencil.koplugin) — Author: yanllsama.
Clean, high-contrast switch designed for e-ink displays.

LuaJIT / Lua 5.1 compatible.
@module kopencil.lib.toggle_switch
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InputContainer = require("ui/widget/container/inputcontainer")
local LeftContainer = require("ui/widget/container/leftcontainer")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local Screen = Device.screen

local floor, max, sqrt = math.floor, math.max, math.sqrt

local ToggleSwitch = InputContainer:extend{
    width = nil,
    height = nil,
    checked = false,
    callback = nil,
    handle_tap = true,
    accent_color = nil,
}

function ToggleSwitch:init()
    self.width = self.width or Screen:scaleBySize(46)
    self.height = self.height or Screen:scaleBySize(24)
    self.dimen = Geom:new{ w = self.width, h = self.height }
    if self.handle_tap then
        self.ges_events = {
            Tap = { GestureRange:new{ ges = "tap", range = function() return self.dimen end } },
        }
    end
end

function ToggleSwitch:getSize()
    return Geom:new{ w = self.width, h = self.height }
end

function ToggleSwitch:toggle()
    self.checked = not self.checked
    if self.callback then
        self.callback(self.checked)
    end
    UIManager:setDirty(self.show_parent or "all", function() return "ui", self.dimen end)
    return true
end

function ToggleSwitch:onTap()
    return self:toggle()
end

local function paintFilledCircle(bb, cx, cy, r, color)
    for row = -r, r do
        local half = floor(sqrt(r * r - row * row) + 0.5)
        if half > 0 then
            bb:paintRect(cx - half, cy + row, half * 2, 1, color)
        end
    end
end

local function paintPill(bb, x, y, w, h, color)
    local r = floor(h / 2)
    local cy = y + r
    local left_cx = x + r
    local right_cx = x + w - r
    if right_cx > left_cx then
        bb:paintRect(left_cx, y, right_cx - left_cx, h, color)
    end
    paintFilledCircle(bb, left_cx, cy, r, color)
    paintFilledCircle(bb, right_cx, cy, r, color)
end

function ToggleSwitch:paintTo(bb, x, y)
    self.dimen = Geom:new{ x = x, y = y, w = self.width, h = self.height }
    local w, h = self.width, self.height
    local r = floor(h / 2)
    local cy = y + r

    bb:paintRect(x, y, w, h, Blitbuffer.COLOR_WHITE)

    if self.checked then
        local fill = self.accent_color or Blitbuffer.COLOR_BLACK
        -- Subtle 1px dark outline ensures even bright yellow/pastel active colors stay crisp on e-ink
        paintPill(bb, x, y, w, h, Blitbuffer.COLOR_DARK_GRAY)
        paintPill(bb, x + 1, y + 1, w - 2, h - 2, fill)
        local pad = max(2, floor(h * 0.12))
        local kr = r - pad
        paintFilledCircle(bb, x + w - r, cy, kr, Blitbuffer.COLOR_DARK_GRAY)
        paintFilledCircle(bb, x + w - r, cy, max(1, kr - 1), Blitbuffer.COLOR_WHITE)
    else
        paintPill(bb, x, y, w, h, Blitbuffer.COLOR_DARK_GRAY)
        local b = max(2, floor(h * 0.08))
        paintPill(bb, x + b, y + b, w - b * 2, h - b * 2, Blitbuffer.Color8(0xE6))
        local pad = max(2, floor(h * 0.12))
        local kr = r - pad
        paintFilledCircle(bb, x + r, cy, kr, Blitbuffer.COLOR_DARK_GRAY)
        paintFilledCircle(bb, x + r, cy, max(1, kr - 1), Blitbuffer.COLOR_WHITE)
    end
end

function ToggleSwitch.buildRow(opts)
    local row_w = opts.width or Screen:scaleBySize(360)
    local toggle_w = Screen:scaleBySize(46)
    local toggle_h = Screen:scaleBySize(24)
    local gap = Screen:scaleBySize(10)
    local text_w = max(80, row_w - toggle_w - gap)

    local toggle = ToggleSwitch:new{
        width = toggle_w,
        height = toggle_h,
        checked = opts.checked and true or false,
        callback = opts.callback,
        handle_tap = false,
        accent_color = opts.accent_color,
    }

    local title_w = TextWidget:new{
        text = opts.title or "",
        face = Font:getFace("cfont", opts.title_size or 16),
        bold = opts.bold,
        max_width = text_w,
        fgcolor = Blitbuffer.COLOR_BLACK,
    }

    local text_col = VerticalGroup:new{ align = "left", title_w }
    if opts.subtitle and opts.subtitle ~= "" then
        local sub_w = TextWidget:new{
            text = opts.subtitle,
            face = Font:getFace("infofont", opts.sub_size or 12),
            max_width = text_w,
            fgcolor = Blitbuffer.COLOR_DARK_GRAY,
        }
        table.insert(text_col, sub_w)
    end

    local content_h = max(toggle_h, text_col:getSize().h)
    local left = LeftContainer:new{
        dimen = Geom:new{ w = text_w, h = content_h },
        text_col,
    }

    local row = HorizontalGroup:new{
        align = "center",
        left,
        HorizontalSpan:new{ width = gap },
        toggle,
    }

    local row_pad = Screen:scaleBySize(4)
    local frame = FrameContainer:new{
        bordersize = 0,
        padding_top = row_pad,
        padding_bottom = row_pad,
        padding_left = 0,
        padding_right = 0,
        row,
    }

    local row_h = max(Screen:scaleBySize(36), frame:getSize().h)
    local container = InputContainer:new{
        dimen = Geom:new{ w = row_w, h = row_h },
        [1] = frame,
    }
    container.ges_events = {
        Tap = { GestureRange:new{ ges = "tap", range = function() return container.dimen end } },
    }
    function container:onTap()
        return toggle:toggle()
    end
    container._toggle = toggle
    return container
end

return ToggleSwitch
