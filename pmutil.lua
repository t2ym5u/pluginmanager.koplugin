-- pmutil.lua -- the helpers several parts of the Plugin Manager share:
-- network (fetch_url, fetch_to_file), filesystem (mkdir_p, rm_rf, read_meta,
-- ...), the full-screen list, safe_call, the staging and backup folders,
-- sha256 and the keep-awake guard. No PluginManager method here.
--
-- Loaded with manager.lua (lrequire, keyed by this plugin's directory), so
-- each helper exists once per session, its state too (the awake count, the
-- cached sha2 module). The parts import what they use as locals.

local _dir = debug.getinfo(1, "S").source:sub(2):match("(.*[/\\])") or "./"

local function lrequire(name)
    local key = _dir .. name
    if not package.loaded[key] then
        package.loaded[key] = assert(loadfile(_dir .. name .. ".lua"))()
    end
    return package.loaded[key]
end

local _plugins_dir = _dir:match("^(.*)/[^/]+/$") or (_dir .. "..")
-- This plugin's own folder (pluginmanager.koplugin): an install, restore or
-- removal into it is a self-update, see PluginManager.loadAllParts.
local _own_dirname = _dir:match("([^/\\]+)[/\\]$")

local function is_own_dir(dirname)
    return dirname ~= nil and dirname == _own_dirname
end

local DataStorage = require("datastorage")
local UIManager   = require("ui/uimanager")
local logger      = require("logger")
local _       = lrequire("i18n")
local PMLogic = lrequire("pmlogic")
local TLS     = lrequire("tls")

local MANIFEST_URL   = "https://raw.githubusercontent.com/t2ym5u/koreader-plugins/master/manifest.json"
local _patches_dir   = DataStorage:getPatchesDir()  -- koreader/patches, see frontend/userpatch.lua

-- Runs fn(...) shielded from Lua errors (a bad manifest entry, an
-- unexpected nil, a third-party source with malformed data...). Any escape
-- is logged to crash.log and turned into a normal (false, message) result,
-- so one broken plugin can never abort the rest of a bulk update.
local function safe_call(fn, ...)
    local ok, a, b = pcall(fn, ...)
    if not ok then
        logger.warn("PluginManager:", a)
        return false, tostring(a)
    end
    return a, b
end

-- Every list is a full-screen Menu. Left to its defaults, Menu is a
-- "popout": a bordered frame with rounded corners (radius = width / 20) and
-- a tap outside it closes the menu. Full screen, that leaves white wedges in
-- the corners, so the lists are drawn flat and borderless, like Dashboard's.
-- A list that fits on one page also drops the "Page 1 of 1" bar and its
-- greyed-out arrows: nothing in it can be used. updatePageInfo already runs
-- inside Menu:init, hence a subclass rather than a patch on the instance.
local FlatMenu
local function full_screen_menu(args)
    if not FlatMenu then
        local Menu = require("ui/widget/menu")
        FlatMenu = Menu:extend{}
        function FlatMenu:updatePageInfo(select_number)
            Menu.updatePageInfo(self, select_number)
            if #self.item_table > 0 and (self.page_num or 1) <= 1 then
                self.page_info_text:setText("")
                self.page_info_left_chev:hide()
                self.page_info_right_chev:hide()
                self.page_info_first_chev:hide()
                self.page_info_last_chev:hide()
            end
        end
    end
    local Screen = require("device").screen
    args.width             = Screen:getWidth()
    args.height            = Screen:getHeight()
    args.is_borderless     = true
    args.is_popout         = false
    args.covers_fullscreen = true
    return FlatMenu:new(args)
end

-- ---------------------------------------------------------------------------
-- Disable / enable installed plugins without deleting them
-- ---------------------------------------------------------------------------

-- Same mechanism KOReader's own plugin management screen and other plugin
-- managers (e.g. appstore.koplugin) use: a plugin id -> true map in the
-- global reader settings. PluginLoader consults this at startup to decide
-- which plugins to actually load, so toggling it only takes effect after a
-- restart -- there is no live enable/disable of an already-loaded plugin.
local function is_plugin_disabled(id)
    local disabled = G_reader_settings:readSetting("plugins_disabled") or {}
    return disabled[id] == true
end

local function set_plugin_disabled(id, disabled)
    local list = G_reader_settings:readSetting("plugins_disabled") or {}
    if disabled then
        list[id] = true
    else
        list[id] = nil
    end
    G_reader_settings:saveSetting("plugins_disabled", list)
end

-- ---------------------------------------------------------------------------
-- Network
-- ---------------------------------------------------------------------------

-- raw.githubusercontent.com rate-limits bursts of requests from the same IP
-- with HTTP 429. A bulk update/reinstall can fire a few hundred requests
-- (every file of every plugin, back to back) in well under a minute, which
-- reliably tripped it and aborted the whole run. Two mitigations: pace every
-- request a little (avoids tripping the limit in the first place) and, if a
-- 429 slips through anyway, back off and retry rather than treating it as a
-- hard failure.
local FETCH_PACE_DELAY   = 0.2  -- seconds between any two requests
local FETCH_MAX_RETRIES  = 5
local FETCH_RETRY_DELAY  = 2    -- seconds, doubles each retry; overridden by Retry-After

local function sleep(seconds)
    local ok, socket = pcall(require, "socket")
    if ok and socket.sleep then socket.sleep(seconds) end
end

-- Explicit timeouts, so a dead connection (Wi-Fi gone, the reader's radio
-- asleep, a stalled CDN edge) fails in seconds instead of hanging the run:
-- LuaSocket's own default is 60 s per blocking operation with no overall
-- limit, and a bulk run makes over a hundred requests. KOReader's socketutil
-- is the supported way (it patches socket.tcp, which LuaSec uses too, and
-- provides sinks that enforce the total once data flows); where it cannot
-- be loaded (headless specs) requests simply run with the library defaults.
local TIMEOUT_CONNECT    = 15   -- seconds without progress on the socket
local TIMEOUT_FILE_TOTAL = 20   -- one small file
local TIMEOUT_ZIP_TOTAL  = 60   -- one plugin zip (a few hundred KB) ...
local ZIP_MIN_RATE       = 32 * 1024  -- ... plus 1 s per 32 KB (fifteen's is 2 MB)
local TIMEOUT_LARGE      = 60   -- manifest.json

local function get_socketutil()
    local ok, su = pcall(require, "socketutil")
    if ok and type(su) == "table" and su.set_timeout and su.reset_timeout then return su end
    return nil
end

-- Runs https.request(req) with the given timeouts (total < 0: none) and
-- always restores KOReader's defaults afterwards, even if the request
-- raises. `make_sink(su)` builds the sink, so it can be socketutil's
-- timeout-aware one. Returns https.request's own (result, status, headers).
local function timed_request(https, req, total, make_sink)
    local su = get_socketutil()
    if su then su:set_timeout(TIMEOUT_CONNECT, total) end
    req.sink = make_sink(su)
    local ok, result, status, headers = pcall(TLS.request, https, req)
    if su then su:reset_timeout() end
    if not ok then return nil, tostring(result) end
    return result, status, headers
end

-- `total_timeout` (seconds) defaults to one small file's.
local function fetch_url(url, total_timeout)
    local ok1, https = pcall(require, "ssl.https")
    if not ok1 then return nil, _("ssl.https not available") end
    local ok2, ltn12 = pcall(require, "ltn12")
    if not ok2 then return nil, _("ltn12 not available") end

    local delay = FETCH_RETRY_DELAY
    for attempt = 1, FETCH_MAX_RETRIES do
        sleep(FETCH_PACE_DELAY)
        local chunks = {}
        local result, status, headers = timed_request(https, {
            url      = url,
        }, total_timeout or TIMEOUT_FILE_TOTAL, function(su)
            return su and su.table_sink and su.table_sink(chunks) or ltn12.sink.table(chunks)
        end)
        if result and status == 200 then
            return table.concat(chunks)
        end
        if status == 429 and attempt < FETCH_MAX_RETRIES then
            local retry_after = headers and tonumber(headers["retry-after"])
            sleep(retry_after or delay)
            delay = delay * 2
        else
            return nil, (not result and TLS.describe(status, _))
                or string.format(_("HTTP %s"), tostring(status or "?"))
        end
    end
    return nil, string.format(_("HTTP %s"), tostring(429))
end

-- Streams a response straight to a file instead of building it up as one Lua
-- string in memory -- used for zip downloads, which can run to a few
-- hundred KB and would otherwise sit fully in RAM twice (once as the ltn12
-- chunk table, once as table.concat's result) on memory-constrained e-ink
-- hardware. The file sink closes the handle itself once done, on both
-- success and failure. `total_timeout` nil: no overall limit (a Discover
-- zipball can be large), only the per-operation one.
local function fetch_to_file(url, path, extra_headers, total_timeout)
    local ok1, https = pcall(require, "ssl.https")
    if not ok1 then return false, _("ssl.https not available") end
    local ok2, ltn12 = pcall(require, "ltn12")
    if not ok2 then return false, _("ltn12 not available") end
    local file, ferr = io.open(path, "wb")
    if not file then return false, ferr end

    local headers = { ["User-Agent"] = "pluginmanager.koplugin" }
    for k, v in pairs(extra_headers or {}) do headers[k] = v end

    local result, status = timed_request(https, {
        url      = url,
        headers  = headers,
    }, total_timeout or -1, function(su)
        return su and su.file_sink and su.file_sink(file) or ltn12.sink.file(file)
    end)
    if result and status == 200 then return true end
    pcall(file.close, file)  -- already closed by the sink in most cases
    os.remove(path)
    return false, (not result and TLS.describe(status, _))
        or string.format(_("HTTP %s"), tostring(status or "?")), status
end

local function github_raw_base_url(owner, name)
    return string.format("https://raw.githubusercontent.com/%s/%s/HEAD/", owner, name)
end

-- rapidjson decodes a JSON `null` into a special sentinel value -- not Lua
-- nil, and not a string -- specifically so a table can still tell "key
-- absent" apart from "key present but null". A bare `x or ""` doesn't catch
-- it (the sentinel is truthy), so reading it as a string later (e.g.
-- `:lower()`) crashes with "attempt to index a userdata value". GitHub
-- routinely sends `description: null` for repos that don't have one, which
-- is exactly what triggered this in practice -- every nullable string field
-- read from a GitHub API response needs to go through this instead.
local function json_str(v)
    return type(v) == "string" and v or ""
end

-- ---------------------------------------------------------------------------
-- Version comparison
-- ---------------------------------------------------------------------------

-- True when `b` is newer than `a`. Lives in pmlogic.lua so the update count,
-- the changelog slicing and the integrity drift rule all compare versions
-- the same way.
local is_newer = PMLogic.isNewer

-- ---------------------------------------------------------------------------
-- Filesystem helpers
-- ---------------------------------------------------------------------------

local PathGuard = lrequire("pathguard")

local function get_lfs()
    local ok, lfs = pcall(require, "libs/libkoreader-lfs")
    if not ok then ok, lfs = pcall(require, "lfs") end
    return ok and lfs or nil
end

local function mkdir_p(path)
    local lfs = get_lfs()
    if lfs then
        local parts = {}
        local p = path:gsub("/$", "")
        while p and p ~= "" and p ~= "/" do
            table.insert(parts, 1, p)
            p = p:match("^(.*)/[^/]+$")
        end
        for _, seg in ipairs(parts) do
            if lfs.attributes(seg, "mode") ~= "directory" then
                lfs.mkdir(seg)
            end
        end
    else
        os.execute("mkdir -p " .. PathGuard.shellQuote(path))
    end
end

local function write_file(path, content)
    local f, err = io.open(path, "wb")
    if not f then return false, err end
    f:write(content)
    f:close()
    return true
end

-- Deletes a path, but only one that sits strictly inside the plugins
-- directory. The previous guard was `path:find(_plugins_dir, 1, true)`, a
-- SUBSTRING test: it also let through any sibling whose name merely began
-- with the plugins directory -- "plugins-backup", "plugins_old" -- and said
-- nothing about "..", although the paths it protects are built from
-- manifest.json's `dir` field, which arrives over the network. See
-- pathguard.lua and its spec.
local function rm_rf(path)
    if not PathGuard.isWithin(_plugins_dir, path) then return end
    local lfs = get_lfs()
    if lfs then
        -- The link itself, not what it points to: a symlink (a developer's
        -- common -> ../game-common) is removed, never walked into, or
        -- Remove would delete the files it points to, outside the plugins
        -- directory (audit 2026-12-08).
        local mode = (lfs.symlinkattributes or lfs.attributes)(path, "mode")
        if mode == "link" then
            os.remove(path)
        elseif mode == "directory" then
            for f in lfs.dir(path) do
                if f ~= "." and f ~= ".." then rm_rf(path .. "/" .. f) end
            end
            lfs.rmdir(path)
        elseif mode then
            os.remove(path)
        end
    else
        -- Quoted: an unquoted path with a space in it would hand `rm -rf`
        -- two targets instead of one.
        os.execute("rm -rf " .. PathGuard.shellQuote(path))
    end
end

-- Isolates a field's value to its own line before extracting the string out
-- of it. A previous version matched fullname's string directly against the
-- rest of the file with a pattern like '[^"]*"([^"]*)"' -- fine for
-- fullname = "Plain" or fullname = _("Plain"), but for
-- fullname = _([[Bracket]]) (no quote anywhere near it), that pattern
-- skipped straight past to the next field's quotes (e.g. version = "1.2.3")
-- and silently captured the version string as the fullname instead.
-- Bounding the search to one line first makes that impossible. Shared by
-- read_meta (a local _meta.lua on disk) and any caller parsing one fetched
-- over the network (e.g. checking a Discover-installed plugin for updates).
local function parse_meta(src)
    local function field(name_pat)
        local line = src:match(name_pat .. '%s*=%s*([^\n]+)')
        if not line then return nil end
        return line:match('%[%[(.-)%]%]') or line:match('"([^"]*)"')
    end
    return {
        fullname = field('fullname'),
        version  = field('version'),
    }
end

local function read_meta(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local src = f:read("*a")
    f:close()
    return parse_meta(src)
end

-- ---------------------------------------------------------------------------
-- Staging and backup folders
-- ---------------------------------------------------------------------------

-- Two working folders, both inside plugins/: a plugin's next version is
-- assembled in .pluginmanager-staging/<dir> before anything live is touched,
-- and the version an update replaces is kept in .pluginmanager-backup/<dir>
-- for "Restore previous version". Inside plugins/ because that is the same
-- filesystem as the plugins themselves (os.rename moves instead of copying)
-- and because rm_rf's guard already covers it; dot-prefixed and without the
-- .koplugin suffix, so neither KOReader's PluginLoader nor scanInstalled()
-- ever takes them for a plugin. PathGuard.pluginPath validates `dir` -- it
-- comes from manifest.json -- before it becomes a path under either.
local STAGING_DIR = ".pluginmanager-staging"
local BACKUP_DIR  = ".pluginmanager-backup"

local function staging_path(dir) return PathGuard.pluginPath(_plugins_dir .. "/" .. STAGING_DIR, dir) end
local function backup_path(dir)  return PathGuard.pluginPath(_plugins_dir .. "/" .. BACKUP_DIR, dir) end

-- SHA-256 from KOReader's own base library (ffi/sha2, on every device).
-- nil when it cannot be loaded, which switches hash checking off -- never
-- installing.
local _sha256
local function sha256(body)
    if _sha256 == nil then
        local ok, sha2 = pcall(require, "ffi/sha2")
        _sha256 = ok and type(sha2) == "table" and sha2.sha256 or false
    end
    if not _sha256 then return nil end
    local ok, h = pcall(_sha256, body)
    return ok and h or nil
end

-- ---------------------------------------------------------------------------
-- Keeping the reader awake during a bulk run
-- ---------------------------------------------------------------------------

-- A full run can take many minutes on a slow reader, with no input from the
-- user. KOReader's autosuspend plugin suspends a Kobo after 15 minutes of
-- that by default, Wi-Fi drops with it, and the run dies mid-way. Two
-- supported switches hold it off, both what KOReader's own background jobs
-- use: PluginShare.pause_auto_suspend (read by autosuspend each time its
-- timer fires; keepalive.koplugin uses the same flag) and
-- UIManager:preventStandby() (paired allowStandby(), counted). Nested runs
-- (Import = bulk install + GitHub installs) share one hold through a count.
-- Each piece is a no-op where it does not exist (emulator, older builds).
local _awake_holds   = 0
local _awake_saved   = nil   -- pause_auto_suspend as it was before the first hold
local _awake_standby = false

local function get_pluginshare()
    local ok, PluginShare = pcall(require, "pluginshare")
    return ok and type(PluginShare) == "table" and PluginShare or nil
end

local function hold_awake()
    _awake_holds = _awake_holds + 1
    if _awake_holds > 1 then return end
    local share = get_pluginshare()
    if share then
        _awake_saved = share.pause_auto_suspend
        share.pause_auto_suspend = true
    end
    _awake_standby = false
    if type(UIManager.preventStandby) == "function" and type(UIManager.allowStandby) == "function" then
        _awake_standby = pcall(UIManager.preventStandby, UIManager)
    end
end

-- Returns a release function that is safe to call more than once: every
-- exit path of a run calls it, and only the first call counts.
local function awake_guard()
    hold_awake()
    local released = false
    return function()
        if released then return end
        released = true
        if _awake_holds <= 0 then return end
        _awake_holds = _awake_holds - 1
        if _awake_holds > 0 then return end
        local share = get_pluginshare()
        if share then share.pause_auto_suspend = _awake_saved end
        _awake_saved = nil
        if _awake_standby then pcall(UIManager.allowStandby, UIManager) end
        _awake_standby = false
        -- The end of a run counts as activity: the suspend countdown starts
        -- from now, so the summary does not vanish into an instant sleep.
        if type(UIManager.event_hook) == "table" and UIManager.event_hook.execute then
            pcall(UIManager.event_hook.execute, UIManager.event_hook, "InputEvent")
        end
    end
end

-- SHA-256 of a file, fed in 64 KB chunks where ffi/sha2 supports it
-- (sha256() with no argument returns an incremental hasher), else from the
-- whole file at once. nil when no sha2 is available.
local function file_sha256(path)
    if sha256("") == nil then return nil end
    local f = io.open(path, "rb")
    if not f then return nil end
    local ok_inc, append = pcall(_sha256)
    if ok_inc and type(append) == "function" then
        local ok, h = pcall(function()
            while true do
                local chunk = f:read(65536)
                if not chunk then break end
                append(chunk)
            end
            return append()
        end)
        f:close()
        return ok and h or nil
    end
    local body = f:read("*a")
    f:close()
    return sha256(body)
end

local function read_file(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local body = f:read("*a")
    f:close()
    return body ~= "" and body or nil
end

-- Runs fn now when online, or after KOReader has brought the network up
-- (asking the user first, as every other network action here does).
local function when_online(fn)
    local ok, NetworkMgr = pcall(require, "ui/network/manager")
    if ok and NetworkMgr then NetworkMgr:runWhenOnline(fn) else fn() end
end

return {
    _patches_dir        = _patches_dir,
    _plugins_dir        = _plugins_dir,
    awake_guard         = awake_guard,
    BACKUP_DIR          = BACKUP_DIR,
    backup_path         = backup_path,
    FETCH_MAX_RETRIES   = FETCH_MAX_RETRIES,
    FETCH_PACE_DELAY    = FETCH_PACE_DELAY,
    FETCH_RETRY_DELAY   = FETCH_RETRY_DELAY,
    fetch_to_file       = fetch_to_file,
    fetch_url           = fetch_url,
    file_sha256         = file_sha256,
    full_screen_menu    = full_screen_menu,
    get_lfs             = get_lfs,
    github_raw_base_url = github_raw_base_url,
    is_newer            = is_newer,
    is_own_dir          = is_own_dir,
    is_plugin_disabled  = is_plugin_disabled,
    json_str            = json_str,
    MANIFEST_URL        = MANIFEST_URL,
    mkdir_p             = mkdir_p,
    parse_meta          = parse_meta,
    read_file           = read_file,
    read_meta           = read_meta,
    rm_rf               = rm_rf,
    safe_call           = safe_call,
    set_plugin_disabled = set_plugin_disabled,
    sha256              = sha256,
    sleep               = sleep,
    STAGING_DIR         = STAGING_DIR,
    staging_path        = staging_path,
    TIMEOUT_LARGE       = TIMEOUT_LARGE,
    TIMEOUT_ZIP_TOTAL   = TIMEOUT_ZIP_TOTAL,
    when_online         = when_online,
    write_file          = write_file,
    ZIP_MIN_RATE        = ZIP_MIN_RATE,
}
