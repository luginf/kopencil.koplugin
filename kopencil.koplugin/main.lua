--[[--
KOPencil plugin for KOReader (kopencil.koplugin).
Author: yanllsama
Smart EPUB & PDF stylus/finger annotation, 6 pen engines, custom pen case, color spectrum, and PDF/PNG export.

@module koplugin.kopencil
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local DataStorage = require("datastorage")
local Device = require("device")
local Dispatcher = require("dispatcher")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local Font = require("ui/font")
local LineWidget = require("ui/widget/linewidget")
local TextWidget = require("ui/widget/textwidget")
local PencilGeometry = require("lib/geometry")
local ReflowAnchor = require("lib/reflow_anchor")
local Recognize = require("lib/recognize")
local EraserRing = require("lib/eraser_ring")
local Wash = require("lib/wash")
local PenEngine = require("lib/pen_engine")
local Storage = require("lib/storage")
local ToolbarUI = require("lib/toolbar_ui")
local SettingsUI = require("lib/settings_ui")
local PDFExport = require("lib/pdf_export")
local Updater = require("lib/updater")
local FingerInput = require("lib/finger_input")
local Screen = Device.screen
local Size = require("ui/size")
local InfoMessage = require("ui/widget/infomessage")
local InputContainer = require("ui/widget/container/inputcontainer")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local ImageWidget = require("ui/widget/imagewidget")
local IconWidget = require("ui/widget/iconwidget")
local Util = require("ffi/util")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local gettext_ = require("gettext")

-- Resolve plugin directory dynamically (safe across Kobo, Kindle, Android, Desktop)
local PLUGIN_DIR
do
    local info = debug.getinfo(1, "S")
    local src = info and info.source
    if src and src:sub(1, 1) == "@" then
        PLUGIN_DIR = src:sub(2):match("^(.*)[/\\][^/\\]+$")
    end
    if not PLUGIN_DIR or PLUGIN_DIR == "" then
        PLUGIN_DIR = DataStorage:getDataDir() .. "/plugins/kopencil.koplugin"
    end
end

local I18n = require("lib/i18n")
local _ = I18n.createTranslator(PLUGIN_DIR)
local T = require("ffi/util").template
local time = require("ui/time")

-- Check if device supports touch input
if not Device:isTouchDevice() then
    return { disabled = true }
end

-- Tool types
local TOOL_PEN = "pen"
local TOOL_HIGHLIGHTER = "highlighter"
local TOOL_ACCENT = "accent"
local TOOL_ERASER = "eraser"

-- Color picker trigger settings
local COLOR_PICKER_DELAY_MS = 650  -- How long pen must be held completely still (milliseconds)
local COLOR_PICKER_TOLERANCE_PIXELS = 10  -- Strict stillness radius (scaled by DPI)

-- Annotation grouping constants
local GROUP_TIME_THRESHOLD_S = 10   -- seconds between strokes to be grouped
local GROUP_SPATIAL_THRESHOLD = 200 -- pixels between bboxes to be grouped

-- Annotation image constants
local IMAGE_CAPTURE_V_MARGIN_PX = 24     -- vertical padding around bbox before clamping
local IMAGE_MIN_HEIGHT_PX = 350          -- floor for captured strip height (legibility)
local IMAGE_MAX_DIM = 1280               -- only downscale captures whose longer side exceeds this
local IMAGE_JPEG_QUALITY = 85
local IMAGE_CAPTURE_DEBOUNCE_S = 4       -- seconds after last stroke before capturing
local IMAGE_BADGE_SIZE = 48              -- on-page badge edge (px) when annotation is stale
local IMAGE_BADGE_HIT_PAD = 32           -- extra pixels around badge for tap hit-test
local IMAGE_BADGE_MARGIN_GAP = 5         -- gap from text/screen edge for margin badge

-- Module-level reference to the most recently initialized Pencil instance.
-- Used by the bookmark-list hook (a class-level monkey-patch installed once)
-- to find the live plugin without coupling to KOReader internals.
local _active_pencil = nil
local _bookmark_hook_installed = false

local Pencil = InputContainer:extend{
    name = "kopencil",
    is_doc_only = true,  -- Only available when a document is open
    current_stroke = nil,
    strokes = nil,       -- All strokes for current document
    current_tool = TOOL_PEN,
    touch_zones_registered = false,
    undo_stack = {},     -- For undo functionality
    eraser_tool_active = false,  -- Track if physical eraser end is in use (via BTN_TOOL_RUBBER)
    eraser_button_active = false,  -- Hardware eraser button held
    eraser_button_deleted = {},    -- Track deletions for undo
    -- Text-highlight state: true while a side-button + pen-drag is building a
    -- KOReader text-highlight selection via ReaderHighlight. Sticky through
    -- pen lift so releasing the side button mid-drag doesn't abort.
    highlighting = false,

    -- Stylus callback for lowest latency (via Input:registerStylusCallback)
    stylus_callback_registered = false,
    finger_mode = false, -- draw with a finger; never saved, off for each book
    pen_down = false,
    erasing = false,  -- Track if currently in erase mode (for finger modifier)
    pen_x = 0,
    pen_y = 0,

    last_refresh_time = 0,
    refresh_interval_ms = 16,  -- Refresh at most every 16ms during drawing (~60fps)
    dirty_region = nil,  -- Accumulated dirty region for batch refresh

    -- Delayed refresh - only refresh after user stops writing
    pending_refresh = nil,
    refresh_delay_ms = 600, -- Wait 600ms after last stroke before final refresh

    -- Debounced save - coalesces full O(N) serialization across consecutive strokes.
    -- Force-flushed on page change, close, and the deferred-work scheduler.
    pending_save = nil,
    save_delay_ms = 1500,
    dirty_groups = nil, -- Set of groups awaiting syncGroupBookmark (id -> group)

    -- Tool settings
    tool_settings = {
        [TOOL_PEN] = {
            width = 3,
            color = nil,  -- Blitbuffer color, set in init
            color_name = "Black",  -- For persistence and display
            alpha = 255,
        },
        [TOOL_HIGHLIGHTER] = {
            width = 20,
            color = nil,  -- Set in init (needs Blitbuffer)
            alpha = 128,
        },
        [TOOL_ACCENT] = {
            width = 20,
            color = nil,  -- Set in init (needs Blitbuffer)
            alpha = 128,
        },
        [TOOL_ERASER] = {
            width = 20,
        },
    },

    -- Side button state
    side_button_down = false,
    side_button_used_for_highlight = false,  -- Track if button was used during a stroke

    -- Color picker state (triggered by holding pen within 5 pixels for 5 seconds)
    color_picker_start_x = nil,  -- Initial X position when pen touched down
    color_picker_start_y = nil,  -- Initial Y position when pen touched down
    color_picker_start_time = nil,  -- Timestamp when pen touched down (nil if moved too far)
    color_picker_check_pending = nil,  -- Scheduled periodic check
    color_picker_showing = false,  -- Whether color picker is currently displayed

    -- Available colors for the pen (initialized in init() with actual Blitbuffer colors)
    available_colors = {},
}

function Pencil:init()
    -- CRITICAL: Add plugin to ReaderUI widget tree so it receives ALL key events
    -- This ensures we catch Eraser button press/release events
    -- Technique borrowed from eraser.koplugin by SimonLiu <simonliu423@gmail.com>
    table.insert(self.ui, self)                -- Add to widget children for event propagation
    table.insert(self.ui.active_widgets, self) -- Always receive events even when hidden

    self.ui.menu:registerToMainMenu(self)
    self.strokes = {}
    self.page_strokes = {}  -- Index: page -> array of stroke indices
    self.annotation_groups = {}  -- Annotation groups for bookmark integration
    self.strokes_loaded = false  -- Set true after successful loadStrokes
    self.undo_stack = {}

    -- Initialize highlighter color (yellow)
    self.tool_settings[TOOL_HIGHLIGHTER].color = Blitbuffer.Color8(0xDD)  -- Light gray for e-ink
    self.tool_settings[TOOL_ACCENT].color = Blitbuffer.ColorRGB32(0x00, 0xAA, 0x66, 0xFF) -- Green by default

    -- Calculate gray value from highlight_lighten_factor setting
    local lighten_factor = G_reader_settings:readSetting("highlight_lighten_factor") or 0.2
    local gray_value = math.floor(255 * (1 - lighten_factor))
    
    -- Patch ReaderHighlight.saveHighlight to prevent color loss during sentence extension
    -- CRITICAL: Always preserve and return orig_saveHighlight's return values (index, item),
    -- otherwise "Add Note" / editNote receives nil index and crashes readerbookmark.lua!
    local ReaderHighlight = require("apps/reader/modules/readerhighlight")
    if ReaderHighlight and not ReaderHighlight._pencil_patched_saveHighlight then
        local orig_saveHighlight = ReaderHighlight.saveHighlight
        ReaderHighlight.saveHighlight = function(rh_self, extend_to_sentence)
            local orig_color = rh_self.selected_text and rh_self.selected_text.color
            local old_saved_color = rh_self.view and rh_self.view.highlight and rh_self.view.highlight.saved_color

            if orig_color and rh_self.view and rh_self.view.highlight then
                rh_self.view.highlight.saved_color = orig_color
            end

            local res = { pcall(orig_saveHighlight, rh_self, extend_to_sentence) }

            if orig_color and rh_self.view and rh_self.view.highlight then
                rh_self.view.highlight.saved_color = old_saved_color
            end

            if not res[1] then error(res[2]) end
            return unpack(res, 2)
        end
        ReaderHighlight._pencil_patched_saveHighlight = true
    end

    -- Available colors for color picker (Blitbuffer color values)
    self.available_colors = {
        { name = "Black", color = Blitbuffer.COLOR_BLACK },
        { name = "Red", color = Blitbuffer.ColorRGB32(0xFF, 0x33, 0x00, 0xFF) },
        { name = "Orange", color = Blitbuffer.ColorRGB32(0xFF, 0x88, 0x00, 0xFF) },
        { name = "Yellow", color = Blitbuffer.ColorRGB32(0xFF, 0xFF, 0x33, 0xFF) },
        { name = "Green", color = Blitbuffer.ColorRGB32(0x00, 0xAA, 0x66, 0xFF) },
        { name = "Olive", color = Blitbuffer.ColorRGB32(0x88, 0xFF, 0x77, 0xFF) },
        { name = "Cyan", color = Blitbuffer.ColorRGB32(0x00, 0xFF, 0xEE, 0xFF) },
        { name = "Blue", color = Blitbuffer.ColorRGB32(0x00, 0x66, 0xFF, 0xFF) },
        { name = "Purple", color = Blitbuffer.ColorRGB32(0xEE, 0x00, 0xFF, 0xFF) },
        { name = "Gray", color = Blitbuffer.Color8(gray_value) },
    }

    -- Available pen widths for the optional experimental width picker.
    -- Gated by self.experimental_pen_width; see loadSettings().
    self.available_widths = {}
    for w = 1, 15 do
        table.insert(self.available_widths, { name = "w" .. w, width = w })
    end

    -- Load tool and stylus button settings
    self:loadSettings()
    self.eraser_ring_state = EraserRing.new()
    Storage.installBookFollow()

    -- Ensure pen color has a default value (black) if not set
    if not self.tool_settings[TOOL_PEN].color then
        self.tool_settings[TOOL_PEN].color = Blitbuffer.COLOR_BLACK
        self.tool_settings[TOOL_PEN].color_name = "Black"
    end

    -- Register as view module to render strokes
    self.view = self.ui.view
    self.view:registerViewModule("kopencil_strokes", self)

    -- Guard ReaderHighlight:showHighlightNoteOrDialog against nil annotation index crash
    if self.ui and self.ui.highlight and type(self.ui.highlight.showHighlightNoteOrDialog) == "function"
            and not self.ui.highlight._kopencil_safe_dialog then
        local rh = self.ui.highlight
        local orig_show = rh.showHighlightNoteOrDialog
        rh._kopencil_safe_dialog = true
        rh.showHighlightNoteOrDialog = function(hl_self, index, ...)
            if index ~= nil and hl_self.ui and hl_self.ui.annotation and hl_self.ui.annotation.annotations then
                if not hl_self.ui.annotation.annotations[index] then
                    logger.warn("KOPencil: prevented nil annotation crash in showHighlightNoteOrDialog for index", tostring(index))
                    return false
                end
            end
            return orig_show(hl_self, index, ...)
        end
    end

    -- Try to load strokes now if doc_settings is ready
    -- (backup: they'll also be loaded in onReaderReady/onReadSettings)
    if self.ui.doc_settings and self.ui.doc_settings.doc_sidecar_dir then
        logger.info("Pencil: doc_settings available in init, loading strokes")
        self:loadStrokes()
    else
        logger.info("Pencil: doc_settings not ready in init, will load in onReaderReady")
    end

    -- Check if plugin is enabled globally and auto-setup
    if self:isEnabled() then
        self:setupPenInput()
    end

    -- Initialize debug logging (if debug mode enabled)
    self:initDebugLog()

    -- Register custom actions for gesture mapping
    Dispatcher:registerAction("kopencil_toggle_finger", {
        category = "none",
        event = "PencilToggleFingerMode",
        title = _("Pencil: toggle finger drawing"),
        reader = true,
    })
    Dispatcher:registerAction("kopencil_toggle_tool", {
        category = "none",
        event = "PencilToggleTool",
        title = _("Pencil: toggle pencil/eraser"),
        reader = true,
    })
    Dispatcher:registerAction("kopencil_toggle_enabled", {
        category = "none",
        event = "PencilToggleEnabled",
        title = _("Pencil: toggle on/off"),
        reader = true,
    })
    Dispatcher:registerAction("pencil_select_pen", {
        category = "none",
        event = "PencilSelectPen",
        title = _("Pencil: select pencil"),
        reader = true,
    })
    Dispatcher:registerAction("kopencil_select_eraser", {
        category = "none",
        event = "PencilSelectEraser",
        title = _("Pencil: select eraser"),
        reader = true,
    })
    Dispatcher:registerAction("kopencil_undo", {
        category = "none",
        event = "PencilUndo",
        title = _("Pencil: undo"),
        reader = true,
    })
    Dispatcher:registerAction("kopencil_show_toolbar", {
        category = "none",
        event = "PencilShowToolbar",
        title = _("Pencil: show toolbar"),
        reader = true,
    })
    Dispatcher:registerAction("kopencil_open_settings", {
        category = "none",
        event = "PencilOpenSettings",
        title = _("Pencil: advanced settings"),
        reader = true,
        separator = true,
    })

    -- Per-instance state for the annotation-image feature
    self.pending_image_captures = {}
    self.image_data_dirty = false
    _active_pencil = self

    -- Install the (class-level, one-time) bookmark list hook so taps on
    -- pencil bookmarks open the saved image.
    self:installBookmarkHook()

    logger.info("Pencil: initialized, enabled =", self:isEnabled(), "tool =", self.current_tool, "strokes =", #self.strokes)
end

-- Dispatcher event handlers (for custom gesture mapping)
function Pencil:onPencilToggleTool()
    self:togglePenEraser()
    return true
end

function Pencil:onPencilToggleEnabled()
    local enabled = self:isEnabled()
    self:setEnabled(not enabled)
    if self:isEnabled() then
        self:setupPenInput()
        UIManager:show(InfoMessage:new{
            text = _("Pencil enabled"),
            timeout = 1,
        })
    else
        self:teardownPenInput()
        UIManager:show(InfoMessage:new{
            text = _("Pencil disabled"),
            timeout = 1,
        })
    end
    return true
end

function Pencil:onPencilSelectPen()
    self.current_tool = TOOL_PEN
    UIManager:show(InfoMessage:new{
        text = _("Pencil tool: pencil"),
        timeout = 1,
    })
    return true
end

function Pencil:onPencilSelectEraser()
    self.current_tool = TOOL_ERASER
    UIManager:show(InfoMessage:new{
        text = _("Eraser selected"),
        timeout = 1,
    })
    return true
end

function Pencil:onPencilUndo()
    self:undoLastStroke()
    return true
end

function Pencil:onPencilShowToolbar()
    self:showToolbarPanel()
    return true
end

-- Install a transparent, zero-core-file-edit NDK MotionEvent proxy on Android so that
-- BOTH older and newer KOReader Android APKs expose:
--   1. Exact hardware tool type per pointer ID (AMotionEvent_getToolType: 2=STYLUS, 4=ERASER, 1=FINGER)
--   2. Live S-Pen / USI stylus side-button state (AMotionEvent_getButtonState: 32=STYLUS_PRIMARY)
--   3. Optional deep signal diagnostics when input_debug_mode (Stylus signal report) is ON
-- This guarantees: S-Pen draws cleanly, finger/palm NEVER draws, and side-button works!
function Pencil:installAndroidStylusProxy()
    if self._android_ndk_proxy_ready then return true end
    local ok_a, android = pcall(require, "android")
    local ok_f, ffi = pcall(require, "ffi")
    local ok_b, bit = pcall(require, "bit")
    if not (ok_a and ok_f and ok_b and type(android) == "table" and android.lib) then
        self._android_ndk_proxy_err = "android/ffi/bit/android.lib unavailable"
        return false
    end

    self._android_pointer_tool = self._android_pointer_tool or {}
    self._android_active_tool = self._android_active_tool or {}
    self._android_consumed_pid = self._android_consumed_pid or {}
    self._android_stylus_btn = false
    self._android_ndk_hits = 0
    self._android_ndk_move_seq = 0

    local real_lib = android._kopencil_real_lib or android.lib
    -- Ensure NDK AMotionEvent / AInputEvent / AKeyEvent helpers are declared in FFI
    local cdefs = {
        { "AMotionEvent_getToolType",    "int32_t AMotionEvent_getToolType(const AInputEvent* motion_event, size_t pointer_index);" },
        { "AMotionEvent_getButtonState", "int32_t AMotionEvent_getButtonState(const AInputEvent* motion_event);" },
        { "AInputEvent_getSource",       "int32_t AInputEvent_getSource(const AInputEvent* event);" },
        { "AMotionEvent_getPressure",    "float AMotionEvent_getPressure(const AInputEvent* motion_event, size_t pointer_index);" },
        { "AMotionEvent_getX",           "float AMotionEvent_getX(const AInputEvent* motion_event, size_t pointer_index);" },
        { "AMotionEvent_getY",           "float AMotionEvent_getY(const AInputEvent* motion_event, size_t pointer_index);" },
        { "AKeyEvent_getKeyCode",        "int32_t AKeyEvent_getKeyCode(const AInputEvent* key_event);" },
        { "AKeyEvent_getAction",         "int32_t AKeyEvent_getAction(const AInputEvent* key_event);" },
    }
    for _, item in ipairs(cdefs) do
        local ok_has = pcall(function() return real_lib[item[1]] end)
        if not ok_has then
            pcall(ffi.cdef, item[2])
        end
    end

    local can_tt  = pcall(function() return real_lib.AMotionEvent_getToolType end)
    local can_btn = pcall(function() return real_lib.AMotionEvent_getButtonState end)
    local can_src = pcall(function() return real_lib.AInputEvent_getSource end)
    local can_prs = pcall(function() return real_lib.AMotionEvent_getPressure end)
    local can_x   = pcall(function() return real_lib.AMotionEvent_getX end)
    local can_y   = pcall(function() return real_lib.AMotionEvent_getY end)
    local can_kc  = pcall(function() return real_lib.AKeyEvent_getKeyCode end)
    local can_ka  = pcall(function() return real_lib.AKeyEvent_getAction end)

    self._android_ndk_caps = {
        tool_type = can_tt,
        button_state = can_btn,
        source = can_src,
        pressure = can_prs,
        xy = (can_x and can_y),
        key_code = can_kc,
        key_action = can_ka,
    }

    if not can_tt then
        self._android_ndk_proxy_err = "AMotionEvent_getToolType unavailable"
        logger.warn("KOPencil: Android NDK AMotionEvent_getToolType unavailable")
        return false
    end

    android._kopencil_real_lib = real_lib
    android._kopencil_plugin = self

    if not android._kopencil_lib_wrapped then
        local orig_getAction       = real_lib.AMotionEvent_getAction
        local orig_getType         = real_lib.AInputEvent_getType
        local orig_getPointerCount = real_lib.AMotionEvent_getPointerCount
        local orig_getPointerId    = real_lib.AMotionEvent_getPointerId
        local orig_getToolType     = real_lib.AMotionEvent_getToolType
        local orig_getButtonState  = can_btn and real_lib.AMotionEvent_getButtonState or nil
        local orig_getSource       = can_src and real_lib.AInputEvent_getSource or nil
        local orig_getPressure     = can_prs and real_lib.AMotionEvent_getPressure or nil
        local orig_getX            = can_x and real_lib.AMotionEvent_getX or nil
        local orig_getY            = can_y and real_lib.AMotionEvent_getY or nil
        local orig_getKeyCode      = can_kc and real_lib.AKeyEvent_getKeyCode or nil
        local orig_getKeyAction    = can_ka and real_lib.AKeyEvent_getAction or nil

        local TOOL_NAMES = { [0] = "UNK", [1] = "FINGER", [2] = "STYLUS", [3] = "MOUSE", [4] = "ERASER" }
        local ACT_NAMES = {
            [0] = "DOWN", [1] = "UP", [2] = "MOVE", [3] = "CANCEL",
            [5] = "PTR_DOWN", [6] = "PTR_UP", [7] = "HOVER_MOVE",
            [9] = "HOVER_ENTER", [10] = "HOVER_EXIT", [11] = "BTN_PRESS", [12] = "BTN_RELEASE",
        }

        local proxy = setmetatable({
            AInputEvent_getType = function(ev)
                local et = orig_getType(ev)
                local p = android._kopencil_plugin
                if p and p.input_debug_mode and ev ~= nil then
                    local et_num = tonumber(et) or -1
                    -- 1 = AINPUT_EVENT_TYPE_KEY (log every Android hardware/S-Pen key event)
                    if et_num == 1 then
                        local kc = orig_getKeyCode and select(2, pcall(orig_getKeyCode, ev)) or -1
                        local ka = orig_getKeyAction and select(2, pcall(orig_getKeyAction, ev)) or -1
                        local src = orig_getSource and select(2, pcall(orig_getSource, ev)) or -1
                        p:writeDebugLog(string.format("NDK_KEY: action=%s keycode=%s source=0x%x",
                            tostring(ka), tostring(kc), tonumber(src) or 0))
                    end
                end
                return et
            end,
            AMotionEvent_getAction = function(motion_event)
                local action_raw = orig_getAction(motion_event)
                local p = android._kopencil_plugin
                if p and motion_event ~= nil then
                    p._android_ndk_hits = (p._android_ndk_hits or 0) + 1
                    local ptr_parts
                    local dbg = (p.input_debug_mode == true)
                    local action_num = tonumber(action_raw) or 0
                    local act_masked = bit.band(action_num, 0xff)
                    local act_idx = bit.rshift(bit.band(action_num, 0xff00), 8)
                    local bs_num = 0
                    if orig_getButtonState then
                        local ok_bs, bs = pcall(orig_getButtonState, motion_event)
                        if ok_bs and bs ~= nil then
                            bs_num = tonumber(bs) or 0
                            -- AMOTION_EVENT_BUTTON_STYLUS_PRIMARY (32) | STYLUS_SECONDARY (64) | SECONDARY (2)
                            p._android_stylus_btn = (bit.band(bs_num, 32) ~= 0)
                                or (bit.band(bs_num, 64) ~= 0)
                                or (bit.band(bs_num, 2) ~= 0)
                        end
                    end

                    local should_log = false
                    if dbg then
                        if act_masked == 2 or act_masked == 7 then
                            p._android_ndk_move_seq = (p._android_ndk_move_seq or 0) + 1
                            if p._android_ndk_move_seq <= 3 or (p._android_ndk_move_seq % 10 == 0)
                                or bs_num ~= p._android_last_logged_bs then
                                should_log = true
                            end
                        else
                            p._android_ndk_move_seq = 0
                            should_log = true
                        end
                        p._android_last_logged_bs = bs_num
                        if should_log then ptr_parts = {} end
                    end

                    local is_touch_act = (act_masked == 0 or act_masked == 5 or act_masked == 2
                        or act_masked == 1 or act_masked == 6 or act_masked == 3)
                    local target_ptr = nil

                    local ok_cnt, cnt = pcall(orig_getPointerCount, motion_event)
                    if ok_cnt and cnt then
                        local n = tonumber(cnt) or 0
                        local map = p._android_pointer_tool
                        for i = 0, n - 1 do
                            local ok_id, pid = pcall(orig_getPointerId, motion_event, i)
                            local ok_t, tt = pcall(orig_getToolType, motion_event, i)
                            if ok_id and ok_t and pid ~= nil and tt ~= nil then
                                local pid_n = tonumber(pid)
                                local tt_n = tonumber(tt)
                                map[pid_n] = tt_n
                                local is_stylus_tt = (tt_n == 2 or tt_n == 4)
                                local need_xy = should_log or (is_touch_act and is_stylus_tt and not p._native_stylus_seen)
                                local px, py, pr
                                if need_xy then
                                    px = orig_getX and select(2, pcall(orig_getX, motion_event, i))
                                    py = orig_getY and select(2, pcall(orig_getY, motion_event, i))
                                    pr = orig_getPressure and select(2, pcall(orig_getPressure, motion_event, i))
                                end
                                if is_touch_act and is_stylus_tt and not p._native_stylus_seen then
                                    if (act_masked == 5 or act_masked == 6) then
                                        if i == act_idx then
                                            target_ptr = { pid = pid_n, tt = tt_n, x = tonumber(px), y = tonumber(py), p = tonumber(pr) }
                                        end
                                    elseif not target_ptr then
                                        target_ptr = { pid = pid_n, tt = tt_n, x = tonumber(px), y = tonumber(py), p = tonumber(pr) }
                                    end
                                end
                                if should_log then
                                    ptr_parts[#ptr_parts + 1] = string.format(
                                        "[i=%d pid=%d tt=%d(%s) xy=(%.0f,%.0f) p=%.2f]",
                                        i, pid_n, tt_n, TOOL_NAMES[tt_n] or "?",
                                        tonumber(px) or -1, tonumber(py) or -1, tonumber(pr) or -1)
                                end
                            end
                        end
                    end

                    if should_log then
                        local src = orig_getSource and select(2, pcall(orig_getSource, motion_event)) or 0
                        p:writeDebugLog(string.format(
                            "NDK_MOTION: act=%d(%s) idx=%d btn=0x%x(%d) src=0x%x %s",
                            act_masked, ACT_NAMES[act_masked] or tostring(act_masked),
                            act_idx, bs_num, bs_num, tonumber(src) or 0,
                            table.concat(ptr_parts or {}, " ")))
                    end

                    -- Direct Android NDK Stylus Dispatch (zero-latency S-Pen / USI stylus + side-button!)
                    -- Finger (tt=1) NEVER enters here. Stylus (tt=2) & Eraser (tt=4) go straight to
                    -- handleStylusSlot; if consumed, return HOVER_MOVE (7) so KOReader ignores it!
                    if target_ptr and target_ptr.x and target_ptr.y then
                        local pid_n = target_ptr.pid
                        local tt_n = target_ptr.tt
                        local is_down = (act_masked == 0 or act_masked == 5)
                        local is_up   = (act_masked == 1 or act_masked == 6 or act_masked == 3)
                        local active_map = p._android_active_tool
                        local consumed_map = p._android_consumed_pid
                        local eff_tool
                        if is_down then
                            if tt_n == 4 then
                                eff_tool = 2 -- ERASER
                            elseif p._android_stylus_btn then
                                eff_tool = 3 -- SIDE BUTTON / HIGHLIGHTER
                            else
                                eff_tool = 1 -- PEN
                            end
                            active_map[pid_n] = eff_tool
                        elseif is_up then
                            -- Keep the stroke's active tool even when BTN_RELEASE fires right before UP!
                            eff_tool = active_map[pid_n] or (tt_n == 4 and 2 or 1)
                            active_map[pid_n] = nil
                        else
                            eff_tool = active_map[pid_n]
                            if not eff_tool then
                                eff_tool = (tt_n == 4) and 2 or (p._android_stylus_btn and 3 or 1)
                                active_map[pid_n] = eff_tool
                            elseif eff_tool == 1 and p._android_stylus_btn then
                                eff_tool = 3
                                active_map[pid_n] = 3
                            end
                        end

                        local slot = {
                            slot = pid_n,
                            id = is_up and -1 or pid_n,
                            x = math.floor(target_ptr.x + 0.5),
                            y = math.floor(target_ptr.y + 0.5),
                            tool = eff_tool,
                            pressure = target_ptr.p,
                        }

                        if is_down then
                            local ok_h, consumed = pcall(p.handleStylusSlot, p, Device.input, slot)
                            if ok_h and consumed then
                                consumed_map[pid_n] = true
                                return 7 -- AMOTION_EVENT_ACTION_HOVER_MOVE (silently ignored by KOReader)
                            else
                                consumed_map[pid_n] = false
                            end
                        elseif is_up then
                            local was_consumed = consumed_map[pid_n]
                            consumed_map[pid_n] = nil
                            if was_consumed then
                                pcall(p.handleStylusSlot, p, Device.input, slot)
                                return 7
                            end
                        else
                            if consumed_map[pid_n] then
                                pcall(p.handleStylusSlot, p, Device.input, slot)
                                return 7
                            end
                        end
                    end
                end
                return action_raw
            end,
        }, {
            __index = real_lib,
        })
        android.lib = proxy
        android._kopencil_lib_wrapped = true
        logger.info("KOPencil: Android NDK stylus/button proxy active (tool_type=true, button_state=", tostring(can_btn), ")")
    end

    self._android_ndk_proxy_ready = true
    return true
end

-- Setup stylus callback for lowest latency pen capture
-- Uses the native Input:registerStylusCallback() API (KOReader 2026.07+) OR a safe
-- runtime Input.handleTouchEv bridge (pre-2026.07 & Android NDK proxy) that intercepts
-- ONLY genuine stylus/eraser slots (tool=1/2/3) while leaving finger/palm completely untouched.
function Pencil:setupStylusCallback()
    FingerInput.install(self)
    if self.stylus_callback_registered then return end

    local Input = Device.input
    if not Input then return end
    local plugin = self
    local is_android = (Device.isAndroid and Device:isAndroid()) and true or false

    -- On Android, attach the transparent NDK proxy so BOTH older and newer KOReader APKs
    -- distinguish S-Pen/stylus vs finger AND detect the S-Pen side barrel button!
    if is_android then
        self:installAndroidStylusProxy()
        if type(Input.event_map) == "table" then
            if not Input.event_map[311] then Input.event_map[311] = "StylusPrimary" end
            if not Input.event_map[312] then Input.event_map[312] = "StylusSecondary" end
            if not Input.event_map[313] then Input.event_map[313] = "StylusTertiary" end
            if not Input.event_map[314] then Input.event_map[314] = "Eraser" end
            if not Input.event_map[331] then Input.event_map[331] = "StylusPrimary" end
            if not Input.event_map[332] then Input.event_map[332] = "StylusSecondary" end
        end
    end

    -- Helper: resolve effective stylus tool (1=pen, 2=eraser, 3=side-button/highlighter, nil=finger)
    local function resolveSlotStylusTool(slot, active_stylus_slots)
        local sid = slot.slot or 0
        local tool = slot.tool
        if is_android and plugin._android_pointer_tool then
            local ndk_tt = plugin._android_pointer_tool[sid]
            if ndk_tt == 2 then -- AMOTION_EVENT_TOOL_TYPE_STYLUS
                tool = plugin._android_stylus_btn and 3 or 1
            elseif ndk_tt == 4 then -- AMOTION_EVENT_TOOL_TYPE_ERASER
                tool = 2
            elseif ndk_tt == 1 then -- AMOTION_EVENT_TOOL_TYPE_FINGER
                return nil -- Strictly ignore finger & palm!
            end
        end
        if tool == 1 or tool == 2 or tool == 3 then
            if is_android and tool == 1 and plugin._android_stylus_btn then
                tool = 3
            end
            return tool
        end
        if active_stylus_slots and active_stylus_slots[sid] ~= nil then
            return active_stylus_slots[sid]
        end
        return nil
    end

    -- Optional passive keyboard/key event observer for Stylus Signal Report (never blocks events)
    if type(Input.handleKeyBoardEv) == "function" and not Input._kopencil_kb_observed then
        local orig_kb = Input.handleKeyBoardEv
        Input._kopencil_kb_observed = true
        Input.handleKeyBoardEv = function(inp, ev)
            if plugin.input_debug_mode and type(ev) == "table" then
                plugin:writeDebugLog(string.format(
                    "RAW_KEY_EV: type=%s code=%s val=%s mapped=%s",
                    tostring(ev.type), tostring(ev.code), tostring(ev.value),
                    tostring(inp.event_map and inp.event_map[ev.code])))
            end
            return orig_kb(inp, ev)
        end
    end

    -- Path A: KOReader 2026.07+ native stylus callback API
    if Input.registerStylusCallback then
        Input:registerStylusCallback(function(input, slot)
            plugin._native_stylus_seen = true
            if plugin.input_debug_mode and type(slot) == "table" then
                plugin:writeDebugLog(string.format(
                    "NATIVE_STYLUS_CB: slot=%s id=%s x=%s y=%s tool=%s ndk_btn=%s",
                    tostring(slot.slot), tostring(slot.id), tostring(slot.x),
                    tostring(slot.y), tostring(slot.tool), tostring(plugin._android_stylus_btn)))
            end
            if is_android and slot and slot.tool == 1 and plugin._android_stylus_btn then
                slot.tool = 3
            end
            return plugin:handleStylusSlot(input, slot)
        end)
        self.stylus_callback_registered = true
        self._native_callback_registered = true
        self._stylus_runtime_hooked = false
        logger.info("KOPencil: native stylus callback registered (android=", tostring(is_android), ")")
        -- On Kobo/Kindle, native callback is sufficient. On Android, also keep Path B armed
        -- ONLY as a fallback if the APK's input_android.lua doesn't emit ABS_MT_TOOL_TYPE!
        if not is_android then
            return
        end
    end

    -- Path B: Pre-2026.07 KOReader compatibility & Android NDK stylus-only bridge
    -- Intercepts ONLY genuine stylus/eraser slots (tool == 1/2/3 or NDK TOOL_TYPE_STYLUS/ERASER),
    -- dominates them out of inp.MTSlots BEFORE GestureDetector runs, and NEVER touches finger/palm!
    if type(Input.handleTouchEv) == "function" then
        self._orig_handleTouchEv = Input.handleTouchEv
        local orig_fn = self._orig_handleTouchEv
        local active_stylus_slots = {}
        local touch_syn_seq = 0
        Input.handleTouchEv = function(inp, ev)
            if plugin.input_debug_mode and type(ev) == "table" then
                -- Log key EV_ABS codes (SLOT=47, TOOL_TYPE=55, TRACKING_ID=57, PRESSURE=58)
                if ev.type == 3 and (ev.code == 47 or ev.code == 55 or ev.code == 57 or ev.code == 58) then
                    plugin:writeDebugLog(string.format("RAW_TOUCH_ABS: code=%d val=%s",
                        ev.code, tostring(ev.value)))
                end
            end
            if ev and ev.type == 0 and ev.code == 0 and inp.MTSlots and #inp.MTSlots > 0 then
                if plugin.input_debug_mode then
                    touch_syn_seq = touch_syn_seq + 1
                    local parts = {}
                    local has_edge = false
                    for _, slot in ipairs(inp.MTSlots) do
                        if type(slot) == "table" then
                            local sid = slot.slot or 0
                            local eff = resolveSlotStylusTool(slot, active_stylus_slots)
                            local ndk_tt = plugin._android_pointer_tool and plugin._android_pointer_tool[sid]
                            if not slot.id or slot.id < 0 or touch_syn_seq <= 4 then
                                has_edge = true
                            end
                            parts[#parts + 1] = string.format(
                                "[slot=%s id=%s xy=(%s,%s) tool=%s ndk_tt=%s eff=%s]",
                                tostring(slot.slot), tostring(slot.id),
                                tostring(slot.x), tostring(slot.y),
                                tostring(slot.tool), tostring(ndk_tt), tostring(eff))
                        end
                    end
                    if has_edge or (touch_syn_seq % 8 == 0) then
                        plugin:writeDebugLog(string.format(
                            "TOUCH_SYN #%d (native_seen=%s ndk_hits=%d btn=%s): %s",
                            touch_syn_seq, tostring(plugin._native_stylus_seen),
                            plugin._android_ndk_hits or 0, tostring(plugin._android_stylus_btn),
                            table.concat(parts, " ")))
                    end
                    if not (inp.MTSlots[1] and inp.MTSlots[1].id and inp.MTSlots[1].id >= 0) then
                        touch_syn_seq = 0
                    end
                end
                -- If native callback already fired on this device, skip Path B to avoid double-handling
                if not plugin._native_stylus_seen then
                    local dominated = {}
                    for i, slot in ipairs(inp.MTSlots) do
                        if type(slot) == "table" then
                            local sid = slot.slot or 0
                            local eff_tool = resolveSlotStylusTool(slot, active_stylus_slots)
                            if eff_tool then
                                slot.tool = eff_tool
                                active_stylus_slots[sid] = eff_tool
                                local ok, consumed = pcall(plugin.handleStylusSlot, plugin, inp, slot)
                                if not slot.id or slot.id < 0 then
                                    active_stylus_slots[sid] = nil
                                end
                                if ok and consumed then
                                    dominated[#dominated + 1] = i
                                end
                            end
                        end
                    end
                    for i = #dominated, 1, -1 do
                        table.remove(inp.MTSlots, dominated[i])
                    end
                end
            end
            return orig_fn(inp, ev)
        end
        self.stylus_callback_registered = true
        self._stylus_runtime_hooked = true
        logger.info("KOPencil: runtime stylus bridge active (android=", tostring(is_android), ")")
    end
end

-- Transform stylus coordinates based on screen rotation
-- Raw stylus coordinates are in hardware space on Kobo/Kindle;
-- Android already delivers logical screen coords (may be subpixel floats — round to integer px).
function Pencil:transformCoordinates(x, y)
    -- Finger contacts follow the touch panel's rotation, like KOReader's gestures.
    if not self._finger_active and Device.isAndroid and Device:isAndroid() then
        return math.floor((x or 0) + 0.5), math.floor((y or 0) + 0.5)
    end
    local rotation = self._finger_active and Screen.getTouchRotation
        and Screen:getTouchRotation() or Screen:getRotationMode()
    return PencilGeometry.transformForRotation(x, y, rotation, Screen:getWidth(), Screen:getHeight())
end


-- Reset all transient hardware stylus / eraser / highlight states cleanly
-- (called when user switches tools in UI or toggles Swap Eraser and Highlighter).
function Pencil:resetHardwareToolStates()
    self.eraser_button_active = false
    self.eraser_tool_active = false
    self._eraser_from_key = false
    self.eraser_button_deleted = nil
    self.side_button_down = false
    self.side_button_used_for_highlight = false
    self.highlighting = false
    self.pen_down = false
    self.erasing = false
    if self.eraser_ring_state then
        EraserRing.hide(self.eraser_ring_state, true)
    end
end

-- Symmetric hardware stylus slot classification (respects swap_eraser_and_highlighter)
function Pencil:isEffectiveEraserSlot(slot_tool)
    if self.swap_eraser_and_highlighter then
        return slot_tool == 3 -- TOOL_TYPE_HIGHLIGHTER acts as Eraser
    end
    return slot_tool == 2 -- TOOL_TYPE_ERASER acts as Eraser
end

function Pencil:isEffectiveHighlightSlot(slot_tool)
    if self.swap_eraser_and_highlighter then
        return slot_tool == 2 -- TOOL_TYPE_ERASER acts as Highlighter
    end
    return slot_tool == 3 -- TOOL_TYPE_HIGHLIGHTER acts as Highlighter
end

-- Map any KOPencil accent color name or custom "#RRGGBB" hex to a valid KOReader highlight color name
local NAMED_HL_COLORS = {
    yellow = { 255, 255, 51 },
    orange = { 255, 136, 0 },
    red    = { 255, 51, 0 },
    green  = { 0, 170, 102 },
    olive  = { 136, 255, 119 },
    cyan   = { 0, 255, 238 },
    blue   = { 0, 102, 255 },
    purple = { 238, 0, 255 },
    gray   = { 160, 160, 160 },
}

function Pencil:resolveNativeHighlightColor(color_name)
    if type(color_name) ~= "string" or color_name == "" then
        return "yellow"
    end
    local lower = string.lower(color_name)
    if lower == "black" or lower == "white" then return "gray" end
    if NAMED_HL_COLORS[lower] then return lower end
    local _, r, g, b = PenEngine.hexToColor(color_name)
    if r and g and b then
        local best_name, best_d = "yellow", math.huge
        for name, rgb in pairs(NAMED_HL_COLORS) do
            local dr, dg, db = r - rgb[1], g - rgb[2], b - rgb[3]
            local d = dr * dr + dg * dg + db * db
            if d < best_d then
                best_d = d
                best_name = name
            end
        end
        return best_name
    end
    return "yellow"
end

-- Refresh only the dirty bounding box around erased strokes (avoids full-screen flicker & lag!)
function Pencil:refreshErasedRegion(dirty_bbox)
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    if dirty_bbox then
        local rx = math.max(0, math.floor(dirty_bbox.x0))
        local ry = math.max(0, math.floor(dirty_bbox.y0))
        local rw = math.min(sw - rx, math.ceil(dirty_bbox.x1 - rx))
        local rh = math.min(sh - ry, math.ceil(dirty_bbox.y1 - ry))
        if rw > 0 and rh > 0 then
            Screen:refreshUI(rx, ry, rw, rh)
            return
        end
    end
    Screen:refreshUI(0, 0, sw, sh)
end

-- Handle a stylus slot from the callback
-- slot = {slot=N, id=N, x=N, y=N, tool=N, timev=timestamp}
-- id >= 0 means contact active, id == -1 means contact lifted
function Pencil:handleStylusSlot(input, slot)
    -- Tool types from Linux input subsystem
    local TOOL_TYPE_PEN = 1
    local TOOL_TYPE_ERASER = 2
    local TOOL_TYPE_HIGHLIGHTER = 3

    -- Debug logging at the very start to see slot.tool
    if self.input_debug_mode then
        self:writeDebugLog(string.format("STYLUS SLOT: id=%d x=%d y=%d tool=%d eraser_active=%s",
            slot.id or -1, slot.x or 0, slot.y or 0, slot.tool or -1,
            tostring(self.eraser_button_active)))
    end

    -- If hold-to-open toolbar or quick-access mini icon just fired, consume remaining
    -- stylus stream until pen lifts BEFORE isOverlayActive() can let it leak to PopupPanel!
    if self._hold_triggered then
        if not slot.id or slot.id < 0 then
            local was_qt = self._qt_down
            local was_held = self._qt_held
            self:cancelQuickTriggerHold()
            self._hold_triggered = false
            self.pen_down = false
            if was_qt and not was_held then
                self._quick_trigger_open_time = time.now()
                UIManager:nextTick(function()
                    self._quick_trigger_open_time = time.now()
                    self:showToolbarPanel()
                end)
            end
        elseif self._qt_down and not self._qt_held and self._qt_down_time then
            -- Live elapsed check on every stylus event (reliable even when UIManager timers wait!)
            if time.to_ms(time.now() - self._qt_down_time) >= 850 then
                self._qt_held = true
                if self._qt_hold_timer then
                    UIManager:unschedule(self._qt_hold_timer)
                    self._qt_hold_timer = nil
                end
                self._quick_trigger_open_time = time.now()
                self:toggleQuickTriggerMode()
            end
        end
        return true
    end

    -- Don't capture pen input when a menu or overlay is on top of the reader
    if not slot.from_finger and self:isOverlayActive() then return false end

    -- Check quick-access corner icon on initial stylus touch:
    -- Short tap -> open toolbar; Hold ~0.85s -> toggle tool mode (T / ━ for pen, / / ━ for highlighter)!
    if slot.id and slot.id >= 0 and not self.pen_down and (self.quick_trigger_enabled or self.finger_mode) and not self._toolbar_widget then
        local qx, qy = self:transformCoordinates(slot.x or 0, slot.y or 0)
        if self:isPointInQuickTrigger(qx, qy) then
            self._hold_triggered = true
            self._qt_down = true
            self._qt_held = false
            self._qt_down_time = time.now()
            if self._qt_hold_timer then
                UIManager:unschedule(self._qt_hold_timer)
                self._qt_hold_timer = nil
            end
            self._qt_hold_timer = function()
                self._qt_hold_timer = nil
                if self._qt_down and not self._qt_held then
                    self._qt_held = true
                    self._quick_trigger_open_time = time.now()
                    self:toggleQuickTriggerMode()
                end
            end
            UIManager:scheduleIn(0.85, self._qt_hold_timer)
            return true
        end
    end

    -- Detect effective hardware eraser vs highlight via slot.tool (symmetric with swap_eraser_and_highlighter)
    local eff_eraser_slot = self:isEffectiveEraserSlot(slot.tool)
    local eff_hl_slot = self:isEffectiveHighlightSlot(slot.tool)

    if eff_eraser_slot and not self.eraser_button_active then
        logger.info("Pencil: Eraser mode activated via slot.tool=", tostring(slot.tool))
        self.eraser_button_active = true
        self._eraser_from_key = false
        self.eraser_button_deleted = {}
    elseif not eff_eraser_slot and self.eraser_button_active and not self._eraser_from_key then
        -- Switched from slot-based eraser end back to pen tip or highlight button
        logger.info("Pencil: Deactivating slot-based eraser mode, slot.tool=", tostring(slot.tool))
        if self.eraser_ring_state then
            EraserRing.hide(self.eraser_ring_state, true)
        end
        if self.eraser_button_deleted and #self.eraser_button_deleted > 0 then
            table.insert(self.undo_stack, { type = "delete", strokes = self.eraser_button_deleted })
            self:rebuildAnnotationGroups()
            self:saveStrokes()
        end
        self.eraser_button_active = false
        self.eraser_tool_active = false
        self.eraser_button_deleted = nil
        UIManager:setDirty(self.view, "ui")
    elseif slot.tool == TOOL_TYPE_PEN and not self._eraser_from_key and self.eraser_tool_active then
        -- Safety net: normal pen tip contact clears any lingering rubber flag
        self.eraser_tool_active = false
    end

    -- Eraser mode (from eraser end or hardware button) - works even if pencil disabled
    if self.eraser_button_active then
        if slot.id and slot.id >= 0 then
            local raw_x = slot.x or self.pen_x
            local raw_y = slot.y or self.pen_y
            local x, y = self:transformCoordinates(raw_x, raw_y)

            if not self.pen_down then
                -- Eraser first touch: show eraser ring immediately and track position
                self.pen_down = true
                self.pen_x = x
                self.pen_y = y
                if self.eraser_ring_enabled and self.eraser_ring_state then
                    EraserRing.moveTo(self.eraser_ring_state, x, y, self.tool_settings[TOOL_ERASER].width, true)
                end
                -- Toolbar hold-to-open tracking
                if self.experimental_color_picker then
                    self.color_picker_start_x = x
                    self.color_picker_start_y = y
                    self.color_picker_start_time = time.now()
                    self:scheduleColorPickerCheck()
                end
            else
                -- Pen is moving - check if moved enough to start erasing
                local dx = math.abs(x - self.pen_x)
                local dy = math.abs(y - self.pen_y)
                local hold_tol = self:getHoldTolerancePx()
                local moved_past_hold = (not self.color_picker_start_x)
                    or math.abs(x - self.color_picker_start_x) > hold_tol
                    or math.abs(y - self.color_picker_start_y) > hold_tol
                if moved_past_hold and (dx > 2 or dy > 2) then
                    -- Pen moved: cancel toolbar tracking and start erasing
                    self:cancelColorPickerTimer()
                    -- Erase at current position (defer group rebuild until lift for silky smoothness)
                    local page = self:getCurrentPage()
                    local deleted, dirty_bbox = self:eraseAtPoint(x, y, page, true)
                    if deleted then
                        self.eraser_button_deleted = self.eraser_button_deleted or {}
                        for _, stroke in ipairs(deleted) do
                            table.insert(self.eraser_button_deleted, stroke)
                        end
                        if self.eraser_ring_state then
                            EraserRing.discard(self.eraser_ring_state)
                        end
                        -- view:paintTo already calls Pencil:paintTo as a registered view module (no double paint!)
                        self.view:paintTo(Screen.bb, 0, 0)
                        self:refreshErasedRegion(dirty_bbox)
                        if self.eraser_ring_enabled and self.eraser_ring_state then
                            EraserRing.moveTo(self.eraser_ring_state, x, y, self.tool_settings[TOOL_ERASER].width, true)
                        end
                    elseif self.eraser_ring_enabled and self.eraser_ring_state then
                        EraserRing.moveTo(self.eraser_ring_state, x, y, self.tool_settings[TOOL_ERASER].width, false)
                    end
                    self:eraseHighlightAtScreenPos(x, y)
                    self.pen_x = x
                    self.pen_y = y
                end
            end
        else
            -- Eraser lifted
            self.pen_down = false
            if self.eraser_ring_state then
                EraserRing.hide(self.eraser_ring_state, true)
            end
            if self.eraser_button_deleted and #self.eraser_button_deleted > 0 then
                table.insert(self.undo_stack, { type = "delete", strokes = self.eraser_button_deleted })
                self.eraser_button_deleted = {}
                self:rebuildAnnotationGroups()
                self:saveStrokes()
            end
            self:resetColorPickerTracking()
            if self.color_picker_check_pending then
                UIManager:unschedule(self.color_picker_check_pending)
                self.color_picker_check_pending = nil
            end
        end
        return true
    end

    -- Native text-highlight path: runs before any draw/stroke logic.
    -- Respects swap_eraser_and_highlighter via eff_hl_slot!
    if (eff_hl_slot or self.side_button_down or self.highlighting or self.current_tool == TOOL_ACCENT) then
        local current_slot_id = slot.id or -1
        if current_slot_id >= 0 then
            local raw_x = slot.x or 0
            local raw_y = slot.y or 0
            local x, y = self:transformCoordinates(raw_x, raw_y)

            if not self.pen_down then
                -- First touch: only track, don't start highlighting yet
                self.pen_down = true
                self.pen_x = x
                self.pen_y = y
                -- Toolbar hold-to-open tracking
                if self.experimental_color_picker then
                    self.color_picker_start_x = x
                    self.color_picker_start_y = y
                    self.color_picker_start_time = time.now()
                    self:scheduleColorPickerCheck()
                end
            else
                -- Pen is moving - check if moved enough to start highlighting
                local dx = math.abs(x - self.pen_x)
                local dy = math.abs(y - self.pen_y)
                local hold_tol = self:getHoldTolerancePx()
                local moved_past_hold = (not self.color_picker_start_x)
                    or math.abs(x - self.color_picker_start_x) > hold_tol
                    or math.abs(y - self.color_picker_start_y) > hold_tol
                if moved_past_hold and (dx > 4 or dy > 4) then
                    -- Pen moved: cancel toolbar tracking and do highlighting
                    self:cancelColorPickerTimer()
                    if not self.highlighting then
                        self:startTextHighlight(raw_x, raw_y)
                    else
                        self:extendTextHighlight(raw_x, raw_y)
                    end
                    self.pen_x = x
                    self.pen_y = y
                end
            end
        elseif current_slot_id < 0 then
            -- Pen lifted
            self.pen_down = false
            self:resetColorPickerTracking()
            if self.color_picker_check_pending then
                UIManager:unschedule(self.color_picker_check_pending)
                self.color_picker_check_pending = nil
            end
            if self.highlighting then
                self:finishTextHighlight()
            end
        end
        return true
    end

    local raw_x_check = slot.x or 0
    local raw_y_check = slot.y or 0
    local check_x, check_y = self:transformCoordinates(raw_x_check, raw_y_check)
    if not self:isEnabled() or (not slot.from_finger and self:isOverlayActive(check_x, check_y)) then return false end

    -- Log in debug mode
    if self.input_debug_mode then
        self:writeDebugLog(string.format("STYLUS: slot=%d id=%d x=%d y=%d tool=%d pen_down=%s tool=%s",
            slot.slot or -1, slot.id or -1, slot.x or 0, slot.y or 0, slot.tool or -1,
            tostring(self.pen_down), self.current_tool))
    end

    -- Determine effective tool:
    -- 1. Effective hardware eraser slot or rubber key takes priority
    -- 2. Otherwise use selected tool
    local effective_tool
    if eff_eraser_slot or self.eraser_tool_active then
        effective_tool = TOOL_ERASER
    else
        effective_tool = self.current_tool
    end

    -- Handle eraser mode
    if effective_tool == TOOL_ERASER then
        if self.input_debug_mode and not self.erasing then
            self:writeDebugLog(string.format("ERASER MODE: pen_down=%s slot.id=%d",
                tostring(self.pen_down), slot.id or -1))
        end
        if slot.id and slot.id >= 0 then
            -- Eraser is touching - erase at this position
            local first_touch = false
            if not self.pen_down then
                self.pen_down = true
                self.erasing = true
                self.eraser_deleted = {}
                first_touch = true
                if self.input_debug_mode then
                    self:writeDebugLog("=== ERASER DOWN ===")
                end
            end

            local raw_x = slot.x or self.pen_x
            local raw_y = slot.y or self.pen_y
            local x, y = self:transformCoordinates(raw_x, raw_y)
            -- Erase on first touch OR when position changes
            if first_touch or x ~= self.pen_x or y ~= self.pen_y then
                local page = self:getCurrentPage()
                if self.input_debug_mode then
                    self:writeDebugLog(string.format("ERASE ATTEMPT at (%d, %d) page=%s erasing=%s",
                        x, y, tostring(page), tostring(self.erasing)))
                end
                local deleted, dirty_bbox = self:eraseAtPoint(x, y, page, true)
                if deleted then
                    for _, stroke in ipairs(deleted) do
                        table.insert(self.eraser_deleted, stroke)
                    end
                    -- Discard ring snapshot before repaint, refresh ONLY deleted region, then redraw ring on top
                    if self.eraser_ring_state then
                        EraserRing.discard(self.eraser_ring_state)
                    end
                    self.view:paintTo(Screen.bb, 0, 0)
                    self:refreshErasedRegion(dirty_bbox)
                    if self.eraser_ring_enabled and self.eraser_ring_state then
                        EraserRing.moveTo(self.eraser_ring_state, x, y, self.tool_settings[TOOL_ERASER].width, true)
                    end
                    if self.input_debug_mode then
                        self:writeDebugLog(string.format("ERASED %d strokes at (%d, %d)", #deleted, x, y))
                    end
                elseif self.eraser_ring_enabled and self.eraser_ring_state then
                    EraserRing.moveTo(self.eraser_ring_state, x, y, self.tool_settings[TOOL_ERASER].width, first_touch)
                end
                self.pen_x = x
                self.pen_y = y
            end
        else
            -- Eraser lifted
            if self.pen_down and self.erasing then
                self.pen_down = false
                self.erasing = false
                if self.eraser_ring_state then
                    EraserRing.hide(self.eraser_ring_state, true)
                end
                if self.eraser_deleted and #self.eraser_deleted > 0 then
                    table.insert(self.undo_stack, { type = "delete", strokes = self.eraser_deleted })
                    self:rebuildAnnotationGroups()
                    self:saveStrokes()
                end
                self.eraser_deleted = nil
                UIManager:setDirty(self.view, "ui")
                if self.input_debug_mode then
                    self:writeDebugLog("=== ERASER UP ===")
                end
            end
        end
        return true  -- Dominate: remove from gesture detection
    end

    -- Handle pen/highlighter mode
    if slot.id and slot.id >= 0 then
        -- Pen down or moving
        if not self.pen_down then
            -- Check if color picker is showing - route pen tap to it
            if self.color_picker_showing and self.color_picker_widget then
                local raw_x = slot.x or 0
                local raw_y = slot.y or 0
                local x, y = self:transformCoordinates(raw_x, raw_y)
                if self.color_picker_widget:handlePenTap(x, y) then
                    -- Color picker handled the tap, don't start a stroke
                    return true
                end
            end

            -- Start new stroke
            self.pen_down = true
            self.erasing = false
            self:cancelPendingRefresh()
            self:cancelColorPickerTimer()
            self:startRawStroke()
            -- Record initial position and timestamp for color picker trigger
            local raw_x = slot.x or 0
            local raw_y = slot.y or 0
            local x, y = self:transformCoordinates(raw_x, raw_y)
            self.pen_x = x
            self.pen_y = y
            -- Only track picker state and schedule the 10Hz poll when the
            -- hold-pen-still gesture would actually produce something to
            -- show. Skipping these when both experimental pickers are off
            -- avoids an UIManager:scheduleIn closure allocation on every
            -- pen-down — real GC pressure on the A53 during multi-second
            -- strokes.
            if self.experimental_color_picker then
                self.color_picker_start_x = x
                self.color_picker_start_y = y
                self.color_picker_start_time = time.now()
                self._hold_travel_px = 0
                -- Schedule single check for still-pen trigger
                self:scheduleColorPickerCheck()
            end
            if self.input_debug_mode then
                self:writeDebugLog("=== PEN DOWN ===")
            end
        else
            -- Pen is moving
            local raw_x = slot.x or self.pen_x
            local raw_y = slot.y or self.pen_y
            local x, y = self:transformCoordinates(raw_x, raw_y)
            if x ~= self.pen_x or y ~= self.pen_y then
                -- Require pen to stay genuinely STILL (small radius AND tiny total path length)
                -- so small handwriting letters ("o", "e", "a") NEVER trigger the toolbar!
                if self.color_picker_start_x and self.color_picker_start_y then
                    local hold_tol = self:getHoldTolerancePx()
                    local max_travel = math.max(16, Screen:scaleBySize(16))
                    local step_d = math.abs(x - self.pen_x) + math.abs(y - self.pen_y)
                    self._hold_travel_px = (self._hold_travel_px or 0) + step_d
                    local dx = math.abs(x - self.color_picker_start_x)
                    local dy = math.abs(y - self.color_picker_start_y)
                    if dx > hold_tol or dy > hold_tol or self._hold_travel_px > max_travel then
                        self:cancelColorPickerTimer()
                    end
                end
                self:addRawPoint(x, y)
                self.pen_x = x
                self.pen_y = y
            end
        end
    else
        -- Pen lifted (id == -1)
        if self.pen_down and not self.erasing then
            self.pen_down = false
            self:cancelColorPickerTimer()
            self:endRawStroke()
            if self.input_debug_mode then
                self:writeDebugLog("=== PEN UP ===")
            end
        end
    end

    return true  -- Dominate: remove from gesture detection
end

-- Teardown stylus callback
function Pencil:teardownStylusCallback()
    FingerInput.uninstall(self)
    if not self.stylus_callback_registered then return end

    local Input = Device.input
    if self._stylus_runtime_hooked and Input and self._orig_handleTouchEv then
        Input.handleTouchEv = self._orig_handleTouchEv
        self._orig_handleTouchEv = nil
        self._stylus_runtime_hooked = false
    end
    if self._native_callback_registered and Input and Input.unregisterStylusCallback then
        Input:unregisterStylusCallback()
        self._native_callback_registered = false
    end

    self.stylus_callback_registered = false
    self._android_drawing_slot = nil
    self.pen_down = false
    logger.info("KOPencil: stylus callback unregistered")
end

-- Start a new stroke from raw input
function Pencil:startRawStroke()
    local page = self:getCurrentPage()
    local tool = self.side_button_down and TOOL_ACCENT or self.current_tool
    local tool_settings = self.tool_settings[tool] or self.tool_settings[TOOL_PEN]

    if self.side_button_down then
        self.side_button_used_for_highlight = true
    end

    -- Resolve the draw color once at stroke start (not per-point)
    local draw_color = tool_settings.color
    if self.night_mode_true_colors then
        draw_color = Wash.resolveColor(tool_settings.color, tool_settings.color_name, Screen.night_mode)
    elseif Screen.night_mode
            and tool_settings.color_name ~= "Black"
            and tool_settings.color_name ~= "Gray" then
        draw_color = tool_settings.color:invert()
    end

    self:cancelStraightenTimer()
    self._stroke_straightened = false
    self._straighten_x = nil
    self._straighten_y = nil
    self._straighten_last_move_time = nil

    self._live_wash = nil
    if tool == TOOL_HIGHLIGHTER or tool == TOOL_ACCENT then
        local hl_w = math.max(12, (tool_settings.width or 3) * 3)
        self._live_wash = Wash.beginLive(Screen:getWidth(), Screen:getHeight(), draw_color, hl_w)
    end

    self.current_stroke = {
        page = page,
        tool = tool,
        pen_style = (tool == TOOL_PEN) and (self.current_pen_style or PenEngine.STYLE_FINELINER) or nil,
        points = {},
        width = tool_settings.width,
        color = tool_settings.color,
        draw_color = draw_color,  -- pre-resolved draw color (night mode aware)
        draw_chromatic = PenEngine.isChromatic(draw_color), -- cached once per stroke (zero per-point pcall!)
        color_name = tool_settings.color_name,
        color_hex = tool_settings.color_hex,
        alpha = tool_settings.alpha,
        datetime = os.time(),
    }
    self.last_refresh_time = time.now()
    self.dirty_region = nil  -- Clear any pending dirty region
    logger.dbg("Pencil: raw stroke started")
end

-- Add a point from raw input and draw it
function Pencil:addRawPoint(x, y)
    if not self.current_stroke then return end
    -- v2.88: Once hold-to-straighten snaps a circle/ellipse/rect/triangle/line, freeze points
    -- until pen-up so slight hand lift NEVER draws a stray chord across the inside of the shape!
    if self._stroke_straightened then return end

    local pts = self.current_stroke.points
    local prev_n = #pts
    -- Filter 1px digitizer micro-jitter (keeps 0.16mm precision at 300 DPI while cutting point bloat ~40%!)
    if prev_n >= 1 then
        local p_last = pts[prev_n]
        if math.abs(x - p_last.x) + math.abs(y - p_last.y) < 2 then
            return
        end
    end

    local n = prev_n + 1
    pts[n] = { x = x, y = y }

    local width = self.current_stroke.width
    local is_highlighter = (self.current_stroke.tool == TOOL_HIGHLIGHTER or self.current_stroke.tool == TOOL_ACCENT)
    if is_highlighter then
        -- Consistent marker width (matches renderStroke identically — never thickens after lift!)
        width = math.max(12, width * 3)
    end
    -- Use pre-resolved draw color & chromatic flag (computed once at stroke start)
    local color = self.current_stroke.draw_color
    local chromatic = self.current_stroke.draw_chromatic
    -- Symmetric dirty padding on ALL 4 sides (fixes right/bottom clipping on highlighter & thick pens!)
    local pad = math.floor(width * 0.5) + 3

    -- Draw to framebuffer and track dirty region
    local dirty_x, dirty_y, dirty_w, dirty_h
    if n == 1 then
        if is_highlighter then
            if self._live_wash then
                Wash.addLivePoint(self._live_wash, Screen.bb, x, y)
            else
                local half_w_draw = math.floor(width / 2)
                Screen.bb:multiplyRectRGB(x - half_w_draw, y - half_w_draw, width, width, Wash.toHighlighterTint(color))
            end
        else
            PenEngine.drawSegment(Screen.bb, x, y, x, y, width, color, self.current_stroke.pen_style, 1.0, chromatic)
        end
        dirty_x = x - pad
        dirty_y = y - pad
        dirty_w = pad * 2
        dirty_h = pad * 2
    else
        local p1 = pts[n - 1]
        if is_highlighter then
            if self._live_wash then
                Wash.addLiveSegment(self._live_wash, Screen.bb, p1.x, p1.y, x, y)
            else
                self:drawHighlighterSegment(Screen.bb, p1.x, p1.y, x, y, width, Wash.toHighlighterTint(color))
            end
        else
            PenEngine.drawSegment(Screen.bb, p1.x, p1.y, x, y, width, color, self.current_stroke.pen_style, 1.0, chromatic)
        end
        local dx = x - p1.x
        local dy = y - p1.y
        dirty_x = (dx >= 0 and p1.x or x) - pad
        dirty_y = (dy >= 0 and p1.y or y) - pad
        dirty_w = (dx < 0 and -dx or dx) + pad * 2
        dirty_h = (dy < 0 and -dy or dy) + pad * 2
    end

    -- Accumulate dirty region for batch refresh
    if dirty_x then
        local r = self.dirty_region
        if r then
            local new_x = dirty_x < r.x and dirty_x or r.x
            local new_y = dirty_y < r.y and dirty_y or r.y
            local rx2 = r.x + r.w
            local ry2 = r.y + r.h
            local dx2 = dirty_x + dirty_w
            local dy2 = dirty_y + dirty_h
            r.x = new_x
            r.y = new_y
            r.w = (dx2 > rx2 and dx2 or rx2) - new_x
            r.h = (dy2 > ry2 and dy2 or ry2) - new_y
        else
            self.dirty_region = { x = dirty_x, y = dirty_y, w = dirty_w, h = dirty_h }
        end
    end

    -- Periodic refresh of dirty region only (16ms fast waveform for pen, 40ms UI waveform for pastel highlighter)
    local now = time.now()
    local interval = is_highlighter and 40 or self.refresh_interval_ms
    if time.to_ms(now - self.last_refresh_time) >= interval then
        self.last_refresh_time = now
        local r = self.dirty_region
        if r then
            local sw = Screen:getWidth()
            local sh = Screen:getHeight()
            local rx = r.x < 0 and 0 or math.floor(r.x)
            local ry = r.y < 0 and 0 or math.floor(r.y)
            local rw = math.ceil(r.w)
            local rh = math.ceil(r.h)
            if rx + rw > sw then rw = sw - rx end
            if ry + rh > sh then rh = sh - ry end
            if rw > 0 and rh > 0 then
                if is_highlighter then
                    -- Color/grayscale e-ink requires refreshUI so pastel highlighter ink is visible LIVE!
                    Screen:refreshUI(rx, ry, rw, rh)
                else
                    Screen:refreshFast(rx, ry, rw, rh)
                end
            end
            self.dirty_region = nil
        end
    end
    -- Zero-churn hold-to-straighten tracking: update timestamp on movement > 8px and schedule ONE timer!
    if self.hold_to_straighten and not self._stroke_straightened and n >= 4 then
        local sx, sy = self._straighten_x, self._straighten_y
        if not sx or math.abs(x - sx) > 8 or math.abs(y - sy) > 8 then
            self._straighten_x = x
            self._straighten_y = y
            self._straighten_last_move_time = now
            if not self._straighten_timer then
                self:scheduleStraightenCheck(0.40)
            end
        end
    end
end

function Pencil:cancelStraightenTimer()
    if self._straighten_timer then
        UIManager:unschedule(self._straighten_timer)
        self._straighten_timer = nil
    end
    self._straighten_last_move_time = nil
end

function Pencil:scheduleStraightenCheck(delay)
    self:cancelStraightenTimer()
    local d = delay or 0.40
    self._straighten_timer = function()
        self._straighten_timer = nil
        if not ((self.pen_down or (Device.isAndroid and Device:isAndroid())) and self.current_stroke and not self._stroke_straightened) then
            return
        end
        if self._straighten_last_move_time then
            local elapsed_ms = time.to_ms(time.now() - self._straighten_last_move_time)
            if elapsed_ms < 370 then
                self:scheduleStraightenCheck(math.max(0.05, (400 - elapsed_ms) / 1000))
                return
            end
        end
        -- Skip hold-to-straighten timer when auto-straight-line is already active for this tool
        local auto_straight = (self.current_stroke.tool == TOOL_PEN and self.pen_straight_line)
            or ((self.current_stroke.tool == TOOL_HIGHLIGHTER or self.current_stroke.tool == TOOL_ACCENT)
                and self.highlighter_straight_line)
        if auto_straight then
            return
        end
        local new_pts, shape_kind = Recognize.detect(self.current_stroke.points)
        if new_pts then
            self._stroke_straightened = true
            self.current_stroke.points = new_pts
            self.current_stroke.shape_kind = shape_kind
            if self.view and Screen and Screen.bb then
                self.view:paintTo(Screen.bb, 0, 0)
                Screen:refreshUI(0, 0, Screen:getWidth(), Screen:getHeight())
            end
        end
    end
    UIManager:scheduleIn(d, self._straighten_timer)
end

-- v2.88: Automatically straighten strokes for Pen (when Straight Line mode is ON)
-- and Highlighter/Accent (when Straight Highlighter setting is ON, default ON).
-- Returns true + union bbox if snapped so raw-input live ink can be cleanly repainted!
function Pencil:applyAutoStraightLine(stroke)
    if not stroke or not stroke.points or #stroke.points < 2 then
        return false, nil
    end
    local is_hl = (stroke.tool == TOOL_HIGHLIGHTER or stroke.tool == TOOL_ACCENT)
    local should_snap = (stroke.tool == TOOL_PEN and self.pen_straight_line)
        or (is_hl and self.highlighter_straight_line)
    if not should_snap then
        return false, nil
    end
    local pts = stroke.points
    local p1, p2 = pts[1], pts[#pts]
    local dx = p2.x - p1.x
    local dy = p2.y - p1.y
    local dist = math.sqrt(dx * dx + dy * dy)
    -- Compute old stroke bbox & path length before replacing points
    local ox0, oy0, ox1, oy1 = p1.x, p1.y, p1.x, p1.y
    local path_len = 0
    for i = 2, #pts do
        local prev, p = pts[i - 1], pts[i]
        if p.x < ox0 then ox0 = p.x end
        if p.y < oy0 then oy0 = p.y end
        if p.x > ox1 then ox1 = p.x end
        if p.y > oy1 then oy1 = p.y end
        local ddx, ddy = p.x - prev.x, p.y - prev.y
        path_len = path_len + math.sqrt(ddx * ddx + ddy * ddy)
    end
    local bw, bh = ox1 - ox0, oy1 - oy0
    -- v2.88 Smart Capsule: in Pen Straight Line mode, if the user draws a closed loop around
    -- a word or long sentence, snap it into a crisp stadium/pill capsule (ruler-straight top &
    -- bottom lines + smooth semicircular rounded caps at both ends)!
    if stroke.tool == TOOL_PEN and bw >= 24 and bh >= 16
            and path_len >= (bw + bh) * 1.55
            and dist <= math.max(bw, bh) * 0.45 then
        local cy = (oy0 + oy1) * 0.5
        local ry = bh * 0.5
        local rc = math.min(ry, bw * 0.5)
        local left_cx = ox0 + rc
        local right_cx = ox1 - rc
        local half_steps = 12
        local pi = math.pi
        local cos, sin, floor = math.cos, math.sin, math.floor
        local loop = {}
        -- Right semicircular cap: top (-pi/2) -> bottom (+pi/2)
        for k = 0, half_steps do
            local ang = -pi * 0.5 + (k / half_steps) * pi
            loop[#loop + 1] = {
                x = floor(right_cx + rc * cos(ang) + 0.5),
                y = floor(cy + ry * sin(ang) + 0.5),
            }
        end
        -- Left semicircular cap: bottom (+pi/2) -> top (+3*pi/2)
        for k = 0, half_steps do
            local ang = pi * 0.5 + (k / half_steps) * pi
            loop[#loop + 1] = {
                x = floor(left_cx + rc * cos(ang) + 0.5),
                y = floor(cy + ry * sin(ang) + 0.5),
            }
        end
        -- Close back to top-right
        loop[#loop + 1] = { x = loop[1].x, y = loop[1].y }
        stroke.points = loop
        stroke.shape_kind = "capsule"
        local pad = math.max(16, (stroke.width or 3) + 12)
        local sw, sh = Screen:getWidth(), Screen:getHeight()
        local rx = math.max(0, floor(ox0 - pad))
        local ryy = math.max(0, floor(oy0 - pad))
        local rx1 = math.min(sw, math.ceil(ox1 + pad))
        local ry1 = math.min(sh, math.ceil(oy1 + pad))
        return true, { x = rx, y = ryy, w = math.max(1, rx1 - rx), h = math.max(1, ry1 - ryy) }
    end
    if dist < 12 then
        return false, nil
    end
    local x1, y1, x2, y2 = p1.x, p1.y, p2.x, p2.y
    if math.abs(dy) <= math.abs(dx) * 0.25 then
        local my = math.floor((y1 + y2) * 0.5 + 0.5)
        y1, y2 = my, my
    elseif math.abs(dx) <= math.abs(dy) * 0.20 then
        local mx = math.floor((x1 + x2) * 0.5 + 0.5)
        x1, x2 = mx, mx
    end
    stroke.points = {
        { x = math.floor(x1 + 0.5), y = math.floor(y1 + 0.5) },
        { x = math.floor(x2 + 0.5), y = math.floor(y2 + 0.5) },
    }
    stroke.shape_kind = "line"
    local pad = math.max(16, is_hl and ((stroke.width or 3) * 3 + 8) or ((stroke.width or 3) + 12))
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    local rx = math.max(0, math.floor(math.min(ox0, x1, x2) - pad))
    local ry = math.max(0, math.floor(math.min(oy0, y1, y2) - pad))
    local rx1 = math.min(sw, math.ceil(math.max(ox1, x1, x2) + pad))
    local ry1 = math.min(sh, math.ceil(math.max(oy1, y1, y2) + pad))
    return true, { x = rx, y = ry, w = math.max(1, rx1 - rx), h = math.max(1, ry1 - ry) }
end

-- End stroke from raw input
function Pencil:endRawStroke()
    self:cancelStraightenTimer()
    local was_straightened = self._stroke_straightened
    self._stroke_straightened = false
    if self._live_wash then
        self._live_wash = Wash.endLive(self._live_wash)
    end
    if self.input_debug_mode then
        self:writeDebugLog(string.format("endRawStroke: current_stroke=%s points=%d",
            tostring(self.current_stroke ~= nil),
            self.current_stroke and #self.current_stroke.points or 0))
    end
    local auto_snapped, snap_bbox = false, nil
    if self.current_stroke and #self.current_stroke.points >= 1 then
        if not was_straightened then
            auto_snapped, snap_bbox = self:applyAutoStraightLine(self.current_stroke)
        end
        if self.smart_epub_reflow and self.ui and (self.ui.rolling or self.ui.paging) then
            local prev_s = self.strokes and self.strokes[#self.strokes] or nil
            self.current_stroke.anchor = ReflowAnchor.capture(self.ui, self.current_stroke, prev_s)
        end
        table.insert(self.strokes, self.current_stroke)
        self:indexStroke(#self.strokes, self.current_stroke.page)
        table.insert(self.undo_stack, { type = "add", stroke_idx = #self.strokes })
        self:assignStrokeToGroup(#self.strokes)
        self:scheduleDeferredWork()
        if self.input_debug_mode then
            self:writeDebugLog(string.format("endRawStroke: SAVED stroke #%d with %d points, total strokes=%d",
                #self.strokes, #self.current_stroke.points, #self.strokes))
        end
        logger.dbg("Pencil: raw stroke ended with", #self.current_stroke.points, "points")
    else
        if self.input_debug_mode then
            self:writeDebugLog("endRawStroke: NOT SAVED (no current_stroke or no points)")
        end
    end
    local was_hl = self.current_stroke and (self.current_stroke.tool == TOOL_HIGHLIGHTER or self.current_stroke.tool == TOOL_ACCENT)
    local hl_bbox = nil
    if was_hl and self.current_stroke.points and #self.current_stroke.points >= 1 then
        local p0 = self.current_stroke.points[1]
        local x0, y0, x1, y1 = p0.x, p0.y, p0.x, p0.y
        for i = 2, #self.current_stroke.points do
            local p = self.current_stroke.points[i]
            if p.x < x0 then x0 = p.x end
            if p.y < y0 then y0 = p.y end
            if p.x > x1 then x1 = p.x end
            if p.y > y1 then y1 = p.y end
        end
        local pad = math.max(16, (self.current_stroke.width or 3) * 3)
        local sw, sh = Screen:getWidth(), Screen:getHeight()
        local rx = math.max(0, math.floor(x0 - pad))
        local ry = math.max(0, math.floor(y0 - pad))
        local rw = math.min(sw - rx, math.ceil(x1 - x0 + pad * 2))
        local rh = math.min(sh - ry, math.ceil(y1 - y0 + pad * 2))
        if rw > 0 and rh > 0 then
            hl_bbox = { x = rx, y = ry, w = rw, h = rh }
        end
    end
    self.current_stroke = nil
    if auto_snapped and snap_bbox and self.view and Screen and Screen.bb then
        -- Repaint & refresh only the stroke region so wobbly live ink cleanly becomes a razor-straight line!
        self.view:paintTo(Screen.bb, 0, 0)
        Screen:refreshUI(snap_bbox.x, snap_bbox.y, snap_bbox.w, snap_bbox.h)
        self:scheduleDelayedRefresh("ui")
    elseif was_hl and hl_bbox then
        -- Immediate UI-waveform refresh on the stroke region so pastel highlighter appears instantly
        Screen:refreshUI(hl_bbox.x, hl_bbox.y, hl_bbox.w, hl_bbox.h)
        self:scheduleDelayedRefresh("ui")
    else
        -- Schedule delayed refresh for clean display after writing stops
        self:scheduleDelayedRefresh()
    end
end

-- Paint the in-progress text selection as "invert" rectangles while a
-- highlight drag is active. Mirrors what KOReader does during a normal
-- finger long-press+drag: the reader's paintTo iterates
-- self.view.highlight.temp[page] and inversion-paints each sbox. All we
-- have to do is populate that table with our current sboxes, then
-- setDirty so a repaint runs.
function Pencil:_paintTempSelection()
    if not (self.ui and self.ui.view and self.ui.view.highlight and self.ui.highlight) then
        return
    end
    local rh = self.ui.highlight
    local temp = self.ui.view.highlight.temp
    -- Reset any previous frame's temp entries so stale sboxes from earlier
    -- in the drag don't linger after the selection shrinks.
    for k in pairs(temp) do temp[k] = nil end
    if rh.selected_text and rh.selected_text.sboxes and #rh.selected_text.sboxes > 0 then
        local page_key = self:getCurrentPage() or (rh.hold_pos and rh.hold_pos.page) or 1
        temp[page_key] = rh.selected_text.sboxes
    end
    UIManager:setDirty(self.ui.dialog or self.ui.view, "ui")
end

-- Clear the in-progress selection preview. Called on pen lift before we
-- persist the selection as a saved highlight (which then paints itself
-- via drawSavedHighlight instead of via temp).
function Pencil:_clearTempSelection()
    if not (self.ui and self.ui.view and self.ui.view.highlight) then return end
    local temp = self.ui.view.highlight.temp
    for k in pairs(temp) do temp[k] = nil end
    UIManager:setDirty(self.ui.dialog or self.ui.view, "ui")
end

-- Start a native KOReader text-highlight selection at a raw stylus position.
-- Called from handleStylusSlot when slot.tool has been promoted to HIGHLIGHTER
-- by input.lua (i.e., the side button is held during a pen contact).
--
-- Manipulates self.ui.highlight (ReaderHighlight) directly because there is
-- no public "start programmatic selection" API — the standard entry points
-- (onHold / onHoldPan) do extra work (panel-zoom probing, gesture wiring)
-- that we don't need and that would interact badly with our stylus-sourced
-- events. The methods we do call (getWordFromPosition / getTextFromPositions
-- / saveHighlight) are the same ones KOReader itself invokes internally.
function Pencil:startTextHighlight(raw_x, raw_y)
    if not (self.ui and self.ui.highlight and self.ui.view and self.ui.document) then
        return
    end
    
    -- Clear edge scrolling state for a new selection
    self.allow_hold_pan_corner_scroll = true
    self.was_in_some_corner = false
    
    local screen_x, screen_y = self:transformCoordinates(raw_x, raw_y)
    local page_pos = self.ui.view:screenToPageTransform({ x = screen_x, y = screen_y })
    if not page_pos then return end  -- Tap outside any page area

    local rh = self.ui.highlight
    rh.hold_pos = page_pos

    if self.side_button_down then
        self.side_button_used_for_highlight = true
    end

    local ok, word = pcall(self.ui.document.getWordFromPosition, self.ui.document, page_pos)
    if ok and word and word.pos0 and word.pos1 then
        rh.selected_text_start_xpointer = word.pos0
        rh.selected_text_end_xpointer = word.pos1
        -- Always use the highlighter tool's color for text highlights (mapped cleanly to KOReader named colors).
        local color_name = self.tool_settings[TOOL_ACCENT] and self.tool_settings[TOOL_ACCENT].color_name
        local hl_color = self:resolveNativeHighlightColor(color_name)

        rh.selected_text = {
            text = word.word or "",
            pos0 = word.pos0,
            pos1 = word.pos1,
            sboxes = word.sbox and { word.sbox } or {},
            pboxes = word.pbox and { word.pbox } or {},
            color = hl_color,
            drawer = "lighten"
        }
    else
        rh.selected_text_start_xpointer = nil
        rh.selected_text_end_xpointer = nil
        rh.selected_text = nil
    end

    self.highlighting = true
    -- Prevent the drawing-path pen-down branch from also firing on subsequent
    -- events for this contact.
    self.pen_down = true

    -- Show the first-word preview immediately.
    self:_paintTempSelection()
end

-- Extend the active text-highlight selection to a new raw stylus position.
-- Called on each stylus slot update while self.highlighting is true.
function Pencil:extendTextHighlight(raw_x, raw_y)
    if not (self.ui and self.ui.highlight and self.ui.view and self.ui.document) then
        return
    end
    local rh = self.ui.highlight
    if not rh.hold_pos then return end

    local screen_x, screen_y = self:transformCoordinates(raw_x, raw_y)
    
    -- Edge detection for cross-page highlighting
    local screen_w = Screen:getWidth()
    local screen_h = Screen:getHeight()
    local edge_margin = math.max(40, math.floor(screen_h / 30))
    local is_in_prev_page_corner = screen_y < edge_margin
    local is_in_next_page_corner = screen_y > (screen_h - edge_margin)

    if not self.allow_hold_pan_corner_scroll then
        if not (screen_y < edge_margin) and not (screen_y > screen_h - edge_margin) then
            self.allow_hold_pan_corner_scroll = true
        end
    end

    if self.ui.rolling and rh.selected_text_start_xpointer then
        local is_in_next_page_corner = (screen_y > screen_h - edge_margin)
        local is_in_prev_page_corner = (screen_y < edge_margin)
        
        if is_in_next_page_corner or is_in_prev_page_corner then
            if not self.was_in_some_corner then
                self.was_in_some_corner = true
                local Event = require("ui/event")
                local orig_y = self.ui.document:getScreenPositionFromXPointer(rh.selected_text_start_xpointer)
                
                -- Prevent ReaderHighlight:clear() from wiping out the start xpointer during page turn
                if not rh.cross_page_highlighting then
                    rh.cross_page_highlighting = true
                end

                if is_in_next_page_corner then
                    self.ui:handleEvent(Event:new("GotoViewRel", 1))
                else
                    self.ui:handleEvent(Event:new("GotoViewRel", -1))
                end
                local new_y = self.ui.document:getScreenPositionFromXPointer(rh.selected_text_start_xpointer)
                rh.hold_pos.y = rh.hold_pos.y - orig_y + new_y
            end
        else
            self.was_in_some_corner = false
        end
    else
        local is_in_next_page_corner = (screen_y > screen_h - edge_margin)
        local is_in_prev_page_corner = (screen_y < edge_margin)
        
        if is_in_next_page_corner or is_in_prev_page_corner then
            if not self.was_in_some_corner then
                self.was_in_some_corner = true
                local Event = require("ui/event")
                if is_in_next_page_corner then
                    self.ui:handleEvent(Event:new("GotoViewRel", 1))
                else
                    self.ui:handleEvent(Event:new("GotoViewRel", -1))
                end
            end
        else
            self.was_in_some_corner = false
        end
    end
    local page_pos = self.ui.view:screenToPageTransform({ x = screen_x, y = screen_y })
    if not page_pos then return end
    rh.holdpan_pos = page_pos

    -- Use getTextFromXPointers for rolling mode (EPUBs) to properly support cross-page selection
    -- where negative/off-screen y coordinates would otherwise break getTextFromPositions.
    local ok, selected
    if self.ui.rolling and rh.selected_text_start_xpointer then
        local word_ok, word = pcall(self.ui.document.getWordFromPosition, self.ui.document, rh.holdpan_pos)
        if word_ok and word and word.pos1 then
            rh.selected_text_end_xpointer = word.pos1
        end
        if rh.selected_text_end_xpointer then
            local text_ok, text_result = pcall(self.ui.document.getTextFromXPointers, self.ui.document, rh.selected_text_start_xpointer, rh.selected_text_end_xpointer, false)
            if text_ok and type(text_result) == "string" then
                local sboxes_ok, sboxes_result = pcall(self.ui.document.getScreenBoxesFromPositions, self.ui.document, rh.selected_text_start_xpointer, rh.selected_text_end_xpointer, true)
                ok = true
                selected = {
                    text = text_result,
                    pos0 = rh.selected_text_start_xpointer,
                    pos1 = rh.selected_text_end_xpointer,
                    sboxes = sboxes_ok and sboxes_result or {},
                    pboxes = sboxes_ok and sboxes_result or {}
                }
            elseif text_ok and type(text_result) == "table" then
                ok = true
                selected = text_result
            end
        end
    end
    
    -- Fallback for PDFs or if rolling logic fails
    if not ok or not selected or not selected.pos0 then
        ok, selected = pcall(self.ui.document.getTextFromPositions,
                             self.ui.document, rh.hold_pos, rh.holdpan_pos)
    end

    if ok and selected and selected.pos0 and selected.pos1 then
        -- Always use the highlighter tool's color for text highlights,
        -- because the side button state might drop during a cross-page screen refresh.
        local color_name = self.tool_settings[TOOL_ACCENT] and self.tool_settings[TOOL_ACCENT].color_name
        local hl_color = self:resolveNativeHighlightColor(color_name)

        rh.selected_text = {
            text = selected.text or "",
            pos0 = (self.ui.rolling and rh.selected_text_start_xpointer) and rh.selected_text_start_xpointer or selected.pos0,
            pos1 = (self.ui.rolling and rh.selected_text_end_xpointer) and rh.selected_text_end_xpointer or selected.pos1,
            sboxes = selected.sboxes and selected.sboxes or {},
            pboxes = selected.pboxes and selected.pboxes or {},
            color = hl_color,
            drawer = "lighten"
        }
        -- Repaint preview with the new sboxes.
        self:_paintTempSelection()
    end
end

-- Persist the current selection as a KOReader highlight annotation and reset.
-- Called on slot.id transitioning to -1 (pen lift) while self.highlighting.
function Pencil:finishTextHighlight()
    local rh = self.ui and self.ui.highlight
    local has_selection = rh and rh.selected_text
        and rh.selected_text.pos0 and rh.selected_text.pos1

    -- Clear edge scrolling state
    self.allow_hold_pan_corner_scroll = false
    self.was_in_some_corner = false
    if rh then
        rh.cross_page_highlighting = false
    end

    local default_action = (self.highlight_after_action == "menu") and "ask" or "highlight"
    -- Keep the selection highlight visible while the highlight menu is open ("ask");
    -- clear temp preview immediately for direct actions.
    if not has_selection or default_action ~= "ask" then
        self:_clearTempSelection()
    end

    if has_selection then
        if default_action == "ask" then
            if rh and rh.onShowHighlightMenu then
                pcall(rh.onShowHighlightMenu, rh)
                -- Guarantee the gray temporary selection is ALWAYS cleared & repainted when
                -- the highlight menu closes (whether cancelled by tapping outside or via an action)!
                local dlg = rh.highlight_dialog
                if dlg and not dlg._kopencil_clear_wrapped then
                    dlg._kopencil_clear_wrapped = true
                    local orig_close = dlg.onCloseWidget
                    local plugin_ref = self
                    dlg.onCloseWidget = function(d_self, ...)
                        local r = orig_close and orig_close(d_self, ...)
                        plugin_ref:_clearTempSelection()
                        if plugin_ref.ui and plugin_ref.ui.view then
                            UIManager:setDirty(plugin_ref.ui.view, "ui")
                        end
                        return r
                    end
                elseif not dlg then
                    self:_clearTempSelection()
                end
            else
                self:_clearTempSelection()
            end
        elseif default_action == "highlight" then
            local ok, err = pcall(rh.saveHighlight, rh, false) -- keep pen precision
            if not ok then logger.warn("Pencil: saveHighlight failed:", tostring(err)) end
            if rh and rh.onClose then pcall(rh.onClose, rh) elseif rh and rh.clear then pcall(rh.clear, rh) end
        elseif default_action == "select" then
            if rh and rh.startSelection then pcall(rh.startSelection, rh) end
            if rh and rh.onClose then pcall(rh.onClose, rh) elseif rh and rh.clear then pcall(rh.clear, rh) end
        elseif default_action == "note" then
            if rh and rh.addNote then pcall(rh.addNote, rh) end
            if rh and rh.onClose then pcall(rh.onClose, rh) elseif rh and rh.clear then pcall(rh.clear, rh) end
        elseif default_action == "translate" then
            if rh and rh.translate then pcall(rh.translate, rh) end
        elseif default_action == "wikipedia" then
            if rh and rh.lookupWikipedia then pcall(rh.lookupWikipedia, rh) end
            if rh and rh.onClose then pcall(rh.onClose, rh) elseif rh and rh.clear then pcall(rh.clear, rh) end
        elseif default_action == "dictionary" then
            if rh and rh.lookupDict then pcall(rh.lookupDict, rh) end
            if rh and rh.onClose then pcall(rh.onClose, rh, true) end
        elseif default_action == "search" then
            if rh and rh.onHighlightSearch then pcall(rh.onHighlightSearch, rh) end
        else
            local ok, err = pcall(rh.saveHighlight, rh, false)
            if not ok then logger.warn("Pencil: saveHighlight failed:", tostring(err)) end
            if rh and rh.clear then pcall(rh.clear, rh) end
        end
    else
        if rh and rh.clear then pcall(rh.clear, rh) end
    end

    self.highlighting = false
    self.pen_down = false
    self.side_button_down = false
end

-- Find the index in self.ui.annotation.annotations of a saved text highlight
-- whose rendered boxes cover screen position (screen_x, screen_y).
-- Returns nil if no highlight is at that position.
-- Used by the eraser path so flipping to the eraser end and swiping across a
-- highlight removes it, the same way it removes freehand strokes.
function Pencil:findHighlightAtScreenPos(screen_x, screen_y)
    if not (self.ui and self.ui.annotation and self.ui.annotation.annotations
            and self.ui.view and self.ui.document) then
        return nil
    end

    local is_paging = self.ui.paging ~= nil
    local page_pos
    if is_paging then
        page_pos = self.ui.view:screenToPageTransform({ x = screen_x, y = screen_y })
        if not page_pos then return nil end
    end

    for index, item in ipairs(self.ui.annotation.annotations) do
        -- drawer is nil for page-bookmarks; only text highlights have it set.
        if item.drawer and item.pos0 and item.pos1 then
            local boxes
            if is_paging then
                if item.page == page_pos.page then
                    local ok, got = pcall(self.ui.document.getPageBoxesFromPositions,
                                          self.ui.document, page_pos.page, item.pos0, item.pos1)
                    if ok then boxes = got end
                end
            else
                -- Rolling mode (EPUB): work in screen coordinates directly.
                local ok, got = pcall(self.ui.document.getScreenBoxesFromPositions,
                                      self.ui.document, item.pos0, item.pos1, true)
                if ok then boxes = got end
            end
            if boxes then
                local px = is_paging and page_pos.x or screen_x
                local py = is_paging and page_pos.y or screen_y
                for _, box in ipairs(boxes) do
                    if px >= box.x and px < box.x + box.w
                            and py >= box.y and py < box.y + box.h then
                        return index
                    end
                end
            end
        end
    end
    return nil
end

-- Delete any KOReader text highlight at the given screen position.
-- Used by the eraser pass inside handleStylusSlot. removeItemByIndex emits
-- AnnotationsModified and does the logical cleanup, but on e-ink its
-- setDirty is not strong enough to clear the highlight's painted pixels
-- from the framebuffer — users saw the removed highlight linger until the
-- next page turn forced a full refresh. Force a UI-mode setDirty here so
-- the overlay actually disappears.
function Pencil:eraseHighlightAtScreenPos(screen_x, screen_y)
    local index = self:findHighlightAtScreenPos(screen_x, screen_y)
    if not index then return false end
    if not (self.ui and self.ui.bookmark and self.ui.bookmark.removeItemByIndex) then
        return false
    end
    local ok = pcall(self.ui.bookmark.removeItemByIndex, self.ui.bookmark, index)
    if ok then
        if self.ui.highlight and self.ui.highlight.clear then
            pcall(self.ui.highlight.clear, self.ui.highlight)
        end
        UIManager:setDirty(self.ui.dialog or self.ui.view, "ui")
    end
    return ok
end

-- Get the path to the plugin's input signal report file
function Pencil:getDebugLogPath()
    -- Write to KOReader's data directory (always writable on Kobo, Kindle, Android)
    local log_dir = DataStorage:getDataDir()
    return log_dir .. "/kopencil_input_report.txt"
end

-- Write a line to the input signal report file
function Pencil:writeDebugLog(msg)
    if not self.input_debug_mode then return end

    local log_path = self:getDebugLogPath()
    local f = io.open(log_path, "a")
    if f then
        local timestamp = os.date("%H:%M:%S")
        f:write(string.format("[%s] %s\n", timestamp, msg))
        f:close()
    end
end

-- Clear the input signal report file and write full device / Android NDK diagnostics header
function Pencil:clearDebugLog()
    local log_path = self:getDebugLogPath()
    local f = io.open(log_path, "w")
    if f then
        f:write("=== KOPencil Input Signal Report (v10.00-Android) ===\n")
        f:write("Started: " .. os.date("%Y-%m-%d %H:%M:%S") .. "\n")
        local device_name = "unknown"
        if Device.model then
            device_name = Device.model
        elseif Device.getDeviceName then
            device_name = Device:getDeviceName() or "unknown"
        end
        local is_android = (Device.isAndroid and Device:isAndroid()) and true or false
        local ok_v, Version = pcall(require, "version")
        local ko_ver = (ok_v and Version and Version.getCurrentRevision) and tostring(Version:getCurrentRevision()) or "unknown"
        f:write("KOReader: " .. ko_ver .. "\n")
        f:write(string.format("Device: %s | isAndroid=%s | Screen=%dx%d DPI=%s\n",
            tostring(device_name), tostring(is_android),
            Screen:getWidth(), Screen:getHeight(), tostring(Screen:getDPI())))
        local Input = Device.input
        if Input then
            f:write(string.format(
                "Input: registerStylusCallback=%s handleTouchEv=%s handleKeyBoardEv=%s handleGenericEv=%s pen_slot=%s\n",
                tostring(type(Input.registerStylusCallback) == "function"),
                tostring(type(Input.handleTouchEv) == "function"),
                tostring(type(Input.handleKeyBoardEv) == "function"),
                tostring(type(Input.handleGenericEv) == "function"),
                tostring(Input.pen_slot)))
            f:write(string.format(
                "Hooks: native_cb=%s runtime_bridge=%s enabled=%s\n",
                tostring(self._native_callback_registered),
                tostring(self._stylus_runtime_hooked),
                tostring(self:isEnabled())))
        end
        if is_android then
            local ok_a, android = pcall(require, "android")
            local caps = self._android_ndk_caps or {}
            f:write(string.format(
                "Android: mod=%s lib_type=%s wrapped=%s proxy_ready=%s err=%s\n",
                tostring(ok_a and type(android)),
                tostring(ok_a and type(android) == "table" and type(android.lib)),
                tostring(ok_a and type(android) == "table" and android._kopencil_lib_wrapped),
                tostring(self._android_ndk_proxy_ready),
                tostring(self._android_ndk_proxy_err)))
            f:write(string.format(
                "Android NDK caps: tool_type=%s button_state=%s source=%s pressure=%s xy=%s key_code=%s\n",
                tostring(caps.tool_type), tostring(caps.button_state),
                tostring(caps.source), tostring(caps.pressure),
                tostring(caps.xy), tostring(caps.key_code)))
            f:write(string.format(
                "Android input_android loaded=%s\n",
                tostring(package.loaded["ffi/input_android"] ~= nil)))
        end
        f:write("============================================\n\n")
        f:close()
        logger.info("KOPencil: cleared input signal report at", log_path)
    end
end

-- Initialize input signal report (clear log and write header)
function Pencil:initDebugLog()
    if not self.input_debug_mode then return end
    self:clearDebugLog()
    self:writeDebugLog("Stylus signal report enabled (test: 1. Finger tap, 2. Stylus stroke, 3. Side-button stroke)")
end

-- v3.00: Toggle Stylus Signal Report from Settings UI
function Pencil:setInputDebugMode(v)
    self.input_debug_mode = (v == true)
    if self.input_debug_mode then
        self:initDebugLog()
    end
    self:saveSettings()
end

-- Load plugin settings
function Pencil:loadSettings()
    local settings = G_reader_settings:readSetting("kopencil_settings") or G_reader_settings:readSetting("pencil_annotation_settings") or {}
    -- Always start with pencil tool when opening a book
    self.current_tool = TOOL_PEN
    -- Input debug mode: log all input details
    self.input_debug_mode = settings.input_debug_mode or false
    -- Experimental features
    self.experimental_bookmark_sync = settings.experimental_bookmark_sync or false
    -- Swap eraser and highlighter
    self.swap_eraser_and_highlighter = settings.swap_eraser_and_highlighter or false
    self.experimental_color_picker = settings.experimental_color_picker or false
    self.experimental_text_highlight = settings.experimental_text_highlight or false
    -- v2.50 features (enabled by default for best out-of-the-box experience)
    self.eraser_ring_enabled = (settings.eraser_ring_enabled ~= false)
    self.hold_to_straighten = (settings.hold_to_straighten ~= false)
    -- v2.88 Straight line mode: pen toggle (default OFF) + highlighter auto-straight (default ON)
    self.pen_straight_line = (settings.pen_straight_line == true)
    self.highlighter_straight_line = (settings.highlighter_straight_line ~= false)
    self.smart_epub_reflow = (settings.smart_epub_reflow ~= false)
    -- v2.87 EPUB Tracking Report (opt-in, default OFF)
    self.reflow_debug_report = (settings.reflow_debug_report == true)
    ReflowAnchor.setDebug(self.reflow_debug_report, self:getReflowReportPath())
    self.clean_highlighter_wash = (settings.clean_highlighter_wash ~= false)
    self.night_mode_true_colors = (settings.night_mode_true_colors ~= false)
    self.toolbar_show_undo = (settings.toolbar_show_undo ~= false)
    self.toolbar_position = settings.toolbar_position or "popup"
    self.modern_ui_enabled = (settings.modern_ui_enabled ~= false)
    self.auto_update_check = (settings.auto_update_check ~= false)
    -- Quick-access corner pen icon is ON by default (user can toggle off anytime in Settings)
    self.quick_trigger_enabled = (settings.quick_trigger_enabled ~= false)
    self.quick_trigger_corner = settings.quick_trigger_corner or "bottom_right"
    self.highlight_after_action = (settings.highlight_after_action == "menu") and "menu" or "direct"
    self.current_pen_style = settings.current_pen_style or PenEngine.STYLE_FINELINER
    self.custom_colors = type(settings.custom_colors) == "table" and settings.custom_colors or {}
    self.active_custom_pen_id = settings.active_custom_pen_id
    if type(settings.eraser_width) == "number" and settings.eraser_width >= 8 and settings.eraser_width <= 60 then
        self.tool_settings[TOOL_ERASER].width = settings.eraser_width
    end

    local function applySavedColor(tool_key, saved_name)
        if not saved_name then return end
        self.tool_settings[tool_key].color_name = saved_name
        local hex_col = PenEngine.hexToColor(saved_name)
        if hex_col then
            self.tool_settings[tool_key].color = hex_col
            self.tool_settings[tool_key].color_hex = saved_name
            return
        end
        for _, color_info in ipairs(self.available_colors) do
            if color_info.name == saved_name then
                self.tool_settings[tool_key].color = color_info.color
                self.tool_settings[tool_key].color_hex = nil
                break
            end
        end
    end
    applySavedColor(TOOL_PEN, settings.pen_color_name)
    applySavedColor(TOOL_HIGHLIGHTER, settings.highlighter_color_name)
    applySavedColor(TOOL_ACCENT, settings.accent_color_name)
    
    -- Load pen widths
    local saved_pen_width = settings.pen_width
    if saved_pen_width then
        for _, w in ipairs(self.available_widths) do
            if w.width == saved_pen_width then
                self.tool_settings[TOOL_PEN].width = saved_pen_width
                break
            end
        end
    end
    
    local saved_hl_width = settings.highlighter_width
    if saved_hl_width then
        for _, w in ipairs(self.available_widths) do
            if w.width == saved_hl_width then
                self.tool_settings[TOOL_HIGHLIGHTER].width = saved_hl_width
                break
            end
        end
    end
    
    local saved_ac_width = settings.accent_width
    if saved_ac_width then
        for _, w in ipairs(self.available_widths) do
            if w.width == saved_ac_width then
                self.tool_settings[TOOL_ACCENT].width = saved_ac_width
                break
            end
        end
    end
end

-- Save plugin settings
function Pencil:saveSettings()
    G_reader_settings:saveSetting("kopencil_settings", {
        input_debug_mode = self.input_debug_mode,
        experimental_bookmark_sync = self.experimental_bookmark_sync,
        experimental_color_picker = self.experimental_color_picker,
        experimental_text_highlight = self.experimental_text_highlight,
        pen_color_name = self.tool_settings[TOOL_PEN].color_name,
        pen_width = self.tool_settings[TOOL_PEN].width,
        highlighter_color_name = self.tool_settings[TOOL_HIGHLIGHTER].color_name,
        highlighter_width = self.tool_settings[TOOL_HIGHLIGHTER].width,
        accent_color_name = self.tool_settings[TOOL_ACCENT].color_name,
        accent_width = self.tool_settings[TOOL_ACCENT].width,
        eraser_width = self.tool_settings[TOOL_ERASER].width,
        swap_eraser_and_highlighter = self.swap_eraser_and_highlighter,
        eraser_ring_enabled = self.eraser_ring_enabled,
        hold_to_straighten = self.hold_to_straighten,
        pen_straight_line = self.pen_straight_line,
        highlighter_straight_line = self.highlighter_straight_line,
        smart_epub_reflow = self.smart_epub_reflow,
        reflow_debug_report = self.reflow_debug_report,
        clean_highlighter_wash = self.clean_highlighter_wash,
        night_mode_true_colors = self.night_mode_true_colors,
        toolbar_show_undo = self.toolbar_show_undo,
        toolbar_position = self.toolbar_position,
        modern_ui_enabled = self.modern_ui_enabled,
        auto_update_check = self.auto_update_check,
        quick_trigger_enabled = self.quick_trigger_enabled,
        quick_trigger_corner = self.quick_trigger_corner,
        highlight_after_action = self.highlight_after_action,
        current_pen_style = self.current_pen_style,
        custom_colors = self.custom_colors,
        active_custom_pen_id = self.active_custom_pen_id,
    })
end

-- Set current tool
function Pencil:setTool(tool)
    self.current_tool = tool
    -- Reset all transient hardware states so switching tools NEVER stays stuck in eraser/highlight mode!
    self:resetHardwareToolStates()
    self:saveSettings()
end

function Pencil:isEnabled()
    local v = G_reader_settings:readSetting("kopencil_enabled"); if v == nil then v = G_reader_settings:readSetting("pencil_annotation_enabled") end; return v == true
end

-- Check if a menu or overlay is shown on top of the reader view.
-- When true, pen input should pass through so the overlay can handle it.
function Pencil:isOverlayActive(x, y)
    local top = UIManager:getTopmostVisibleWidget()
    if not top then return false end
    
    local is_reader = (top.name or top.id) == "ReaderUI"
    if is_reader then return false end

    -- If the top widget is our toolbar/strip, allow pen input outside of it.
    -- Docked strip stays open while drawing; floating popup closes on outside tap.
    if top == self._toolbar_widget and x and y and top.dimen then
        -- Never auto-close a toolbar that just opened (e.g. stylus lift / micro-bounce on corner icon)
        if (top._open_time and time.to_ms(time.now() - top._open_time) < 450)
            or (self._quick_trigger_open_time and time.to_ms(time.now() - self._quick_trigger_open_time) < 450) then
            return true
        end
        local inside = x >= top.dimen.x and x < top.dimen.x + top.dimen.w
                   and y >= top.dimen.y and y < top.dimen.y + top.dimen.h
        if not inside then
            if not top.is_docked_strip then
                UIManager:close(top)
                self._toolbar_widget = nil
            end
            return false
        end
    end

    -- If the top widget is our color picker, allow pen input (it handles its own bounds)
    if self.color_picker_showing and self.color_picker_widget then
        return false
    end

    return true
end

-- Set enabled state (global setting) and immediately repaint so corner quick icon hides/shows
function Pencil:setEnabled(enabled)
    G_reader_settings:saveSetting("kopencil_enabled", enabled)
    if self.view then
        UIManager:setDirty(self.view, "ui")
    end
end

function Pencil:setFingerMode(on)
    if on then
        if not self:isEnabled() then self:setEnabled(true) end
        self:setupPenInput()
        FingerInput.install(self)
        self.finger_mode = true
    else
        self.finger_mode = false
        FingerInput.release(self)
    end
    UIManager:setDirty(self.view and self.view.dialog or "all", "ui")
end

function Pencil:onPencilToggleFingerMode()
    self:setFingerMode(not self.finger_mode)
    UIManager:show(InfoMessage:new{
        text = self.finger_mode
            and _("Finger drawing on.\nCorner pen icon: toolbar. Top edge: reader menu.")
            or _("Finger drawing off"),
        timeout = self.finger_mode and 3 or 1,
    })
    return true
end

-- Show the modern toolbar (floating popup or docked right/left/top strip)
function Pencil:showToolbarPanel()
    return ToolbarUI.show(self, PLUGIN_DIR, _)
end

function Pencil:getVersion()
    return Updater.getCurrentVersion(PLUGIN_DIR)
end

function Pencil:checkForUpdates(silent)
    return Updater.check(self, PLUGIN_DIR, _, silent)
end

-- Show the tabbed advanced settings dialog
function Pencil:showSettingsDialog(initial_tab)
    return SettingsUI.show(self, _, initial_tab)
end

function Pencil:onPencilOpenSettings()
    self:showSettingsDialog("general")
    return true
end

-- Open the native KOReader Pencil submenu directly (shortcut from Advanced Settings)
function Pencil:openKOReaderPencilMenu()
    if self.ui and self.ui.menu then
        self.ui.menu:onShowMenu()
        local menu_container = self.ui.menu.menu_container
        local main_menu = menu_container and menu_container[1]
        if main_menu and main_menu.onMenuSelect then
            local dummy_menu = {}
            self:addToMainMenu(dummy_menu)
            if dummy_menu.kopencil then
                main_menu:onMenuSelect(dummy_menu.kopencil)
            end
        end
    end
end

function Pencil:showQuickSettingsDialog()
    return self:showSettingsDialog("general")
end

function Pencil:exportCurrentPagePDF()
    return PDFExport.exportCurrentPagePDF(self.ui, self, _)
end

function Pencil:exportRangePDF()
    return PDFExport.promptAndExportRangePDF(self.ui, self, _)
end

function Pencil:exportWholeBookPDF()
    return PDFExport.exportWholeBookPDF(self.ui, self, _)
end

function Pencil:exportCurrentPagePNG()
    local path, err = Storage.exportCurrentPagePNG(self.ui, self)
    if path then
        UIManager:show(InfoMessage:new{
            text = T(_("Exported page to:\n%1"), path),
            timeout = 4,
        })
    else
        UIManager:show(InfoMessage:new{
            text = T(_("Export failed: %1"), tostring(err)),
            timeout = 3,
        })
    end
end

function Pencil:exportAllAnnotatedPagesPNG()
    local count, dir, err = Storage.exportAllAnnotatedPagesPNG(self.ui, self)
    if err == "no_strokes" or count == 0 then
        UIManager:show(InfoMessage:new{
            text = _("No annotated pages to export."),
            timeout = 2.5,
        })
    elseif err then
        UIManager:show(InfoMessage:new{
            text = T(_("Export failed: %1"), tostring(err)),
            timeout = 3,
        })
    else
        UIManager:show(InfoMessage:new{
            text = T(_("Exported %1 page(s) to:\n%2"), count, dir),
            timeout = 4,
        })
    end
end

function Pencil:addToMainMenu(menu_items)
    menu_items.kopencil = {
        text = _("KOPencil"),
        sorting_hint = "more_tools",
        sub_item_table = {
            {
                text = _("Enabled"),
                checked_func = function()
                    return self:isEnabled()
                end,
                callback = function()
                    self:onPencilToggleEnabled()
                end,
            },
            {
                text = _("Finger drawing"),
                checked_func = function()
                    return self.finger_mode
                end,
                callback = function()
                    self:onPencilToggleFingerMode()
                end,
                separator = true,
            },
            {
                text = _("Clear this page's drawings"),
                callback = function()
                    self:clearPageStrokes()
                end,
                enabled_func = function()
                    return self:hasStrokesOnCurrentPage()
                end,
            },
            {
                text = _("Clear all pages' drawings"),
                callback = function()
                    self:clearAllStrokes()
                end,
                enabled_func = function()
                    return #self.strokes > 0
                end,
                separator = true,
            },
            {
                text = _("Export"),
                sub_item_table = {
                    {
                        text = _("Export current page (PDF)"),
                        callback = function() self:exportCurrentPagePDF() end,
                    },
                    {
                        text = _("Export page range (PDF)..."),
                        callback = function() self:exportRangePDF() end,
                    },
                    {
                        text = _("Export whole book (PDF)"),
                        callback = function() self:exportWholeBookPDF() end,
                        separator = true,
                    },
                    {
                        text = _("Export current page (PNG)"),
                        callback = function() self:exportCurrentPagePNG() end,
                    },
                    {
                        text = _("Export all annotated pages (PNG)"),
                        enabled_func = function() return #self.strokes > 0 end,
                        callback = function() self:exportAllAnnotatedPagesPNG() end,
                    },
                },
                separator = true,
            },
            {
                text_func = function()
                    local bytes = self:getImagesSizeBytes()
                    if bytes <= 0 then
                        return _("Preview cache: empty")
                    elseif bytes < 1024 * 1024 then
                        return T(_("Preview cache: %1 KB"), math.floor(bytes / 1024))
                    else
                        return T(_("Preview cache: %1 MB"),
                            string.format("%.1f", bytes / (1024 * 1024)))
                    end
                end,
                keep_menu_open = true,
                enabled_func = function()
                    return self:getImagesSizeBytes() > 0
                end,
                callback = function(touchmenu_instance)
                    self:purgeAllImages()
                    if touchmenu_instance then touchmenu_instance:updateItems() end
                    UIManager:show(InfoMessage:new{
                        text = _("Cleared all annotation preview images for this book."),
                        timeout = 2,
                    })
                end,
                separator = true,
            },
            {
                text = _("Open Toolbar"),
                callback = function()
                    self:showToolbarPanel()
                end,
                no_icon = true,
            },
            {
                text = _("Advanced Settings"),
                callback = function()
                    self:showSettingsDialog("general")
                end,
            },
        },
    }
end

-- Show current annotation status for debugging
function Pencil:showAnnotationStatus()
    local page = self:getCurrentPage()
    local page_strokes = self.page_strokes[page] and #self.page_strokes[page] or 0
    local filepath = self:getStrokesFilePath() or "not available"

    -- Show all pages with strokes for debugging
    local pages_info = ""
    for p, indices in pairs(self.page_strokes) do
        pages_info = pages_info .. string.format("\n  %s (%s): %d", tostring(p), type(p), #indices)
    end
    if pages_info == "" then
        pages_info = "\n  (none)"
    end

    -- Stylus callback status
    local Input = Device.input
    local pen_slot = Input and Input.pen_slot or "N/A"
    local stylus_callback_status = self.stylus_callback_registered and "registered" or "not registered"
    local pen_down_status = self.pen_down and "YES" or "no"

    local status_text = T(_([[Pencil Annotation Status

Selected tool: %1
Total strokes: %2
Strokes on this page: %3
Current page: %4 (%5)
Storage file: %6
Enabled: %7

Stylus callback: %9
Pen slot: %10
Pen down: %11

Side button: tap to toggle pen/eraser, hold+drag to highlight.

Pages with strokes:%8]]),
        self.current_tool,
        #self.strokes,
        page_strokes,
        tostring(page),
        type(page),
        filepath,
        self:isEnabled() and _("Yes") or _("No"),
        pages_info,
        stylus_callback_status,
        tostring(pen_slot),
        pen_down_status
    )

    UIManager:show(InfoMessage:new{
        text = status_text,
    })
end

-- Handle stylus button press (down event)
-- Side button behavior:
--   - Hold + drag = temporarily highlight, then return to original tool
--   - Quick press (no drawing while held) = toggle between pen and eraser
function Pencil:onStylusButtonPress()
    if not self:isEnabled() or self:isOverlayActive() then return false end

    self.side_button_down = true
    self.side_button_used_for_highlight = false

    logger.dbg("Pencil: side button pressed")
    return true
end

-- Handle stylus button release (up event)
function Pencil:onStylusButtonRelease()
    if not self:isEnabled() or self:isOverlayActive() then return false end

    local was_down = self.side_button_down
    self.side_button_down = false

    -- If the button was NOT used for highlighting (no drawing while held),
    -- treat it as a quick press to toggle between pen and eraser
    if was_down and not self.side_button_used_for_highlight then
        logger.dbg("Pencil: side button quick press - toggling pen/eraser")
        self:togglePenEraser()
    else
        -- Was used for highlighting - show brief feedback that we're back to normal
        logger.dbg("Pencil: highlight complete, back to", self.current_tool)
    end

    self.side_button_used_for_highlight = false
    return true
end

function Pencil:setPenColor(color, color_name)
    local target_tool = self.current_tool == TOOL_ERASER and TOOL_PEN or self.current_tool
    self.tool_settings[target_tool].color = color
    self.tool_settings[target_tool].color_name = color_name
    self.tool_settings[target_tool].color_hex = (type(color_name) == "string" and color_name:sub(1, 1) == "#") and color_name or nil
    self.active_custom_pen_id = nil
    logger.info("Pencil: setPenColor - color_name =", color_name, "for tool =", target_tool)
    self:saveSettings()
end

function Pencil:setPenStyle(style)
    self.current_pen_style = style or PenEngine.STYLE_FINELINER
    self.active_custom_pen_id = nil
    self:saveSettings()
end

function Pencil:saveCustomColor(hex)
    if type(hex) ~= "string" then return end
    self.custom_colors = self.custom_colors or {}
    local up = string.upper(hex)
    for _, existing in ipairs(self.custom_colors) do
        if string.upper(existing) == up then return end
    end
    table.insert(self.custom_colors, 1, up)
    while #self.custom_colors > 5 do
        table.remove(self.custom_colors)
    end
    self:saveSettings()
end

function Pencil:removeCustomColor(hex)
    if type(hex) ~= "string" or not self.custom_colors then return end
    local up = string.upper(hex)
    for i = #self.custom_colors, 1, -1 do
        if string.upper(self.custom_colors[i]) == up then
            table.remove(self.custom_colors, i)
        end
    end
    self:saveSettings()
end

function Pencil:applyCustomPen(pen)
    if not pen then return end
    local tool = pen.tool or TOOL_PEN
    self.current_tool = tool
    if tool == TOOL_PEN and pen.style then
        self.current_pen_style = pen.style
    end
    local ts = self.tool_settings[tool] or self.tool_settings[TOOL_PEN]
    if pen.width then ts.width = pen.width end
    if pen.color_hex then
        local col = PenEngine.hexToColor(pen.color_hex)
        if col then
            ts.color = col
            ts.color_name = pen.color_hex
            ts.color_hex = pen.color_hex
        end
    end
    self.active_custom_pen_id = pen.id
    self:saveSettings()
end

-- Set pen width. Only callable while experimental_pen_width is on
-- (the picker is the only UI path that invokes this).
function Pencil:setPenWidth(width)
    local target_tool = self.current_tool
    if not self.tool_settings[target_tool] then
        target_tool = TOOL_PEN
    end
    self.tool_settings[target_tool].width = width
    logger.info("Pencil: setPenWidth - width =", width, "for tool =", target_tool)
    self:saveSettings()
end



-- Toggle between pen and eraser
function Pencil:togglePenEraser()
    local old_tool = self.current_tool
    local new_tool
    if self.current_tool == TOOL_HIGHLIGHTER then
        new_tool = TOOL_PEN
    else
        new_tool = TOOL_HIGHLIGHTER
    end

    self.current_tool = new_tool
    -- Reset all potentially stuck hardware states
    self:resetHardwareToolStates()
    self:saveSettings()
    logger.dbg("Pencil: toggled from", old_tool, "to", new_tool)

    -- Update toolbar if it's open, instead of showing an annoying popup
    if self._toolbar_widget then
        UIManager:setDirty(self.view, "ui")
        UIManager:close(self._toolbar_widget)
        self._toolbar_widget = nil
        self:showToolbarPanel()
    end
end

-- Classify raw hardware stylus keys cleanly (Kobo, Kindle & Android S-Pen / USI)
local function classifyStylusKey(key_val, key_str)
    local is_raw_eraser = (key_val == "Eraser")
        or (key_val == 314) or (key_str == "314")
        or (key_str:match("BTN_TOOL_RUBBER") ~= nil)
        or (key_str:match("ToolRubber") ~= nil)
        or (key_str:match("STYLUS_BUTTON_TAIL") ~= nil)
    local is_raw_hl = (key_str:match("Highlighter") ~= nil)
        or (key_str:match("Stylus") ~= nil)
        or (key_str:match("STYLUS") ~= nil)
        or (key_val == 311) or (key_str == "311")
        or (key_val == 312) or (key_str == "312")
        or (key_val == 313) or (key_str == "313")
        or (key_val == 331) or (key_str == "331")
        or (key_val == 332) or (key_str == "332")
    return is_raw_eraser, is_raw_hl
end

-- Handle stylus button and tool events (100% symmetric with swap_eraser_and_highlighter)
function Pencil:onKeyPress(key)
    local key_val = type(key) == "table" and key.key or key
    local key_str = tostring(key_val)

    -- Always log key events when debug mode is on (even if not enabled)
    if self.input_debug_mode then
        self:writeDebugLog(string.format("KEY PRESS: %s", key_str))
    end

    -- BTN_TOOL_PEN - pen tip - always deactivate eraser mode cleanly
    if key_str:match("BTN_TOOL_PEN") or key_str:match("ToolPen") then
        logger.info("Pencil: BTN_TOOL_PEN press - deactivating eraser mode")
        if self.eraser_button_active and self.eraser_button_deleted and #self.eraser_button_deleted > 0 then
            table.insert(self.undo_stack, { type = "delete", strokes = self.eraser_button_deleted })
            self:rebuildAnnotationGroups()
            self:saveStrokes()
        end
        if self.eraser_ring_state then
            EraserRing.hide(self.eraser_ring_state, true)
        end
        self.eraser_button_active = false
        self._eraser_from_key = false
        self.eraser_button_deleted = nil
        self.eraser_tool_active = false
        return true
    end

    local is_raw_eraser, is_raw_hl = classifyStylusKey(key_val, key_str)
    local acts_as_eraser = (not self.swap_eraser_and_highlighter and is_raw_eraser)
        or (self.swap_eraser_and_highlighter and is_raw_hl)
    local acts_as_highlight = (not self.swap_eraser_and_highlighter and is_raw_hl)
        or (self.swap_eraser_and_highlighter and is_raw_eraser)

    -- Effective Hardware Eraser press - works regardless of pencil enabled state
    if acts_as_eraser then
        logger.info("Pencil: Hardware eraser key PRESSED:", key_str)
        self.eraser_button_active = true
        self._eraser_from_key = true
        self.eraser_tool_active = true
        self.eraser_button_deleted = self.eraser_button_deleted or {}
        return true
    end

    if not self:isEnabled() or self:isOverlayActive() then return false end

    -- Effective Hardware Highlight/Stylus side button press
    if acts_as_highlight then
        logger.dbg("Pencil: Hardware highlight key PRESSED:", key_str)
        return self:onStylusButtonPress()
    end
    return false
end

function Pencil:onKeyRelease(key)
    local key_val = type(key) == "table" and key.key or key
    local key_str = tostring(key_val)

    -- Always log key events when debug mode is on (even if not enabled)
    if self.input_debug_mode then
        self:writeDebugLog(string.format("KEY RELEASE: %s", key_str))
    end

    -- BTN_TOOL_PEN released
    if key_str:match("BTN_TOOL_PEN") or key_str:match("ToolPen") then
        logger.dbg("Pencil: BTN_TOOL_PEN release detected")
        return true
    end

    local is_raw_eraser, is_raw_hl = classifyStylusKey(key_val, key_str)
    local acts_as_eraser = (not self.swap_eraser_and_highlighter and is_raw_eraser)
        or (self.swap_eraser_and_highlighter and is_raw_hl)
    local acts_as_highlight = (not self.swap_eraser_and_highlighter and is_raw_hl)
        or (self.swap_eraser_and_highlighter and is_raw_eraser)

    -- Effective Hardware Eraser released (EXACT mirror of onKeyPress — NEVER gets stuck!)
    if acts_as_eraser then
        logger.info("Pencil: Hardware eraser key RELEASED:", key_str)
        if self.eraser_ring_state then
            EraserRing.hide(self.eraser_ring_state, true)
        end
        if self.eraser_button_deleted and #self.eraser_button_deleted > 0 then
            table.insert(self.undo_stack, { type = "delete", strokes = self.eraser_button_deleted })
            self:rebuildAnnotationGroups()
            self:saveStrokes()
        end
        self.eraser_button_active = false
        self._eraser_from_key = false
        self.eraser_tool_active = false
        self.eraser_button_deleted = nil
        UIManager:setDirty(self.view, "ui")
        return true
    end

    -- Safety net: if a swapped key is released while eraser flags were left on from before a setting change
    if (is_raw_eraser or is_raw_hl) and (self.eraser_button_active or self.eraser_tool_active) then
        self.eraser_button_active = false
        self._eraser_from_key = false
        self.eraser_tool_active = false
        self.eraser_button_deleted = nil
        if self.eraser_ring_state then
            EraserRing.hide(self.eraser_ring_state, true)
        end
    end

    if not self:isEnabled() or self:isOverlayActive() then return false end

    -- Effective Hardware Highlight/Stylus side button released (EXACT mirror of onKeyPress!)
    if acts_as_highlight then
        logger.dbg("Pencil: Hardware highlight key RELEASED:", key_str)
        return self:onStylusButtonRelease()
    end
    return false
end

-- Undo last stroke
function Pencil:undoLastStroke()
    if #self.undo_stack == 0 then return end

    local last_action = table.remove(self.undo_stack)
    local changed = false
    if last_action.type == "add" then
        local stroke_idx = last_action.stroke_idx
        if stroke_idx and self.strokes[stroke_idx] then
            table.remove(self.strokes, stroke_idx)
            changed = true
        elseif #self.strokes > 0 then
            table.remove(self.strokes)
            changed = true
        end
    elseif last_action.type == "delete" then
        for _, stroke in ipairs(last_action.strokes) do
            table.insert(self.strokes, stroke)
        end
        changed = true
    end

    if changed then
        self:rebuildPageIndex()
        -- Immediate visual repaint so Undo feels instantaneous (zero lag, no double paint!)
        if self.view and Screen and Screen.bb then
            self.view:paintTo(Screen.bb, 0, 0)
            if self._toolbar_widget and self._toolbar_widget.paintTo then
                self._toolbar_widget:paintTo(Screen.bb, 0, 0)
            end
            Screen:refreshUI(0, 0, Screen:getWidth(), Screen:getHeight())
        else
            UIManager:setDirty("all", "ui")
        end
        -- Defer disk save & group rebuild so UI never stutters
        self:scheduleDeferredWork()
    end
end

function Pencil:setupPenInput()
    if self.touch_zones_registered then return end

    logger.dbg("Pencil: setting up touch zones")

    -- Setup stylus callback for lowest latency pen capture
    self:setupStylusCallback()
    -- Register touch zones through the UI so they're in the active gesture hierarchy
    -- We need to override ALL gestures that might interfere with drawing
    self.ui:registerTouchZones({
        {
            -- Touch gesture fires IMMEDIATELY on first contact - critical for capturing stroke start
            id = "pencil_draw_touch",
            ges = "touch",
            screen_zone = {
                ratio_x = 0, ratio_y = 0,
                ratio_w = 1, ratio_h = 1,
            },
            overrides = {},
            handler = function(ges)
                return self:onDrawTouch(ges)
            end,
        },
        {
            id = "pencil_draw_tap",
            ges = "tap",
            screen_zone = {
                ratio_x = 0, ratio_y = 0,
                ratio_w = 1, ratio_h = 1,
            },
            overrides = {
                "tap_forward",
                "tap_backward",
                "readerfooter_tap",
                "readerconfigmenu_tap",
                "readerhighlight_tap",
                "readermenu_tap",
                "paging_tap",
                "rolling_tap",
            },
            handler = function(ges)
                return self:onDrawTap(ges)
            end,
        },
        {
            id = "pencil_draw_hold",
            ges = "hold",
            screen_zone = {
                ratio_x = 0, ratio_y = 0,
                ratio_w = 1, ratio_h = 1,
            },
            overrides = {
                "readerhighlight_hold",
                "readerfooter_hold",
            },
            handler = function(ges)
                return self:onDrawHold(ges)
            end,
        },
        {
            id = "pencil_draw_pan",
            ges = "pan",
            screen_zone = {
                ratio_x = 0, ratio_y = 0,
                ratio_w = 1, ratio_h = 1,
            },
            overrides = {
                "paging_pan",
                "rolling_pan",
                "paging_swipe",
                "rolling_swipe",
                "readerhighlight_pan",
            },
            handler = function(ges)
                return self:onDrawPan(ges)
            end,
        },
        {
            id = "pencil_draw_pan_release",
            ges = "pan_release",
            screen_zone = {
                ratio_x = 0, ratio_y = 0,
                ratio_w = 1, ratio_h = 1,
            },
            overrides = {
                "paging_pan_release",
                "rolling_pan_release",
                "readerhighlight_pan_release",
            },
            handler = function(ges)
                return self:onDrawPanRelease(ges)
            end,
        },
        {
            id = "pencil_draw_swipe",
            ges = "swipe",
            screen_zone = {
                ratio_x = 0, ratio_y = 0,
                ratio_w = 1, ratio_h = 1,
            },
            overrides = {
                "paging_swipe",
                "rolling_swipe",
                "readerhighlight_swipe",
            },
            handler = function(ges)
                return self:onDrawSwipe(ges)
            end,
        },
    })
    self.touch_zones_registered = true
end

function Pencil:teardownPenInput()
    if not self.touch_zones_registered then return end

    -- Teardown stylus callback
    self:teardownStylusCallback()

    self.ui:unRegisterTouchZones({
        { id = "pencil_draw_touch" },  -- Must unregister touch zone too
        { id = "pencil_draw_tap" },
        { id = "pencil_draw_hold" },
        { id = "pencil_draw_pan" },
        { id = "pencil_draw_pan_release" },
        { id = "pencil_draw_swipe" },
    })
    self.touch_zones_registered = false
end

-- Handle swipe gestures (block them when drawing mode is active)
function Pencil:onDrawSwipe(ges)
    local gx = ges and ges.pos and ges.pos.x or nil
    local gy = ges and ges.pos and ges.pos.y or nil
    if not self:isEnabled() or self:isOverlayActive(gx, gy) then return false end

    -- If raw input detected pen, block swipe to prevent page turns
    if self.pen_down then return true end

    -- Fallback: check pen input via gesture system's slot data
    local is_pen, _ = self:isPenInput(ges)
    if not is_pen then return false end

    -- Block the swipe - if a fallback gesture stroke was in progress (e.g. fast Android drag),
    -- complete and save it cleanly instead of discarding it!
    if self.current_stroke and ges and ges.pos then
        self:onDrawPan(ges)
        self:onDrawPanRelease(ges)
    end
    return true
end

-- Handle tip long press (hold gesture)
function Pencil:onDrawHold(ges)
    local gx = ges and ges.pos and ges.pos.x or nil
    local gy = ges and ges.pos and ges.pos.y or nil
    if self.quick_trigger_enabled and not self._toolbar_widget and gx and gy and self:isPointInQuickTrigger(gx, gy) then
        if not self._qt_down then
            self._quick_trigger_open_time = time.now()
            self:toggleQuickTriggerMode()
        end
        return true
    end
    if not self:isEnabled() or self:isOverlayActive(gx, gy) then return false end

    -- If raw input detected pen, block hold to prevent reader highlight mode
    if self.pen_down then return true end

    -- Fallback: check pen input via gesture system's slot data
    local is_pen, _ = self:isPenInput(ges)
    if not is_pen then return false end

    -- Block pen hold gestures while drawing mode is active
    return true
end

-- Schedule a delayed refresh after writing stops
function Pencil:scheduleDelayedRefresh(mode)
    -- Cancel any existing pending refresh
    self:cancelPendingRefresh()

    local refresh_mode = mode or "fast"
    -- Schedule new refresh
    self.pending_refresh = UIManager:scheduleIn(self.refresh_delay_ms / 1000, function()
        self.pending_refresh = nil
        -- Do a clean refresh of the whole view to show all recent strokes
        UIManager:setDirty(self.view, refresh_mode)
        logger.dbg("KOPencil: delayed refresh triggered:", refresh_mode)
    end)
end

-- Cancel pending refresh (called when new stroke starts)
function Pencil:cancelPendingRefresh()
    if self.pending_refresh then
        UIManager:unschedule(self.pending_refresh)
        self.pending_refresh = nil
    end
end

-- Schedule a debounced save + bookmark flush after writing pauses.
function Pencil:scheduleDeferredWork()
    self:cancelPendingSave()
    self.pending_save = UIManager:scheduleIn(self.save_delay_ms / 1000, function()
        self.pending_save = nil
        self:flushDirtyGroups()
        self:saveStrokes()
    end)
end

function Pencil:cancelPendingSave()
    if self.pending_save then
        UIManager:unschedule(self.pending_save)
        self.pending_save = nil
    end
end

-- Run any pending deferred work immediately. Called before close, page change,
-- or any path that must persist state synchronously.
function Pencil:flushDeferredWork()
    if not self.pending_save and not (self.dirty_groups and next(self.dirty_groups)) then
        return
    end
    self:cancelPendingSave()
    self:flushDirtyGroups()
    self:saveStrokes()
end

-- Sync bookmarks for any groups marked dirty since the last flush. No-op when
-- the experimental bookmark sync feature is off or nothing is pending.
function Pencil:flushDirtyGroups()
    if not self.dirty_groups then return end
    if not self.experimental_bookmark_sync then
        self.dirty_groups = nil
        return
    end
    for _, group in pairs(self.dirty_groups) do
        self:syncGroupBookmark(group)
    end
    self.dirty_groups = nil
end

-- Strict stillness tolerance (~1mm): triggers ONLY when pen is genuinely stationary
function Pencil:getHoldTolerancePx()
    return math.max(COLOR_PICKER_TOLERANCE_PIXELS, Screen:scaleBySize(10))
end

function Pencil:cancelQuickTriggerHold()
    if self._qt_hold_timer then
        UIManager:unschedule(self._qt_hold_timer)
        self._qt_hold_timer = nil
    end
    self._qt_down = false
    self._qt_held = false
    self._qt_down_time = nil
end

-- Toggle straight-line / freehand mode for the active tool directly from the corner icon!
function Pencil:toggleQuickTriggerMode()
    local tool = self.current_tool or TOOL_PEN
    if tool == TOOL_PEN then
        self.pen_straight_line = not self.pen_straight_line
    elseif tool == TOOL_HIGHLIGHTER or tool == TOOL_ACCENT then
        self.highlighter_straight_line = not self.highlighter_straight_line
    else
        self.eraser_ring_enabled = not self.eraser_ring_enabled
    end
    self:saveSettings()
    self._quick_trigger_widget = nil
    self:refreshQuickTrigger()
end

-- Compute the screen rect of the optional Quick Access corner icon (flush to screen corner!)
function Pencil:getQuickTriggerRect()
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    local sz = Screen:scaleBySize(34)
    local edge = 1
    local corner = self.quick_trigger_corner or "bottom_right"
    local x, y
    if corner == "bottom_left" then
        x, y = edge, sh - sz - edge
    elseif corner == "top_right" then
        x, y = sw - sz - edge, edge
    elseif corner == "top_left" then
        x, y = edge, edge
    else -- "bottom_right"
        x, y = sw - sz - edge, sh - sz - edge
    end
    return { x = x, y = y, w = sz, h = sz }
end

function Pencil:isPointInQuickTrigger(px, py)
    if not self:isEnabled() or not (self.quick_trigger_enabled or self.finger_mode) or not px or not py then return false end
    local r = self:getQuickTriggerRect()
    local pad = Screen:scaleBySize(10)
    return px >= r.x - pad and px <= r.x + r.w + pad
       and py >= r.y - pad and py <= r.y + r.h + pad
end

function Pencil:paintQuickTriggerIcon(bb)
    if not self:isEnabled() or not (self.quick_trigger_enabled or self.finger_mode) then return end
    if self._toolbar_widget then return end
    local r = self:getQuickTriggerRect()
    local tool = self.current_tool or TOOL_PEN
    local icon_map = {
        [TOOL_PEN]         = "pencil.svg",
        [TOOL_HIGHLIGHTER] = "marker.svg",
        [TOOL_ACCENT]      = "highlighter.svg",
        [TOOL_ERASER]      = "eraser.svg",
    }
    local badge_txt = nil
    if tool == TOOL_PEN then
        badge_txt = self.pen_straight_line and "━" or "T"
    elseif tool == TOOL_HIGHLIGHTER or tool == TOOL_ACCENT then
        badge_txt = self.highlighter_straight_line and "━" or "/"
    end
    local ts = self.tool_settings and (self.tool_settings[tool] or self.tool_settings[TOOL_PEN])
    local accent_col = (tool ~= TOOL_ERASER and ts and ts.color) or Blitbuffer.Color8(0x2A)
    local ar, ag, ab = PenEngine.colorToRGB(accent_col)
    local alum = 0.299 * (ar or 0) + 0.587 * (ag or 0) + 0.114 * (ab or 0)
    local badge_fg = (alum > 165) and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_WHITE
    local cache_key = table.concat({
        tostring(r.w), tostring(tool), tostring(badge_txt or ""),
        tostring(ar or 0), tostring(ag or 0), tostring(ab or 0),
    }, "|")

    if not self._quick_trigger_widget or self._quick_trigger_cache_key ~= cache_key then
        local icon_sz = math.max(13, math.floor(r.w * 0.52))
        local icon_file = PLUGIN_DIR .. "/icons/" .. (icon_map[tool] or "pencil.svg")
        local inner_w
        local f = io.open(icon_file, "r")
        if f then
            f:close()
            inner_w = ImageWidget:new{
                file = icon_file,
                width = icon_sz, height = icon_sz,
                scale_factor = 0,
                alpha = true,
            }
        else
            inner_w = TextWidget:new{
                text = "✎",
                face = Font:getFace("cfont", 14),
                fgcolor = Blitbuffer.Color8(0x2A),
            }
        end
        self._quick_trigger_widget = FrameContainer:new{
            width = r.w, height = r.h,
            bordersize = 2,
            color = accent_col,
            background = Blitbuffer.COLOR_WHITE,
            radius = math.max(4, math.floor(r.w / 2) - 2),
            padding = 0, margin = 0,
            [1] = CenterContainer:new{
                dimen = Geom:new{ w = r.w - 4, h = r.h - 4 },
                [1] = inner_w,
            },
        }
        if badge_txt then
            local bsz = math.max(12, math.floor(r.w * 0.42))
            self._quick_trigger_badge = FrameContainer:new{
                width = bsz, height = bsz,
                bordersize = 1,
                color = Blitbuffer.COLOR_DARK_GRAY,
                background = accent_col,
                radius = math.max(2, math.floor(bsz / 2) - 1),
                padding = 0, margin = 0,
                [1] = CenterContainer:new{
                    dimen = Geom:new{ w = bsz - 2, h = bsz - 2 },
                    [1] = TextWidget:new{
                        text = badge_txt,
                        face = Font:getFace("infofont", 9),
                        bold = true,
                        fgcolor = badge_fg,
                    },
                },
            }
            self._quick_trigger_badge_sz = bsz
        else
            self._quick_trigger_badge = nil
            self._quick_trigger_badge_sz = 0
        end
        self._quick_trigger_cache_key = cache_key
    end
    self._quick_trigger_widget:paintTo(bb, r.x, r.y)
    if self._quick_trigger_badge then
        local bsz = self._quick_trigger_badge_sz
        self._quick_trigger_badge:paintTo(bb, r.x + r.w - bsz, r.y + r.h - bsz)
    end
end

-- Guarantee the corner quick-access pen icon is repainted and visible whenever toolbar closes
function Pencil:refreshQuickTrigger()
    if not self:isEnabled() or not (self.quick_trigger_enabled or self.finger_mode) or self._toolbar_widget then return end
    local r = self:getQuickTriggerRect()
    if Screen and Screen.bb then
        self:paintQuickTriggerIcon(Screen.bb)
        Screen:refreshUI(r.x, r.y, r.w, r.h)
    else
        UIManager:setDirty("all", function() return "ui", Geom:new{ x = r.x, y = r.y, w = r.w, h = r.h } end)
    end
end

-- Reset color picker tracking (called when pen moves too far)
function Pencil:resetColorPickerTracking()
    self.color_picker_start_x = nil
    self.color_picker_start_y = nil
    self.color_picker_start_time = nil
    self._hold_travel_px = 0
end

-- Trigger toolbar when pen has been held completely still within tolerance
function Pencil:checkColorPickerTrigger()
    if not self.experimental_color_picker then return end
    if not self.color_picker_start_time then return end
    if not self.pen_down then
        self:resetColorPickerTracking()
        return
    end
    local max_travel = math.max(16, Screen:scaleBySize(16))
    if (self._hold_travel_px or 0) > max_travel then
        self:resetColorPickerTracking()
        return
    end
    if self.color_picker_showing or self._toolbar_widget then
        self:resetColorPickerTracking()
        return
    end

    local elapsed_ms = time.to_ms(time.now() - self.color_picker_start_time)
    if elapsed_ms >= COLOR_PICKER_DELAY_MS then
        -- Abort any tiny dot/in-progress raw stroke so holding doesn't leave ink behind
        self.raw_stroke = nil
        self.current_stroke = nil
        self.pen_down = false
        self._hold_triggered = true
        self:resetColorPickerTracking()
        if self.view and Screen and Screen.bb then
            self.view:paintTo(Screen.bb, 0, 0)
        end
        self:showColorPicker(self.pen_x, self.pen_y)
    end
end

-- Schedule single clean check for hold-to-open toolbar
function Pencil:scheduleColorPickerCheck()
    if self.color_picker_check_pending then
        UIManager:unschedule(self.color_picker_check_pending)
        self.color_picker_check_pending = nil
    end

    local plugin = self
    local delay_s = (COLOR_PICKER_DELAY_MS + 15) / 1000
    self.color_picker_check_pending = UIManager:scheduleIn(delay_s, function()
        plugin.color_picker_check_pending = nil
        if plugin.pen_down and plugin.color_picker_start_time then
            plugin:checkColorPickerTrigger()
        end
    end)
end

-- Cancel color picker check
function Pencil:cancelColorPickerTimer()
    if self.color_picker_check_pending then
        UIManager:unschedule(self.color_picker_check_pending)
        self.color_picker_check_pending = nil
    end
    self:resetColorPickerTracking()
end

-- Color picker widget for selecting pen color (and optionally pen width).
-- When `widths` is provided, the widget shows two rows: colors on top,
-- widths below. The width row contains black bars whose vertical thickness
-- matches the actual stroke thickness in device pixels (what-you-see is
-- what-you-draw).
-- Legacy entry point: route directly to the modern toolbar/strip
function Pencil:showColorPicker(x, y)
    self:showToolbarPanel()
end

function Pencil:onDrawTouch(ges)
    if self._hold_triggered or (self._quick_trigger_open_time and time.to_ms(time.now() - self._quick_trigger_open_time) < 400) then
        return true
    end
    local gx = ges and ges.pos and ges.pos.x or nil
    local gy = ges and ges.pos and ges.pos.y or nil
    if self.quick_trigger_enabled and not self._toolbar_widget and gx and gy and self:isPointInQuickTrigger(gx, gy) then
        return true
    end
    if not self:isEnabled() or self:isOverlayActive(gx, gy) then return false end

    -- Check if this is a finger touch (not pen) - let gesture system handle it
    local is_pen, is_eraser_end, is_highlighter = self:isPenInput(ges)
    if not is_pen then
        return false
    end

    -- Check if raw input hook detected pen - if so, block gesture but don't duplicate
    -- This is the primary pen detection method (lowest latency)
    if self.pen_down then
        -- Raw input is handling drawing - just block the gesture
        self:cancelPendingRefresh()
        return true
    end

    -- Cancel any pending refresh - user is still writing
    self:cancelPendingRefresh()

    local effective_tool = self:getEffectiveTool(is_eraser_end, is_highlighter)

    -- For eraser, we handle in pan (need movement to erase)
    if effective_tool == TOOL_ERASER then
        return true  -- Block but don't start stroke
    end

    -- Native text-highlight tool (e.g. Android tablet / gesture path)
    if effective_tool == TOOL_ACCENT then
        self:startTextHighlight(ges.pos.x, ges.pos.y)
        return true
    end

    -- Fallback / Finger drawing: handle via gesture system
    local page = self:getCurrentPage()

    -- If side button is held for highlighting
    if self.side_button_down then
        self.side_button_used_for_highlight = true
    end

    -- Start new stroke immediately with first point
    local tool_settings = self.tool_settings[effective_tool] or self.tool_settings[TOOL_PEN]
    local stroke_style = (effective_tool == TOOL_PEN) and (self.current_pen_style or PenEngine.STYLE_FINELINER) or nil
    local draw_color = tool_settings.color
    if self.night_mode_true_colors then
        draw_color = Wash.resolveColor(tool_settings.color, tool_settings.color_name, Screen.night_mode)
    end
    local is_hl = (effective_tool == TOOL_HIGHLIGHTER or effective_tool == TOOL_ACCENT)
    self._live_wash = nil
    if is_hl then
        local hl_w = math.max(12, (tool_settings.width or 3) * 3)
        self._live_wash = Wash.beginLive(Screen:getWidth(), Screen:getHeight(), draw_color, hl_w)
    end

    self.current_stroke = {
        page = page,
        tool = effective_tool,
        pen_style = stroke_style,
        points = { { x = ges.pos.x, y = ges.pos.y } },
        width = tool_settings.width,
        color = tool_settings.color,
        draw_color = draw_color,
        draw_chromatic = PenEngine.isChromatic(draw_color),
        color_name = tool_settings.color_name,
        color_hex = tool_settings.color_hex,
        alpha = tool_settings.alpha,
        datetime = os.time(),
    }

    -- Draw first point to framebuffer with immediate refresh
    local width = is_hl and math.max(12, (tool_settings.width or 3) * 3) or tool_settings.width
    local half_w = math.floor(width / 2)
    if is_hl then
        if self._live_wash then
            Wash.addLivePoint(self._live_wash, Screen.bb, ges.pos.x, ges.pos.y)
        else
            Screen.bb:multiplyRectRGB(ges.pos.x - half_w, ges.pos.y - half_w, width, width, Wash.toHighlighterTint(draw_color))
        end
        Screen:refreshUI(ges.pos.x - half_w - 2, ges.pos.y - half_w - 2, width + 4, width + 4)
    else
        PenEngine.drawSegment(Screen.bb, ges.pos.x, ges.pos.y, ges.pos.x, ges.pos.y, width, draw_color, stroke_style, 1.0, self.current_stroke.draw_chromatic)
        Screen:refreshFast(ges.pos.x - half_w - 2, ges.pos.y - half_w - 2, width + 4, width + 4)
    end

    return true
end

-- Check if this is a stylus/pen event (or Android tablet drawing input)
-- Returns: is_pen (boolean), is_eraser_end (boolean), is_highlighter (boolean)
function Pencil:isPenInput(ges)
    if Device:isEmulator() then
        return true, false, false
    end

    -- 1. Linux / Kobo / Kindle native stylus slot (highest priority; keeps finger for page turns!)
    local Input = Device.input
    if Input and Input.pen_slot then
        local TOOL_TYPE_PEN = 1
        local TOOL_TYPE_ERASER = 2
        local TOOL_TYPE_HIGHLIGHTER = 3

        local pen_slot_data = Input:getMtSlot(Input.pen_slot)
        if pen_slot_data and pen_slot_data.id and pen_slot_data.id ~= -1 then
            if pen_slot_data.tool == TOOL_TYPE_PEN then
                return true, false, false
            elseif pen_slot_data.tool == TOOL_TYPE_ERASER then
                return true, true, false
            elseif pen_slot_data.tool == TOOL_TYPE_HIGHLIGHTER then
                return true, false, true
            end
        end
    end

    -- 2. Android tablet support:
    --    STRICT stylus-only check — finger touches (tool == 0 or nil) MUST NEVER draw!
    if Device.isAndroid and Device:isAndroid() then
        if ges and ges.tool == 4 then -- AMOTION_EVENT_TOOL_TYPE_ERASER
            return true, true, false
        elseif ges and ges.tool == 2 then -- AMOTION_EVENT_TOOL_TYPE_STYLUS
            return true, false, false
        end
        return false, false, false
    end

    return false, false, false
end

-- Get the effective tool (considers physical eraser end and side button)
function Pencil:getEffectiveTool(is_eraser_end, is_highlighter)
    -- Check both the tool type detection AND the BTN_TOOL_RUBBER state
    if self.eraser_tool_active or ((self.swap_eraser_and_highlighter and is_highlighter) or (not self.swap_eraser_and_highlighter and is_eraser_end)) then
        return TOOL_ERASER
    end

    -- Side button held = highlighter mode (for hold+drag highlighting)
    if self.side_button_down or ((self.swap_eraser_and_highlighter and is_eraser_end) or (not self.swap_eraser_and_highlighter and is_highlighter)) then
        return TOOL_ACCENT
    end

    return self.current_tool
end

-- Called on tap - create a dot or erase at point
function Pencil:onDrawTap(ges)
    if self._hold_triggered or (self._quick_trigger_open_time and time.to_ms(time.now() - self._quick_trigger_open_time) < 400) then
        return true
    end
    local gx = ges and ges.pos and ges.pos.x or nil
    local gy = ges and ges.pos and ges.pos.y or nil
    -- Quick-access corner pen icon works anytime (even if toolbar is closed)
    if self.quick_trigger_enabled and not self._toolbar_widget and gx and gy and self:isPointInQuickTrigger(gx, gy) then
        self._quick_trigger_open_time = time.now()
        self:showToolbarPanel()
        return true
    end
    if not self:isEnabled() or self:isOverlayActive(gx, gy) then return false end

    -- If raw input detected pen recently, block tap to prevent navigation
    -- Note: pen_down will be false by tap time, but we may have just drawn
    -- We should block taps if there's a current stroke or recent drawing
    if self.current_stroke then
        return true  -- Block tap while stroke in progress
    end

    -- Rotation badge hit-test: consume taps (pen or finger) over the camera
    -- badge of a stale-rotation annotation and open its saved image.
    if ges and ges.pos then
        local hit = self:findGroupBadgeAtPoint(ges.pos.x, ges.pos.y)
        if hit then
            logger.info("Pencil: badge tap hit group", hit.id,
                "at (", ges.pos.x, ",", ges.pos.y, ")")
            self:showGroupImagePreview(hit)
            return true
        end
    end

    -- Check if finger tap - let gesture system handle it
    local is_pen, is_eraser_end, is_highlighter = self:isPenInput(ges)
    if not is_pen then
        return false
    end

    local page = self:getCurrentPage()
    local effective_tool = self:getEffectiveTool(is_eraser_end, is_highlighter)
    logger.dbg("Pencil: onDrawTap - effective_tool =", effective_tool)

    -- Log to debug file for analysis
    self:writeDebugLog(string.format("=== TAP at (%d, %d) ===", ges.pos.x, ges.pos.y))
    self:writeDebugLog(string.format("  is_eraser_end=%s eraser_tool_active=%s effective_tool=%s",
        tostring(is_eraser_end), tostring(self.eraser_tool_active), effective_tool))

    if effective_tool == TOOL_ERASER then
        -- Eraser: delete strokes near tap point
        logger.info("Pencil: eraser tap at", ges.pos.x, ges.pos.y, "page =", page)
        local erased = self:eraseAtPoint(ges.pos.x, ges.pos.y, page)
        if erased then
            logger.info("Pencil: erased", #erased, "strokes")
            table.insert(self.undo_stack, { type = "delete", strokes = erased })
            self:saveStrokes()
            UIManager:setDirty(self.view, "ui")
        else
            logger.info("Pencil: eraser tap found no strokes to erase")
        end
        return true
    end

    -- Pen or Highlighter: create a dot
    local tool_settings = self.tool_settings[effective_tool] or self.tool_settings[TOOL_PEN]
    local stroke = {
        page = page,
        tool = effective_tool,
        pen_style = (effective_tool == TOOL_PEN) and (self.current_pen_style or PenEngine.STYLE_FINELINER) or nil,
        points = { { x = ges.pos.x, y = ges.pos.y } },
        width = tool_settings.width,
        color = tool_settings.color,
        color_name = tool_settings.color_name,
        color_hex = tool_settings.color_hex,
        alpha = tool_settings.alpha,
        datetime = os.time(),
    }
    if self.smart_epub_reflow and self.ui and (self.ui.rolling or self.ui.paging) then
        local prev_s = self.strokes and self.strokes[#self.strokes] or nil
        stroke.anchor = ReflowAnchor.capture(self.ui, stroke, prev_s)
    end

    table.insert(self.strokes, stroke)
    self:indexStroke(#self.strokes, page)
    self:saveStrokes()

    -- Add to undo stack
    table.insert(self.undo_stack, { type = "add", stroke_idx = #self.strokes })

    -- Draw directly to screen buffer
    self:renderStroke(Screen.bb, stroke)

    -- Direct framebuffer refresh for instant feedback
    local w = stroke.width
    Screen:refreshFast(ges.pos.x - w, ges.pos.y - w, w * 2, w * 2)

    return true
end

-- Called during pan - continues stroke started by onDrawTouch
-- NOTE: For pen/highlighter, raw input hook handles drawing directly for lowest latency
-- This handler blocks gestures and handles eraser mode
function Pencil:onDrawPan(ges)
    local gx = ges and ges.pos and ges.pos.x or nil
    local gy = ges and ges.pos and ges.pos.y or nil
    if not self:isEnabled() or self:isOverlayActive(gx, gy) then return false end

    -- Check if raw input hook detected pen - if so, block gesture
    -- Raw input handles all drawing; this just needs to block swipe/pan gestures
    if self.pen_down then
        return true  -- Block pan gesture, raw input is drawing
    end

    -- Fallback: check pen input via gesture system's slot data
    local is_pen, is_eraser_end, is_highlighter = self:isPenInput(ges)
    if not is_pen then return false end

    local page = self:getCurrentPage()
    local effective_tool = self:getEffectiveTool(is_eraser_end, is_highlighter)

    -- If side button is held and we're drawing, mark it as used for highlighting
    if self.side_button_down and effective_tool == TOOL_ACCENT then
        self.side_button_used_for_highlight = true
    end

    -- Native text-highlight drag (e.g. Android tablet / gesture path)
    if effective_tool == TOOL_ACCENT or self.highlighting then
        if not self.highlighting then
            self:startTextHighlight(ges.pos.x, ges.pos.y)
        else
            self:extendTextHighlight(ges.pos.x, ges.pos.y)
        end
        return true
    end

    -- Eraser mode: erase along path (smooth partial refresh + eraser ring on Android too!)
    if effective_tool == TOOL_ERASER then
        if not self.eraser_deleted then
            self.eraser_deleted = {}
        end

        local deleted, dirty_bbox = self:eraseAtPoint(ges.pos.x, ges.pos.y, page, true)
        if deleted then
            for _, stroke in ipairs(deleted) do
                table.insert(self.eraser_deleted, stroke)
            end
            if self.eraser_ring_state then
                EraserRing.discard(self.eraser_ring_state)
            end
            self.view:paintTo(Screen.bb, 0, 0)
            self:refreshErasedRegion(dirty_bbox)
            if self.eraser_ring_enabled and self.eraser_ring_state then
                EraserRing.moveTo(self.eraser_ring_state, ges.pos.x, ges.pos.y, self.tool_settings[TOOL_ERASER].width, true)
            end
        elseif self.eraser_ring_enabled and self.eraser_ring_state then
            EraserRing.moveTo(self.eraser_ring_state, ges.pos.x, ges.pos.y, self.tool_settings[TOOL_ERASER].width, false)
        end
        return true
    end

    -- Fallback: handle via gesture system if raw input not working
    local tool_settings = self.tool_settings[effective_tool] or self.tool_settings[TOOL_PEN]

    -- Stroke should already exist from onDrawTouch, but handle fallback cases
    local is_highlighter = (effective_tool == TOOL_HIGHLIGHTER or effective_tool == TOOL_ACCENT)
    if not self.current_stroke or self.current_stroke.page ~= page or self.current_stroke.tool ~= effective_tool then
        -- Fallback: create stroke if touch event was missed or context changed
        logger.dbg("Pencil: onDrawPan creating fallback stroke")
        local draw_color = tool_settings.color
        if self.night_mode_true_colors then
            draw_color = Wash.resolveColor(tool_settings.color, tool_settings.color_name, Screen.night_mode)
        end
        self._live_wash = nil
        if is_highlighter then
            local hl_w = math.max(12, (tool_settings.width or 3) * 3)
            self._live_wash = Wash.beginLive(Screen:getWidth(), Screen:getHeight(), draw_color, hl_w)
        end

        self.current_stroke = {
            page = page,
            tool = effective_tool,
            pen_style = (effective_tool == TOOL_PEN) and (self.current_pen_style or PenEngine.STYLE_FINELINER) or nil,
            points = {},
            width = tool_settings.width,
            color = tool_settings.color,
            draw_color = draw_color,
            draw_chromatic = PenEngine.isChromatic(draw_color),
            color_name = tool_settings.color_name,
            color_hex = tool_settings.color_hex,
            alpha = tool_settings.alpha,
            datetime = os.time(),
        }
        -- Use start_pos if available for the first point
        if ges.start_pos then
            table.insert(self.current_stroke.points, { x = ges.start_pos.x, y = ges.start_pos.y })
        end
    end

    -- Add current point to stroke (freeze if hold-to-straighten already snapped the shape!)
    if self._stroke_straightened then return true end
    local point = { x = ges.pos.x, y = ges.pos.y }
    table.insert(self.current_stroke.points, point)

    -- Draw the new segment to framebuffer
    local n = #self.current_stroke.points
    local width = self.current_stroke.width
    if is_highlighter then
        width = math.max(12, width * 3)
    end
    local color = self.current_stroke.draw_color or self.current_stroke.color

    if n >= 2 then
        local p1 = self.current_stroke.points[n - 1]
        local p2 = self.current_stroke.points[n]

        if is_highlighter then
            if self._live_wash then
                Wash.addLiveSegment(self._live_wash, Screen.bb, p1.x, p1.y, p2.x, p2.y)
            else
                self:drawHighlighterSegment(Screen.bb, p1.x, p1.y, p2.x, p2.y, width, Wash.toHighlighterTint(color))
            end
        else
            local style = self.current_stroke.pen_style or self.current_pen_style or PenEngine.STYLE_FINELINER
            PenEngine.drawSegment(Screen.bb, p1.x, p1.y, p2.x, p2.y, width, color, style, 1.0, self.current_stroke.draw_chromatic)
        end
        local pad = math.max(6, width + 4)
        local bx = math.min(p1.x, p2.x) - pad
        local by = math.min(p1.y, p2.y) - pad
        local bw = math.abs(p2.x - p1.x) + pad * 2
        local bh = math.abs(p2.y - p1.y) + pad * 2
        if is_highlighter then
            Screen:refreshUI(bx, by, bw, bh)
        else
            Screen:refreshFast(bx, by, bw, bh)
        end
    elseif n == 1 then
        local p = self.current_stroke.points[1]
        local half_w = math.floor(width / 2)
        if is_highlighter then
            Screen.bb:multiplyRectRGB(p.x - half_w, p.y - half_w, width, width, Wash.toHighlighterTint(color))
            Screen:refreshUI(p.x - half_w - 2, p.y - half_w - 2, width + 4, width + 4)
        else
            Screen.bb:paintRectRGB32(p.x - half_w, p.y - half_w, width, width, color)
            Screen:refreshFast(p.x - half_w - 2, p.y - half_w - 2, width + 4, width + 4)
        end
    end

    -- Hold-to-straighten on gesture/Android path too (snaps lines, squares, rectangles, circles, triangles!)
    if self.hold_to_straighten and not self._stroke_straightened and n >= 4 then
        local sx, sy = self._straighten_x, self._straighten_y
        if not sx or math.abs(ges.pos.x - sx) > 8 or math.abs(ges.pos.y - sy) > 8 then
            self._straighten_x = ges.pos.x
            self._straighten_y = ges.pos.y
            self._straighten_last_move_time = time.now()
            if not self._straighten_timer then
                self:scheduleStraightenCheck(0.40)
            end
        end
    end

    return true
end

-- Called when pan ends - finalize stroke
-- NOTE: For pen/highlighter, raw input hook may have already finalized the stroke
function Pencil:onDrawPanRelease(ges)
    local gx = ges and ges.pos and ges.pos.x or nil
    local gy = ges and ges.pos and ges.pos.y or nil
    if not self:isEnabled() or self:isOverlayActive(gx, gy) then return false end

    -- Let finger releases be handled by gesture system
    local is_pen, is_eraser_end, is_highlighter = self:isPenInput(ges)
    if not is_pen then
        return false
    end

    local effective_tool = self:getEffectiveTool(is_eraser_end, is_highlighter)

    -- Log pan end to debug file
    self:writeDebugLog(string.format("=== PAN END at (%d, %d) ===", ges.pos.x, ges.pos.y))
    self:writeDebugLog(string.format("  is_eraser_end=%s eraser_tool_active=%s effective_tool=%s",
        tostring(is_eraser_end), tostring(self.eraser_tool_active), effective_tool))

    -- Native text-highlight release (Android / gesture path)
    if effective_tool == TOOL_ACCENT or self.highlighting then
        self:finishTextHighlight()
        return true
    end

    -- Handle eraser pan release (raw input doesn't handle eraser)
    if effective_tool == TOOL_ERASER then
        if self.eraser_ring_state then
            EraserRing.hide(self.eraser_ring_state, true)
        end
        if self.eraser_deleted and #self.eraser_deleted > 0 then
            -- Add deleted strokes to undo stack
            table.insert(self.undo_stack, { type = "delete", strokes = self.eraser_deleted })
            self:rebuildAnnotationGroups()
            self:saveStrokes()
        end
        -- Always refresh screen after erasing to clear any visual artifacts
        UIManager:setDirty(self.view, "partial")
        self.eraser_deleted = nil
        return true
    end

    self:cancelStraightenTimer()
    local was_straightened = self._stroke_straightened
    self._stroke_straightened = false

    -- For pen/highlighter: raw input hook already finalized the stroke
    -- Just consume the event and ensure delayed refresh is scheduled
    if not self.current_stroke then
        -- Raw input already handled it, just schedule refresh if not already pending
        self:scheduleDelayedRefresh()
        return true
    end

    -- Fallback: finalize stroke via gesture system
    if #self.current_stroke.points >= 1 then
        if not was_straightened then
            self:applyAutoStraightLine(self.current_stroke)
        end
        if self.smart_epub_reflow and self.ui and (self.ui.rolling or self.ui.paging) then
            local prev_s = self.strokes and self.strokes[#self.strokes] or nil
            self.current_stroke.anchor = ReflowAnchor.capture(self.ui, self.current_stroke, prev_s)
        end
        -- Finalize the stroke
        table.insert(self.strokes, self.current_stroke)
        self:indexStroke(#self.strokes, self.current_stroke.page)
        self:saveStrokes()

        -- Add to undo stack
        table.insert(self.undo_stack, { type = "add", stroke_idx = #self.strokes })
        self:assignStrokeToGroup(#self.strokes)

        logger.dbg("Pencil: stroke completed with", #self.current_stroke.points, "points")
    end

    if self._live_wash then
        self._live_wash = Wash.endLive(self._live_wash)
    end
    self.current_stroke = nil

    -- Repaint & refresh UI (view:paintTo already invokes Pencil:paintTo — no double paint!)
    if self.view and Screen and Screen.bb then
        self.view:paintTo(Screen.bb, 0, 0)
        Screen:refreshUI(0, 0, Screen:getWidth(), Screen:getHeight())
    else
        self:scheduleDelayedRefresh("ui")
    end

    return true
end

-- Get current page number (stable reference for both paged and rolling modes)
function Pencil:getCurrentPage()
    if self.ui.paging then
        return self.view.state.page
    else
        -- For rolling/EPUB documents, convert XPointer to stable page number
        local xp = self.ui.document:getXPointer()
        if xp and self.ui.document.getPageFromXPointer then
            return self.ui.document:getPageFromXPointer(xp)
        end
        -- Fallback to XPointer if conversion not available
        return xp
    end
end

-- Index a stroke by page for quick lookup
function Pencil:indexStroke(stroke_idx, page)
    if not self.page_strokes[page] then
        self.page_strokes[page] = {}
    end
    table.insert(self.page_strokes[page], stroke_idx)
end

-- Get an XPointer for a screen-space position on the current rolling-mode
-- page. Used to remember WHERE an annotation lives (so it can be re-resolved
-- to a post-rotation page) rather than just the top of the page it was
-- drawn on. Returns nil for paging docs or when the API is unavailable.
function Pencil:getXPointerAtBboxCenter(bbox)
    if not bbox then return nil end
    if not self.ui.rolling then return nil end
    if not self.ui.document or not self.ui.document.getTextFromPositions then
        return nil
    end
    local cx = math.floor((bbox.x0 + bbox.x1) / 2)
    local cy = math.floor((bbox.y0 + bbox.y1) / 2)
    local ok, range = pcall(self.ui.document.getTextFromPositions,
        self.ui.document, { x = cx, y = cy }, { x = cx, y = cy }, true)
    if ok and range and range.pos0 then
        return range.pos0
    end
    -- Fallback: nearest-line xpointer via the current scroll top.
    if self.ui.document.getXPointer then
        local ok2, xp = pcall(self.ui.document.getXPointer, self.ui.document)
        if ok2 and xp then return xp end
    end
    return nil
end

-- Get a hash of layout-affecting settings to detect reflows in EPUB documents,
-- and viewport pans/zooms in PDF documents.
function Pencil:getLayoutHash()
    if not self.ui then return nil end
    local hash = ""
    
    -- EPUB settings
    if self.ui.doc_settings then
        local ds = self.ui.doc_settings
        hash = hash .. tostring(ds:readSetting("font_size")) .. "|" ..
               tostring(ds:readSetting("font_family")) .. "|" ..
               tostring(ds:readSetting("line_space_percent")) .. "|" ..
               tostring(ds:readSetting("page_margin_left")) .. "|"
    end
    
    -- PDF Viewport (Panning/Zooming)
    if self.ui.paging and self.ui.view and self.ui.view.screenToPageTransform then
        local sw, sh = Screen:getWidth(), Screen:getHeight()
        local ok1, p1 = pcall(self.ui.view.screenToPageTransform, self.ui.view, {x=0, y=0})
        local ok2, p2 = pcall(self.ui.view.screenToPageTransform, self.ui.view, {x=sw, y=sh})
        if ok1 and p1 and ok2 and p2 then
            hash = hash .. "vp:" .. math.floor(p1.x) .. "," .. math.floor(p1.y) .. "|" .. math.floor(p2.x) .. "," .. math.floor(p2.y)
        end
    end
    
    return hash
end

-- Resolve a group's page number in the current layout. For paging docs (PDF)
-- the saved group.page is stable. For rolling docs (EPUB) page numbers shift
-- with rotation / font / spacing changes, so re-derive from the saved
-- XPointer if we have one. Falls back to the original page number when no
-- XPointer was stored (older groups created before this code shipped).
function Pencil:getGroupCurrentPage(group)
    if not group then return nil end
    if self.ui.rolling and group.xpointer
            and self.ui.document and self.ui.document.getPageFromXPointer then
        local ok, pn = pcall(self.ui.document.getPageFromXPointer,
            self.ui.document, group.xpointer)
        if ok and pn then return pn end
    end
    return group.page
end

-- Lazily store / upgrade an XPointer for rolling-doc groups on the current
-- page. Two paths:
--   1. Legacy group with no xpointer: drop in the page-top xpointer so at
--      least same-rotation matching keeps working.
--   2. Group whose xpointer was stored at page-top (old buggy code) or for
--      any reason isn't marked precise: when we're on the same page AND in
--      the rotation the annotation was captured at, the bbox coords are
--      valid on the current screen, so we can resolve a precise per-bbox
--      xpointer. Mark xpointer_v2 to avoid repeated work.
function Pencil:backfillGroupXPointers()
    if not self.ui.rolling then return end
    if not self.ui.document or not self.ui.document.getXPointer
            or not self.ui.document.getPageFromXPointer then
        return
    end
    local cur_page = self:getCurrentPage()
    local cur_rot = Screen:getRotationMode()
    local cur_hash = self:getLayoutHash()
    local cur_xp_top = nil
    for _, group in ipairs(self.annotation_groups or {}) do
        if group.page == cur_page then
            local upgraded = false
            if not group.xpointer_v2 and group.bbox
                    and (group.image_rotation == nil
                            or group.image_rotation == cur_rot)
                    and (group.layout_hash == nil
                            or group.layout_hash == cur_hash) then
                local precise = self:getXPointerAtBboxCenter(group.bbox)
                if precise then
                    group.xpointer = precise
                    group.xpointer_v2 = true
                    group.layout_hash = cur_hash
                    self.image_data_dirty = true
                    upgraded = true
                end
            end
            if not upgraded and not group.xpointer then
                cur_xp_top = cur_xp_top or self.ui.document:getXPointer()
                if cur_xp_top then
                    group.xpointer = cur_xp_top
                    group.layout_hash = cur_hash
                    self.image_data_dirty = true
                end
            end
        end
    end
end

-- Assign a newly-added stroke to an annotation group (or create a new one).
-- Called after a stroke is finalized and inserted into self.strokes.
-- @param stroke_idx number  index of the stroke in self.strokes
-- @param skip_bookmark boolean  if true, skip bookmark sync (used during bootstrap)
function Pencil:assignStrokeToGroup(stroke_idx, skip_bookmark)
    local stroke = self.strokes[stroke_idx]
    if not stroke then return end

    local bbox = PencilGeometry.computeStrokeBbox(stroke)
    if not bbox then return end

    local stroke_time = stroke.datetime or 0
    local best_group = nil

    for _, group in ipairs(self.annotation_groups) do
        if group.page == stroke.page then
            local time_diff = math.abs(stroke_time - (group.datetime_last or group.datetime or 0))
            if time_diff <= GROUP_TIME_THRESHOLD_S then
                local dist = PencilGeometry.bboxDistance(bbox, group.bbox)
                if dist <= GROUP_SPATIAL_THRESHOLD then
                    best_group = group
                    break
                end
            end
        end
    end

    if best_group then
        -- Merge into existing group
        table.insert(best_group.stroke_indices, stroke_idx)
        best_group.bbox = PencilGeometry.bboxUnion(best_group.bbox, bbox)
        best_group.datetime_last = math.max(best_group.datetime_last or 0, stroke_time)
        -- Update tool to majority
        local pen_count, hl_count = 0, 0
        for _, si in ipairs(best_group.stroke_indices) do
            local s = self.strokes[si]
            if s then
                if s.tool == TOOL_HIGHLIGHTER then hl_count = hl_count + 1
                else pen_count = pen_count + 1 end
            end
        end
        best_group.tool = hl_count > pen_count and TOOL_HIGHLIGHTER or TOOL_PEN
        if not skip_bookmark then
            self:markGroupDirty(best_group)
            -- A merged stroke invalidates the previously captured image (bbox
            -- grew); re-schedule the deferred capture.
            self:removeGroupImage(best_group)
            self:scheduleGroupImageCapture(best_group)
        end
    else
        -- Create new group
        local group = {
            id = "pencil_" .. os.date("%Y%m%d%H%M%S") .. "_" .. stroke_idx,
            page = stroke.page,
            stroke_indices = { stroke_idx },
            bbox = bbox,
            datetime = stroke_time,
            datetime_last = stroke_time,
            tool = (stroke.tool == TOOL_HIGHLIGHTER) and TOOL_HIGHLIGHTER or TOOL_PEN,
        }
        -- For rolling/EPUB docs, capture an XPointer AT THE ANNOTATION'S
        -- POSITION (bbox center) so we can re-resolve which page the
        -- annotation falls on after rotation / font change. CRITICAL: only
        -- valid when we're actually viewing the page this stroke was drawn
        -- on, because getTextFromPositions reads from the currently
        -- rendered page. During a full rebuild (after erase / undo) we
        -- process strokes from every page; for off-current-page strokes
        -- we skip the xpointer and let getGroupCurrentPage fall back to
        -- the saved group.page number. Backfill upgrades them later.
        if stroke.page == self:getCurrentPage() then
            local annot_xp = self:getXPointerAtBboxCenter(bbox)
            if annot_xp then
                group.xpointer = annot_xp
                group.xpointer_v2 = true
            end
            group.layout_hash = self:getLayoutHash()
        end
        table.insert(self.annotation_groups, group)
        if not skip_bookmark then
            self:markGroupDirty(group)
            self:scheduleGroupImageCapture(group)
        end
    end
end

-- Mark a group as needing a bookmark sync on the next deferred-work flush.
-- Keeps the heavy getPageXPointer / annotation insertion off the writing path.
function Pencil:markGroupDirty(group)
    if not self.experimental_bookmark_sync then return end
    self.dirty_groups = self.dirty_groups or {}
    self.dirty_groups[group.id] = group
end

-- Rebuild all annotation groups from scratch by re-running the grouping algorithm
-- on all existing strokes sorted by datetime. Called after erase/undo operations.
function Pencil:rebuildAnnotationGroups()
    local ok, err = pcall(function()
        -- Remove all existing bookmarks for pencil groups, and cancel any
        -- pending image captures (group ids will change).
        for _, group in ipairs(self.annotation_groups) do
            self:removeGroupBookmark(group)
            self:cancelGroupImageCapture(group.id)
        end

        self.annotation_groups = {}

        -- Build list of {index, datetime} sorted by datetime
        local sorted = {}
        for i, stroke in ipairs(self.strokes) do
            table.insert(sorted, { idx = i, dt = stroke.datetime or 0 })
        end
        table.sort(sorted, function(a, b) return a.dt < b.dt end)

        -- Re-assign each stroke
        for _, entry in ipairs(sorted) do
            self:assignStrokeToGroup(entry.idx)
        end
    end)
    if not ok then
        logger.warn("Pencil: rebuildAnnotationGroups failed:", err)
        self.annotation_groups = self.annotation_groups or {}
    end
    -- Any JPEGs whose stem no longer matches a current group.id are now stale.
    self:purgeOrphanImages()
end

-- Get page number for bookmark display (always numeric).
function Pencil:getPageNumber(page_ref)
    if type(page_ref) == "number" then
        return page_ref
    end
    -- For XPointer (rolling docs), try to convert
    if self.ui.document and self.ui.document.getPageFromXPointer then
        local pn = self.ui.document:getPageFromXPointer(page_ref)
        if pn then return pn end
    end
    return 0
end

-- Get the bookmark page reference for a group.
-- For paging mode (PDF), this is the page number.
-- For rolling mode (EPUB), this must be an XPointer.
function Pencil:getBookmarkPageRef(group_page)
    if self.ui.rolling and self.ui.document and self.ui.document.getPageXPointer then
        -- group.page is a number (from getCurrentPage), convert back to XPointer
        return self.ui.document:getPageXPointer(group_page)
    end
    return group_page
end

-- Sync a group's bookmark into KOReader's annotation system.
function Pencil:syncGroupBookmark(group)
    if not self.experimental_bookmark_sync then return end
    if not self.ui or not self.ui.annotation then
        logger.dbg("Pencil: annotation module not available, skipping bookmark sync")
        return
    end
    if not self.ui.annotation.annotations then
        logger.dbg("Pencil: annotations not loaded yet, skipping bookmark sync")
        return
    end

    local ok, err = pcall(function()
        -- Remove existing bookmark for this group first
        self:removeGroupBookmark(group)

        local pageno = self:getPageNumber(group.page)
        local bookmark_page = self:getBookmarkPageRef(group.page)
        local chapter = ""
        if self.ui.toc and self.ui.toc.getTocTitleByPage then
            chapter = self.ui.toc:getTocTitleByPage(bookmark_page) or ""
        end

        local datetime = group.id  -- use group id as unique datetime key
        group.bookmark_datetime = datetime

        local item = {
            page = bookmark_page,
            datetime = datetime,
            text = string.format("Pencil annotation on page %d", pageno),
            chapter = chapter,
        }

        if self.ui.annotation.addItem then
            self.ui.annotation:addItem(item)
            logger.dbg("Pencil: synced bookmark for group", group.id, "on page", pageno)
        else
            logger.warn("Pencil: annotation.addItem not available")
        end
    end)
    if not ok then
        logger.warn("Pencil: bookmark sync failed:", err)
    end
end

-- Remove a group's bookmark from KOReader's annotation system.
function Pencil:removeGroupBookmark(group)
    if not self.experimental_bookmark_sync then return end
    if not self.ui or not self.ui.annotation then return end
    if not group.bookmark_datetime then return end

    local ok, err = pcall(function()
        local annotations = self.ui.annotation.annotations
        if not annotations then return end

        for i, ann in ipairs(annotations) do
            if ann.datetime == group.bookmark_datetime then
                table.remove(annotations, i)
                logger.dbg("Pencil: removed bookmark for group", group.id)
                return
            end
        end
    end)
    if not ok then
        logger.warn("Pencil: bookmark removal failed:", err)
    end
end

-- Remove ALL pencil bookmarks from KOReader's annotation system.
-- Used before re-syncing to avoid duplicates.
-- Note: always runs regardless of feature flag, so disabling cleans up.
function Pencil:removeAllPencilBookmarks()
    if not self.ui or not self.ui.annotation then return end
    local annotations = self.ui.annotation.annotations
    if not annotations then return end

    -- Remove in reverse order to maintain indices
    for i = #annotations, 1, -1 do
        if annotations[i].datetime and annotations[i].datetime:match("^pencil_") then
            table.remove(annotations, i)
        end
    end
end

-- Sync all annotation groups to bookmarks (used after load/rebuild).
function Pencil:syncAllBookmarks()
    if not self.experimental_bookmark_sync then return end

    -- Clean slate: remove all pencil bookmarks first to avoid duplicates
    self:removeAllPencilBookmarks()

    for _, group in ipairs(self.annotation_groups) do
        self:syncGroupBookmark(group)
    end
    logger.info("Pencil: synced", #self.annotation_groups, "annotation group bookmarks")
end

------------------------------------------------------------------------------
-- Annotation image capture & preview (issue #51)
------------------------------------------------------------------------------

-- Directory holding per-group preview JPEGs for this document.
function Pencil:getImagesDir()
    if not self.ui or not self.ui.doc_settings then return nil end
    local sidecar_dir = self.ui.doc_settings.doc_sidecar_dir
    if not sidecar_dir then return nil end
    return sidecar_dir .. "/pencil_images"
end

function Pencil:ensureImagesDir()
    local dir = self:getImagesDir()
    if not dir then return nil end
    local ok, err = lfs.mkdir(dir)
    if not ok and err ~= "File exists" then
        logger.warn("Pencil: failed to create images dir:", err)
        return nil
    end
    return dir
end

function Pencil:getGroupImagePath(group)
    local dir = self:getImagesDir()
    if not dir or not group or not group.image_path then return nil end
    return dir .. "/" .. group.image_path
end

-- Render the captured-page-context image for a group into a Blitbuffer and
-- write it as a JPEG. Returns true on success.
function Pencil:captureGroupImage(group)
    if not group or not group.bbox then return false end
    if not self.view or not self.view.paintTo then return false end

    local dir = self:ensureImagesDir()
    if not dir then return false end

    -- Only capture if the group's page matches the current pagination;
    -- otherwise ReaderView would render the wrong content. For rolling docs
    -- this uses the group's XPointer (rotation-stable) when available.
    local gpage = self:getGroupCurrentPage(group)
    if gpage ~= self:getCurrentPage() then
        logger.dbg("Pencil: captureGroupImage: page mismatch (group=", tostring(gpage),
            " current=", tostring(self:getCurrentPage()), "), deferring")
        return false
    end

    -- Capture a full-screen-width strip vertically bounded by the bbox + a
    -- small margin. This gives the user enough context (full line of text)
    -- when they preview the annotation from the bookmark list or rotation
    -- badge, instead of a tight crop that just shows the strokes.
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    local rect = PencilGeometry.captureStripRect(
        group.bbox, sw, sh, IMAGE_CAPTURE_V_MARGIN_PX, IMAGE_MIN_HEIGHT_PX)
    local w = math.floor(rect.x1 - rect.x0)
    local h = math.floor(rect.y1 - rect.y0)
    if w < 8 or h < 8 then return false end

    -- Allocate offscreen buffer of the same type as Screen.bb so paintTo writes
    -- pixels in the format ReaderView expects.
    local bb_type = Screen.bb:getType()
    local ok_bb, off_bb = pcall(Blitbuffer.new, w, h, bb_type)
    if not ok_bb or not off_bb then
        logger.warn("Pencil: failed to allocate offscreen buffer for capture")
        return false
    end

    -- Paint the page (and other plugins / highlights / dogear etc.) into the
    -- offscreen buffer. The (-x, -y) offset places the captured page region
    -- at (0, 0) inside off_bb; Blitbuffer paints clip to buffer bounds.
    local x0, y0 = math.floor(rect.x0), math.floor(rect.y0)
    self._capturing = true
    local ok_paint, paint_err = pcall(self.view.paintTo, self.view, off_bb, -x0, -y0)
    self._capturing = false
    if not ok_paint then
        logger.warn("Pencil: ReaderView paint to offscreen failed:", paint_err)
        if off_bb.free then off_bb:free() end
        return false
    end

    -- Render this group's strokes over the painted page background.
    for _, idx in ipairs(group.stroke_indices or {}) do
        local stroke = self.strokes[idx]
        if stroke then
            self:renderStrokeOffset(off_bb, stroke, -x0, -y0)
        end
    end

    -- Downscale if longer side exceeds IMAGE_MAX_DIM (storage / encode budget).
    local final_bb = off_bb
    local longer = math.max(w, h)
    if longer > IMAGE_MAX_DIM and off_bb.scale then
        local scale = IMAGE_MAX_DIM / longer
        local sw_new = math.max(1, math.floor(w * scale))
        local sh_new = math.max(1, math.floor(h * scale))
        local ok_scale, scaled = pcall(off_bb.scale, off_bb, sw_new, sh_new)
        if ok_scale and scaled then
            final_bb = scaled
        end
    end

    -- Encode + write.
    local filename = group.id .. ".jpg"
    local fullpath = dir .. "/" .. filename
    local ok_write, write_err = pcall(final_bb.writeJPG, final_bb, fullpath, IMAGE_JPEG_QUALITY)

    -- Free buffers we own (final_bb might be the same object as off_bb after
    -- skipping the downscale path).
    if final_bb ~= off_bb and final_bb.free then final_bb:free() end
    if off_bb.free then off_bb:free() end

    if not ok_write then
        logger.warn("Pencil: failed to write JPEG:", write_err)
        return false
    end

    group.image_path = filename
    group.image_rotation = Screen:getRotationMode()
    self.image_data_dirty = true
    logger.info("Pencil: captured image for group", group.id, "rotation", group.image_rotation, "->", fullpath)
    return true
end

-- Variant of renderStroke that translates points by (dx, dy) before drawing.
-- Used during capture to render a group's strokes onto an offscreen buffer
-- whose origin corresponds to the bbox top-left.
function Pencil:renderStrokeOffset(bb, stroke, dx, dy)
    if not stroke or not stroke.points or #stroke.points < 1 then return end

    local tool = stroke.tool or TOOL_PEN
    local width = stroke.width or self.tool_settings[tool].width or 3
    local color = stroke.color or self.tool_settings[tool].color or Blitbuffer.COLOR_BLACK

    if Screen.night_mode and stroke.color_name ~= "Black" and stroke.color_name ~= "Gray" then
        color = color:invert()
    end

    local is_highlighter = (tool == TOOL_HIGHLIGHTER or tool == TOOL_ACCENT)
    if is_highlighter then
        -- Keep the selected color, only widen the stroke for highlighter mode
        width = width * 6
    end

    if #stroke.points == 1 then
        local p = stroke.points[1]
        local half_w = math.floor(width / 2)
        if is_highlighter then
            bb:multiplyRectRGB(p.x + dx - half_w, p.y + dy - half_w, width, width, color)
        else
            bb:paintRectRGB32(p.x + dx - half_w, p.y + dy - half_w, width, width, color)
        end
    else
        for i = 2, #stroke.points do
            local p1 = stroke.points[i - 1]
            local p2 = stroke.points[i]
            if is_highlighter then
                self:drawHighlighterSegment(bb, p1.x + dx, p1.y + dy, p2.x + dx, p2.y + dy, width, color)
            else
                self:drawLineSegment(bb, p1.x + dx, p1.y + dy, p2.x + dx, p2.y + dy, width, color)
            end
        end
    end
end

-- Schedule a deferred capture for the group. If a capture is already pending
-- for this group id, cancel and re-arm so we only capture once after the
-- grouping window has settled.
-- delay (optional): seconds before firing. Defaults to IMAGE_CAPTURE_DEBOUNCE_S
-- so we wait past the GROUP_TIME_THRESHOLD_S merge window before capturing a
-- fresh stroke. Backfill uses a shorter delay since no merges are pending.
function Pencil:scheduleGroupImageCapture(group, delay)
    if not group or not group.id then return end
    -- Smart EPUB reflow moves & scales strokes live; margin badge screenshots are not needed.
    if self.smart_epub_reflow and self.ui and self.ui.rolling then return end
    self.pending_image_captures = self.pending_image_captures or {}

    self:cancelGroupImageCapture(group.id)

    local cb = function()
        self.pending_image_captures[group.id] = nil
        -- The group might have been deleted by the eraser by now.
        local current = nil
        for _, g in ipairs(self.annotation_groups) do
            if g.id == group.id then current = g; break end
        end
        if not current then return end
        local ok, err = pcall(self.captureGroupImage, self, current)
        if not ok then
            logger.warn("Pencil: captureGroupImage error:", err)
        end
        if self.image_data_dirty then
            self.image_data_dirty = false
            self:saveStrokes()
        end
    end

    self.pending_image_captures[group.id] = cb
    local d = delay or IMAGE_CAPTURE_DEBOUNCE_S
    UIManager:scheduleIn(d, cb)
    logger.dbg("Pencil: scheduled image capture for group", group.id, "in", d, "seconds")
end

function Pencil:cancelGroupImageCapture(group_id)
    if not self.pending_image_captures then return end
    local cb = self.pending_image_captures[group_id]
    if cb then
        UIManager:unschedule(cb)
        self.pending_image_captures[group_id] = nil
    end
end

-- Run all pending captures synchronously and clear the queue. Called on
-- document close / suspend so we don't lose freshly drawn annotations.
function Pencil:flushPendingCaptures()
    if not self.pending_image_captures then return end
    local pending = self.pending_image_captures
    self.pending_image_captures = {}
    for _, cb in pairs(pending) do
        UIManager:unschedule(cb)
        local ok, err = pcall(cb)
        if not ok then
            logger.warn("Pencil: flushPendingCaptures error:", err)
        end
    end
end

function Pencil:removeGroupImage(group)
    local path = self:getGroupImagePath(group)
    if not path then return end
    os.remove(path)
    group.image_path = nil
    group.image_rotation = nil
end

-- Delete any JPEG in pencil_images/ whose stem isn't a current group.id.
-- Called after group rebuilds (which regenerate ids) and during saveStrokes.
function Pencil:purgeOrphanImages()
    local dir = self:getImagesDir()
    if not dir then return end
    local attr = lfs.attributes(dir)
    if not attr or attr.mode ~= "directory" then return end

    local valid = {}
    for _, g in ipairs(self.annotation_groups or {}) do
        if g.image_path then
            valid[g.image_path] = true
        end
    end

    for file in lfs.dir(dir) do
        if file ~= "." and file ~= ".." and file:match("%.jpg$") and not valid[file] then
            os.remove(dir .. "/" .. file)
            logger.dbg("Pencil: purged orphan image", file)
        end
    end
end

-- Open the saved image for a group in an ImageViewer popup.
function Pencil:showGroupImagePreview(group)
    if not group then return end
    local path = self:getGroupImagePath(group)
    if not path then
        UIManager:show(InfoMessage:new{
            text = _("No saved image for this annotation yet."),
            timeout = 2,
        })
        return
    end
    local attr = lfs.attributes(path)
    if not attr then
        UIManager:show(InfoMessage:new{
            text = _("Annotation image is missing on disk."),
            timeout = 2,
        })
        return
    end
    local ImageViewer = require("ui/widget/imageviewer")
    local pageno = self:getPageNumber(group.page) or 0
    UIManager:show(ImageViewer:new{
        file = path,
        with_title_bar = true,
        title_text = T(_("Annotation - page %1"), pageno),
        fullscreen = false,
    })
end

-- Compute the on-screen badge rect for a stale-rotation group. The badge is
-- pinned to the right edge of the screen (i.e. in the margin) at a vertical
-- position proportional to the original bbox center Y, so multiple stale
-- annotations stack along the right side in roughly their original reading
-- order.
function Pencil:getGroupBadgeRect(group)
    if not group or not group.bbox or not group.image_rotation then return nil end
    local current_rot = Screen:getRotationMode()

    local sw = Screen:getWidth()
    local sh = Screen:getHeight()

    -- Source-rotation screen height: rotations 0/2 vs 1/3 swap width/height.
    local src_sh = sh
    if (group.image_rotation == 1 or group.image_rotation == 3) ~=
            (current_rot == 1 or current_rot == 3) then
        src_sh = sw
    end

    -- Vertical: proportional remap of the bbox center onto current screen.
    local cy = (group.bbox.y0 + group.bbox.y1) / 2
    local y_fraction = src_sh > 0 and (cy / src_sh) or 0.5
    local target_y = math.floor(y_fraction * sh)

    -- Horizontal: fixed position in the right margin. Simple and reliable;
    -- avoids depending on the document's reported page margins which can
    -- behave unexpectedly across EPUB engines.
    local badge_x = sw - IMAGE_BADGE_SIZE - IMAGE_BADGE_MARGIN_GAP

    local half = math.floor(IMAGE_BADGE_SIZE / 2)
    local x = math.max(0, math.min(sw - IMAGE_BADGE_SIZE, badge_x))
    local y = math.max(0, math.min(sh - IMAGE_BADGE_SIZE, target_y - half))
    return { x = x, y = y, w = IMAGE_BADGE_SIZE, h = IMAGE_BADGE_SIZE }
end

-- Pick a representative color for an annotation group: the first stroke's
-- saved color. Returns nil if no usable color is found, so the caller can
-- fall back to a default.
function Pencil:getGroupColor(group)
    if not group or not group.stroke_indices then return nil end
    for _, idx in ipairs(group.stroke_indices) do
        local stroke = self.strokes[idx]
        if stroke and stroke.color then
            return stroke.color
        end
    end
    return nil
end

function Pencil:renderRotationBadge(bb, group)
    local rect = self:getGroupBadgeRect(group)
    if not rect then return end
    -- Fill matches the annotation color so users can tell badges apart when
    -- a page has annotations in different colors. Black border for
    -- definition, white inner mark to suggest interactivity (and to keep
    -- light colors like gray / highlighter yellow visible).
    -- Must use paintRectRGB32 (not paintRect) to preserve the color channels
    -- of ColorRGB32 fills; paintRect treats the value as a luminance and
    -- would render colored fills as gray.
    local fill = self:getGroupColor(group)
            or Blitbuffer.ColorRGB32(0xCC, 0x00, 0x00, 0xFF)
    bb:paintRectRGB32(rect.x, rect.y, rect.w, rect.h, Blitbuffer.COLOR_BLACK)
    bb:paintRectRGB32(rect.x + 2, rect.y + 2, rect.w - 4, rect.h - 4, fill)
    local inset = math.floor(rect.w / 3)
    bb:paintRectRGB32(rect.x + inset, rect.y + inset,
        rect.w - 2 * inset, rect.h - 2 * inset, Blitbuffer.COLOR_WHITE)
end

-- Compute the list of stale-rotation groups whose badges should be drawn on
-- the current page in the current rotation. Returns nil if no badges should
-- show (no stale groups, or suppressed because a native annotation is also
-- on this page). Shared by paintTo and findGroupBadgeAtPoint to keep
-- drawing and hit-testing in lockstep.
function Pencil:getStaleGroupsForCurrentView()
    local current_rot = Screen:getRotationMode()
    local cur_hash = self:getLayoutHash()
    local page = self:getCurrentPage()
    local stale = nil
    local has_native = false
    for _, group in ipairs(self.annotation_groups or {}) do
        local gpage = self:getGroupCurrentPage(group)
        if gpage == page then
            local is_native = (group.image_rotation == nil or group.image_rotation == current_rot) and
                              (group.layout_hash == nil or group.layout_hash == cur_hash) and
                              (gpage == group.page)
            if is_native then
                has_native = true
            elseif group.image_path then
                stale = stale or {}
                stale[#stale + 1] = group
            end
        end
    end
    if has_native then return nil end
    return stale
end

-- Hit-test the rotation badges on the current page. Mirrors the drawing
-- logic in paintTo: a badge is tappable iff its group would have its badge
-- drawn by the current render pass.
function Pencil:findGroupBadgeAtPoint(x, y)
    local stale = self:getStaleGroupsForCurrentView()
    if not stale then return nil end
    for _, group in ipairs(stale) do
        local rect = self:getGroupBadgeRect(group)
        if rect
                and x >= rect.x - IMAGE_BADGE_HIT_PAD
                and x <= rect.x + rect.w + IMAGE_BADGE_HIT_PAD
                and y >= rect.y - IMAGE_BADGE_HIT_PAD
                and y <= rect.y + rect.h + IMAGE_BADGE_HIT_PAD then
            return group
        end
    end
    return nil
end

-- Called by the bookmark-list hook on menu select. Returns true if we
-- handled the tap (and the original navigation should be skipped).
function Pencil:tryShowImageForBookmark(item)
    if not item or not item.datetime then return false end
    if not item.datetime:match("^pencil_") then return false end
    -- Find the matching group by id (group.id is stored as the bookmark datetime).
    for _, group in ipairs(self.annotation_groups or {}) do
        if group.id == item.datetime then
            if group.image_path then
                self:showGroupImagePreview(group)
                return true
            end
            return false  -- pencil bookmark but no image yet; fall through to navigate
        end
    end
    return false
end

-- Total disk usage of pencil_images/ for the current document, in bytes.
function Pencil:getImagesSizeBytes()
    local dir = self:getImagesDir()
    if not dir then return 0 end
    local attr = lfs.attributes(dir)
    if not attr or attr.mode ~= "directory" then return 0 end
    local total = 0
    for file in lfs.dir(dir) do
        if file ~= "." and file ~= ".." then
            local fattr = lfs.attributes(dir .. "/" .. file)
            if fattr and fattr.size then total = total + fattr.size end
        end
    end
    return total
end

-- Remove all preview images for the current book and clear group references.
function Pencil:purgeAllImages()
    local dir = self:getImagesDir()
    if dir then
        local attr = lfs.attributes(dir)
        if attr and attr.mode == "directory" then
            for file in lfs.dir(dir) do
                if file ~= "." and file ~= ".." then
                    os.remove(dir .. "/" .. file)
                end
            end
        end
    end
    for _, group in ipairs(self.annotation_groups or {}) do
        group.image_path = nil
        group.image_rotation = nil
    end
    self:saveStrokes()
    UIManager:setDirty(self.view, "ui")
end

-- Re-capture missing images for groups on the currently visible page.
-- Called from onReaderReady and onPageUpdate so the user sees rotation
-- badges work without needing to redraw the annotation. Uses a short delay
-- so the page has fully rendered before we ask ReaderView to repaint into
-- our offscreen, but no merge-window wait since the group is already final.
function Pencil:backfillMissingImages()
    local page = self:getCurrentPage()
    for _, group in ipairs(self.annotation_groups or {}) do
        if self:getGroupCurrentPage(group) == page and not group.image_path then
            self:scheduleGroupImageCapture(group, 1.0)
        end
    end
end

-- Install a one-time class-level patch on ReaderBookmark so that
-- long-pressing a pencil bookmark that has a saved image opens a
-- full-screen ImageViewer popup directly, instead of the standard
-- bookmark detail dialog. Closing the ImageViewer returns to the
-- bookmark list with nothing else stacked behind it.
--
-- Falls through to the standard dialog for non-pencil bookmarks and for
-- pencil bookmarks without a saved image. Short-tap still navigates to
-- the bookmark (default behavior, untouched).
function Pencil:installBookmarkHook()
    if _bookmark_hook_installed then return end

    local ok, ReaderBookmark = pcall(require, "apps/reader/modules/readerbookmark")
    if not ok or not ReaderBookmark or not ReaderBookmark.showBookmarkDetails then
        logger.warn("Pencil: ReaderBookmark module not available, skipping hook")
        return
    end

    local original_showBookmarkDetails = ReaderBookmark.showBookmarkDetails
    function ReaderBookmark:showBookmarkDetails(item_or_index)
        local item = type(item_or_index) == "table"
            and item_or_index
            or (self.ui.annotation and self.ui.annotation.annotations
                    and self.ui.annotation.annotations[item_or_index])
        if item and item.datetime and item.datetime:match("^pencil_")
                and _active_pencil and _active_pencil.annotation_groups then
            for _, group in ipairs(_active_pencil.annotation_groups) do
                if group.id == item.datetime and group.image_path then
                    local path = _active_pencil:getGroupImagePath(group)
                    if path and lfs.attributes(path) then
                        _active_pencil:showGroupImagePreview(group)
                        return true  -- suppress standard dialog
                    end
                    break
                end
            end
        end
        return original_showBookmarkDetails(self, item_or_index)
    end

    _bookmark_hook_installed = true
    logger.info("Pencil: installed bookmark list hook")
end

-- Rebuild page index from strokes
function Pencil:rebuildPageIndex()
    self.page_strokes = {}
    for i, stroke in ipairs(self.strokes) do
        self:indexStroke(i, stroke.page)
    end
end

-- Get strokes for a specific page
function Pencil:getStrokesForPage(page)
    local result = {}
    local indices = self.page_strokes[page] or {}
    for _, idx in ipairs(indices) do
        if self.strokes[idx] then
            table.insert(result, self.strokes[idx])
        end
    end
    return result
end

-- Check if current page has strokes
function Pencil:hasStrokesOnCurrentPage()
    local page = self:getCurrentPage()
    return self.page_strokes[page] and #self.page_strokes[page] > 0
end

-- Clear strokes on current page
function Pencil:clearPageStrokes()
    local page = self:getCurrentPage()
    local indices_to_remove = self.page_strokes[page]

    if not indices_to_remove or #indices_to_remove == 0 then
        UIManager:show(InfoMessage:new{
            text = _("No annotations found on this page."),
            timeout = 1,
        })
        return
    end

    -- Copy and sort in reverse order to maintain indices during removal
    local sorted_indices = {}
    for _, idx in ipairs(indices_to_remove) do
        table.insert(sorted_indices, idx)
    end
    table.sort(sorted_indices, function(a, b) return a > b end)

    local deleted_strokes = {}
    for _, idx in ipairs(sorted_indices) do
        if self.strokes[idx] then
            table.insert(deleted_strokes, self.strokes[idx])
            table.remove(self.strokes, idx)
        end
    end

    if #deleted_strokes > 0 then
        table.insert(self.undo_stack, { type = "delete", strokes = deleted_strokes })
    end

    self:rebuildPageIndex()
    self:rebuildAnnotationGroups()
    self:saveStrokes()

    UIManager:show(InfoMessage:new{
        text = T(_("Cleared %1 annotation(s) from page."), #deleted_strokes),
        timeout = 1,
    })
    UIManager:setDirty(self.view, "ui")
end

-- Clear all strokes
function Pencil:clearAllStrokes()
    -- Remove all bookmarks for annotation groups + delete their images.
    for _, group in ipairs(self.annotation_groups) do
        self:removeGroupBookmark(group)
        self:cancelGroupImageCapture(group.id)
        self:removeGroupImage(group)
    end
    self.strokes = {}
    self.page_strokes = {}
    self.annotation_groups = {}
    self:saveStrokes()
    -- Belt-and-suspenders: any leftover files get reaped.
    self:purgeOrphanImages()

    UIManager:setDirty(self.view, "ui")
end

-- Render a line segment using rectangles (since BlitBuffer has no native line drawing)
function Pencil:drawLineSegment(bb, x1, y1, x2, y2, width, color)
    local dx = x2 - x1
    local dy = y2 - y1
    local dist = math.sqrt(dx * dx + dy * dy)

    if dist < 1 then
        local half_w = math.floor(width / 2)
        bb:paintRectRGB32(x1 - half_w, y1 - half_w, width, width, color)
        return
    end

    -- Step every (width/2) pixels minimum so we never skip gaps,
    -- but no finer than needed. This balances smoothness vs CPU.
    local half_w = math.floor(width / 2)
    local step_size = half_w < 1 and 1 or half_w
    local steps = math.ceil(dist / step_size)

    for i = 0, steps do
        local t = i / steps
        local x = math.floor(x1 + dx * t)
        local y = math.floor(y1 + dy * t)
        bb:paintRectRGB32(x - half_w, y - half_w, width, width, color)
    end
end

-- Render a highlighter segment (semi-transparent, wider)
function Pencil:drawHighlighterSegment(bb, x1, y1, x2, y2, width, color)
    local dx = x2 - x1
    local dy = y2 - y1
    local dist = math.sqrt(dx * dx + dy * dy)

    -- Use the selected color. Fallback to light gray (e-ink friendly) if nil.
    local highlight_color = color or Blitbuffer.Color8(0xDD)

    if dist < 1 then
        local half_w = math.floor(width / 2)
        -- Use multiplyRectRGB so the ink blends with the text instead of obscuring it!
        bb:multiplyRectRGB(x1 - half_w, y1 - half_w, width, width, highlight_color)
        return
    end

    -- OPTIMIZATION: Maximize performance for slow e-ink processors by stepping every (width / 2) pixels.
    -- This drastically reduces the number of expensive multiplyRectRGB blending operations,
    -- eliminating the stutter/lag while keeping the line continuous.
    local step_size = math.max(1, math.floor(width / 2))
    local steps = math.ceil(dist / step_size)
    local half_w = math.floor(width / 2)

    for i = 0, steps do
        local t = i / steps
        local x = math.floor(x1 + dx * t)
        local y = math.floor(y1 + dy * t)
        bb:multiplyRectRGB(x - half_w, y - half_w, width, width, highlight_color)
    end
end

-- Check if a point is near a stroke (for eraser)
function Pencil:isPointNearStroke(px, py, stroke, threshold)
    return PencilGeometry.isPointNearStroke(px, py, stroke, threshold)
end

-- Resolve the current page number of a stroke (EPUB & PDF smart tracking)
function Pencil:getStrokeCurrentPage(stroke)
    if self.smart_epub_reflow and self.ui and (self.ui.rolling or self.ui.paging) and stroke and stroke.anchor then
        return ReflowAnchor.getCurrentPage(self.ui, stroke)
    end
    return stroke and stroke.page
end

-- Erase strokes at a given point
-- Returns array of deleted strokes (for undo) and their combined screen dirty_bbox, or nil if none
function Pencil:eraseAtPoint(x, y, page, defer_group_rebuild)
    -- Only erase strokes on the current page
    if self.input_debug_mode then
        self:writeDebugLog(string.format("ERASE: searching %d strokes at (%d, %d)",
            #self.strokes, x, y))
    end

    if #self.strokes == 0 then
        if self.input_debug_mode then
            self:writeDebugLog("ERASE: no strokes exist")
        end
        return nil
    end

    local eraser_width = self.tool_settings[TOOL_ERASER].width
    local deleted = {}
    local indices_to_remove = {}
    local dirty_bbox = nil
    local use_reflow = (self.smart_epub_reflow and self.ui and (self.ui.rolling or self.ui.paging))
    local layout_key = use_reflow and ReflowAnchor.getLayoutKey(self.ui) or nil
    local view_key = use_reflow and ReflowAnchor.getViewKey(self.ui, page, layout_key) or nil

    local function expandDirty(test_stroke)
        local pad = math.max(8, ((test_stroke.tool == TOOL_HIGHLIGHTER or test_stroke.tool == TOOL_ACCENT)
            and math.max(12, (test_stroke.width or 3) * 3) or (test_stroke.width or 3)) + 6)
        local function addPts(pts)
            if not pts or #pts == 0 then return end
            local bb = PencilGeometry.computeStrokeBbox({ points = pts })
            if not bb then return end
            local x0, y0, x1, y1 = bb.x0 - pad, bb.y0 - pad, bb.x1 + pad, bb.y1 + pad
            if not dirty_bbox then
                dirty_bbox = { x0 = x0, y0 = y0, x1 = x1, y1 = y1 }
            else
                if x0 < dirty_bbox.x0 then dirty_bbox.x0 = x0 end
                if y0 < dirty_bbox.y0 then dirty_bbox.y0 = y0 end
                if x1 > dirty_bbox.x1 then dirty_bbox.x1 = x1 end
                if y1 > dirty_bbox.y1 then dirty_bbox.y1 = y1 end
            end
        end
        if test_stroke.extra_segments then
            for _, seg_pts in ipairs(test_stroke.extra_segments) do addPts(seg_pts) end
        else
            addPts(test_stroke.points)
        end
    end

    local function checkStrokeAt(i, stroke, already_on_page)
        if not stroke then return end
        local test_stroke = stroke
        if view_key and stroke.anchor then
            if not already_on_page and not ReflowAnchor.isStrokeOnPage(self.ui, stroke, page, layout_key) then return end
            local resolved, status = ReflowAnchor.resolveStroke(self.ui, stroke, page, view_key, layout_key, true)
            if not resolved or status == "offpage" or status == "unresolved" then return end
            test_stroke = resolved
        end
        local hit = false
        if test_stroke.extra_segments then
            for _, seg_pts in ipairs(test_stroke.extra_segments) do
                if self:isPointNearStroke(x, y, { points = seg_pts, width = test_stroke.width, tool = test_stroke.tool }, eraser_width) then
                    hit = true
                    break
                end
            end
        else
            hit = self:isPointNearStroke(x, y, test_stroke, eraser_width)
        end
        if hit then
            table.insert(deleted, stroke)
            table.insert(indices_to_remove, i)
            expandDirty(test_stroke)
            if self.input_debug_mode then
                self:writeDebugLog(string.format("ERASE: found stroke %d to delete", i))
            end
        end
    end

    if view_key then
        -- EPUB smart reflow: cached O(1) page check for anchored strokes, fallback only for legacy unanchored strokes
        for i, stroke in ipairs(self.strokes) do
            if stroke.anchor then
                if ReflowAnchor.isStrokeOnPage(self.ui, stroke, page, layout_key) then
                    checkStrokeAt(i, stroke, true)
                end
            elseif stroke.page == page then
                checkStrokeAt(i, stroke, true)
            end
        end
    else
        local page_indices = self.page_strokes and self.page_strokes[page] or nil
        if page_indices then
            for _, i in ipairs(page_indices) do
                checkStrokeAt(i, self.strokes[i], true)
            end
        end
    end

    -- Remove strokes (in reverse order to maintain indices)
    if #indices_to_remove > 0 then
        table.sort(indices_to_remove, function(a, b) return a > b end)
        for _, idx in ipairs(indices_to_remove) do
            table.remove(self.strokes, idx)
        end
        self:rebuildPageIndex()
        if not defer_group_rebuild then
            self:rebuildAnnotationGroups()
        end
        if self.input_debug_mode then
            self:writeDebugLog(string.format("ERASE: deleted %d strokes", #deleted))
        end
        return deleted, dirty_bbox
    end

    return nil
end

-- Render a complete stroke
function Pencil:renderStroke(bb, stroke)
    if not stroke or (not stroke.points and not stroke.extra_segments) then
        return
    end

    local tool = stroke.tool or TOOL_PEN
    local width = stroke.width or self.tool_settings[tool].width or 3

    -- Get color directly (it's already a Blitbuffer color)
    local color = stroke.color or self.tool_settings[tool].color or Blitbuffer.COLOR_BLACK

    -- True hue-preserving night mode color (or legacy inversion if disabled)
    if self.night_mode_true_colors then
        color = Wash.resolveColor(color, stroke.color_name, Screen.night_mode)
    elseif Screen.night_mode and stroke.color_name ~= "Black" and stroke.color_name ~= "Gray" then
        color = color:invert()
    end

    -- Highlighter uses lighter color and consistent width (matches addRawPoint identically)
    local is_highlighter = (tool == TOOL_HIGHLIGHTER or tool == TOOL_ACCENT)
    if is_highlighter then
        width = math.max(12, width * 3)
    end

    local function renderPointList(pts)
        if not pts or #pts < 1 then return end
        if is_highlighter and self.clean_highlighter_wash then
            Wash.renderHighlighterStroke(bb, pts, width, color)
            return
        end
        if not is_highlighter then
            PenEngine.renderPoints(bb, pts, width, color, stroke.pen_style)
            return
        end
        if #pts == 1 then
            local p = pts[1]
            local half_w = math.floor(width / 2)
            bb:multiplyRectRGB(p.x - half_w, p.y - half_w, width, width, color)
        else
            for i = 2, #pts do
                local p1 = pts[i - 1]
                local p2 = pts[i]
                self:drawHighlighterSegment(bb, p1.x, p1.y, p2.x, p2.y, width, color)
            end
        end
    end

    if stroke.extra_segments then
        for _, seg_pts in ipairs(stroke.extra_segments) do
            renderPointList(seg_pts)
        end
    else
        renderPointList(stroke.points)
    end
end

-- View module paintTo method - called by ReaderView during repaints.
-- When the captureGroupImage routine asks ReaderView to repaint into our
-- offscreen buffer, this method is invoked recursively as part of the view
-- module loop; the _capturing guard suppresses re-entry so we can paint the
-- group's strokes deliberately onto the captured page background.
function Pencil:paintTo(bb, x, y)
    if self._capturing then return end

    local page = self:getCurrentPage()
    local current_rot = Screen:getRotationMode()

    -- Smart Text Tracking (EPUB & PDF): strict page-isolated rendering & proportional scaling.
    -- When enabled, margin badges and "Layout changed" popups are disabled, so we skip the
    -- expensive stale-group XPointer scan completely for instant page turns!
    local use_reflow = (self.smart_epub_reflow and self.ui and (self.ui.rolling or self.ui.paging))
    local layout_key = use_reflow and ReflowAnchor.getLayoutKey(self.ui) or nil
    local view_key = use_reflow and ReflowAnchor.getViewKey(self.ui, page, layout_key) or nil

    local stale_indices = {}
    local stale_groups = nil
    local groups_on_page = 0
    local groups_with_image = 0
    local has_native_annotation = false

    if not use_reflow then
        -- Backfill XPointers for legacy groups only when legacy badge mode is active
        self:backfillGroupXPointers()
        local cur_hash = self:getLayoutHash()

        for _, group in ipairs(self.annotation_groups) do
            local gpage = self:getGroupCurrentPage(group)
            local is_native = (group.image_rotation == nil or group.image_rotation == current_rot) and
                              (group.layout_hash == nil or group.layout_hash == cur_hash) and
                              (gpage == group.page)

            if not is_native then
                if group.stroke_indices then
                    for _, idx in ipairs(group.stroke_indices) do
                        stale_indices[idx] = true
                    end
                end
            end

            if gpage == page then
                groups_on_page = groups_on_page + 1
                if group.image_path then
                    groups_with_image = groups_with_image + 1
                end
                if is_native then
                    has_native_annotation = true
                elseif group.image_path then
                    stale_groups = stale_groups or {}
                    stale_groups[#stale_groups + 1] = group
                end
            end
        end
    end

    local live_reflow_indices = {}
    local reflow_render_list = {}

    if use_reflow then
        -- Cached O(1) page filtering via layout_key (zero C++ XPointer calls on page turns!)
        for idx, stroke in ipairs(self.strokes or {}) do
            if stroke and stroke.anchor then
                if ReflowAnchor.isStrokeOnPage(self.ui, stroke, page, layout_key) then
                    local resolved, status = ReflowAnchor.resolveStroke(self.ui, stroke, page, view_key, layout_key, true)
                    if resolved and (status == "native" or status == "transformed") then
                        live_reflow_indices[idx] = true
                        reflow_render_list[#reflow_render_list + 1] = resolved
                        has_native_annotation = true
                    end
                end
            end
        end
    end

    if has_native_annotation then
        -- v2.87: final line-harmonizing pass (one common height + bridge continuous marks)
        if use_reflow and self.ui.rolling and #reflow_render_list > 1 then
            pcall(ReflowAnchor.harmonize, reflow_render_list)
        end
        -- Drop badges entirely; native/live-reflowed strokes will render below.
        stale_groups = nil
    end
    local stale_count = stale_groups and #stale_groups or 0
    if not self._last_paint_log
            or self._last_paint_log.page ~= page
            or self._last_paint_log.rot ~= current_rot
            or self._last_paint_log.on_page ~= groups_on_page
            or self._last_paint_log.with_image ~= groups_with_image
            or self._last_paint_log.stale ~= stale_count
            or self._last_paint_log.native ~= has_native_annotation then
        logger.info("Pencil: paintTo page=", page, " rot=", current_rot,
            " groups_on_page=", groups_on_page,
            " with_image=", groups_with_image,
            " native=", tostring(has_native_annotation),
            " badges=", stale_count)
            
        if stale_count > 0 and not use_reflow and not self._stale_badge_notified then
            self._stale_badge_notified = true
            UIManager:scheduleIn(0.1, function()
                UIManager:show(InfoMessage:new{
                    text = _("Layout changed.\nTap the colored badge on the right margin to view your original notes."),
                    timeout = 5,
                })
            end)
        end

        self._last_paint_log = {
            page = page,
            rot = current_rot,
            on_page = groups_on_page,
            with_image = groups_with_image,
            stale = stale_count,
            native = has_native_annotation,
        }
    end

    -- Render live-reflowed EPUB strokes for current page.
    if use_reflow then
        for _, rstroke in ipairs(reflow_render_list) do
            self:renderStroke(bb, rstroke)
        end
    end

    -- Render saved strokes for current page.
    -- CRITICAL: If `use_reflow` is active and a stroke has an `anchor`, NEVER render it
    -- from `page_strokes[page]`! Its sole authoritative page is ReflowAnchor.isStrokeOnPage(),
    -- preventing strokes that reflowed onto another page from ever leaking back onto their old page.
    local indices = self.page_strokes[page] or {}
    for _, idx in ipairs(indices) do
        local stroke = self.strokes[idx]
        if stroke then
            if use_reflow and stroke.anchor then
                -- Already handled strictly by reflow_render_list above; never leak across pages!
            elseif not live_reflow_indices[idx] and not (stale_indices and stale_indices[idx]) then
                self:renderStroke(bb, stroke)
            end
        end
    end

    -- Draw rotation-mismatch badges only when smart EPUB reflow is NOT active.
    if stale_groups and not use_reflow and not has_native_annotation then
        for _, group in ipairs(stale_groups) do
            self:renderRotationBadge(bb, group)
        end
    end

    -- Render current stroke being drawn (only if on current page)
    if self.current_stroke and self.current_stroke.page == page then
        self:renderStroke(bb, self.current_stroke)
    end

    -- Optional quick-access pen icon at the selected screen edge/corner
    self:paintQuickTriggerIcon(bb)
end

-- Get the pencil strokes file path for this document
-- v2.87: EPUB Tracking Report file (koreader/kopencil_reflow_report.txt)
function Pencil:getReflowReportPath()
    return DataStorage:getDataDir() .. "/kopencil_reflow_report.txt"
end

-- v2.87 / v10.00: turn the EPUB Tracking Report on/off and force every stroke to be re-resolved
function Pencil:setReflowDebugReport(v)
    self.reflow_debug_report = (v == true)
    local rpath = self:getReflowReportPath()
    ReflowAnchor.setDebug(self.reflow_debug_report, rpath)
    for _, s in ipairs(self.strokes or {}) do
        s._reflow_key = nil
        s._reflow_resolved = nil
    end
    self:saveSettings()
    UIManager:setDirty(self.view, "ui")
    if self.reflow_debug_report then
        local f, err = io.open(rpath, "a")
        local msg
        if f then
            f:close()
            msg = "EPUB report ON:\n" .. tostring(rpath)
        else
            msg = "EPUB report FAILED:\n" .. tostring(rpath) .. "\n" .. tostring(err)
        end
        UIManager:show(InfoMessage:new{ text = msg, timeout = 4 })
    end
end

-- Get the pencil strokes file path for this document
function Pencil:getStrokesFilePath()
    if not self.ui or not self.ui.doc_settings then
        logger.warn("Pencil: doc_settings not available")
        return nil
    end
    local sidecar_dir = self.ui.doc_settings.doc_sidecar_dir
    if sidecar_dir then
        local new_p = sidecar_dir .. "/kopencil_strokes.lua"; local f = io.open(new_p, "r"); if f then f:close(); return new_p end; local old_p = sidecar_dir .. "/pencil_strokes.lua"; local fo = io.open(old_p, "r"); if fo then fo:close(); return old_p end; return new_p
    end
    logger.warn("Pencil: sidecar_dir not available")
    return nil
end

-- Load strokes from our own file
function Pencil:loadStrokes()
    local filepath = self:getStrokesFilePath()
    logger.info("Pencil: loadStrokes - filepath =", filepath)

    if not filepath then
        logger.warn("Pencil: no filepath available for loading strokes")
        self.strokes = {}
        self.page_strokes = {}
        return
    end

    -- Check if file exists
    local file_exists = io.open(filepath, "r")
    if not file_exists then
        logger.info("Pencil: strokes file does not exist yet:", filepath)
        self.strokes = {}
        self.page_strokes = {}
        self.strokes_loaded = true
        return
    end
    file_exists:close()

    local data, recovered = Storage.safeLoadLua(filepath)
    if data and data.strokes then
        if recovered then
            logger.warn("Pencil: loaded strokes from .old recovery backup")
        end
        -- Convert saved strokes back to usable format
        self.strokes = {}
        for i, saved in ipairs(data.strokes) do
            self.strokes[i] = self:strokeFromSaved(saved)
        end
        self:rebuildPageIndex()

        -- Load annotation groups or bootstrap from v1 data
        if data.annotation_groups and #data.annotation_groups > 0 then
            self.annotation_groups = data.annotation_groups
            logger.info("Pencil: loaded", #self.annotation_groups, "annotation groups")
        else
            -- v1 data or no groups — bootstrap by running grouping on all strokes
            -- skip_bookmark=true because annotation module isn't ready yet during load
            logger.info("Pencil: bootstrapping annotation groups from strokes")
            self.annotation_groups = {}
            local sorted = {}
            for i, stroke in ipairs(self.strokes) do
                table.insert(sorted, { idx = i, dt = stroke.datetime or 0 })
            end
            table.sort(sorted, function(a, b) return a.dt < b.dt end)
            for _, entry in ipairs(sorted) do
                self:assignStrokeToGroup(entry.idx, true)
            end
        end

        self.strokes_loaded = true
        logger.info("Pencil: loaded", #self.strokes, "strokes from", filepath)
    else
        logger.warn("Pencil: failed to load strokes from", filepath)
        self.strokes = {}
        self.page_strokes = {}
        self.annotation_groups = {}
    end
end

-- Convert stroke for saving (remove non-serializable values)
function Pencil:strokeToSaveable(stroke)
    return {
        page = stroke.page,
        tool = stroke.tool,
        pen_style = stroke.pen_style,
        width = stroke.width,
        alpha = stroke.alpha,
        datetime = stroke.datetime,
        points = stroke.points,
        color_name = stroke.color_name,
        color_hex = stroke.color_hex,
        anchor = stroke.anchor,
    }
end

-- Convert saved stroke back to usable format
function Pencil:strokeFromSaved(saved)
    local tool = saved.tool or TOOL_PEN
    local tool_settings = self.tool_settings[tool] or self.tool_settings[TOOL_PEN]

    -- Look up color from color_hex first (custom spectrum colors), then color_name
    local color = tool_settings.color
    local hex = saved.color_hex or (type(saved.color_name) == "string" and saved.color_name:sub(1, 1) == "#" and saved.color_name or nil)
    if hex then
        local hcol = PenEngine.hexToColor(hex)
        if hcol then color = hcol end
    elseif saved.color_name then
        for _, color_info in ipairs(self.available_colors) do
            if color_info.name == saved.color_name then
                color = color_info.color
                break
            end
        end
    end

    return {
        page = saved.page,
        tool = saved.tool,
        pen_style = saved.pen_style,
        width = saved.width or tool_settings.width,
        color = color,
        color_name = saved.color_name,
        color_hex = hex,
        alpha = saved.alpha or tool_settings.alpha,
        datetime = saved.datetime,
        points = saved.points,
        anchor = saved.anchor,
    }
end

-- Save strokes to our own file
function Pencil:saveStrokes()
    local filepath = self:getStrokesFilePath()
    logger.info("Pencil: saveStrokes - filepath =", filepath, "strokes count =", #self.strokes)

    if not filepath then
        logger.warn("Pencil: no filepath available for saving strokes")
        return
    end

    -- Safety: don't save empty data if strokes were never successfully loaded
    -- (prevents data loss if a crash causes save before load completes)
    if #self.strokes == 0 and not self.strokes_loaded then
        logger.warn("Pencil: refusing to save empty strokes (strokes never loaded)")
        return
    end

    -- Ensure the directory exists
    local sidecar_dir = self.ui.doc_settings.doc_sidecar_dir
    if sidecar_dir then
        local ok, err = lfs.mkdir(sidecar_dir)
        if not ok and err ~= "File exists" then
            logger.warn("Pencil: failed to create sidecar dir:", err)
        end
    end

    -- Convert strokes to saveable format (remove non-serializable values)
    local saveable_strokes = {}
    for i, stroke in ipairs(self.strokes) do
        saveable_strokes[i] = self:strokeToSaveable(stroke)
    end

    -- Serialize and write. Version 3 marks files that may contain image_path /
    -- image_rotation fields on annotation groups; older readers can ignore
    -- those fields and continue to use the strokes directly.
    local data = {
        version = 3,
        strokes = saveable_strokes,
        annotation_groups = self.annotation_groups,
    }

    local content = "return " .. require("dump")(data)
    local ok_w, err = Storage.atomicWrite(filepath, content)
    if ok_w then
        logger.info("Pencil: atomically saved", #self.strokes, "strokes to", filepath)
    else
        logger.err("Pencil: failed to save strokes:", filepath, "error:", tostring(err))
    end
end

-- Handle document close
function Pencil:onCloseDocument()
    logger.info("Pencil: onCloseDocument called, strokes count =", #self.strokes)

    -- Cancel any pending refresh
    self:cancelPendingRefresh()
    -- Drop any scheduled debounced save - we save unconditionally below.
    self:cancelPendingSave()
    if self._auto_update_timer then
        UIManager:unschedule(self._auto_update_timer)
        self._auto_update_timer = nil
    end
    self.dirty_groups = nil

    -- Save any in-progress stroke (with anchor capture!)
    if self.current_stroke and #self.current_stroke.points >= 2 then
        logger.info("Pencil: saving in-progress stroke before close")
        if self.smart_epub_reflow and self.ui and (self.ui.rolling or self.ui.paging) and not self.current_stroke.anchor then
            local prev_s = self.strokes and self.strokes[#self.strokes] or nil
            self.current_stroke.anchor = ReflowAnchor.capture(self.ui, self.current_stroke, prev_s)
        end
        table.insert(self.strokes, self.current_stroke)
        self:indexStroke(#self.strokes, self.current_stroke.page)
        self.current_stroke = nil
    end

    if self.eraser_ring_state then
        EraserRing.free(self.eraser_ring_state)
    end
    self:teardownPenInput()

    -- Run any pending deferred image captures synchronously before close so
    -- we don't lose a fresh annotation. Must happen before the final save so
    -- new image_path / image_rotation fields land in the strokes file.
    self:flushPendingCaptures()

    -- Final bookmark sync before close
    self:syncAllBookmarks()

    -- Always save strokes on close (even if empty, to clear any previous data)
    logger.info("Pencil: saving strokes on document close")
    self:saveStrokes()

    -- Clear state
    self.eraser_deleted = nil
    self.undo_stack = {}

    if _active_pencil == self then _active_pencil = nil end
end

function Pencil:onSuspend()
    -- Same idea as onCloseDocument: don't lose a freshly drawn annotation
    -- across a device sleep.
    self:flushPendingCaptures()
end

-- Handle reader ready (document fully loaded)
function Pencil:onReaderReady()
    logger.info("Pencil: onReaderReady called")
    logger.info("Pencil: doc_settings available:", self.ui.doc_settings ~= nil)
    if self.ui.doc_settings then
        logger.info("Pencil: sidecar_dir:", self.ui.doc_settings.doc_sidecar_dir)
    end

    -- Force reload strokes (in case they weren't loaded in init)
    if #self.strokes == 0 then
        self:loadStrokes()
    end
    logger.info("Pencil: after loadStrokes, strokes count =", #self.strokes,
        "groups =", #self.annotation_groups)

    -- Sync annotation group bookmarks now that UI modules are ready
    self:syncAllBookmarks()

    -- Re-setup touch zones if enabled
    if self:isEnabled() and not self.touch_zones_registered then
        self:setupPenInput()
    end

    -- Lazy backfill: any group on the currently visible page that's missing
    -- an image (e.g. created in an older version, or capture was lost mid-
    -- session) gets re-captured now that ReaderView can paint the page.
    self:backfillMissingImages()

    -- Optional silent automatic update check (runs once per 24h when Wi-Fi is online)
    if self.auto_update_check and not self._auto_update_scheduled then
        self._auto_update_scheduled = true
        local plugin_ref = self
        self._auto_update_timer = UIManager:scheduleIn(6, function()
            plugin_ref._auto_update_timer = nil
            if plugin_ref.auto_update_check then
                pcall(plugin_ref.checkForUpdates, plugin_ref, true)
            end
        end)
    end
end

-- Handle read settings (document opened) - backup in case onReaderReady not called
function Pencil:onReadSettings(config)
    logger.dbg("Pencil: onReadSettings called")
    -- Only load if not already loaded
    if not self.strokes or #self.strokes == 0 then
        self:loadStrokes()
    end
    -- Re-setup touch zones if enabled (in case they were torn down)
    if self:isEnabled() and not self.touch_zones_registered then
        self:setupPenInput()
    end
end

-- Handle page changes (paging mode)
function Pencil:onPageUpdate(pageno)
    -- Clear any in-progress stroke when page changes
    if self.current_stroke and #self.current_stroke.points >= 2 then
        -- Save the stroke before clearing. The inline saveStrokes below covers
        -- everything in self.strokes, so drop any queued debounced save first.
        self:cancelPendingSave()
        if self.smart_epub_reflow and self.ui and (self.ui.rolling or self.ui.paging) and not self.current_stroke.anchor then
            local prev_s = self.strokes and self.strokes[#self.strokes] or nil
            self.current_stroke.anchor = ReflowAnchor.capture(self.ui, self.current_stroke, prev_s)
        end
        table.insert(self.strokes, self.current_stroke)
        self:indexStroke(#self.strokes, self.current_stroke.page)
        table.insert(self.undo_stack, { type = "add", stroke_idx = #self.strokes })
        self:flushDirtyGroups()
        self:saveStrokes()
    else
        -- No in-progress stroke, but a debounced save may still be queued from
        -- earlier strokes on this page. Persist it before navigating away.
        self:flushDeferredWork()
    end
    self.current_stroke = nil
    self.eraser_deleted = nil
    -- Re-schedule capture for any group on the newly visible page that's
    -- still missing an image (e.g. user turned past the original page before
    -- the debounce fired).
    self:backfillMissingImages()
end

-- Handle position changes (rolling/scroll mode)
function Pencil:onUpdatePos()
    -- Clear any in-progress stroke when position changes
    if self.current_stroke and #self.current_stroke.points >= 2 then
        self:cancelPendingSave()
        if self.smart_epub_reflow and self.ui and (self.ui.rolling or self.ui.paging) and not self.current_stroke.anchor then
            local prev_s = self.strokes and self.strokes[#self.strokes] or nil
            self.current_stroke.anchor = ReflowAnchor.capture(self.ui, self.current_stroke, prev_s)
        end
        table.insert(self.strokes, self.current_stroke)
        self:indexStroke(#self.strokes, self.current_stroke.page)
        table.insert(self.undo_stack, { type = "add", stroke_idx = #self.strokes })
        self:flushDirtyGroups()
        self:saveStrokes()
    else
        self:flushDeferredWork()
    end
    self.current_stroke = nil
    self.eraser_deleted = nil
    self:backfillMissingImages()
end

return Pencil
