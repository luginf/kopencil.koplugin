--[[--
Finger drawing for KOPencil, for readers without a stylus digitizer.

While plugin.finger_mode is on, finger contacts are taken away from KOReader's
gesture detector and fed to Pencil:handleStylusSlot as if they were a pen.

@module kopencil.lib.finger_input
--]]

local Device = require("device")
local Screen = Device.screen

local FingerInput = {}

-- Contacts starting in this top fraction of the screen are left to KOReader,
-- so that the reader menu stays reachable while drawing.
local MENU_STRIP_RATIO = 0.07

local function isStylusSlot(input, slot)
    return slot.tool == 1 or slot.tool == 2 or slot.tool == 3
        or (input.pen_slot ~= nil and slot.slot == input.pen_slot)
end

local function send(plugin, input, slot, id)
    -- Always a copy: "tool" would stick to the real slot inside ev_slots.
    local fake = {
        slot = slot.slot, id = id, x = slot.x, y = slot.y,
        timev = slot.timev, tool = 1, from_finger = true,
    }
    plugin._finger_active = true
    local ok, err = pcall(plugin.handleStylusSlot, plugin, input, fake)
    plugin._finger_active = false
    if not ok then
        require("logger").warn("KOPencil: finger drawing failed:", err)
    end
end

-- Decide, once per contact, who gets it: "draw", "pass" or "swallow".
local function claim(plugin, state, slot)
    if not plugin.finger_mode or not plugin:isEnabled() then return "pass" end
    if state.drawing then return "swallow" end -- one drawing finger at a time
    plugin._finger_active = true
    local x, y = plugin:transformCoordinates(slot.x or 0, slot.y or 0)
    plugin._finger_active = false
    if plugin:isPointInQuickTrigger(x, y) and not plugin._toolbar_widget then
        return "draw" -- handleStylusSlot opens the toolbar
    end
    if y < Screen:getHeight() * MENU_STRIP_RATIO or plugin:isOverlayActive(x, y) then
        return "pass"
    end
    return "draw"
end

--- Return the contacts that KOReader's gesture detector should still see.
function FingerInput.route(plugin, state, input, tevs)
    local kept = {}
    for _, slot in ipairs(tevs) do
        local key = slot.slot
        local owner = state.owners[key]
        local down = slot.id ~= nil and slot.id >= 0
        if not isStylusSlot(input, slot) then
            if not owner and down then
                owner = claim(plugin, state, slot)
                state.owners[key] = owner
                if owner == "draw" then state.drawing = slot end
            end
            if owner == "draw" then
                send(plugin, input, slot, down and slot.id or -1)
            end
            if not down then
                state.owners[key] = nil
                if owner == "draw" then state.drawing = nil end
            end
        end
        if owner ~= "draw" and owner ~= "swallow" then
            table.insert(kept, slot)
        end
    end
    return kept
end

--- Finish the stroke in progress, e.g. when finger mode is switched off.
function FingerInput.release(plugin)
    local state = plugin._finger_state
    if not state or not state.drawing then return end
    local slot = state.drawing
    state.drawing = nil
    state.owners[slot.slot] = "swallow" -- the detector never saw this contact
    send(plugin, Device.input, slot, -1)
end

function FingerInput.install(plugin)
    local input = Device.input
    local detector = input and input.gesture_detector
    if plugin._finger_hook or not detector then return end

    local state = { owners = {} }
    local previous = rawget(detector, "feedEvent")
    local feed = detector.feedEvent
    local hook = function(gd, tevs)
        -- Keep routing after the mode is switched off, until every contact lifts.
        if plugin.finger_mode or next(state.owners) then
            tevs = FingerInput.route(plugin, state, input, tevs)
        end
        return feed(gd, tevs)
    end
    detector.feedEvent = hook
    plugin._finger_state = state
    plugin._finger_hook = { detector = detector, hook = hook, previous = previous }
end

function FingerInput.uninstall(plugin)
    local h = plugin._finger_hook
    if not h then return end
    FingerInput.release(plugin)
    plugin.finger_mode = false
    if rawget(h.detector, "feedEvent") == h.hook then
        rawset(h.detector, "feedEvent", h.previous)
    end
    plugin._finger_hook = nil
    plugin._finger_state = nil
end

return FingerInput
