--[[--
PDF & PNG Exporter for KOPencil (kopencil.koplugin) — Author: yanllsama.
Pure-Lua PDF 1.4 writer embedding crisp JPEG-encoded screen renders (book text +
KOReader highlights + KOPencil strokes) with zero external dependencies and low RAM
usage (frees each page buffer immediately).

Supports:
  - Single current page PDF
  - Specific screen-page range PDF (e.g. "15-20")
  - Entire book PDF
  - Current page PNG & all annotated pages PNG

LuaJIT / Lua 5.1 compatible.
@module kopencil.lib.pdf_export
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local DataStorage = require("datastorage")
local Device = require("device")
local Event = require("ui/event")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local Screen = Device.screen
local UIManager = require("ui/uimanager")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")

local PDFExport = {}

local JPEG_QUALITY = 85

local function sanitizeFilename(name)
    if not name or name == "" then return "book" end
    local s = name:gsub("[^%w%-%_%. ]", "_")
    s = s:gsub("%s+", "_")
    if #s > 55 then s = s:sub(1, 55) end
    return s
end

local function getExportDir(ui)
    local base = DataStorage:getDataDir() .. "/pencil_exports"
    lfs.mkdir(base)
    local doc_file = ui and ui.document and ui.document.file or "book"
    local basename = doc_file:match("([^/\\]+)$") or "book"
    basename = basename:gsub("%.[^%.]+$", "")
    local dir = base .. "/" .. sanitizeFilename(basename)
    lfs.mkdir(dir)
    return dir, sanitizeFilename(basename)
end

-- Render a single currently displayed screen into a JPEG byte string (freed immediately).
local function captureCurrentScreenJPEG(ui, tmp_path)
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    local bb = Blitbuffer.new(sw, sh, Screen.bb:getType())
    if not bb then
        return nil, 0, 0, "buffer allocation failed"
    end
    local ok, err = pcall(function()
        ui.view:paintTo(bb, 0, 0)
        bb:writeJPG(tmp_path, JPEG_QUALITY)
    end)
    bb:free()
    if not ok then
        os.remove(tmp_path)
        return nil, 0, 0, tostring(err)
    end
    local f = io.open(tmp_path, "rb")
    if not f then
        os.remove(tmp_path)
        return nil, 0, 0, "failed to read temp jpg"
    end
    local data = f:read("*a")
    f:close()
    os.remove(tmp_path)
    if not data or #data < 16 then
        return nil, 0, 0, "empty jpg output"
    end
    return data, sw, sh, nil
end

-- Detect whether a JPEG byte stream is 1-channel grayscale or 3-channel RGB by reading SOF marker.
local function detectJPEGColorSpace(jpg)
    local i = 3
    local len = #jpg
    while i < len - 9 do
        if jpg:byte(i) == 0xFF then
            local marker = jpg:byte(i + 1)
            -- SOF0..SOF3 markers
            if marker == 0xC0 or marker == 0xC1 or marker == 0xC2 or marker == 0xC3 then
                local comps = jpg:byte(i + 9)
                if comps == 1 then return "/DeviceGray" end
                return "/DeviceRGB"
            end
            if marker == 0xD9 or marker == 0xDA then break end
            local seg_len = jpg:byte(i + 2) * 256 + jpg:byte(i + 3)
            i = i + 2 + seg_len
        else
            i = i + 1
        end
    end
    return "/DeviceRGB"
end

-- Build a valid PDF 1.4 file on disk from a list of page numbers by streaming each page
-- directly to disk so large books never accumulate full-book images in RAM.
local function writePagesToPDF(ui, plugin, pages_list, out_pdf_path)
    local f, err = io.open(out_pdf_path, "wb")
    if not f then return 0, tostring(err) end

    local tmp_jpg = out_pdf_path .. ".tmp.jpg"
    local orig_page = plugin:getCurrentPage()
    local offsets = {}
    local page_obj_ids = {}
    local next_obj_id = 3 -- 1 = Catalog, 2 = Pages

    local function writeStr(s)
        f:write(s)
    end
    local function startObj(id)
        offsets[id] = f:seek()
        writeStr(string.format("%d 0 obj\n", id))
    end
    local function endObj()
        writeStr("\nendobj\n")
    end

    writeStr("%PDF-1.4\n%\xE2\xE3\xCF\xD3\n")

    local written_count = 0
    for idx, pno in ipairs(pages_list) do
        if type(pno) == "number" and pno >= 1 then
            if #pages_list > 1 or pno ~= orig_page then
                pcall(function() ui:handleEvent(Event:new("GotoPage", pno)) end)
            end
            local jpg, w, h = captureCurrentScreenJPEG(ui, tmp_jpg)
            if jpg and w > 0 and h > 0 then
                local img_id = next_obj_id
                local content_id = next_obj_id + 1
                local page_id = next_obj_id + 2
                next_obj_id = next_obj_id + 3

                -- PDF page dimensions in points (72 dpi scaled proportionally, ~595pt wide A4 aspect)
                local pt_w = 595.0
                local pt_h = pt_w * (h / w)
                local cs = detectJPEGColorSpace(jpg)

                -- Image XObject
                startObj(img_id)
                writeStr(string.format(
                    "<< /Type /XObject /Subtype /Image /Width %d /Height %d /ColorSpace %s /BitsPerComponent 8 /Filter /DCTDecode /Length %d >>\nstream\n",
                    w, h, cs, #jpg
                ))
                writeStr(jpg)
                writeStr("\nendstream")
                endObj()

                -- Content stream placing image full-bleed on page
                local stream = string.format("q %.2f 0 0 %.2f 0 0 cm /Im0 Do Q", pt_w, pt_h)
                startObj(content_id)
                writeStr(string.format("<< /Length %d >>\nstream\n%s\nendstream", #stream, stream))
                endObj()

                -- Page object
                startObj(page_id)
                writeStr(string.format(
                    "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 %.2f %.2f] /Resources << /XObject << /Im0 %d 0 R >> >> /Contents %d 0 R >>",
                    pt_w, pt_h, img_id, content_id
                ))
                endObj()

                page_obj_ids[#page_obj_ids + 1] = page_id
                written_count = written_count + 1
            end
        end
        if idx % 10 == 0 then
            collectgarbage("step", 200)
        end
    end

    -- Restore original page
    if #pages_list > 1 and type(orig_page) == "number" then
        pcall(function() ui:handleEvent(Event:new("GotoPage", orig_page)) end)
    end

    if written_count == 0 then
        f:close()
        os.remove(out_pdf_path)
        return 0, "no pages captured"
    end

    -- 2 0 obj: Pages tree
    local kids = {}
    for _, pid in ipairs(page_obj_ids) do
        kids[#kids + 1] = string.format("%d 0 R", pid)
    end
    startObj(2)
    writeStr(string.format("<< /Type /Pages /Kids [ %s ] /Count %d >>", table.concat(kids, " "), #page_obj_ids))
    endObj()

    -- 1 0 obj: Catalog
    startObj(1)
    writeStr("<< /Type /Catalog /Pages 2 0 R >>")
    endObj()

    -- Cross-reference table
    local xref_pos = f:seek()
    local total_objs = next_obj_id - 1
    writeStr(string.format("xref\n0 %d\n", total_objs + 1))
    writeStr("0000000000 65535 f \n")
    for id = 1, total_objs do
        writeStr(string.format("%010d 00000 n \n", offsets[id] or 0))
    end
    writeStr(string.format("trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n", total_objs + 1, xref_pos))
    f:close()

    return written_count, nil
end

--- Parse user page range input such as "15-20", "15", or "3, 7-9".
function PDFExport.parsePageRange(input_str, max_pages)
    if not input_str or input_str == "" then return nil end
    local seen = {}
    local out = {}
    for token in input_str:gmatch("[^,;]+") do
        local trimmed = token:match("^%s*(.-)%s*$")
        local a, b = trimmed:match("^(%d+)%s*%-%s*(%d+)$")
        if a and b then
            local p1, p2 = tonumber(a), tonumber(b)
            if p1 > p2 then p1, p2 = p2, p1 end
            p1 = math.max(1, p1)
            p2 = math.min(max_pages, p2)
            for p = p1, p2 do
                if not seen[p] then
                    seen[p] = true
                    out[#out + 1] = p
                end
            end
        else
            local single = tonumber(trimmed)
            if single and single >= 1 and single <= max_pages and not seen[single] then
                seen[single] = true
                out[#out + 1] = single
            end
        end
    end
    table.sort(out)
    return #out > 0 and out or nil
end

function PDFExport.getPageCount(ui)
    if ui and ui.document and ui.document.getPageCount then
        local ok, n = pcall(ui.document.getPageCount, ui.document)
        if ok and type(n) == "number" and n > 0 then return n end
    end
    return 1
end

function PDFExport.exportCurrentPagePDF(ui, plugin, _)
    local dir, base = getExportDir(ui)
    local page = plugin:getCurrentPage() or 1
    local out_path = string.format("%s/%s_sayfa_%s_%s.pdf", dir, base, tostring(page), os.date("%Y%m%d_%H%M%S"))
    local count, err = writePagesToPDF(ui, plugin, { page }, out_path)
    if count > 0 then
        UIManager:show(InfoMessage:new{
            text = string.format(_("PDF exported:\n%s"), out_path),
            timeout = 4,
        })
    else
        UIManager:show(InfoMessage:new{
            text = string.format(_("Export failed: %s"), tostring(err)),
            timeout = 3,
        })
    end
end

function PDFExport.promptAndExportRangePDF(ui, plugin, _)
    local total = PDFExport.getPageCount(ui)
    local cur = plugin:getCurrentPage() or 1
    local default_end = math.min(total, cur + 4)
    local hint = ui.rolling
        and string.format(_("Enter screen page range (1-%d).\nExample: %d-%d\nNote: In EPUB, screen pages depend on your current font size."), total, cur, default_end)
        or string.format(_("Enter page range (1-%d).\nExample: %d-%d"), total, cur, default_end)

    local dlg
    dlg = InputDialog:new{
        title = _("Export Page Range (PDF)"),
        input = string.format("%d-%d", cur, default_end),
        description = hint,
        buttons = {
            {
                {
                    text = _("Cancel"),
                    callback = function() UIManager:close(dlg) end,
                },
                {
                    text = _("Export PDF"),
                    is_enter_default = true,
                    callback = function()
                        local val = dlg:getInputText()
                        UIManager:close(dlg)
                        local pages = PDFExport.parsePageRange(val, total)
                        if not pages then
                            UIManager:show(InfoMessage:new{
                                text = _("Invalid page range."),
                                timeout = 2.5,
                            })
                            return
                        end
                        local dir, base = getExportDir(ui)
                        local tag = string.format("%d-%d", pages[1], pages[#pages])
                        local out_path = string.format("%s/%s_sayfa_%s_%s.pdf", dir, base, tag, os.date("%Y%m%d_%H%M%S"))
                        local busy = InfoMessage:new{
                            text = string.format(_("Exporting %d pages to PDF..."), #pages),
                        }
                        UIManager:show(busy)
                        UIManager:forceRePaint()
                        local count, err = writePagesToPDF(ui, plugin, pages, out_path)
                        UIManager:close(busy)
                        if count > 0 then
                            UIManager:show(InfoMessage:new{
                                text = string.format(_("Exported %d pages to PDF:\n%s"), count, out_path),
                                timeout = 4,
                            })
                        else
                            UIManager:show(InfoMessage:new{
                                text = string.format(_("Export failed: %s"), tostring(err)),
                                timeout = 3,
                            })
                        end
                    end,
                },
            },
        },
    }
    UIManager:show(dlg)
    dlg:onShowKeyboard()
end

function PDFExport.exportWholeBookPDF(ui, plugin, _)
    local total = PDFExport.getPageCount(ui)
    local pages = {}
    for p = 1, total do pages[p] = p end
    local dir, base = getExportDir(ui)
    local out_path = string.format("%s/%s_tam_kitap_%s.pdf", dir, base, os.date("%Y%m%d_%H%M%S"))
    local busy = InfoMessage:new{
        text = string.format(_("Exporting all %d pages to PDF...\nPlease wait."), total),
    }
    UIManager:show(busy)
    UIManager:forceRePaint()
    local count, err = writePagesToPDF(ui, plugin, pages, out_path)
    UIManager:close(busy)
    if count > 0 then
        UIManager:show(InfoMessage:new{
            text = string.format(_("Exported %d pages to PDF:\n%s"), count, out_path),
            timeout = 5,
        })
    else
        UIManager:show(InfoMessage:new{
            text = string.format(_("Export failed: %s"), tostring(err)),
            timeout = 3,
        })
    end
end

return PDFExport
