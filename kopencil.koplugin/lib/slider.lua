local InputContainer = require("ui/widget/container/inputcontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local Blitbuffer = require("ffi/blitbuffer")
local Math = require("optmath")
local UIManager = require("ui/uimanager")

local SliderWidget = InputContainer:extend{
    width = 300,
    height = 30,
    min_val = 1,
    max_val = 15,
    value = 3,
    callback = nil,
}

function SliderWidget:init()
    self.dimen = Geom:new{ w = self.width, h = self.height }
    self.ges_events = {
        Tap = { GestureRange:new{ ges = "tap", range = function() return self.dimen end } },
        Pan = { GestureRange:new{ ges = "pan", range = function() return self.dimen end } },
    }
end

function SliderWidget:onTap(arg, ges)
    self:handleInputX(ges.pos.x)
    return true
end

function SliderWidget:onPan(arg, ges)
    self:handleInputX(ges.pos.x)
    return true
end

function SliderWidget:setValue(val, silent)
    local clamped = math.max(self.min_val, math.min(self.max_val, Math.round(val)))
    if clamped ~= self.value then
        self.value = clamped
        if not silent and self.callback then
            self.callback(clamped)
        end
        UIManager:setDirty(self, function() return "ui", self.dimen end)
    end
end

function SliderWidget:handleInputX(screen_x)
    local local_x = screen_x - self.dimen.x
    local r = math.floor(self.height / 2)
    local track_w = math.max(1, self.width - 2 * r)
    local p = math.max(0, math.min(1, (local_x - r) / track_w))
    local val = Math.round(self.min_val + p * (self.max_val - self.min_val))
    self:setValue(val, false)
end

function SliderWidget:paintTo(bb, x, y)
    self.dimen = Geom:new{ x = x, y = y, w = self.width, h = self.height }

    -- Clear background cleanly
    bb:paintRect(x, y, self.width, self.height, Blitbuffer.COLOR_WHITE)

    local r = math.floor(self.height / 2)
    local track_y = y + r
    local track_w = math.max(1, self.width - 2 * r)
    local span = math.max(1, self.max_val - self.min_val)
    local ratio = math.max(0, math.min(1, (self.value - self.min_val) / span))
    local knob_x = x + r + math.floor(track_w * ratio)

    -- Modern rounded-feel track: light gray base + crisp dark filled track
    local track_h = math.max(4, math.floor(self.height * 0.22))
    local half_th = math.floor(track_h / 2)
    bb:paintRect(x + r, track_y - half_th, track_w, track_h, Blitbuffer.Color8(0xCC))

    local fill_w = knob_x - (x + r)
    if fill_w > 0 then
        bb:paintRect(x + r, track_y - half_th, fill_w, track_h, Blitbuffer.COLOR_BLACK)
    end

    -- Crisp modern knob: black ring + white core + subtle center dot
    for row = -r, r do
        local half = math.floor(math.sqrt(r * r - row * row) + 0.5)
        if half > 0 then
            bb:paintRect(knob_x - half, track_y + row, half * 2, 1, Blitbuffer.COLOR_BLACK)
        end
    end
    local inner_r = math.max(1, r - math.max(2, math.floor(r * 0.24)))
    for row = -inner_r, inner_r do
        local half = math.floor(math.sqrt(inner_r * inner_r - row * row) + 0.5)
        if half > 0 then
            bb:paintRect(knob_x - half, track_y + row, half * 2, 1, Blitbuffer.COLOR_WHITE)
        end
    end
end

function SliderWidget:getSize()
    return Geom:new{ w = self.width, h = self.height }
end

return SliderWidget
