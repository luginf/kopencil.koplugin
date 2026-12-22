--[[--
Safe GitHub Releases Updater for KOPencil (kopencil.koplugin) — Author: yanllsama.

Checks https://api.github.com/repos/luginf/kopencil.koplugin/releases/latest,
downloads kopencil.koplugin.zip (following redirects), validates the archive
(PK header + main.lua + _meta.lua), installs cleanly over plugin_dir without
touching user strokes or settings, and prompts to restart KOReader.

Supports both:
  - Manual "Check for Updates" (prompts to enable Wi-Fi if offline)
  - Optional silent automatic check (once per 24h when Wi-Fi is already online)

LuaJIT / Lua 5.1 compatible.
@module kopencil.lib.updater
--]]--

local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local InfoMessage = require("ui/widget/infomessage")
local UIManager = require("ui/uimanager")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")

local Updater = {}

Updater.REPO_OWNER = "yanllsama"
Updater.REPO_NAME  = "kopencil.koplugin"
Updater.REPO_URL   = "https://github.com/luginf/kopencil.koplugin"
Updater.API_URL    = "https://api.github.com/repos/luginf/kopencil.koplugin/releases/latest"
Updater.AUTO_CHECK_INTERVAL_S = 86400 -- 24 hours

--- Read current installed plugin version from _meta.lua.
function Updater.getCurrentVersion(plugin_dir)
    if plugin_dir then
        local ok, meta = pcall(dofile, plugin_dir .. "/_meta.lua")
        if ok and type(meta) == "table" and type(meta.version) == "string" and meta.version ~= "" then
            return meta.version
        end
    end
    return "1.02"
end

