--[[--
Safe Atomic Storage, Book Move/Delete Follow, and Annotated Page PNG Export
for KOPencil (kopencil.koplugin) — Author: yanllsama.

LuaJIT / Lua 5.1 compatible.
@module kopencil.lib.storage
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local DataStorage = require("datastorage")
local Device = require("device")
local Screen = Device.screen
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")

local Storage = {}
local _follow_installed = false

--- Atomically write a Lua table/string to `filepath`:
--  1. Write to `filepath .. ".tmp"`
--  2. Keep previous valid file as `filepath .. ".old"`
--  3. Rename `.tmp` into `filepath`
function Storage.atomicWrite(filepath, content)
    if not filepath then return false, "no filepath" end
    local tmp = filepath .. ".tmp"
    local old = filepath .. ".old"

    local f, err = io.open(tmp, "wb")
    if not f then
        return false, err
    end
    local ok_w, w_err = f:write(content)
    f:flush()
    f:close()
    if not ok_w then
        os.remove(tmp)
        return false, w_err
    end

    -- Preserve existing file as .old backup
    local existing = io.open(filepath, "rb")
    if existing then
        existing:close()
        os.remove(old)
        os.rename(filepath, old)
    end

    local ok_r, r_err = os.rename(tmp, filepath)
    if not ok_r then
        -- Attempt direct overwrite fallback if rename failed across filesystems
        local f2, err2 = io.open(filepath, "wb")
        if f2 then
            f2:write(content)
            f2:flush()
            f2:close()
            os.remove(tmp)
            return true
        end
        return false, r_err or err2
    end
    return true
end

--- Load a Lua data file with automatic fallback to `.old` if the main file is corrupt.
function Storage.safeLoadLua(filepath)
    if not filepath then return nil, "no filepath" end
    local function tryLoad(p)
        local f = io.open(p, "r")
        if not f then return nil, "missing" end
        f:close()
        local ok, data = pcall(dofile, p)
        if ok and type(data) == "table" then
            return data, nil
        end
        return nil, data
    end

    local data, err = tryLoad(filepath)
    if data then return data, false end

    local old = filepath .. ".old"
    local old_data = tryLoad(old)
    if old_data then
        logger.warn("Pencil: recovered strokes from .old backup:", old)
        return old_data, true
    end
    return nil, err
end

--- Copy a file cleanly in binary chunks.
local function copyFile(src, dst)
    local fin = io.open(src, "rb")
    if not fin then return false end
    local content = fin:read("*a")
    fin:close()
    local fout = io.open(dst, "wb")
    if not fout then return false end
    fout:write(content or "")
    fout:close()
    return true
end

--- Install a safe hook on DocSettings so kokopencil_strokes.lua follows the book
--  when KOReader moves, renames, copies, or deletes a book.
function Storage.installBookFollow()
    if _follow_installed then return end
    _follow_installed = true

    local ok_ds, DocSettings = pcall(require, "docsettings")
    if not (ok_ds and DocSettings) then return end

    -- Hook updateLocation(old_path, new_path, is_copy) if present
    if type(DocSettings.updateLocation) == "function" then
        local orig_update = DocSettings.updateLocation
        DocSettings.updateLocation = function(old_path, new_path, is_copy, ...)
            local old_sdr = old_path and DocSettings:findSidecarDir(old_path) or nil
            local res = { orig_update(old_path, new_path, is_copy, ...) }
            pcall(function()
                if not old_sdr then return end
                local new_sdr = new_path and DocSettings:getSidecarDir(new_path) or nil
                local files = { "kopencil_strokes.lua", "kopencil_strokes.lua.old" }
                for _, fname in ipairs(files) do
                    local sp = old_sdr .. "/" .. fname
                    local f = io.open(sp, "r")
                    if f then
                        f:close()
                        if new_sdr then
                            lfs.mkdir(new_sdr)
                            local dp = new_sdr .. "/" .. fname
                            if is_copy then
                                copyFile(sp, dp)
                            else
                                if not os.rename(sp, dp) then
                                    if copyFile(sp, dp) then os.remove(sp) end
                                end
                            end
                        elseif not is_copy then
                            os.remove(sp)
                        end
                    end
                end
            end)
            return unpack(res)
        end
    end
end

local function sanitizeFilename(name)
    if not name or name == "" then return "book" end
    local s = name:gsub("[^%w%-%_%. ]", "_")
    s = s:gsub("%s+", "_")
    if #s > 60 then s = s:sub(1, 60) end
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
    return dir
end

--- Render and export the currently displayed page (book text + highlights + pencil ink)
--  as a crisp PNG file.
function Storage.exportCurrentPagePNG(ui, plugin)
    if not (ui and ui.view and Screen and Screen.bb) then
        return nil, "view unavailable"
    end
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    local page = plugin:getCurrentPage()
    local dir = getExportDir(ui)
    local ts = os.date("%Y%m%d_%H%M%S")
    local out_path = string.format("%s/page_%s_%s.png", dir, tostring(page or 1), ts)

    local bb = Blitbuffer.new(sw, sh, Screen.bb:getType())
    if not bb then
        return nil, "buffer allocation failed"
    end

    local ok, err = pcall(function()
        ui.view:paintTo(bb, 0, 0)
        bb:writePNG(out_path)
    end)
    bb:free()

    if not ok then
        return nil, tostring(err)
    end
    return out_path
end

--- Export all pages that have pencil strokes in the current book as PNGs.
--  Navigates cleanly through annotated pages and restores the original page.
function Storage.exportAllAnnotatedPagesPNG(ui, plugin)
    if not (ui and ui.view and ui.document and plugin) then
        return 0, nil, "view unavailable"
    end
    local pages_map = {}
    local pages_list = {}
    for _, stroke in ipairs(plugin.strokes or {}) do
        local p = plugin:getStrokeCurrentPage(stroke)
        if type(p) == "number" and not pages_map[p] then
            pages_map[p] = true
            pages_list[#pages_list + 1] = p
        end
    end
    if #pages_list == 0 then
        return 0, nil, "no_strokes"
    end
    table.sort(pages_list)

    local dir = getExportDir(ui)
    local orig_page = plugin:getCurrentPage()
    local Event = require("ui/event")
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    local exported = 0

    for _, p in ipairs(pages_list) do
        local ok_go = pcall(function()
            if ui.paging then
                ui:handleEvent(Event:new("GotoPage", p))
            else
                ui:handleEvent(Event:new("GotoPage", p))
            end
        end)
        if ok_go then
            local bb = Blitbuffer.new(sw, sh, Screen.bb:getType())
            if bb then
                local out_path = string.format("%s/page_%04d.png", dir, p)
                local ok_w = pcall(function()
                    ui.view:paintTo(bb, 0, 0)
                    bb:writePNG(out_path)
                end)
                bb:free()
                if ok_w then exported = exported + 1 end
            end
        end
    end

    -- Restore original page
    if type(orig_page) == "number" then
        pcall(function() ui:handleEvent(Event:new("GotoPage", orig_page)) end)
    end

    return exported, dir, nil
end

return Storage
