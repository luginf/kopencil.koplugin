--[[--
Tabbed Advanced Settings Dialog for KOPencil (kopencil.koplugin) — Author: yanllsama.
Organizes growing settings into 4 clean, e-ink friendly tabs:
  1. General   (Toolbar position dropdown, Quick access corner icon toggle + corner dropdown,
                Undo button, Hold-to-open, Bookmarks)
  2. Drawing   (Smart EPUB tracking, Finger draw, Hold to straighten, Clean highlighter, Night colors)
  3. Highlight (Post-highlight action: Direct / Show Options, Eraser ring, Side button)
  4. Export    (Single page PDF, Page range PDF, Whole book PDF, PNG exports)

LuaJIT / Lua 5.1 compatible.
@module kopencil.lib.settings_ui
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
local LineWidget = require("ui/widget/linewidget")
local PenEngine = require("lib/pen_engine")
local Size = require("ui/size")
local SliderWidget = require("lib/slider")
local TextWidget = require("ui/widget/textwidget")
local ToggleSwitch = require("lib/toggle_switch")
local TopContainer = require("ui/widget/container/topcontainer")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local Screen = Device.screen

local SettingsUI = {}

local SURFACE_BG   = Blitbuffer.Color8(0xF3)
local ACTIVE_BG    = Blitbuffer.Color8(0xE6)
local LIGHT_BORDER = Blitbuffer.Color8(0xC8)
local HAIRLINE     = Blitbuffer.Color8(0xDC)
local CHARCOAL     = Blitbuffer.Color8(0x22)
local MUTED_TXT    = Blitbuffer.Color8(0x55)

-- Build a dynamic color theme from the currently active pen color!
local function resolveTheme(plugin)
    local tool = (plugin and plugin.current_tool) or "pen"
    if tool == "eraser" then tool = "pen" end
    local ts = plugin and plugin.tool_settings and (plugin.tool_settings[tool] or plugin.tool_settings.pen)
    local col = (ts and ts.color) or Blitbuffer.COLOR_BLACK
    local r, g, b = PenEngine.colorToRGB(col)
    r, g, b = r or 0, g or 0, b or 0

    local lum = 0.299 * r + 0.587 * g + 0.114 * b
    local text_on_accent = (lum > 165) and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_WHITE

    local tr = math.floor(255 - (255 - r) * 0.15 + 0.5)
    local tg = math.floor(255 - (255 - g) * 0.15 + 0.5)
    local tb = math.floor(255 - (255 - b) * 0.15 + 0.5)

    local br = math.floor(255 - (255 - r) * 0.45 + 0.5)
    local bg = math.floor(255 - (255 - g) * 0.45 + 0.5)
    local bb = math.floor(255 - (255 - b) * 0.45 + 0.5)

    return {
        accent = col,
        text_on_accent = text_on_accent,
        tint = Blitbuffer.ColorRGB32(tr, tg, tb, 0xFF),
        soft_border = Blitbuffer.ColorRGB32(br, bg, bb, 0xFF),
        title_color = (lum > 185) and CHARCOAL or col,
    }
end

local function makeChoicePill(label, w, h, selected, face, on_tap, theme)
    local accent = (theme and theme.accent) or Blitbuffer.COLOR_BLACK
    local fg_sel = (theme and theme.text_on_accent) or Blitbuffer.COLOR_WHITE
    local bw = selected and 0 or Size.border.thin
    local fr = FrameContainer:new{
        width = w,
        height = h,
        bordersize = bw,
        color = (theme and theme.soft_border) or Blitbuffer.Color8(0xB0),
        background = selected and accent or Blitbuffer.Color8(0xF2),
        radius = math.max(0, math.floor(h / 2) - bw - 1),
        padding = 0,
        margin = 0,
        [1] = CenterContainer:new{
            dimen = Geom:new{ w = w - bw * 2, h = h - bw * 2 },
            [1] = TextWidget:new{
                text = label,
                face = face,
                bold = selected,
                fgcolor = selected and fg_sel or Blitbuffer.COLOR_BLACK,
                max_width = w - 8,
            },
        },
    }
    local cont = InputContainer:new{
        dimen = Geom:new{ w = w, h = h },
        [1] = fr,
    }
    cont.ges_events = {
        Tap = { GestureRange:new{ ges = "tap", range = function() return cont.dimen end } },
    }
    function cont:onTap() on_tap(); return true end
    return cont
end

-- Clean modal dropdown selector popup (follows dynamic pen color theme)
local function showDropdownPicker(title, options, current_id, on_select, theme)
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    local sc = function(v) return Screen:scaleBySize(v) end
    local dlg_w = math.min(sw - sc(48), sc(320))
    local pad = sc(16)
    local inner_w = dlg_w - pad * 2
    local accent = (theme and theme.accent) or CHARCOAL
    local tint = (theme and theme.tint) or ACTIVE_BG
    local title_col = (theme and theme.title_color) or CHARCOAL
    local popup

    local body = VerticalGroup:new{ align = "left" }
    local close_sz = sc(28)
    local title_w = TextWidget:new{
        text = title,
        face = Font:getFace("cfont", 16),
        bold = true,
        fgcolor = title_col,
        max_width = math.max(80, inner_w - close_sz - sc(8)),
    }
    local close_btn = makeChoicePill("×", close_sz, close_sz, false, Font:getFace("infofont", 14), function()
        if popup then UIManager:close(popup) end
    end, theme)
    table.insert(body, HorizontalGroup:new{
        align = "center",
        title_w,
        HorizontalSpan:new{ width = math.max(sc(6), inner_w - title_w:getSize().w - close_sz) },
        close_btn,
    })
    table.insert(body, VerticalSpan:new{ width = sc(10) })

    for i, opt in ipairs(options) do
        local oid = opt.id
        local sel = (current_id == oid)
        local row_h = sc(40)
        local row_txt = TextWidget:new{
            text = (sel and "✓  " or "    ") .. opt.label,
            face = Font:getFace("cfont", 15),
            bold = sel,
            fgcolor = CHARCOAL,
            max_width = inner_w - sc(20),
        }
        local row_card = InputContainer:new{
            dimen = Geom:new{ w = inner_w, h = row_h },
            [1] = FrameContainer:new{
                width = inner_w, height = row_h,
                bordersize = sel and 2 or 1,
                color = sel and accent or HAIRLINE,
                background = sel and tint or Blitbuffer.COLOR_WHITE,
                radius = sc(10),
                padding_left = sc(10),
                padding_right = sc(10),
                padding_top = 0,
                padding_bottom = 0,
                [1] = CenterContainer:new{
                    dimen = Geom:new{ w = inner_w - sc(20), h = row_h - 4 },
                    [1] = row_txt,
                },
            },
        }
        row_card.ges_events = { Tap = { GestureRange:new{ ges = "tap", range = function() return row_card.dimen end } } }
        function row_card:onTap()
            UIManager:close(popup)
            if on_select then on_select(oid) end
            return true
        end
        table.insert(body, row_card)
        if i < #options then
            table.insert(body, VerticalSpan:new{ width = sc(6) })
        end
    end

    local card = FrameContainer:new{
        bordersize = Size.border.window,
        color = accent,
        background = Blitbuffer.COLOR_WHITE,
        radius = sc(16),
        padding = pad,
        [1] = body,
    }
    popup = InputContainer:new{
        modal = true,
        dimen = Geom:new{ x = 0, y = 0, w = sw, h = sh },
        [1] = CenterContainer:new{ dimen = Geom:new{ w = sw, h = sh }, [1] = card },
    }
    popup.ges_events = { TapClose = { GestureRange:new{ ges = "tap", range = function() return popup.dimen end } } }
    function popup:onShow()
        UIManager:setDirty(self, function() return "flashui", card.dimen or self.dimen end)
        return true
    end
    function popup:onCloseWidget()
        UIManager:setDirty("all", function() return "ui", card.dimen or self.dimen end)
    end
    function popup:onTapClose(_, ges)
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
    UIManager:show(popup)
end

-- Modern, themed percentage slider dialog for Custom Toolbar Size (35%..120%)
-- Always opens cleanly ON TOP via UIManager:nextTick and matches the active pen color theme.
local function showCustomScaleDialog(title, cur_pct, theme, tr, on_apply)
    local _ = tr
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    local sc = function(v) return Screen:scaleBySize(v) end
    local dlg_w = math.min(sw - sc(44), sc(340))
    local pad = sc(18)
    local inner_w = dlg_w - pad * 2
    local accent = (theme and theme.accent) or CHARCOAL
    local title_col = (theme and theme.title_color) or CHARCOAL
    local val = math.max(35, math.min(120, cur_pct or 55))
    local popup

    local close_sz = sc(28)
    local title_w = TextWidget:new{
        text = title,
        face = Font:getFace("cfont", 16),
        bold = true,
        fgcolor = title_col,
        max_width = math.max(80, inner_w - close_sz - sc(8)),
    }
    local close_btn = makeChoicePill("×", close_sz, close_sz, false, Font:getFace("infofont", 14), function()
        if popup then UIManager:close(popup) end
    end, theme)

    local val_text = TextWidget:new{
        text = tostring(val) .. "%",
        face = Font:getFace("cfont", 24),
        bold = true,
        fgcolor = title_col,
    }

    local step_sz = sc(38)
    local slider
    slider = SliderWidget:new{
        width = math.max(80, inner_w - step_sz * 2 - sc(16)),
        height = sc(28),
        min_val = 35,
        max_val = 120,
        value = val,
        callback = function(v)
            val = math.max(35, math.min(120, math.floor(v + 0.5)))
            val_text:setText(tostring(val) .. "%")
            if popup then
                UIManager:setDirty(popup, function() return "ui", popup._card and popup._card.dimen or popup.dimen end)
            end
        end,
    }

    local btn_gap = sc(10)
    local btn_w = math.floor((inner_w - btn_gap) / 2)
    local btn_h = sc(36)
    local btn_face = Font:getFace("cfont", 14)

    local body = VerticalGroup:new{
        align = "left",
        HorizontalGroup:new{
            align = "center",
            title_w,
            HorizontalSpan:new{ width = math.max(sc(6), inner_w - title_w:getSize().w - close_sz) },
            close_btn,
        },
        VerticalSpan:new{ width = sc(14) },
        CenterContainer:new{
            dimen = Geom:new{ w = inner_w, h = sc(34) },
            [1] = val_text,
        },
        VerticalSpan:new{ width = sc(12) },
        HorizontalGroup:new{
            align = "center",
            makeChoicePill("−", step_sz, step_sz, false, Font:getFace("cfont", 16), function()
                slider:setValue(math.max(35, val - 5), false)
            end, theme),
            HorizontalSpan:new{ width = sc(8) },
            slider,
            HorizontalSpan:new{ width = sc(8) },
            makeChoicePill("+", step_sz, step_sz, false, Font:getFace("cfont", 16), function()
                slider:setValue(math.min(120, val + 5), false)
            end, theme),
        },
        VerticalSpan:new{ width = sc(6) },
        HorizontalGroup:new{
            align = "center",
            TextWidget:new{ text = "35%", face = Font:getFace("infofont", 11), fgcolor = MUTED_TXT },
            HorizontalSpan:new{ width = math.max(sc(10), inner_w - sc(58)) },
            TextWidget:new{ text = "120%", face = Font:getFace("infofont", 11), fgcolor = MUTED_TXT },
        },
        VerticalSpan:new{ width = sc(16) },
        HorizontalGroup:new{
            align = "center",
            makeChoicePill(_("Cancel"), btn_w, btn_h, false, btn_face, function()
                if popup then UIManager:close(popup) end
            end, theme),
            HorizontalSpan:new{ width = btn_gap },
            makeChoicePill(_("Apply"), btn_w, btn_h, true, btn_face, function()
                if popup then UIManager:close(popup) end
                if on_apply then on_apply(val) end
            end, theme),
        },
    }

    local card = FrameContainer:new{
        bordersize = Size.border.window,
        color = accent,
        background = Blitbuffer.COLOR_WHITE,
        radius = sc(18),
        padding = pad,
        [1] = body,
    }
    popup = InputContainer:new{
        modal = true,
        dimen = Geom:new{ x = 0, y = 0, w = sw, h = sh },
        [1] = CenterContainer:new{ dimen = Geom:new{ w = sw, h = sh }, [1] = card },
    }
    popup._card = card
    popup.ges_events = { TapClose = { GestureRange:new{ ges = "tap", range = function() return popup.dimen end } } }
    function popup:onShow()
        UIManager:setDirty(self, function() return "flashui", card.dimen or self.dimen end)
        return true
    end
    function popup:onCloseWidget()
        UIManager:setDirty("all", function() return "ui", card.dimen or self.dimen end)
    end
    function popup:onTapClose(_, ges)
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
    UIManager:show(popup)
end

-- Compact single-row dropdown control: "Label        [ Selected ▾ ]"
local function makeDropdownRow(inner_w, label_text, value_text, lbl_face, val_face, on_tap, theme)
    local sc = function(v) return Screen:scaleBySize(v) end
    local row_h = sc(38)
    local btn_w = math.min(math.floor(inner_w * 0.46), sc(168))
    local btn_h = sc(32)
    local lbl = TextWidget:new{
        text = label_text,
        face = lbl_face,
        bold = false,
        fgcolor = Blitbuffer.COLOR_BLACK,
        max_width = math.max(80, inner_w - btn_w - sc(10)),
    }
    local val_w = TextWidget:new{
        text = value_text .. " ▾",
        face = val_face,
        bold = true,
        fgcolor = (theme and theme.title_color) or CHARCOAL,
        max_width = btn_w - sc(16),
    }
    local btn_frame = FrameContainer:new{
        width = btn_w,
        height = btn_h,
        bordersize = 1,
        color = (theme and theme.soft_border) or LIGHT_BORDER,
        background = (theme and theme.tint) or SURFACE_BG,
        radius = sc(10),
        padding = 0,
        margin = 0,
        [1] = CenterContainer:new{
            dimen = Geom:new{ w = btn_w - 2, h = btn_h - 2 },
            [1] = val_w,
        },
    }
    local row = HorizontalGroup:new{
        align = "center",
        lbl,
        HorizontalSpan:new{ width = math.max(sc(6), inner_w - lbl:getSize().w - btn_w) },
        btn_frame,
    }
    local cont = InputContainer:new{
        dimen = Geom:new{ w = inner_w, h = row_h },
        [1] = CenterContainer:new{
            dimen = Geom:new{ w = inner_w, h = row_h },
            [1] = row,
        },
    }
    cont.ges_events = { Tap = { GestureRange:new{ ges = "tap", range = function() return cont.dimen end } } }
    function cont:onTap() on_tap(); return true end
    return cont
end

function SettingsUI.show(plugin, tr, initial_tab)
    local _ = tr
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    local sc = function(v) return Screen:scaleBySize(v) end
    local dlg_w = math.min(sw - sc(28), sc(450))
    local pad = sc(16)
    local inner_w = dlg_w - pad * 2
    local active_tab = initial_tab or "general"
    local dialog

    local tab_face = Font:getFace("infofont", 13)
    local lbl_face = Font:getFace("cfont", 15)
    local sub_face = Font:getFace("infofont", 12)
    local title_face = Font:getFace("cfont", 19)

    local function makeSep()
        return LineWidget:new{
            dimen = Geom:new{ w = inner_w, h = Size.line.thin },
            background = HAIRLINE,
        }
    end

    local function findLabel(opts, id)
        for _, o in ipairs(opts) do
            if o.id == id then return o.label end
        end
        return opts[1] and opts[1].label or ""
    end

    local fixed_body_h = nil

    local function buildCard(override_tab)
        local cur_tab = override_tab or active_tab
        local theme = resolveTheme(plugin)
        local body = VerticalGroup:new{ align = "left" }

        -- Header (dynamic active pen color theme)
        local title_w = TextWidget:new{
            text = _("KOPencil Settings"),
            face = title_face,
            bold = true,
            fgcolor = theme.title_color,
        }
        table.insert(body, title_w)
        table.insert(body, VerticalSpan:new{ width = sc(10) })

        -- 5 Tab Pills
        local tabs = {
            { id = "general",   label = _("General") },
            { id = "drawing",   label = _("Drawing") },
            { id = "highlight", label = _("Highlight") },
            { id = "export",    label = _("Export") },
            { id = "about",     label = _("About") },
        }
        local tab_gap = sc(4)
        local tab_w = math.floor((inner_w - tab_gap * (#tabs - 1)) / #tabs)
        local tab_h = sc(32)
        local tab_row = HorizontalGroup:new{ align = "center" }
        for i, tb in ipairs(tabs) do
            if i > 1 then table.insert(tab_row, HorizontalSpan:new{ width = tab_gap }) end
            local tid = tb.id
            table.insert(tab_row, makeChoicePill(tb.label, tab_w, tab_h, active_tab == tid, tab_face, function()
                if active_tab ~= tid then
                    active_tab = tid
                    dialog:rebuildInPlace()
                end
            end, theme))
        end
        table.insert(body, tab_row)
        table.insert(body, VerticalSpan:new{ width = sc(10) })
        table.insert(body, LineWidget:new{
            dimen = Geom:new{ w = inner_w, h = Size.line.medium },
            background = theme.soft_border,
        })
        table.insert(body, VerticalSpan:new{ width = sc(8) })

        local tab_body = VerticalGroup:new{ align = "left" }
        local body_target = tab_body

        local function addToggles(defs)
            for idx, def in ipairs(defs) do
                def.width = inner_w
                def.accent_color = theme.accent
                table.insert(body_target, ToggleSwitch.buildRow(def))
                if idx < #defs then
                    table.insert(body_target, makeSep())
                end
            end
        end

        if cur_tab == "general" then
            -- 0. Master KOPencil Enabled switch (pill toggle at top!)
            table.insert(body_target, ToggleSwitch.buildRow({
                width = inner_w,
                accent_color = theme.accent,
                title = _("Enabled"),
                subtitle = _("Enable or disable KOPencil drawing on pages."),
                checked = plugin:isEnabled(),
                callback = function(v)
                    plugin:setEnabled(v)
                    if v then
                        plugin:setupPenInput()
                    elseif not plugin.quick_trigger_enabled then
                        plugin:teardownPenInput()
                    end
                end,
            }))
            table.insert(body_target, makeSep())

            -- 0b. Modern Design (left-rail sidebar tabs) toggle
            table.insert(body_target, ToggleSwitch.buildRow({
                width = inner_w,
                accent_color = theme.accent,
                title = _("Modern design"),
                subtitle = _("Use the side-tabbed floating panel layout."),
                checked = plugin.modern_ui_enabled,
                callback = function(v)
                    plugin.modern_ui_enabled = v
                    plugin:saveSettings()
                    if plugin._toolbar_widget and not plugin._toolbar_widget.is_docked_strip then
                        plugin:showToolbarPanel()
                    end
                end,
            }))
            table.insert(body_target, makeSep())

            -- 1. Toolbar position dropdown (Popup / Right / Left / Top)
            local positions = {
                { id = "popup", label = _("Popup") },
                { id = "right", label = _("Right") },
                { id = "left",  label = _("Left") },
                { id = "top",   label = _("Top") },
            }
            local cur_pos = plugin.toolbar_position or "popup"
            table.insert(body_target, makeDropdownRow(
                inner_w,
                _("Toolbar Position"),
                findLabel(positions, cur_pos),
                lbl_face, tab_face,
                function()
                    showDropdownPicker(_("Toolbar Position"), positions, cur_pos, function(pid)
                        plugin.toolbar_position = pid
                        plugin:saveSettings()
                        if plugin._toolbar_widget then
                            plugin:showToolbarPanel()
                        end
                        dialog:rebuildInPlace()
                    end, theme)
                end,
                theme
            ))
            table.insert(body_target, makeSep())

            -- 1b. Toolbar Size dropdown (Very Large .. Very Small + Custom 35%-120%)
            local cur_scale = G_reader_settings:readSetting("kopencil_toolbar_scale") or 0.55
            local cur_pct = math.floor(cur_scale * 100 + 0.5)
            local size_opts = {
                { id = "100",    label = _("Very Large") .. " (100%)" },
                { id = "75",     label = _("Large") .. " (75%)" },
                { id = "55",     label = _("Medium (Default)") .. " (55%)" },
                { id = "45",     label = _("Small") .. " (45%)" },
                { id = "35",     label = _("Very Small") .. " (35%)" },
                { id = "custom", label = _("Custom...") .. " (35%–120%)" },
            }
            local cur_size_id = tostring(cur_pct)
            if cur_size_id ~= "100" and cur_size_id ~= "75" and cur_size_id ~= "55"
                    and cur_size_id ~= "45" and cur_size_id ~= "35" then
                cur_size_id = "custom"
            end
            local size_display = tostring(cur_pct) .. "%"
            table.insert(body_target, makeDropdownRow(
                inner_w,
                _("Toolbar Size"),
                size_display,
                lbl_face, tab_face,
                function()
                    showDropdownPicker(_("Toolbar Size"), size_opts, cur_size_id, function(sid)
                        if sid == "custom" then
                            UIManager:nextTick(function()
                                showCustomScaleDialog(_("Custom Toolbar Size (%)"), cur_pct, theme, _, function(new_pct)
                                    local nv = math.max(35, math.min(120, new_pct)) / 100
                                    G_reader_settings:saveSetting("kopencil_toolbar_scale", nv)
                                    if plugin._toolbar_widget then
                                        plugin:showToolbarPanel()
                                    end
                                    dialog:rebuildInPlace()
                                end)
                            end)
                        else
                            local nv = (tonumber(sid) or 55) / 100
                            G_reader_settings:saveSetting("kopencil_toolbar_scale", nv)
                            if plugin._toolbar_widget then
                                plugin:showToolbarPanel()
                            end
                            dialog:rebuildInPlace()
                        end
                    end, theme)
                end,
                theme
            ))
            table.insert(body_target, makeSep())

            -- 2. Quick access corner pencil icon (toggle + corner dropdown)
            local corner_opts = {
                { id = "bottom_right", label = _("Bottom Right") },
                { id = "bottom_left",  label = _("Bottom Left") },
                { id = "top_right",    label = _("Top Right") },
                { id = "top_left",     label = _("Top Left") },
            }
            local cur_corner = plugin.quick_trigger_corner or "bottom_right"
            table.insert(body_target, ToggleSwitch.buildRow({
                width = inner_w,
                accent_color = theme.accent,
                title = _("Quick access pen icon"),
                subtitle = _("Show a small pen icon at the screen edge to open the panel."),
                checked = plugin.quick_trigger_enabled,
                callback = function(v)
                    plugin.quick_trigger_enabled = v
                    if v then
                        plugin:setupPenInput()
                    end
                    plugin:saveSettings()
                    UIManager:setDirty("all", "ui")
                    dialog:rebuildInPlace()
                end,
            }))
            if plugin.quick_trigger_enabled then
                table.insert(body_target, makeDropdownRow(
                    inner_w,
                    _("Icon Corner"),
                    findLabel(corner_opts, cur_corner),
                    lbl_face, tab_face,
                    function()
                        showDropdownPicker(_("Icon Corner"), corner_opts, cur_corner, function(cid)
                            plugin.quick_trigger_corner = cid
                            plugin:saveSettings()
                            UIManager:setDirty("all", "ui")
                            dialog:rebuildInPlace()
                        end, theme)
                    end,
                    theme
                ))
            end
            table.insert(body_target, makeSep())

            addToggles({
                {
                    title = _("Show Undo on toolbar"),
                    subtitle = _("Show a quick Undo button in the toolbar."),
                    checked = plugin.toolbar_show_undo,
                    callback = function(v)
                        plugin.toolbar_show_undo = v
                        plugin:saveSettings()
                    end,
                },
                {
                    title = _("Hold-to-open toolbar"),
                    subtitle = _("Hold pen still for 0.5s to open the toolbar."),
                    checked = plugin.experimental_color_picker,
                    callback = function(v)
                        plugin.experimental_color_picker = v
                        plugin:saveSettings()
                    end,
                },
                {
                    title = _("Bookmark sync"),
                    subtitle = _("List annotated pages in KOReader Bookmarks."),
                    checked = plugin.experimental_bookmark_sync,
                    callback = function(v)
                        plugin.experimental_bookmark_sync = v
                        plugin:saveSettings()
                        if v then plugin:syncAllBookmarks() else plugin:removeAllPencilBookmarks() end
                    end,
                },
            })

        elseif cur_tab == "drawing" then
            addToggles({
                {
                    title = _("Smart EPUB text tracking"),
                    subtitle = _("Move and scale strokes & thickness with font size."),
                    checked = plugin.smart_epub_reflow,
                    callback = function(v)
                        plugin.smart_epub_reflow = v
                        plugin:saveSettings()
                        UIManager:setDirty(plugin.view, "ui")
                    end,
                },
                {
                    title = _("EPUB tracking report"),
                    subtitle = _("Log font-change tracking to kopencil_reflow_report.txt."),
                    checked = plugin.reflow_debug_report,
                    callback = function(v)
                        plugin:setReflowDebugReport(v)
                    end,
                },
                {
                    title = _("Stylus signal report"),
                    subtitle = _("Log touch & stylus signals to kopencil_input_report.txt."),
                    checked = plugin.input_debug_mode,
                    callback = function(v)
                        plugin:setInputDebugMode(v)
                    end,
                },
                {
                    title = _("Hold to straighten"),
                    subtitle = _("Pause at stroke end to snap lines, boxes & circles."),
                    checked = plugin.hold_to_straighten,
                    callback = function(v)
                        plugin.hold_to_straighten = v
                        plugin:saveSettings()
                    end,
                },
                {
                    title = _("Night mode true colors"),
                    subtitle = _("Keep pen colors natural in night mode."),
                    checked = plugin.night_mode_true_colors,
                    callback = function(v)
                        plugin.night_mode_true_colors = v
                        plugin:saveSettings()
                        UIManager:setDirty(plugin.view, "ui")
                    end,
                },
            })

        elseif cur_tab == "highlight" then
            -- Post-highlight behavior selector (2 clean choices: Direct / Show Options)
            table.insert(body_target, TextWidget:new{
                text = _("After Text Highlight"),
                face = lbl_face,
                bold = true,
                fgcolor = Blitbuffer.COLOR_BLACK,
            })
            table.insert(body_target, VerticalSpan:new{ width = sc(6) })
            local modes = {
                { id = "direct", label = _("Direct Highlight") },
                { id = "menu",   label = _("Show Options") },
            }
            local cur_mode = (plugin.highlight_after_action == "menu") and "menu" or "direct"
            local mw = math.floor((inner_w - tab_gap) / 2)
            local mode_row = HorizontalGroup:new{ align = "center" }
            for i, mdef in ipairs(modes) do
                if i > 1 then table.insert(mode_row, HorizontalSpan:new{ width = tab_gap }) end
                local mid = mdef.id
                table.insert(mode_row, makeChoicePill(mdef.label, mw, sc(32), cur_mode == mid, tab_face, function()
                    plugin.highlight_after_action = mid
                    plugin:saveSettings()
                    dialog:rebuildInPlace()
                end, theme))
            end
            table.insert(body_target, mode_row)
            table.insert(body_target, VerticalSpan:new{ width = sc(10) })
            table.insert(body_target, makeSep())

            addToggles({
                {
                    title = _("Eraser ring cursor"),
                    subtitle = _("Show a ring under the stylus tip while erasing."),
                    checked = plugin.eraser_ring_enabled,
                    callback = function(v)
                        plugin.eraser_ring_enabled = v
                        plugin:saveSettings()
                    end,
                },
                {
                    title = _("Swap Eraser and Highlighter"),
                    subtitle = _("Swap stylus eraser and highlighter button functions."),
                    checked = plugin.swap_eraser_and_highlighter,
                    callback = function(v)
                        plugin.swap_eraser_and_highlighter = v
                        if plugin.resetHardwareToolStates then
                            plugin:resetHardwareToolStates()
                        end
                        plugin:saveSettings()
                    end,
                },
                {
                    title = _("Text highlight (side button)"),
                    subtitle = _("Hold stylus side button to highlight words."),
                    checked = plugin.experimental_text_highlight,
                    callback = function(v)
                        plugin.experimental_text_highlight = v
                        plugin:saveSettings()
                    end,
                },
            })

        elseif cur_tab == "export" then
            table.insert(body_target, TextWidget:new{
                text = _("Export your annotated pages with ink & highlights:"),
                face = sub_face,
                fgcolor = MUTED_TXT,
                max_width = inner_w,
            })
            table.insert(body_target, VerticalSpan:new{ width = sc(12) })

            local function makeExportCard(title_txt, badge_txt, w, primary, on_tap)
                local h = sc(44)
                local bg = primary and theme.accent or theme.tint
                local fg = primary and theme.text_on_accent or CHARCOAL
                local brd = primary and Blitbuffer.COLOR_DARK_GRAY or theme.soft_border
                local badge_w = TextWidget:new{
                    text = badge_txt,
                    face = sub_face,
                    bold = true,
                    fgcolor = primary and theme.text_on_accent or theme.title_color,
                }
                local t_w = TextWidget:new{
                    text = title_txt,
                    face = lbl_face,
                    bold = true,
                    fgcolor = fg,
                    max_width = math.max(60, w - sc(32) - badge_w:getSize().w),
                }
                local sp_w = math.max(sc(6), w - sc(24) - t_w:getSize().w - badge_w:getSize().w)
                local fr = FrameContainer:new{
                    width = w, height = h,
                    bordersize = 1,
                    color = brd,
                    background = bg,
                    radius = sc(12),
                    padding_left = sc(12), padding_right = sc(12),
                    padding_top = 0, padding_bottom = 0,
                    [1] = CenterContainer:new{
                        dimen = Geom:new{ w = w - sc(24), h = h - 2 },
                        [1] = HorizontalGroup:new{
                            align = "center",
                            t_w,
                            HorizontalSpan:new{ width = sp_w },
                            badge_w,
                        },
                    },
                }
                local cont = InputContainer:new{ dimen = Geom:new{ w = w, h = h }, [1] = fr }
                cont.ges_events = { Tap = { GestureRange:new{ ges = "tap", range = function() return cont.dimen end } } }
                function cont:paintTo(bb, x, y)
                    self.dimen = Geom:new{ x = x, y = y, w = w, h = h }
                    fr:paintTo(bb, x, y)
                end
                function cont:onTap() on_tap(); return true end
                return cont
            end

            local function runExport(fn)
                UIManager:close(dialog)
                UIManager:nextTick(fn)
            end

            table.insert(body_target, makeExportCard(_("Export current page (PDF)"), "PDF ›", inner_w, true, function()
                runExport(function() plugin:exportCurrentPagePDF() end)
            end))
            table.insert(body_target, VerticalSpan:new{ width = sc(8) })
            table.insert(body_target, makeExportCard(_("Export page range (PDF)..."), "PDF ›", inner_w, false, function()
                runExport(function() plugin:exportRangePDF() end)
            end))
            table.insert(body_target, VerticalSpan:new{ width = sc(8) })
            table.insert(body_target, makeExportCard(_("Export whole book (PDF)"), "PDF ›", inner_w, false, function()
                runExport(function() plugin:exportWholeBookPDF() end)
            end))
            table.insert(body_target, VerticalSpan:new{ width = sc(12) })

            local half_gap = sc(8)
            local half_w = math.floor((inner_w - half_gap) / 2)
            table.insert(body_target, HorizontalGroup:new{
                align = "center",
                makeExportCard(_("Current page (PNG)"), "PNG", half_w, false, function()
                    runExport(function() plugin:exportCurrentPagePNG() end)
                end),
                HorizontalSpan:new{ width = half_gap },
                makeExportCard(_("Annotated pages (PNG)"), "PNG", inner_w - half_w - half_gap, false, function()
                    runExport(function() plugin:exportAllAnnotatedPagesPNG() end)
                end),
            })

        elseif cur_tab == "about" then
            local ver = (plugin.getVersion and plugin:getVersion()) or "1.02"
            local about_card_inner = VerticalGroup:new{ align = "left" }
            table.insert(about_card_inner, TextWidget:new{
                text = "KOPencil  v" .. tostring(ver),
                face = title_face,
                bold = true,
                fgcolor = theme.title_color,
                max_width = inner_w - sc(24),
            })
            table.insert(about_card_inner, VerticalSpan:new{ width = sc(6) })
            table.insert(about_card_inner, TextWidget:new{
                text = _("Author") .. ":  yanllsama",
                face = lbl_face,
                bold = true,
                fgcolor = CHARCOAL,
                max_width = inner_w - sc(24),
            })
            table.insert(about_card_inner, VerticalSpan:new{ width = sc(4) })
            table.insert(about_card_inner, TextWidget:new{
                text = "GitHub:  github.com/yanllsama/kopencil.koplugin",
                face = sub_face,
                fgcolor = MUTED_TXT,
                max_width = inner_w - sc(24),
            })
            table.insert(about_card_inner, VerticalSpan:new{ width = sc(8) })
            table.insert(about_card_inner, TextWidget:new{
                text = _("Smart EPUB & PDF stylus annotation plugin for KOReader."),
                face = sub_face,
                fgcolor = CHARCOAL,
                max_width = inner_w - sc(24),
            })
            table.insert(body_target, FrameContainer:new{
                width = inner_w,
                bordersize = 1,
                color = theme.soft_border,
                background = SURFACE_BG,
                radius = sc(12),
                padding = sc(12),
                margin = 0,
                [1] = about_card_inner,
            })
            table.insert(body_target, VerticalSpan:new{ width = sc(10) })
            table.insert(body_target, ToggleSwitch.buildRow({
                width = inner_w,
                accent_color = theme.accent,
                title = _("Automatic update check"),
                subtitle = _("Check GitHub once a day when Wi-Fi is connected."),
                checked = (plugin.auto_update_check ~= false),
                callback = function(v)
                    plugin.auto_update_check = v
                    plugin:saveSettings()
                end,
            }))
            table.insert(body_target, VerticalSpan:new{ width = sc(10) })
            local upd_btn = ButtonTable:new{
                width = inner_w,
                shrink_unneeded_width = false,
                buttons = {
                    {
                        {
                            text = _("Check for Updates"),
                            callback = function()
                                UIManager:close(dialog)
                                UIManager:nextTick(function()
                                    if plugin.checkForUpdates then
                                        plugin:checkForUpdates(false)
                                    end
                                end)
                            end,
                        },
                    },
                },
            }
            table.insert(body_target, upd_btn)
        end

        -- Standardize window height across ALL 4 tabs (locked to the tallest tab so zero resizing/ghosting!)
        local std_h = math.min(math.floor(sh * 0.54), sc(430))
        local actual_h = tab_body:getSize().h
        local box_h = math.max(std_h, fixed_body_h or 0, actual_h)
        if fixed_body_h and actual_h > fixed_body_h then
            fixed_body_h = actual_h
        end
        table.insert(body, TopContainer:new{
            dimen = Geom:new{ w = inner_w, h = box_h },
            [1] = tab_body,
        })

        table.insert(body, VerticalSpan:new{ width = sc(12) })
        local footer = ButtonTable:new{
            width = inner_w,
            shrink_unneeded_width = false,
            buttons = {
                {
                    {
                        text = _("KOReader KOPencil Menu"),
                        callback = function()
                            UIManager:close(dialog)
                            UIManager:nextTick(function() plugin:openKOReaderPencilMenu() end)
                        end,
                    },
                    {
                        text = _("Close"),
                        callback = function() UIManager:close(dialog) end,
                    },
                },
            },
        }
        table.insert(body, footer)

        return FrameContainer:new{
            bordersize = Size.border.window,
            color = theme.accent,
            background = Blitbuffer.COLOR_WHITE,
            radius = sc(16),
            padding = pad,
            [1] = body,
        }
    end

    -- Pre-measure all 5 tabs once so every tab has the EXACT same pixel height (zero ghosting!)
    do
        local max_tab_h = 0
        local orig_qt = plugin.quick_trigger_enabled
        for _, tid in ipairs({ "general", "drawing", "highlight", "export", "about" }) do
            if tid == "general" then
                -- Measure general tab at its tallest state (including corner dropdown row)
                plugin.quick_trigger_enabled = true
            end
            local probe = buildCard(tid)
            if tid == "general" then
                plugin.quick_trigger_enabled = orig_qt
            end
            if probe then
                local ph = probe:getSize().h
                if ph > max_tab_h then max_tab_h = ph end
                if probe.free then probe:free() end
            end
        end
        local base_probe = buildCard("export")
        local base_total = base_probe and base_probe:getSize().h or 0
        local base_std = math.min(math.floor(sh * 0.54), sc(430))
        if base_probe and base_probe.free then base_probe:free() end
        if max_tab_h > base_total then
            fixed_body_h = base_std + (max_tab_h - base_total)
        else
            fixed_body_h = base_std
        end
    end

    local card = buildCard()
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
    function dialog:rebuildInPlace()
        local old_dimen = self._card and self._card.dimen and self._card.dimen:copy()
        local new_card = buildCard()
        self._card = new_card
        self[1] = CenterContainer:new{
            dimen = Geom:new{ w = sw, h = sh },
            [1] = new_card,
        }
        -- Zero-flash tab switch (Ink-Away style): union old+new dimen so zero ghosting can remain
        local new_dimen = self._card.dimen or self.dimen
        local dirty_region = (old_dimen and new_dimen) and old_dimen:combine(new_dimen) or new_dimen
        UIManager:setDirty("all", function() return "ui", dirty_region end)
    end
    function dialog:onShow()
        UIManager:setDirty(self, function() return "flashui", self._card.dimen or self.dimen end)
        return true
    end
    function dialog:onCloseWidget()
        UIManager:setDirty("all", function() return "ui", self._card.dimen or self.dimen end)
    end
    function dialog:onTapClose(_, ges)
        local c = self._card
        if ges and ges.pos and c and c.dimen then
            local x, y = ges.pos.x, ges.pos.y
            if x >= c.dimen.x and x < c.dimen.x + c.dimen.w
                    and y >= c.dimen.y and y < c.dimen.y + c.dimen.h then
                return false
            end
        end
        UIManager:close(self)
        return true
    end

    UIManager:show(dialog)
    return dialog
end

return SettingsUI