--- Parse a version string like "v1.02", "1.10.3", "v2.0" into a numeric array.
local function parseVersion(v)
    if type(v) ~= "string" then return { 0 } end
    local clean = v:gsub("^[vV]", ""):match("^([%d%.]+)") or "0"
    local nums = {}
    for part in clean:gmatch("%d+") do
        nums[#nums + 1] = tonumber(part) or 0
    end
    if #nums == 0 then nums[1] = 0 end
    return nums
end

--- Compare two version strings.
-- Returns: 1 if a > b, -1 if a < b, 0 if equal.
function Updater.compareVersions(a, b)
    local va = parseVersion(a)
    local vb = parseVersion(b)
    local n = math.max(#va, #vb)
    for i = 1, n do
        local na = va[i] or 0
        local nb = vb[i] or 0
        if na > nb then return 1 end
        if na < nb then return -1 end
    end
    return 0
end

--- HTTP/HTTPS GET with redirect following (up to 6 hops) and safe timeouts.
-- If `sink_path` is provided, streams response directly to that file.
-- Otherwise returns response body string.
local function httpGet(url, headers, sink_path, max_redirects)
    local ok_http, http = pcall(require, "socket.http")
    local ok_https, https = pcall(require, "ssl.https")
    local ok_ltn12, ltn12 = pcall(require, "ltn12")
    local ok_su, socketutil = pcall(require, "socketutil")
    if not (ok_http and ok_ltn12) then
        return false, "HTTP libraries unavailable"
    end

    local cur_url = url
    local hops = max_redirects or 6

    for _ = 1, hops do
        local is_https = (cur_url:sub(1, 8):lower() == "https://")
        local req_mod = is_https and https or http
        if not req_mod then
            return false, "HTTPS library unavailable"
        end

        local out_chunks = nil
        local out_file = nil
        local sink
        if sink_path then
            local f, ferr = io.open(sink_path, "wb")
            if not f then return false, "Cannot open temp file: " .. tostring(ferr) end
            out_file = f
            sink = ltn12.sink.file(f)
        else
            out_chunks = {}
            sink = ltn12.sink.table(out_chunks)
        end

        if ok_su and socketutil and socketutil.set_timeout then
            socketutil:set_timeout(12, 25)
        end

        local req_headers = {}
        if headers then
            for k, v in pairs(headers) do req_headers[k] = v end
        end
        req_headers["User-Agent"] = req_headers["User-Agent"] or "KOPencil-KOReader"

        -- LuaSocket / LuaSec table-form request() returns: (1, status_code, headers, status_line) on success,
        -- or (nil, err_msg) on network/TLS error!
        local ok_req, r_ok, code, resp_headers = pcall(req_mod.request, {
            url = cur_url,
            method = "GET",
            headers = req_headers,
            sink = sink,
            redirect = false,
        })

        if ok_su and socketutil and socketutil.reset_timeout then
            socketutil:reset_timeout()
        end

        if not ok_req then
            if sink_path then os.remove(sink_path) end
            return false, tostring(r_ok)
        end

        if not r_ok then
            if sink_path then os.remove(sink_path) end
            return false, tostring(code or "Network error")
        end

        local num_code = tonumber(code)
        if num_code and (num_code == 301 or num_code == 302 or num_code == 303 or num_code == 307 or num_code == 308) then
            local loc = resp_headers and (resp_headers["location"] or resp_headers["Location"])
            if not loc or loc == "" then
                if sink_path then os.remove(sink_path) end
                return false, "Redirect without Location header"
            end
            if sink_path then os.remove(sink_path) end
            cur_url = loc
        elseif num_code == 200 then
            if sink_path then
                return true, sink_path
            end
            return true, table.concat(out_chunks)
        else
            if sink_path then os.remove(sink_path) end
            return false, "HTTP " .. tostring(code)
        end
    end

    if sink_path then os.remove(sink_path) end
    return false, "Too many redirects"
end

--- Parse GitHub latest release JSON cleanly.
local function parseReleaseJson(body)
    local ok_j, json = pcall(require, "json")
    if not ok_j or not json or not json.decode then
        ok_j, json = pcall(require, "rapidjson")
    end
    if not (ok_j and json and json.decode) then
        return nil, "JSON decoder unavailable"
    end
    local ok_d, data = pcall(json.decode, body)
    if not ok_d or type(data) ~= "table" then
        return nil, "Invalid release JSON"
    end
    local tag = data.tag_name
    if type(tag) ~= "string" or tag == "" then
        return nil, "No release tag found"
    end

    local zip_url = nil
    if type(data.assets) == "table" then
        -- Prefer exact kopencil.koplugin.zip asset first
        for _, asset in ipairs(data.assets) do
            if type(asset) == "table" and type(asset.name) == "string" and type(asset.browser_download_url) == "string" then
                if asset.name:lower() == "kopencil.koplugin.zip" then
                    zip_url = asset.browser_download_url
                    break
                end
            end
        end
        -- Fallback to any .zip asset
        if not zip_url then
            for _, asset in ipairs(data.assets) do
                if type(asset) == "table" and type(asset.name) == "string" and type(asset.browser_download_url) == "string" then
                    if asset.name:lower():match("%.zip$") then
                        zip_url = asset.browser_download_url
                        break
                    end
                end
            end
        end
    end

    return {
        tag = tag,
        version = tag:gsub("^[vV]", ""),
        notes = type(data.body) == "string" and data.body or "",
        zip_url = zip_url or data.zipball_url,
        html_url = data.html_url or Updater.REPO_URL,
    }, nil
end

--- Fetch latest release info from GitHub API.
function Updater.fetchLatestRelease(current_ver)
    local ok, body = httpGet(Updater.API_URL, {
        ["Accept"] = "application/vnd.github+json",
        ["User-Agent"] = "KOPencil-KOReader/" .. tostring(current_ver or "1.02"),
    }, nil)
    if not ok then
        return nil, body
    end
    return parseReleaseJson(body)
end

-- Recursively ensure parent directories exist
local function ensureDir(path)
    if not path or path == "" then return end
    local acc = path:sub(1, 1) == "/" and "/" or ""
    for part in path:gmatch("[^/\\]+") do
        acc = (acc == "" or acc == "/") and (acc .. part) or (acc .. "/" .. part)
        lfs.mkdir(acc)
    end
end

-- Safe atomic file copy
local function copyFileAtomic(src, dst)
    local fin = io.open(src, "rb")
    if not fin then return false end
    local data = fin:read("*a")
    fin:close()
    local tmp = dst .. ".upd_tmp"
    local fout = io.open(tmp, "wb")
    if not fout then return false end
    local ok_w = fout:write(data or "")
    fout:flush()
    fout:close()
    if not ok_w then
        os.remove(tmp)
        return false
    end
    os.remove(dst)
    if not os.rename(tmp, dst) then
        local f2 = io.open(dst, "wb")
        if not f2 then os.remove(tmp); return false end
        f2:write(data or "")
        f2:close()
        os.remove(tmp)
    end
    return true
end

-- Recursively copy directory tree src_dir -> dst_dir
local function copyDirRecursive(src_dir, dst_dir)
    ensureDir(dst_dir)
    for entry in lfs.dir(src_dir) do
        if entry ~= "." and entry ~= ".." then
            local sp = src_dir .. "/" .. entry
            local dp = dst_dir .. "/" .. entry
            local attr = lfs.attributes(sp)
            if attr and attr.mode == "directory" then
                if not copyDirRecursive(sp, dp) then return false end
            elseif attr and attr.mode == "file" then
                if not copyFileAtomic(sp, dp) then return false end
            end
        end
    end
    return true
end

-- Recursively remove temporary directory
local function removeDirRecursive(dir)
    local attr = lfs.attributes(dir)
    if not attr then return end
    if attr.mode == "file" then
        os.remove(dir)
        return
    end
    for entry in lfs.dir(dir) do
        if entry ~= "." and entry ~= ".." then
            removeDirRecursive(dir .. "/" .. entry)
        end
    end
    lfs.rmdir(dir)
end

-- Extract ZIP using KOReader's built-in ffi/archiver (works on Kobo, Kindle, Android, Desktop!)
local function extractZip(zip_path, dest_dir)
    ensureDir(dest_dir)
    local ok_arc, Archiver = pcall(require, "ffi/archiver")
    if ok_arc and Archiver and Archiver.Reader then
        local reader = Archiver.Reader:new()
        if reader:open(zip_path) then
            local extracted_count = 0
            local ok_ext = pcall(function()
                for entry in reader:iterate() do
                    if entry and entry.path then
                        local rel = entry.path:gsub("\\", "/"):gsub("^/+", "")
                        if rel ~= "" and not rel:match("%.%.") then
                            local full = dest_dir .. "/" .. rel
                            if entry.mode == "directory" or rel:sub(-1) == "/" then
                                ensureDir(full)
                            else
                                local parent = full:match("^(.*)/[^/]+$")
                                if parent then ensureDir(parent) end
                                if reader:extractToPath(entry.path, full) then
                                    extracted_count = extracted_count + 1
                                end
                            end
                        end
                    end
                end
            end)
            pcall(reader.close, reader)
            if ok_ext and extracted_count > 0 then return true end
        end
    end
    -- Fallback: system unzip command (available on Linux/Kobo/Kindle)
    local cmd = string.format('unzip -o -q "%s" -d "%s"', zip_path, dest_dir)
    local rc = os.execute(cmd)
    if rc == 0 or rc == true then
        return true
    end
    return false, "Could not extract update archive"
end

-- Find the extracted folder containing both main.lua and _meta.lua
local function findPluginRoot(dir, depth)
    depth = depth or 0
    if depth > 3 then return nil end
    local fm = io.open(dir .. "/main.lua", "r")
    local fmeta = io.open(dir .. "/_meta.lua", "r")
    if fm and fmeta then
        fm:close(); fmeta:close()
        return dir
    end
    if fm then fm:close() end
    if fmeta then fmeta:close() end
    for entry in lfs.dir(dir) do
        if entry ~= "." and entry ~= ".." then
            local sub = dir .. "/" .. entry
            local attr = lfs.attributes(sub)
            if attr and attr.mode == "directory" then
                local found = findPluginRoot(sub, depth + 1)
                if found then return found end
            end
        end
    end
    return nil
end

--- Download, verify, and install a release ZIP over `plugin_dir`.
function Updater.downloadAndInstall(release, plugin_dir, current_ver)
    if not (release and release.zip_url and plugin_dir) then
        return false, "Missing download URL or plugin directory"
    end
    local cache_dir = DataStorage:getDataDir() .. "/cache"
    ensureDir(cache_dir)
    local zip_path = cache_dir .. "/kopencil_update.zip"
    local stage_dir = cache_dir .. "/kopencil_update_stage"
    os.remove(zip_path)
    removeDirRecursive(stage_dir)

    local ok_dl, dl_err = httpGet(release.zip_url, {
        ["User-Agent"] = "KOPencil-KOReader/" .. tostring(current_ver or "1.02"),
    }, zip_path)
    if not ok_dl then
        os.remove(zip_path)
        return false, tostring(dl_err)
    end

    -- Verify ZIP magic bytes ("PK\003\004") and minimum size (> 4 KB)
    local f = io.open(zip_path, "rb")
    if not f then return false, "Downloaded file missing" end
    local magic = f:read(4)
    local size = f:seek("end") or 0
    f:close()
    if magic ~= "PK\003\004" or size < 4096 then
        os.remove(zip_path)
        return false, "Invalid ZIP archive"
    end

    local ok_ex, ex_err = extractZip(zip_path, stage_dir)
    if not ok_ex then
        os.remove(zip_path)
        removeDirRecursive(stage_dir)
        return false, tostring(ex_err)
    end

    local extracted_root = findPluginRoot(stage_dir, 0)
    if not extracted_root then
        os.remove(zip_path)
        removeDirRecursive(stage_dir)
        return false, "Invalid plugin package (missing main.lua or _meta.lua)"
    end

    local ok_cp = copyDirRecursive(extracted_root, plugin_dir)
    os.remove(zip_path)
    removeDirRecursive(stage_dir)
    if not ok_cp then
        return false, "Failed to copy updated files"
    end
    return true, nil
end

local function isOnline()
    local ok_nm, NetworkMgr = pcall(require, "ui/network/manager")
    if ok_nm and NetworkMgr and NetworkMgr.isOnline then
        return NetworkMgr:isOnline()
    end
    return false
end

--- Show update prompt dialog and install on confirmation.
local function showUpdateDialog(release, current_ver, plugin_dir, _)
    local notes = release.notes or ""
    if #notes > 420 then
        notes = notes:sub(1, 417) .. "..."
    end
    local msg = string.format(
        "%s\n\n%s: v%s  →  v%s",
        _("A new version of KOPencil is available!"),
        _("Version"),
        tostring(current_ver),
        tostring(release.version)
    )
    if notes ~= "" then
        msg = msg .. "\n\n" .. notes
    end

    UIManager:show(ConfirmBox:new{
        text = msg,
        ok_text = _("Update Now"),
        cancel_text = _("Later"),
        ok_callback = function()
            local prog = InfoMessage:new{
                text = _("Downloading and installing KOPencil update..."),
            }
            UIManager:show(prog)
            UIManager:forceRePaint()
            local ok_ins, err = Updater.downloadAndInstall(release, plugin_dir, current_ver)
            UIManager:close(prog)
            if ok_ins then
                G_reader_settings:saveSetting("kopencil_last_update_check", os.time())
                UIManager:show(ConfirmBox:new{
                    text = _("KOPencil updated successfully!\nRestart KOReader now to apply the new version?"),
                    ok_text = _("Restart"),
                    cancel_text = _("Later"),
                    ok_callback = function()
                        if UIManager.restartKOReader then
                            UIManager:restartKOReader()
                        end
                    end,
                })
            else
                UIManager:show(InfoMessage:new{
                    text = _("Update failed:") .. "\n" .. tostring(err),
                    timeout = 5,
                })
            end
        end,
    })
end

--- Check for updates (manual or silent automatic).
-- @param plugin Pencil plugin instance
-- @param plugin_dir Absolute path to kopencil.koplugin
-- @param tr Translator function _()
-- @param silent boolean true for automatic background check (no popups unless update found)
function Updater.check(plugin, plugin_dir, tr, silent)
    local _ = tr or function(s) return s end
    local current_ver = Updater.getCurrentVersion(plugin_dir)

    local function doCheck()
        local checking_msg = nil
        if not silent then
            checking_msg = InfoMessage:new{ text = _("Checking for KOPencil updates...") }
            UIManager:show(checking_msg)
            UIManager:forceRePaint()
        end

        local release, err = Updater.fetchLatestRelease(current_ver)
        if checking_msg then UIManager:close(checking_msg) end

        if not release then
            if not silent then
                UIManager:show(InfoMessage:new{
                    text = _("Could not check for updates:") .. "\n" .. tostring(err),
                    timeout = 4,
                })
            else
                logger.dbg("KOPencil updater: silent check skipped/failed:", tostring(err))
            end
            return
        end

        G_reader_settings:saveSetting("kopencil_last_update_check", os.time())

        if Updater.compareVersions(release.version, current_ver) > 0 then
            showUpdateDialog(release, current_ver, plugin_dir, _)
        elseif not silent then
            UIManager:show(InfoMessage:new{
                text = _("KOPencil is up to date!") .. "\n(" .. _("Version") .. " v" .. tostring(current_ver) .. ")",
                timeout = 3,
            })
        end
    end

    if silent then
        if not isOnline() then return end
        local last = G_reader_settings:readSetting("kopencil_last_update_check") or 0
        if (os.time() - last) < Updater.AUTO_CHECK_INTERVAL_S then
            return
        end
        doCheck()
        return
    end

    -- Manual check: prompt to turn on Wi-Fi if offline
    local ok_nm, NetworkMgr = pcall(require, "ui/network/manager")
    if ok_nm and NetworkMgr and NetworkMgr.runWhenOnline then
        NetworkMgr:runWhenOnline(doCheck)
    else
        doCheck()
    end
end

return Updater
