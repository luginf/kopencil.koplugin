--[[--
Custom Pen Case & "Add / Edit Pen" Studio Dialog for KOPencil (kopencil.koplugin) — Author: yanllsama.

Lets the user create, name, customize, save, and switch between their own favorite
pens (combining pen type, thickness, and any color from the spectrum), persisted in
KOReader's G_reader_settings.

LuaJIT / Lua 5.1 compatible.
@module kopencil.lib.pen_case
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local ButtonTable = require("ui/widget/buttontable")
local CenterContainer = require("ui/widget/container/centercontainer")
local ColorSpectrum = require("lib/color_spectrum")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InputContainer = require("ui/widget/container/inputcontainer")
local InputText = require("ui/widget/inputtext")
local LineWidget = require("ui/widget/linewidget")
local PenEngine = require("lib/pen_engine")
local Size = require("ui/size")
local SliderWidget = require("lib/slider")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local Screen = Device.screen

local PenCase = {}

local SETTINGS_KEY = "kopencil_custom_pens"

local DEFAULT_PENS = {
    { id = "p1", name = "Black Fine",         tool = "pen",         style = "fineliner",   width = 3, color_hex = "#000000" },
    { id = "p2", name = "Blue Fountain",      tool = "pen",         style = "fountain",    width = 4, color_hex = "#0055CC" },
    { id = "p3", name = "Red Note",           tool = "pen",         style = "ballpoint",   width = 3, color_hex = "#D62828" },
    { id = "p4", name = "Yellow Highlighter", tool = "highlighter", style = "marker",      width = 6, color_hex = "#FFDD00" },
}

local DEFAULT_NAME_KEYS = {
    ["Black Fine"] = true,
    ["Blue Fountain"] = true,
    ["Red Note"] = true,
    ["Yellow Highlighter"] = true,
}

local function copyList(list, tr)
    local out = {}
    for i, p in ipairs(list) do
        local pname = p.name
        if tr and type(pname) == "string" and DEFAULT_NAME_KEYS[pname] then
            pname = tr(pname)
        end
        out[i] = {
            id = p.id or ("p" .. tostring(i)),
            name = pname,
            tool = p.tool or "pen",
            style = p.style or "fineliner",
            width = p.width or 3,
            color_hex = p.color_hex or "#000000",
        }
    end
    return out
end

function PenCase.load(tr)
    local saved = G_reader_settings:readSetting(SETTINGS_KEY)
    if type(saved) == "table" and #saved > 0 then
        return copyList(saved, tr)
    end
    return copyList(DEFAULT_PENS, tr)
end

function PenCase.save(pens)
    G_reader_settings:saveSetting(SETTINGS_KEY, copyList(pens))
end

-- Live S-curve preview widget
local PenPreviewWidget = WidgetContainer:extend{
    width = 280,
    height = 48,
    style = "fineliner",
    stroke_width = 3,
    color = nil,
    is_marker = false,
}

function PenPreviewWidget:getSize()
    return Geom:new{ w = self.width, h = self.height }
end

function PenPreviewWidget:paintTo(bb, x, y)
    self.dimen = Geom:new{ x = x, y = y, w = self.width, h = self.height }
    bb:paintRect(x, y, self.width, self.height, Blitbuffer.Color8(0xF7))
    PenEngine.drawPreviewWave(bb, x, y, self.width, self.height,
        self.style, self.stroke_width, self.color or Blitbuffer.COLOR_BLACK, self.is_marker)
end

PenCase.PenPreviewWidget = PenPreviewWidget

local function accentTextColor(col)
    if not col then return Blitbuffer.COLOR_WHITE end
    local r, g, b = PenEngine.colorToRGB(col)
    local lum = 0.299 * (r or 0) + 0.587 * (g or 0) + 0.114 * (b or 0)
    return (lum > 165) and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_WHITE
end

local function makeChip(label, w, h, selected, face, on_tap, accent_col)
    local sel_bg = accent_col or Blitbuffer.COLOR_BLACK
    local sel_fg = accent_col and accentTextColor(accent_col) or Blitbuffer.COLOR_WHITE
    local bw = selected and 1 or Size.border.thin
    local fr = FrameContainer:new{
        width = w, height = h,
        bordersize = bw,
        color = selected and Blitbuffer.COLOR_DARK_GRAY or Blitbuffer.Color8(0xB0),
        background = selected and sel_bg or Blitbuffer.Color8(0xF2),
        radius = math.max(0, math.floor(h / 2) - bw - 1),
        padding = 0, margin = 0,
        [1] = CenterContainer:new{
            dimen = Geom:new{ w = w - bw * 2, h = h - bw * 2 },
            [1] = TextWidget:new{
                text = label,
                face = face,
                bold = selected,
                fgcolor = selected and sel_fg or Blitbuffer.COLOR_BLACK,
                max_width = w - 6,
            },
        },
    }
    local cont
    cont = InputContainer:new{
        dimen = Geom:new{ w = w, h = h },
        [1] = fr,
        ges_events = {
            Tap = { GestureRange:new{ ges = "tap", range = function() return cont.dimen end } },
        },
    }
    -- CRITICAL: Record exact painted screen (x, y) so GestureRange hit-testing works inside modal dialogs!
    function cont:paintTo(bb, x, y)
        self.dimen = Geom:new{ x = x, y = y, w = w, h = h }
        fr:paintTo(bb, x, y)
    end
    function cont:onTap() on_tap(); return true end
    return cont
end

--- Show the "Add Pen" or "Edit Pen" dialog.
-- @param plugin Pencil plugin instance
-- @param tr translation function `_`
-- @param edit_idx optional 1-based index into custom pens (nil = create new pen)
-- @param on_saved optional callback(saved_pen, idx)
function PenCase.showEditor(plugin, tr, edit_idx, on_saved)
    local _ = tr
    local pens = PenCase.load(_)
    local existing = edit_idx and pens[edit_idx] or nil

    local cur_name = existing and existing.name or (_("My Pen") .. " " .. tostring(#pens + 1))
    local cur_style = existing and existing.style or (plugin.current_pen_style or "fineliner")
    local cur_tool = existing and existing.tool or (cur_style == "marker" and "highlighter" or "pen")
    local cur_width = existing and existing.width or (plugin.tool_settings[cur_tool] and plugin.tool_settings[cur_tool].width or 3)
    local cur_hex = existing and existing.color_hex
    if not cur_hex then
        local c = plugin.tool_settings[cur_tool] and plugin.tool_settings[cur_tool].color or Blitbuffer.COLOR_BLACK
        local r, g, b = PenEngine.colorToRGB(c)
        cur_hex = PenEngine.rgbToHex(r, g, b)
    end

    local sw, sh = Screen:getWidth(), Screen:getHeight()
    local sc = function(v) return Screen:scaleBySize(v) end
    local dlg_w = math.min(sw - sc(32), sc(420))
    local pad = sc(16)
    local inner_w = dlg_w - pad * 2
    local dialog

    local title_face = Font:getFace("cfont", 19)
    local lbl_face = Font:getFace("infofont", 12)
    local chip_face = Font:getFace("infofont", 13)

    local all_styles = {
        { id = "fineliner",   label = _("Fineliner"),   tool = "pen" },
        { id = "ballpoint",   label = _("Ballpoint"),   tool = "pen" },
        { id = "fountain",    label = _("Fountain"),    tool = "pen" },
        { id = "calligraphy", label = _("Calligraphy"), tool = "pen" },
        { id = "pencil",      label = _("Graphite"),    tool = "pen" },
        { id = "marker",      label = _("Marker"),      tool = "highlighter" },
    }

    local quick_hexes = { "#000000", "#D62828", "#0055CC", "#008B55", "#E87A00", "#8B2FC9", "#FFDD00" }

    local function buildCard()
        local cur_col = PenEngine.hexToColor(cur_hex) or Blitbuffer.COLOR_BLACK
        local body = VerticalGroup:new{ align = "left" }

        -- Title
        table.insert(body, TextWidget:new{
            text = existing and _("Edit Pen") or _("Add Custom Pen"),
            face = title_face,
            bold = true,
            fgcolor = Blitbuffer.COLOR_BLACK,
        })
        table.insert(body, VerticalSpan:new{ width = sc(8) })

        -- Live S-curve preview box
        local preview = PenPreviewWidget:new{
            width = inner_w - 2,
            height = sc(52),
            style = cur_style,
            stroke_width = cur_width,
            color = cur_col,
            is_marker = (cur_tool == "highlighter"),
        }
        table.insert(body, FrameContainer:new{
            bordersize = Size.border.thin,
            color = Blitbuffer.Color8(0xB8),
            radius = sc(10),
            padding = 0, margin = 0,
            [1] = preview,
        })
        table.insert(body, VerticalSpan:new{ width = sc(10) })

        -- Modern centered Pen Name modal dialog (always renders ABOVE PopupPanel & Edit Pen!)
        local name_btn = makeChip(_("Name") .. ": " .. cur_name, inner_w, sc(32), false, chip_face, function()
            local sw2, sh2 = Screen:getWidth(), Screen:getHeight()
            local mw = math.min(sw2 - sc(36), sc(380))
            local mpad = sc(18)
            local miw = mw - mpad * 2
            local ndlg, input_box, card_frame

            local function closeNameDlg()
                if not ndlg then return end
                local d = ndlg
                ndlg = nil
                if input_box and input_box.onCloseKeyboard then
                    pcall(input_box.onCloseKeyboard, input_box)
                end
                UIManager:close(d)
            end

            local function commitName()
                local txt = input_box and input_box:getText() or ""
                closeNameDlg()
                if txt and txt:match("%S") then
                    cur_name = txt:match("^%s*(.-)%s*$")
                    dialog:rebuildInPlace()
                end
            end

            -- Pre-create modal container so InputText has a valid `parent = ndlg` at init time!
            ndlg = InputContainer:new{
                modal = true,
                dimen = Geom:new{ x = 0, y = 0, w = sw2, h = sh2 },
                key_events = {
                    Close = { { "Back" } },
                },
                ges_events = {
                    TapClose = { GestureRange:new{ ges = "tap", range = function() return ndlg and ndlg.dimen or Geom:new{ x = 0, y = 0, w = sw2, h = sh2 } end } },
                },
            }

            input_box = InputText:new{
                text = cur_name,
                face = Font:getFace("cfont", 19),
                width = miw - sc(18),
                focused = true,
                scroll = false,
                allow_newline = false,
                parent = ndlg,
                enter_callback = commitName,
            }

            local btn_gap = sc(10)
            local bw2 = math.floor((miw - btn_gap) / 2)
            local card_inner = VerticalGroup:new{
                align = "left",
                TextWidget:new{
                    text = _("Pen Name"),
                    face = title_face,
                    bold = true,
                    fgcolor = Blitbuffer.COLOR_BLACK,
                },
                VerticalSpan:new{ width = sc(12) },
                FrameContainer:new{
                    width = miw,
                    bordersize = Size.border.thin,
                    color = Blitbuffer.Color8(0x70),
                    background = Blitbuffer.COLOR_WHITE,
                    radius = sc(10),
                    padding = sc(8),
                    margin = 0,
                    [1] = input_box,
                },
                VerticalSpan:new{ width = sc(14) },
                HorizontalGroup:new{
                    align = "center",
                    makeChip(_("Cancel"), bw2, sc(38), false, chip_face, closeNameDlg),
                    HorizontalSpan:new{ width = btn_gap },
                    makeChip(_("OK"), bw2, sc(38), true, chip_face, commitName, cur_col),
                },
            }

            card_frame = FrameContainer:new{
                width = mw,
                bordersize = Size.border.window,
                color = cur_col,
                background = Blitbuffer.COLOR_WHITE,
                radius = sc(16),
                padding = mpad,
                [1] = card_inner,
            }

            -- Center perfectly horizontally & vertically in the upper 56% above the on-screen keyboard
            local avail_h = math.max(sc(220), math.floor(sh2 * 0.56))
            ndlg[1] = CenterContainer:new{
                dimen = Geom:new{ w = sw2, h = avail_h },
                [1] = card_frame,
            }
            ndlg._card = card_frame
            local orig_card_paint = card_frame.paintTo
            function card_frame:paintTo(bb, x, y)
                local sz = self:getSize()
                ndlg._card_rect = Geom:new{ x = x, y = y, w = sz.w, h = sz.h }
                return orig_card_paint(self, bb, x, y)
            end
            ndlg.onCloseDialog = closeNameDlg
            function ndlg:onClose()
                closeNameDlg()
                return true
            end
            function ndlg:onTapClose(_, ges)
                local c = self._card_rect or (self._card and self._card.dimen)
                if ges and ges.pos and c then
                    local x, y = ges.pos.x, ges.pos.y
                    if x >= c.x and x < c.x + c.w and y >= c.y and y < c.y + c.h then
                        return false
                    end
                end
                closeNameDlg()
                return true
            end
            function ndlg:onShow()
                UIManager:setDirty(self, function() return "flashui", self._card.dimen or self.dimen end)
                if input_box and input_box.onShowKeyboard then
                    pcall(input_box.onShowKeyboard, input_box)
                end
                return true
            end
            function ndlg:onCloseWidget()
                if input_box and input_box.onCloseKeyboard then
                    pcall(input_box.onCloseKeyboard, input_box)
                end
                UIManager:setDirty("all", function() return "ui", self._card.dimen or self.dimen end)
            end
            UIManager:show(ndlg)
        end)
        table.insert(body, name_btn)
        table.insert(body, VerticalSpan:new{ width = sc(10) })

        -- Pen Type grid (2 rows x 3 chips)
        table.insert(body, TextWidget:new{ text = _("PEN TYPE"), face = lbl_face, bold = true, fgcolor = Blitbuffer.COLOR_DARK_GRAY })
        table.insert(body, VerticalSpan:new{ width = sc(5) })
        local gap = sc(6)
        local cw = math.floor((inner_w - gap * 2) / 3)
        for row_idx = 0, 1 do
            local r = HorizontalGroup:new{ align = "center" }
            for col_idx = 1, 3 do
                local st = all_styles[row_idx * 3 + col_idx]
                if col_idx > 1 then table.insert(r, HorizontalSpan:new{ width = gap }) end
                local sid, stool = st.id, st.tool
                table.insert(r, makeChip(st.label, cw, sc(30), cur_style == sid, chip_face, function()
                    cur_style = sid
                    cur_tool = stool
                    dialog:rebuildInPlace()
                end, cur_col))
            end
            table.insert(body, r)
            if row_idx == 0 then table.insert(body, VerticalSpan:new{ width = sc(6) }) end
        end
        table.insert(body, VerticalSpan:new{ width = sc(10) })

        -- Width slider
        local w_lbl = TextWidget:new{
            text = _("PEN SIZE") .. "  " .. tostring(cur_width) .. " px",
            face = lbl_face,
            bold = true,
            fgcolor = Blitbuffer.COLOR_DARK_GRAY,
        }
        table.insert(body, w_lbl)
        table.insert(body, VerticalSpan:new{ width = sc(5) })
        local step_sz = sc(30)
        local slider
        slider = SliderWidget:new{
            width = math.max(80, inner_w - step_sz * 2 - sc(12)),
            height = sc(24),
            min_val = 1,
            max_val = 15,
            value = cur_width,
            callback = function(v)
                cur_width = v
                preview.stroke_width = v
                w_lbl:setText(_("PEN SIZE") .. "  " .. tostring(v) .. " px")
                UIManager:setDirty(dialog, function() return "ui", dialog._card.dimen end)
            end,
        }
        local srow = HorizontalGroup:new{
            align = "center",
            makeChip("−", step_sz, step_sz, false, chip_face, function() slider:setValue(slider.value - 1, false) end),
            HorizontalSpan:new{ width = sc(6) },
            slider,
            HorizontalSpan:new{ width = sc(6) },
            makeChip("+", step_sz, step_sz, false, chip_face, function() slider:setValue(slider.value + 1, false) end),
        }
        table.insert(body, srow)
        table.insert(body, VerticalSpan:new{ width = sc(10) })

        -- Color swatches + Spectrum button
        table.insert(body, TextWidget:new{ text = _("PEN COLOR") .. "  " .. cur_hex, face = lbl_face, bold = true, fgcolor = Blitbuffer.COLOR_DARK_GRAY })
        table.insert(body, VerticalSpan:new{ width = sc(6) })
        local dot_sz = sc(34)
        local c_count = #quick_hexes + 1
        local cgap = math.max(3, math.floor((inner_w - dot_sz * c_count) / (c_count - 1)))
        local crow = HorizontalGroup:new{ align = "center" }
        for i, hx in ipairs(quick_hexes) do
            if i > 1 then table.insert(crow, HorizontalSpan:new{ width = cgap }) end
            local col = PenEngine.hexToColor(hx)
            local sel = (string.upper(cur_hex) == string.upper(hx))
            local bw = sel and 3 or 1
            local dot = InputContainer:new{
                dimen = Geom:new{ w = dot_sz, h = dot_sz },
                [1] = FrameContainer:new{
                    width = dot_sz, height = dot_sz,
                    bordersize = bw,
                    color = Blitbuffer.COLOR_BLACK,
                    background = col,
                    radius = math.max(0, math.floor(dot_sz / 2) - bw - 1),
                    padding = 0, margin = 0,
                    [1] = WidgetContainer:new{ dimen = Geom:new{ w = dot_sz - bw * 2, h = dot_sz - bw * 2 } },
                },
            }
            dot.ges_events = { Tap = { GestureRange:new{ ges = "tap", range = function() return dot.dimen end } } }
            function dot:onTap()
                cur_hex = hx
                dialog:rebuildInPlace()
                return true
            end
            table.insert(crow, dot)
        end
        table.insert(crow, HorizontalSpan:new{ width = cgap })
        table.insert(crow, makeChip("+", dot_sz, dot_sz, false, chip_face, function()
            ColorSpectrum.show{
                title = _("Color Spectrum"),
                initial_color = PenEngine.hexToColor(cur_hex),
                tr = _,
                on_pick = function(_, hex)
                    cur_hex = hex
                    dialog:rebuildInPlace()
                end,
            }
        end))
        table.insert(body, crow)
        table.insert(body, VerticalSpan:new{ width = sc(14) })

        -- Action buttons
        local btns = {
            { text = _("Cancel"), callback = function() UIManager:close(dialog) end },
        }
        if existing and #pens > 1 then
            table.insert(btns, {
                text = _("Delete"),
                callback = function()
                    table.remove(pens, edit_idx)
                    PenCase.save(pens)
                    UIManager:close(dialog)
                    if on_saved then on_saved(nil, nil) end
                end,
            })
        end
        table.insert(btns, {
            text = _("Save Pen"),
            is_enter_default = true,
            callback = function()
                local entry = {
                    id = existing and existing.id or ("p" .. tostring(os.time()) .. tostring(#pens + 1)),
                    name = cur_name,
                    tool = cur_tool,
                    style = cur_style,
                    width = cur_width,
                    color_hex = cur_hex,
                }
                local target_idx = edit_idx
                if existing then
                    pens[edit_idx] = entry
                else
                    pens[#pens + 1] = entry
                    target_idx = #pens
                end
                PenCase.save(pens)
                UIManager:close(dialog)
                if on_saved then on_saved(entry, target_idx) end
            end,
        })
        table.insert(body, ButtonTable:new{
            width = inner_w,
            shrink_unneeded_width = false,
            buttons = { btns },
        })

        return FrameContainer:new{
            bordersize = Size.border.window,
            color = Blitbuffer.COLOR_BLACK,
            background = Blitbuffer.COLOR_WHITE,
            radius = sc(16),
            padding = pad,
            [1] = body,
        }
    end

    local card = buildCard()
    -- Must be `modal = true` so Edit Pen stacks ABOVE modal PopupPanel/QuickPenCase,
    -- and child Pen Name dialog + VirtualKeyboard also use `modal = true` so they stack ABOVE Edit Pen!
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
        local nc = buildCard()
        self._card = nc
        self[1] = CenterContainer:new{ dimen = Geom:new{ w = sw, h = sh }, [1] = nc }
        UIManager:setDirty(self, function() return "ui", self._card.dimen or self.dimen end)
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

return PenCase
