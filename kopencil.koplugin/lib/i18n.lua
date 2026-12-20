--[[--
Standard GNU Gettext .po Loader for KOPencil (kopencil.koplugin) — Author: yanllsama.

Reads `l10n/<lang>/kopencil.po` directly at runtime with zero external dependencies
and zero `.mo` compilation required. Automatically follows KOReader's active language
setting (`G_reader_settings:readSetting("language")`).

Supported languages out of the box (10 total):
  en (source), tr, de, fr, es, it, pt, ru, ar, ja

LuaJIT / Lua 5.1 compatible.
@module kopencil.lib.i18n
--]]--

local gettext_ = require("gettext")

local I18n = {}

local function unescapePo(s)
    if not s or s == "" then return "" end
    s = s:gsub("\\n", "\n")
    s = s:gsub("\\t", "\t")
    s = s:gsub('\\"', '"')
    s = s:gsub("\\\\", "\\")
    return s
end

local function parsePoFile(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local dict = {}
    local mode = nil
    local cur_id = nil
    local cur_str = nil

    local function flush()
        if cur_id and cur_id ~= "" and cur_str and cur_str ~= "" then
            dict[cur_id] = cur_str
        end
        cur_id = nil
        cur_str = nil
        mode = nil
    end

    for raw_line in f:lines() do
        local line = raw_line:gsub("\r$", "")
        if line == "" or line:sub(1, 1) == "#" then
            if line == "" then flush() end
        else
            local id_part = line:match('^msgid%s+"(.*)"%s*$')
            if id_part then
                flush()
                mode = "id"
                cur_id = unescapePo(id_part)
            else
                local str_part = line:match('^msgstr%s+"(.*)"%s*$')
                if str_part then
                    mode = "str"
                    cur_str = unescapePo(str_part)
                else
                    local cont = line:match('^"(.*)"%s*$')
                    if cont then
                        if mode == "id" and cur_id ~= nil then
                            cur_id = cur_id .. unescapePo(cont)
                        elseif mode == "str" and cur_str ~= nil then
                            cur_str = cur_str .. unescapePo(cont)
                        end
                    end
                end
            end
        end
    end
    flush()
    f:close()
    return dict
end

local function getActiveLang()
    local lang = G_reader_settings and G_reader_settings:readSetting("language")
    if type(lang) == "string" and lang ~= "" then
        return lang
    end
    return "en"
end

--- Create a translator function `_(str)` bound to `plugin_dir/l10n/<lang>/kopencil.po`.
-- Automatically reloads if the user changes KOReader's UI language.
function I18n.createTranslator(plugin_dir)
    local loaded_lang = nil
    local dict = {}

    local function ensureLoaded()
        local lang = getActiveLang()
        if lang == loaded_lang then return end
        loaded_lang = lang
        dict = {}
        if lang == "C" or lang == "en" or lang:sub(1, 3) == "en_" then
            return
        end
        local base = lang:match("^([a-zA-Z]+)")
        local candidates = {
            plugin_dir .. "/l10n/" .. lang .. "/kopencil.po",
        }
        if base and base ~= lang then
            candidates[#candidates + 1] = plugin_dir .. "/l10n/" .. base:lower() .. "/kopencil.po"
        end
        for _, path in ipairs(candidates) do
            local parsed = parsePoFile(path)
            if parsed then
                dict = parsed
                return
            end
        end
    end

    return function(str)
        if not str then return "" end
        ensureLoaded()
        local tr = dict[str]
        if tr and tr ~= "" then
            return tr
        end
        return gettext_(str)
    end
end

return I18n
