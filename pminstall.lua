-- pminstall.lua -- installs, updates, removal and roll back:
-- the zip / per-file install engine, shared libraries, backups, the bulk
-- Update run and its progress dialog.
--
-- One of the parts manager.lua loads on demand: the first call of one of
-- the methods below loads this file, which adds them to the PluginManager
-- class manager.lua passes in (see PARTS in manager.lua). Loaded once per
-- session.

local _dir = debug.getinfo(1, "S").source:sub(2):match("(.*[/\\])") or "./"

local function lrequire(name)
    local key = _dir .. name
    if not package.loaded[key] then
        package.loaded[key] = assert(loadfile(_dir .. name .. ".lua"))()
    end
    return package.loaded[key]
end

local PluginManager = ...

local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox   = require("ui/widget/confirmbox")
local DataStorage  = require("datastorage")
local InfoMessage  = require("ui/widget/infomessage")
local UIManager    = require("ui/uimanager")
local logger       = require("logger")
local _         = lrequire("i18n")
local PMLogic   = lrequire("pmlogic")
local PathGuard = lrequire("pathguard")

local U = lrequire("pmutil")
local _plugins_dir        = U._plugins_dir
local awake_guard         = U.awake_guard
local BACKUP_DIR          = U.BACKUP_DIR
local backup_path         = U.backup_path
local FETCH_MAX_RETRIES   = U.FETCH_MAX_RETRIES
local FETCH_PACE_DELAY    = U.FETCH_PACE_DELAY
local FETCH_RETRY_DELAY   = U.FETCH_RETRY_DELAY
local fetch_to_file       = U.fetch_to_file
local fetch_url           = U.fetch_url
local file_sha256         = U.file_sha256
local get_lfs             = U.get_lfs
local github_raw_base_url = U.github_raw_base_url
local is_newer            = U.is_newer
local is_own_dir          = U.is_own_dir
local MANIFEST_URL        = U.MANIFEST_URL
local mkdir_p             = U.mkdir_p
local parse_meta          = U.parse_meta
local read_meta           = U.read_meta
local rm_rf               = U.rm_rf
local safe_call           = U.safe_call
local sha256              = U.sha256
local sleep               = U.sleep
local STAGING_DIR         = U.STAGING_DIR
local staging_path        = U.staging_path
local TIMEOUT_LARGE       = U.TIMEOUT_LARGE
local TIMEOUT_ZIP_TOTAL   = U.TIMEOUT_ZIP_TOTAL
local write_file          = U.write_file
local ZIP_MIN_RATE        = U.ZIP_MIN_RATE

-- ---------------------------------------------------------------------------
-- Install helpers
-- ---------------------------------------------------------------------------

-- Files a user puts in a plugin's folder by hand. Installs never delete them
-- as stale (see installPlugin).
local USER_FILES = {
    ["pluginmanager_configuration.lua"] = true,
}

-- Top-level regular files directly inside `path` (directories, such as a
-- symlinked/copied `common`, are left untouched).
local function list_top_level_files(path)
    local lfs = get_lfs()
    if not lfs then return {} end
    local files = {}
    pcall(function()
        for entry in lfs.dir(path) do
            if entry ~= "." and entry ~= ".."
               and lfs.attributes(path .. "/" .. entry, "mode") == "file" then
                files[#files + 1] = entry
            end
        end
    end)
    return files
end

local function copy_file(src, dst)
    local f = io.open(src, "rb")
    if not f then return false end
    local data = f:read("*a")
    f:close()
    return write_file(dst, data)
end

local function copy_tree(src, dst)
    local lfs = get_lfs()
    if not lfs then return false end
    mkdir_p(dst)
    for entry in lfs.dir(src) do
        if entry ~= "." and entry ~= ".." then
            local s, d = src .. "/" .. entry, dst .. "/" .. entry
            local mode = lfs.attributes(s, "mode")
            if mode == "directory" then
                if not copy_tree(s, d) then return false end
            elseif mode == "file" then
                if not copy_file(s, d) then return false end
            end
        end
    end
    return true
end

-- The manifest's expected hash for `fname`, or nil: a manifest written
-- before the sha256 maps existed simply has none, and installs unverified
-- exactly as it always did.
local function expected_hash(map, fname)
    local h = type(map) == "table" and map[fname]
    return type(h) == "string" and h ~= "" and h or nil
end

-- Downloads one file and checks it. Returns (body, verdict, compiles) --
-- verdict is PMLogic.hashVerdict's "ok" / "unverified" / "mismatch",
-- compiles is false only for a .lua file that does not compile -- or
-- (nil, err) when the download itself failed.
--
-- A file failing either check is fetched once more before anything is
-- concluded: a transfer cut short, or a CDN edge still serving half of a
-- fresh push, usually comes back right the second time.
local function fetch_checked(url, fname, expected)
    local body, verdict, compiles
    for _attempt = 1, 2 do
        local b, err = fetch_url(url)
        if not b then return nil, err end
        body     = b
        verdict  = PMLogic.hashVerdict(expected, expected and sha256(b))
        compiles = not PMLogic.isLuaFile(fname) or PMLogic.compiles(b, fname)
        if verdict ~= "mismatch" and compiles then break end
    end
    return body, verdict, compiles
end

-- ---------------------------------------------------------------------------
-- Cooperative yielding: keeps the UI alive during a bulk run
-- ---------------------------------------------------------------------------

-- A bulk run installs each plugin inside a coroutine of its own (run_async).
-- ui_yield() hands control back to UIManager for one turn of its loop --
-- the progress dialog repaints, a tap on Stop is processed -- and the
-- install resumes on the next tick. Outside that coroutine (a single
-- install, the specs calling installPlugin directly, any coroutine someone
-- else owns) it does nothing, so the install code stays plain sequential
-- code either way.
local _run_co = nil

local function ui_yield()
    if _run_co ~= nil and coroutine.running() == _run_co then
        coroutine.yield()
    end
end

-- Runs fn() in a coroutine, resuming it from UIManager after every
-- ui_yield(), then calls on_done(fn's two results) -- or on_done(false,
-- message) when fn raised, like safe_call.
local function run_async(fn, on_done)
    local co = coroutine.create(fn)
    local function resume()
        local prev = _run_co
        _run_co = co
        local ok, a, b = coroutine.resume(co)
        _run_co = prev
        if not ok then
            logger.warn("PluginManager:", a)
            return on_done(false, tostring(a))
        end
        if coroutine.status(co) == "dead" then return on_done(a, b) end
        UIManager:scheduleIn(0, resume)
    end
    resume()
end

-- ---------------------------------------------------------------------------
-- One zip per plugin
-- ---------------------------------------------------------------------------

-- The monorepo commits a ready zip of every plugin (dist/<id>.zip, built by
-- scripts/build_release.sh: <dir>/ with its common/, plus game-common/ or
-- sudoku-common/ beside it), and manifest.json names it with its sha256 and
-- size. One download per plugin instead of one per file -- about ten times
-- fewer HTTPS requests over a whole Update -- which is what makes a full run
-- bearable on a slow reader. Any problem with it (no sha2 to check it with,
-- HTTP error, wrong size or hash -- e.g. the CDN still serving the previous
-- release's zip for a few minutes --, a corrupt archive, a missing or
-- unsafe entry) falls back to the per-file download for that plugin.
local ZIP_BASE_URL = MANIFEST_URL:match("^(.*/)")
local ZIP_DIR      = DataStorage:getDataDir() .. "/cache/pluginmanager"

-- The manifest's `zip` field, validated, or nil.
local function zip_spec(info)
    local z = type(info) == "table" and info.zip
    if type(z) ~= "table" then return nil end
    if type(z.path) ~= "string" or not z.path:match("^dist/[%w][%w%._-]*%.zip$") or z.path:find("..", 1, true) then
        return nil
    end
    if type(z.sha256) ~= "string" or not z.sha256:match("^%x+$") then return nil end
    local size = tonumber(z.size)
    if not size or size <= 0 then return nil end
    return { url = ZIP_BASE_URL .. z.path, sha256 = z.sha256:lower(), size = size }
end

local function file_size(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local n = f:seek("end")
    f:close()
    return n
end

-- Downloads `info`'s zip to a cache file and checks its size and hash.
-- Returns the file's path, or (nil, message). Paced and retried on 429 like
-- fetch_url.
local function download_zip(info)
    local z = zip_spec(info)
    if not z then return nil, "no zip in the manifest" end
    if sha256("") == nil then return nil, "sha256 not available" end
    mkdir_p(ZIP_DIR)
    local path = string.format("%s/%s.zip", ZIP_DIR, tostring(info.id or info.dir):gsub("[^%w%._-]", "_"))
    local delay = FETCH_RETRY_DELAY
    for attempt = 1, FETCH_MAX_RETRIES do
        sleep(FETCH_PACE_DELAY)
        local ok, err, status = fetch_to_file(z.url, path, nil, TIMEOUT_ZIP_TOTAL + math.ceil(z.size / ZIP_MIN_RATE))
        if ok then break end
        if status == 429 and attempt < FETCH_MAX_RETRIES then
            sleep(delay)
            delay = delay * 2
        else
            return nil, err
        end
    end
    local size = file_size(path)
    if size ~= z.size then
        os.remove(path)
        return nil, string.format("zip size %s, expected %d", tostring(size), z.size)
    end
    if file_sha256(path) ~= z.sha256 then
        os.remove(path)
        return nil, "zip sha256 mismatch"
    end
    return path
end

local function open_zip(path)
    local ok, Archiver = pcall(require, "ffi/archiver")
    if not ok or type(Archiver) ~= "table" or not Archiver.Reader then
        return nil, _("Archive support not available.")
    end
    local reader = Archiver.Reader:new()
    local ok_open, opened = pcall(reader.open, reader, path)
    if not ok_open or not opened then
        return nil, _("Failed to open downloaded archive.")
    end
    return reader
end

-- Extracts, from the open zip, every entry `prefix .. rel` with `wanted[rel]`
-- into dest_root/rel, in one pass in archive order (ffi/archiver reads
-- sequentially; seeking backwards re-opens the file). The whole archive is
-- refused at the first entry name PathGuard rejects -- anywhere in it, not
-- only under `prefix`: a zip carrying a "../" entry is not one
-- build_release.sh made. Every wanted entry must be found.
local function extract_from_zip(reader, prefix, wanted, dest_root)
    local found, n = {}, 0
    for entry in reader:iterate() do
        local name  = entry.path or ""
        local check = name:gsub("/+$", "")
        if check == "" or not PathGuard.filePath(dest_root, check) then
            return false, string.format(_("Refused archive entry: %s"), name)
        end
        if entry.mode == "file" and name:sub(1, #prefix) == prefix then
            local rel = name:sub(#prefix + 1)
            if wanted[rel] and not found[rel] then
                local dest = PathGuard.filePath(dest_root, rel)
                if not dest then
                    return false, string.format(_("Refused archive entry: %s"), name)
                end
                local subdir = dest:match("^(.*)/[^/]+$")
                if subdir then mkdir_p(subdir) end
                if not reader:extractToPath(name, dest) then
                    return false, string.format(_("Failed to extract %s"), rel)
                end
                found[rel] = true
                n = n + 1
                if n % 8 == 0 then ui_yield() end
            end
        end
    end
    if reader.err then return false, tostring(reader.err) end
    for rel in pairs(wanted) do
        if not found[rel] then return false, "missing from zip: " .. rel end
    end
    return true
end

-- The compile check of the per-file path, on extracted files: every .lua
-- in `files` under `root` must compile. Returns true or (false, message).
local function check_compiles(root, files)
    for _i, fname in ipairs(files) do
        if PMLogic.isLuaFile(fname) then
            local f = io.open(root .. "/" .. fname, "rb")
            local body = f and f:read("*a")
            if f then f:close() end
            if not body or not PMLogic.compiles(body, fname) then
                return false, string.format(_("%s does not compile (incomplete download?)"), fname)
            end
        end
    end
    return true
end

-- Downloads `info`'s zip and extracts `entries` (a list of paths relative
-- to `prefix` inside the zip) into `stage`, which is emptied first. On
-- failure `stage` is removed again. Returns true or (false, message).
local function stage_from_zip(info, prefix, entries, stage)
    local zip_path, err = download_zip(info)
    if not zip_path then return false, err end
    ui_yield()
    local reader, oerr = open_zip(zip_path)
    if not reader then
        os.remove(zip_path)
        return false, oerr
    end
    local wanted = {}
    for _i, rel in ipairs(entries) do wanted[rel] = true end
    rm_rf(stage)
    mkdir_p(stage)
    local ok, xerr = safe_call(extract_from_zip, reader, prefix, wanted, stage)
    pcall(reader.close, reader)
    os.remove(zip_path)
    if ok then ok, xerr = check_compiles(stage, entries) end
    if not ok then
        rm_rf(stage)
        return false, xerr
    end
    return true
end

-- A plugin whose zip can refresh shared library `lib_key`: one that uses it
-- and ships a zip, preferring the smallest download.
local function lib_carrier(manifest, lib_key)
    local best, best_size
    for _i, p in ipairs(manifest.plugins or {}) do
        local z = p.common_lib == lib_key and zip_spec(p)
        if z and (not best_size or z.size < best_size) then
            best, best_size = p, z.size
        end
    end
    return best
end

-- `lib_key` is a manifest.json top-level key naming a downloadable common/
-- bundle -- "common" (game-common, ScreenBase-based games) or
-- "sudoku_common" (sudoku-common, BaseScreen-based sudoku variants); see the
-- project-sudoku-common-architecture memory for why the two are NOT
-- interchangeable. Each plugin_info names the one it needs via its own
-- common_lib field, which indexes straight into manifest[lib_key] here.
--
-- `force` skips the .version short-circuit and re-fetches the bundle even
-- when the stamp already says it is current. Update wants the gate (there
-- is nothing to re-download); Reinstall All must not have it. The stamp
-- records a version, not integrity, so a bundle truncated by a mid-write
-- crash or a half-finished run keeps a perfectly current .version and was
-- silently skipped -- by the one action whose whole purpose is to re-fetch
-- everything, and whose own prompt promises "including shared libraries".
-- Worse, installPlugin then copies that stale bundle into every consuming
-- plugin's common/, so the damage was propagated fleet-wide rather than
-- repaired.
--
-- Every file is downloaded and checked before the first one is written, so
-- a failure leaves the bundle on disk as it was. A shared library has no
-- _meta.lua to tell "upstream moved ahead of the manifest" from "stale
-- copy", so a hash mismatch that survives the re-download is accepted for a
-- .lua that compiles (the common case: the library was pushed and the
-- manifest not yet regenerated) and refused for anything else.
function PluginManager:ensureCommon(manifest, lib_key, force)
    local spec    = manifest[lib_key]
    local lib_dir = PathGuard.pluginPath(_plugins_dir, spec.dir)
    if not lib_dir then
        return false, string.format("%s: refused directory entry %q", lib_key, tostring(spec.dir))
    end
    local lfs     = get_lfs()
    if not force and lfs and lfs.attributes(lib_dir, "mode") == "directory" then
        local vf = io.open(lib_dir .. "/.version", "r")
        if vf then
            local v = vf:read("*l"); vf:close()
            if not is_newer(v or "0", spec.version) then return true end
        end
    end
    -- Zip first: the library sits at the top level of every consuming
    -- plugin's zip (as <spec.dir>/), so one download refreshes all of it.
    -- Staged and compile-checked before the first file is written, like the
    -- per-file path below, which remains the fallback.
    local carrier = lib_carrier(manifest, lib_key)
    local stage   = carrier and type(spec.files) == "table" and staging_path(spec.dir)
    if stage then
        local all_safe = true
        for _i, fname in ipairs(spec.files) do
            if not PathGuard.filePath(lib_dir, fname) or not PathGuard.filePath(stage, fname) then all_safe = false end
        end
        local ok, zerr = false, "refused file entry"
        if all_safe then ok, zerr = stage_from_zip(carrier, spec.dir .. "/", spec.files, stage) end
        if ok then
            mkdir_p(lib_dir)
            for _i, fname in ipairs(spec.files) do
                local src, dest = PathGuard.filePath(stage, fname), PathGuard.filePath(lib_dir, fname)
                local subdir = dest:match("^(.*)/[^/]+$")
                if subdir then mkdir_p(subdir) end
                if not os.rename(src, dest) and not copy_file(src, dest) then
                    rm_rf(stage)
                    return false, string.format("%s: %s", dest, "rename")
                end
            end
            rm_rf(stage)
            write_file(lib_dir .. "/.version", spec.version)
            return true
        end
        logger.info("PluginManager:", lib_key, "zip refresh failed, downloading file by file:", zerr)
    end

    local base    = spec.raw_base_url or ((manifest.raw_base_url or "") .. spec.dir .. "/")
    local fetched = {}
    for _i, fname in ipairs(spec.files) do
        -- fname comes straight out of manifest.json, so it is checked
        -- before it becomes a path, the same way `dir` already is.
        local dest = PathGuard.filePath(lib_dir, fname)
        if not dest then
            return false, string.format("%s: refused file entry %q", spec.dir, tostring(fname))
        end
        local body, verdict, compiles = fetch_checked(base .. fname, fname, expected_hash(spec.sha256, fname))
        if not body then
            return false, string.format("%s/%s: %s", spec.dir, fname, verdict)
        end
        if not compiles then
            return false, string.format(_("%s does not compile (incomplete download?)"), spec.dir .. "/" .. fname)
        end
        if verdict == "mismatch" then
            if not PMLogic.isLuaFile(fname) then
                return false, string.format(_("%s failed its integrity check."), spec.dir .. "/" .. fname)
            end
            logger.info("PluginManager: accepted hash drift for", spec.dir .. "/" .. fname)
        end
        fetched[#fetched + 1] = { dest = dest, body = body }
        ui_yield()
    end
    mkdir_p(lib_dir)
    for _i, f in ipairs(fetched) do
        local subdir = f.dest:match("^(.*)/[^/]+$")
        if subdir then mkdir_p(subdir) end
        local ok, werr = write_file(f.dest, f.body)
        if not ok then
            return false, string.format("%s: %s", f.dest, tostring(werr))
        end
    end
    -- Stamped last: a run that dies before this point leaves the old stamp,
    -- so the next Update fetches the bundle again.
    write_file(lib_dir .. "/.version", spec.version)
    return true
end

-- ---------------------------------------------------------------------------
-- Roll back: the version an update replaced
-- ---------------------------------------------------------------------------

-- Version of the kept copy of `dir`, or nil when there is none.
function PluginManager:getBackupVersion(dir)
    local path = backup_path(dir)
    if not path then return nil end
    local meta = read_meta(path .. "/_meta.lua")
    return meta and meta.version or nil
end

-- Keeps the version about to be replaced. Only a real version change is
-- kept: reinstalling the same version would otherwise overwrite the one
-- useful copy (the version before the last update) with what is installed
-- now. One version per plugin -- the previous one -- and best effort: a
-- backup that cannot be written never blocks the update itself.
function PluginManager:backupPlugin(plugin_info, plugin_dir)
    local lfs = get_lfs()
    if not lfs or lfs.attributes(plugin_dir, "mode") ~= "directory" then return end
    local meta = read_meta(plugin_dir .. "/_meta.lua")
    if not meta or not meta.version or meta.version == plugin_info.version then return end
    local dest = backup_path(plugin_info.dir)
    if not dest then return end
    rm_rf(dest)
    mkdir_p(_plugins_dir .. "/" .. BACKUP_DIR)
    local ok = safe_call(copy_tree, plugin_dir, dest)
    if not ok then rm_rf(dest) end
end

-- Puts the kept copy back in place of the installed plugin. A swap of two
-- renames on one filesystem: installed -> staging, backup -> installed, so
-- there is never a moment with no plugin directory at all, and if the
-- second rename fails the first is undone. Every path goes through
-- PathGuard and every delete through rm_rf. Returns (true, version) or
-- (false, message).
function PluginManager:restoreBackup(dir)
    local live   = PathGuard.pluginPath(_plugins_dir, dir)
    local backup = backup_path(dir)
    local aside  = staging_path(dir)
    if not live or not backup or not aside then
        return false, _("Refused: unsafe directory name.")
    end
    local meta = read_meta(backup .. "/_meta.lua")
    if not meta or not meta.version then
        return false, _("No previous version is kept for this plugin.")
    end
    local lfs = get_lfs()
    if not lfs then return false, _("No previous version is kept for this plugin.") end
    if is_own_dir(dir) then PluginManager.loadAllParts() end
    rm_rf(aside)
    mkdir_p(_plugins_dir .. "/" .. STAGING_DIR)
    local had_live = lfs.attributes(live, "mode") == "directory"
    if had_live and not os.rename(live, aside) then
        return false, _("Could not restore the previous version.")
    end
    if not os.rename(backup, live) then
        if had_live then os.rename(aside, live) end
        return false, _("Could not restore the previous version.")
    end
    rm_rf(aside)
    return true, meta.version
end

-- Installs or updates one plugin, in three steps:
--
-- 1. Every file is downloaded into the staging folder and checked -- taken
--    from the plugin's zip when the manifest names one, else (or when the
--    zip is unusable) downloaded one by one. Nothing
--    under the plugin's own directory is touched yet, so any failure leaves
--    the installed version exactly as it was. (The old code wrote each file
--    over the live plugin as it arrived; a download failing half way left a
--    mix of two versions that KOReader then failed to load.)
-- 2. Checks. Every .lua must compile, whatever the manifest says: that alone
--    catches a truncated download. When the manifest carries sha256, each
--    file must also match it -- except that a mismatch can be legitimate:
--    files come from raw.githubusercontent at the branch head, hashes from
--    the monorepo's checked-out submodule at the last manifest regeneration,
--    and between a plugin push and the next regeneration the two differ. So
--    a mismatch that survives a re-download is accepted when the downloaded
--    _meta.lua is at least the manifest's version (upstream moved ahead),
--    and refused when it is older (a stale copy; see PMLogic.driftAcceptable).
--    Drift therefore never blocks a good install, and a refused install
--    leaves nothing behind.
-- 3. The version being replaced is kept for roll back, then the staged
--    files are moved into place.
function PluginManager:installPlugin(plugin_info, manifest)
    -- A template (_skeleton.koplugin) is never installed, whatever lists it.
    if PMLogic.isTemplate(plugin_info.id) or PMLogic.isTemplate(plugin_info.dir) then
        return false, string.format(_("Refused: %s is a template, not a plugin."), tostring(plugin_info.dir))
    end
    local plugin_dir = PathGuard.pluginPath(_plugins_dir, plugin_info.dir)
    local stage      = staging_path(plugin_info.dir)
    if not plugin_dir or not stage then
        return false, string.format(_("Refused file entry: %s"), tostring(plugin_info.dir))
    end
    local base   = plugin_info.raw_base_url or ((manifest.raw_base_url or "") .. plugin_info.dir .. "/")
    local hashes = plugin_info.sha256

    local function fail(msg)
        rm_rf(stage)
        return false, msg
    end

    -- Every entry is checked against both trees before anything is
    -- downloaded: it names where the file will finally land, not just where
    -- it is staged.
    for _i, fname in ipairs(plugin_info.files) do
        if not PathGuard.filePath(stage, fname) or not PathGuard.filePath(plugin_dir, fname) then
            return fail(string.format(_("Refused file entry: %s"), tostring(fname)))
        end
    end

    -- 1. Into staging: from the plugin's zip when the manifest names one
    --    (one download, verified by its sha256 as a whole; see "One zip per
    --    plugin" above), else -- or when anything about the zip is wrong --
    --    file by file.
    local staged_from_zip = false
    if zip_spec(plugin_info) then
        local ok, zerr = stage_from_zip(plugin_info, plugin_info.dir .. "/", plugin_info.files, stage)
        if ok then
            local meta = read_meta(stage .. "/_meta.lua")
            if PMLogic.driftAcceptable(meta and meta.version, plugin_info.version) then
                staged_from_zip = true
            else
                zerr = "zip holds an older version"
            end
        end
        if not staged_from_zip then
            logger.info("PluginManager:", plugin_info.id, "zip install failed, downloading file by file:", zerr)
        end
    end

    if not staged_from_zip then
        rm_rf(stage)
        mkdir_p(stage)
        local drifted, meta_body = {}, nil
        for _i, fname in ipairs(plugin_info.files) do
            local staged = PathGuard.filePath(stage, fname)
            local body, verdict, compiles = fetch_checked(base .. fname, fname, expected_hash(hashes, fname))
            if not body then
                return fail(string.format(_("Download failed: %s \u{2014} %s"), fname, verdict))
            end
            -- 2a. Compile check.
            if not compiles then
                return fail(string.format(_("%s does not compile (incomplete download?)"), fname))
            end
            if verdict == "mismatch" then drifted[#drifted + 1] = fname end
            if fname == "_meta.lua" then meta_body = body end
            local subdir = staged:match("^(.*)/[^/]+$")
            if subdir then mkdir_p(subdir) end
            local ok, werr = write_file(staged, body)
            if not ok then
                return fail(string.format(_("Write failed: %s \u{2014} %s"), fname, werr))
            end
            body = nil
            ui_yield()
        end

        -- 2b. Hash drift.
        if #drifted > 0 then
            local meta_version = meta_body and parse_meta(meta_body).version
            if not PMLogic.driftAcceptable(meta_version, plugin_info.version) then
                return fail(string.format(
                    _("%s failed its integrity check (%s)."),
                    plugin_info.fullname or plugin_info.id, table.concat(drifted, ", ")
                ))
            end
            logger.info("PluginManager:", plugin_info.id, "accepted hash drift, upstream is ahead of the manifest:",
                table.concat(drifted, ", "))
        end
    end -- per-file staging

    -- 3. Keep the replaced version, then commit.
    if is_own_dir(plugin_info.dir) then PluginManager.loadAllParts() end
    self:backupPlugin(plugin_info, plugin_dir)
    mkdir_p(plugin_dir)
    for _i, fname in ipairs(plugin_info.files) do
        local src  = PathGuard.filePath(stage, fname)
        local dest = PathGuard.filePath(plugin_dir, fname)
        local subdir = dest:match("^(.*)/[^/]+$")
        if subdir then mkdir_p(subdir) end
        if not os.rename(src, dest) and not copy_file(src, dest) then
            return fail(string.format(_("Write failed: %s \u{2014} %s"), fname, "rename"))
        end
    end
    rm_rf(stage)

    -- Remove stale files left over from a previous version (renamed/removed
    -- source files) that are no longer listed for this version. Only
    -- top-level regular files are considered; `common` and any other
    -- subdirectory are never touched here. Files the user creates beside the
    -- plugin's own (USER_FILES) are never in the manifest and must survive:
    -- a Plugin Manager self-update used to delete the GitHub token.
    local expected = {}
    for _i, fname in ipairs(plugin_info.files) do expected[fname] = true end
    for _i, fname in ipairs(list_top_level_files(plugin_dir)) do
        if not expected[fname] and not USER_FILES[fname] then
            os.remove(plugin_dir .. "/" .. fname)
        end
    end

    if plugin_info.common_lib then
        -- Always copy real files into common/ on the device -- never a
        -- symlink here. Symlinks are a local-dev-only shortcut (see the
        -- feedback-user-local-symlinks memory); on a real reader they're
        -- one more thing that can dangle or dead-end, and previously this
        -- was also a one-time-only copy (skipped whenever common/ already
        -- existed in any form), so a shared-lib fix could silently never
        -- reach an already-installed plugin no matter how many times it
        -- got reinstalled. Re-copying every install/update is cheap (a
        -- handful of .lua files) and guarantees common/ is never stale.
        local spec = manifest[plugin_info.common_lib]
        local common_path = plugin_dir .. "/common"
        local lib_dir = PathGuard.pluginPath(_plugins_dir, spec.dir)
        local lfs = get_lfs()
        mkdir_p(common_path)
        if lib_dir and lfs and lfs.attributes(lib_dir, "mode") == "directory" then
            for fname in lfs.dir(lib_dir) do
                if fname:match("%.lua$") then
                    local src = io.open(lib_dir .. "/" .. fname, "rb")
                    if src then
                        local data = src:read("*a"); src:close()
                        write_file(common_path .. "/" .. fname, data)
                    end
                end
            end
        end
    end
    return true
end

-- Install / update a single plugin with UI feedback.
function PluginManager:_doInstall(plugin_info, manifest)
    local msg = InfoMessage:new{
        text = string.format(_("Installing %s\u{2026}"), plugin_info.fullname),
    }
    UIManager:show(msg)
    UIManager:scheduleIn(0.2, function()
        UIManager:close(msg)
        if plugin_info.common_lib and manifest[plugin_info.common_lib] then
            local ok, err = safe_call(function() return self:ensureCommon(manifest, plugin_info.common_lib) end)
            if not ok then
                logger.warn("PluginManager: " .. plugin_info.common_lib .. " error:", err)
                UIManager:show(InfoMessage:new{
                    text    = _("Shared library error:") .. "\n" .. (err or "?"),
                    timeout = 5,
                })
                return
            end
        end
        local ok, err = safe_call(function() return self:installPlugin(plugin_info, manifest) end)
        if ok then
            self:refreshHome()
            local is_self = plugin_info.id == "pluginmanager"
            self:askRestart(is_self
                and string.format(
                    _("%s v%s installed.\nPlease restart KOReader to apply the update."),
                    plugin_info.fullname, plugin_info.version
                )
                or  string.format(
                    _("%s v%s installed.\nPlease restart KOReader to load it."),
                    plugin_info.fullname, plugin_info.version
                ))
        else
            logger.warn("PluginManager: install failed for", plugin_info.id, ":", err)
            UIManager:show(InfoMessage:new{
                text    = _("Install failed:") .. "\n" .. (err or "?"),
                timeout = 5,
            })
        end
    end)
end

-- ---------------------------------------------------------------------------
-- Remove
-- ---------------------------------------------------------------------------

function PluginManager:_doRemove(fullname, plugin_dir)
    -- Validate the name before building a path out of it, rather than relying
    -- on rm_rf to catch it afterwards.
    local target = PathGuard.pluginPath(_plugins_dir, plugin_dir)
    if not target then
        UIManager:show(InfoMessage:new{
            text    = string.format(_("Refused to remove %s: unsafe directory name."), fullname),
            timeout = 5,
        })
        return
    end
    if is_own_dir(plugin_dir) then PluginManager.loadAllParts() end
    rm_rf(target)
    -- Its kept previous version goes with it: nothing could restore it
    -- (the restore button lives on the installed plugin's dialog).
    local backup = backup_path(plugin_dir)
    if backup then rm_rf(backup) end
    local id = plugin_dir:match("^(.*)%.koplugin$")
    if id then self:forgetDiscoverInstall(id) end
    self:refreshHome()
    UIManager:show(InfoMessage:new{
        text    = string.format(_("%s removed."), fullname),
        timeout = 5,
    })
end

-- ---------------------------------------------------------------------------
-- Renamed-plugin cleanup
-- ---------------------------------------------------------------------------

-- When a plugin is renamed upstream (both its id and its dir change, e.g.
-- tabou.koplugin -> taboo.koplugin), scanInstalled() keys the old install by
-- its old id, which no longer matches anything in the manifest: installPlugin
-- happily creates the new dir alongside it, but nothing ever removes the old
-- one, so both show up as separate active plugins on the reader. A manifest
-- entry can declare `renamed_from = {"old_id", ...}` to mark this; once the
-- new plugin is confirmed present on disk under a different dir, the old
-- directory is deleted.
-- Never one the catalogue still lists, nor Plugin Manager itself: a
-- renamed_from naming either is a mistake, and it deletes without asking.
function PluginManager:_cleanupRenamed(manifest)
    local installed = self:scanInstalled()
    local removed = {}
    local listed = { pluginmanager = true }
    for _, p in ipairs(manifest.plugins) do listed[p.id] = true end
    for _, p in ipairs(manifest.plugins) do
        if type(p.renamed_from) == "table" and installed[p.id] then
            for _, old_id in ipairs(p.renamed_from) do
                local old = not listed[old_id] and installed[old_id]
                if old and old.dir ~= installed[p.id].dir then
                    local old_path = PathGuard.pluginPath(_plugins_dir, old.dir)
                    if old_path then rm_rf(old_path) end
                    removed[#removed + 1] = old.fullname
                end
            end
        end
    end
    return removed
end

-- ---------------------------------------------------------------------------
-- Retired plugins and templates: removal (scanUnwanted is in manager.lua)
-- ---------------------------------------------------------------------------

local function unwanted_line(u)
    local why = u.reason == "template"
        and _("developer template, not a plugin")
        or  _("retired from the catalogue")
    return string.format("\u{2022} %s (%s): %s", u.fullname, u.dir, why)
end

function PluginManager:showUnwantedDialog(list)
    list = list or self:scanUnwanted()
    if #list == 0 then
        UIManager:show(InfoMessage:new{ text = _("No outdated plugins found."), timeout = 3 })
        return
    end
    local lines = {}
    for _i, u in ipairs(list) do lines[#lines + 1] = unwanted_line(u) end
    UIManager:show(ConfirmBox:new{
        text = _("These plugins should not be installed:") .. "\n\n"
            .. table.concat(lines, "\n") .. "\n\n"
            .. _("Retired plugins get no more updates, and KOReader still loads them at every start: their outdated shared code can make other games crash when opened. A template is not a plugin.\nRemove them? All their files will be deleted."),
        ok_text     = _("Remove"),
        ok_callback = function() self:removeUnwanted(list) end,
    })
end

-- Deletes each directory of `list` (and its kept backup), then checks it is
-- really gone: a partly deleted plugin is the worst outcome -- invisible
-- here once its _meta.lua is gone, still loaded by KOReader.
function PluginManager:removeUnwanted(list)
    local lfs = get_lfs()
    local removed, failed = 0, {}
    for _i, u in ipairs(list) do
        local path = PathGuard.pluginPath(_plugins_dir, u.dir)
        if path then
            rm_rf(path)
            local backup = backup_path(u.dir)
            if backup then rm_rf(backup) end
            self:forgetDiscoverInstall(u.id)
        end
        if not path or (lfs and lfs.attributes(_plugins_dir .. "/" .. u.dir, "mode")) then
            failed[#failed + 1] = u.dir
        else
            removed = removed + 1
        end
    end
    self:refreshHome()
    local text = string.format(_("%d plugin(s) removed."), removed)
    if #failed > 0 then
        text = text .. "\n" .. _("Could not remove:") .. "\n" .. table.concat(failed, "\n")
    end
    if removed > 0 then
        self:askRestart(text .. "\n" .. _("Please restart KOReader."))
    else
        UIManager:show(InfoMessage:new{ text = text, timeout = 5 })
    end
end

-- ---------------------------------------------------------------------------
-- Roll back from the plugin dialog
-- ---------------------------------------------------------------------------

-- Restores the kept previous version and, if the manifest still offers the
-- version just rolled back from (or newer), ignores it: otherwise the very
-- next Update would reinstall what the user has just backed out of.
function PluginManager:_doRestore(plugin_info, inst_info)
    local ok, result = safe_call(function() return self:restoreBackup(plugin_info.dir) end)
    if not ok then
        UIManager:show(InfoMessage:new{
            text    = _("Restore failed:") .. "\n" .. (result or "?"),
            timeout = 5,
        })
        return
    end
    local parts = { string.format(_("%s v%s restored."), inst_info.fullname, result) }
    if is_newer(result, plugin_info.version) then
        self:setIgnoredVersion(plugin_info.id, plugin_info.version)
        parts[#parts + 1] = string.format(
            _("v%s will be hidden from updates until a newer version is released.\nSee \u{201c}Ignored updates\u{2026}\u{201d} in the main menu to undo."),
            plugin_info.version
        )
    end
    self:refreshHome()
    parts[#parts + 1] = _("Please restart KOReader to apply the change.")
    self:askRestart(table.concat(parts, "\n"))
end

-- ---------------------------------------------------------------------------
-- Full update (fetch manifest + install new + update existing)
-- ---------------------------------------------------------------------------

-- Fetches manifest.json and caches the result on success. On failure, shows
-- the network-error dialog itself and returns nil -- callers can just bail
-- out when manifest is nil.
function PluginManager:_fetchManifest()
    local body, err = fetch_url(MANIFEST_URL, TIMEOUT_LARGE)
    if not body then
        UIManager:show(InfoMessage:new{
            text    = _("Network error:") .. "\n" .. (err or "?"),
            timeout = 5,
        })
        return nil
    end
    local manifest, jerr = parse_json(body)
    if not manifest or not manifest.plugins then
        UIManager:show(InfoMessage:new{
            text    = _("Network error:") .. "\n" .. (jerr or _("invalid manifest")),
            timeout = 5,
        })
        return nil
    end
    self._manifest = manifest
    self:saveManifestCache(manifest)
    return manifest
end

-- The end of every bulk run: its summary lines, and -- when anything was
-- written -- the restart offer, asked once for the whole batch.
--
-- KOReader only loads plugin Lua at startup (see is_plugin_disabled above --
-- there is no live reload), so every file written by a run is inert until a
-- restart. This prompt used to be shown only when Plugin Manager had updated
-- *itself*, which meant a bulk run that updated thirty games ended on a bare
-- "30 plugin(s) updated" and nothing said the new code wasn't live yet: the
-- user opened a game, got the previous version's behaviour, and reasonably
-- concluded the update had not been delivered.
function PluginManager:_showSummary(parts, needs_restart, has_self)
    if has_self then
        parts[#parts + 1] = _("Please restart KOReader to apply the Plugin Manager update.")
    elseif needs_restart then
        parts[#parts + 1] = _("Please restart KOReader to apply the update.")
    end
    if has_self or needs_restart then
        self:askRestart(table.concat(parts, "\n"))
    else
        UIManager:show(InfoMessage:new{ text = table.concat(parts, "\n"), timeout = 6 })
    end
end

-- Lists the entries of `plugins` this KOReader can run, and the names of the
-- ones it cannot (min_koreader): bulk runs skip those and say so in their
-- summary instead of installing something that will not load.
function PluginManager:_splitCompatible(plugins)
    local ok, skipped = {}, {}
    for _i, p in ipairs(plugins) do
        if self:isCompatible(p) then
            ok[#ok + 1] = p
        else
            skipped[#skipped + 1] = string.format("%s (KOReader %s)", p.fullname or p.id, p.min_koreader)
        end
    end
    return ok, skipped
end

-- One dialog for a whole bulk run: a heading ("Updating 110 plugin(s)…"),
-- the current item ("12/110 · Boggle") and a Stop button. Updated in place
-- with a "ui" refresh of its own area, instead of the old close-one-
-- InfoMessage-show-the-next per plugin. Stop is honoured between items: the
-- run finishes the one in progress, then ends with its summary. Neither Back
-- nor a tap beside the dialog closes it -- the run would carry on unseen.
-- Returns an object with update(line), stopped(), close() and a writable
-- `heading`.
function PluginManager:_openProgress(heading)
    local prog = { heading = heading, stop_requested = false, closed = false }
    local function text()
        local t = { prog.heading }
        if prog.line then t[#t + 1] = prog.line end
        if prog.note then t[#t + 1] = prog.note end
        return table.concat(t, "\n")
    end
    function prog.refresh()
        if prog.closed then return end
        local d = prog.dialog
        d.title = text()
        if type(d.reinit) ~= "function" then return end
        safe_call(function()
            local old = d.movable and d.movable.dimen
            if old and old.copy then old = old:copy() end
            d:reinit()
            UIManager:setDirty("all", function()
                local new = d.movable and d.movable.dimen
                if old and new and old.combine then return "ui", old:combine(new) end
                return "ui", new or old
            end)
        end)
    end
    function prog.update(_self, line)
        prog.line = line
        prog.refresh()
    end
    function prog.stopped() return prog.stop_requested end
    function prog.close()
        if prog.closed then return end
        prog.closed = true
        UIManager:close(prog.dialog)
    end
    local dialog = ButtonDialog:new{
        title       = text(),
        title_align = "center",
        buttons     = { {
            {
                text     = _("Stop"),
                callback = function()
                    if prog.stop_requested then return end
                    prog.stop_requested = true
                    prog.note = _("Stopping after the current one\u{2026}")
                    prog.refresh()
                end,
            },
        } },
    }
    dialog.onClose    = function() return true end
    dialog.onTapClose = function() return true end
    prog.dialog = dialog
    UIManager:show(dialog)
    return prog
end

-- Shared by doFullUpdate, doFullReinstall, Install everything and Import:
-- refreshes every shared library referenced by `to_process` (or already
-- installed), then installs each plugin in `to_process` one at a time, under
-- one progress dialog (see _openProgress) and with the reader kept awake
-- (see awake_guard) until the very end, whichever way the run ends.
-- `opts` lets callers customise the three user-facing strings without
-- duplicating this whole flow: nothing_to_do_text, done_text (takes one
-- %d, the count), progress_text (same). `opts.force_common` re-fetches the
-- shared libraries even when their .version stamp is already current.
-- `opts.skipped` lists plugins left out for needing a newer KOReader, for
-- the summary. `opts.progress`, if given, is a progress dialog the caller
-- owns (and closes): Install everything keeps one for plugins and patches.
-- `opts.on_done(parts, succeeded, has_self, stopped)`, if given, gets the
-- summary instead of it being shown (Import appends its GitHub installs);
-- `stopped` is true when the user pressed Stop.
function PluginManager:_runBulkInstall(manifest, to_process, opts)
    opts = opts or {}
    local installed = self:scanInstalled()

    -- Shared libraries must be refreshed independently of per-plugin
    -- version deltas: a plugin whose own version didn't change would never
    -- otherwise get its common/ mirror refreshed even when the shared lib
    -- itself did. Check every common_lib used by anything installed or
    -- about to be processed, every run.
    local to_process_ids = {}
    for _, p in ipairs(to_process) do to_process_ids[p.id] = true end
    local needed_libs, lib_order = {}, {}
    for _, p in ipairs(manifest.plugins) do
        if p.common_lib and manifest[p.common_lib] and (installed[p.id] or to_process_ids[p.id])
           and not needed_libs[p.common_lib] then
            needed_libs[p.common_lib] = true
            lib_order[#lib_order + 1] = p.common_lib
        end
    end

    local total    = #to_process
    local failed   = {}
    local has_self = false

    local own_progress = not opts.progress
    local progress = opts.progress or self:_openProgress(total == 0 and _("Checking for updates\u{2026}")
        or string.format(opts.progress_text or _("Updating %d plugin(s)\u{2026}"), total))
    local release = awake_guard()

    -- Every way out of the run goes through here first.
    local function leave()
        if own_progress then progress:close() end
        release()
    end

    local function skipped_line(parts)
        if opts.skipped and #opts.skipped > 0 then
            parts[#parts + 1] = string.format(_("Skipped, needs a newer KOReader: %s"), table.concat(opts.skipped, ", "))
        end
    end

    local function nothing_to_do()
        local removed_renamed = safe_call(function() return self:_cleanupRenamed(manifest) end) or {}
        local parts = {}
        parts[#parts + 1] = opts.nothing_to_do_text or _("All plugins are up to date.")
        for _i, fullname in ipairs(removed_renamed) do
            parts[#parts + 1] = string.format(_("Removed superseded %s."), fullname)
        end
        skipped_line(parts)
        leave()
        self:refreshHome()
        if opts.on_done then return opts.on_done(parts, 0, false, false) end
        UIManager:show(InfoMessage:new{
            text    = table.concat(parts, "\n"),
            timeout = 4,
        })
        if opts.release_wifi then self:releaseWifi() end
    end

    -- `done`: how many plugins were attempted.
    local function finish(done, stopped)
        local removed_renamed = safe_call(function() return self:_cleanupRenamed(manifest) end) or {}
        local parts = {}
        if stopped then
            parts[#parts + 1] = string.format(_("Stopped after %d/%d."), done, total)
            if #failed > 0 then
                parts[#parts + 1] = _("Failures:")
                for _, f in ipairs(failed) do parts[#parts + 1] = f end
            end
        elseif #failed > 0 then
            parts[#parts + 1] = string.format(
                _("%d/%d done. Failures:"), total - #failed, total)
            for _, f in ipairs(failed) do parts[#parts + 1] = f end
        else
            parts[#parts + 1] = string.format(opts.done_text or _("%d plugin(s) updated/installed."), total)
        end
        for _i, fullname in ipairs(removed_renamed) do
            parts[#parts + 1] = string.format(_("Removed superseded %s."), fullname)
        end
        skipped_line(parts)
        local succeeded = done - #failed
        leave()
        self:refreshHome()
        if opts.on_done then return opts.on_done(parts, succeeded, has_self, stopped) end
        self:_showSummary(parts, succeeded > 0, has_self)
        if opts.release_wifi then self:releaseWifi() end
    end

    local function step(i)
        if i > total then return finish(total, false) end
        if progress:stopped() then return finish(i - 1, true) end
        local p = to_process[i]
        progress:update(string.format(_("%d/%d \u{00b7} %s"), i, total, p.fullname or p.id))
        -- A short delay rather than nextTick: the dialog repaints, and a tap
        -- on Stop made during the previous plugin is read, before the next
        -- one starts.
        UIManager:scheduleIn(0.1, function()
            run_async(function() return self:installPlugin(p, manifest) end, function(ok, err)
                if not ok then
                    logger.warn("PluginManager: install failed for", p.id, ":", err)
                    failed[#failed + 1] = (p.fullname or p.id) .. ": " .. (err or "?")
                elseif p.id == "pluginmanager" then
                    has_self = true
                end
                -- Each fetch accumulates response-body strings that only
                -- become collectible once installPlugin returns; forcing a
                -- cycle here (rather than waiting for Lua to decide it's
                -- needed) matters on memory-constrained e-ink hardware during
                -- a long bulk run (Reinstall All processes every installed
                -- plugin, potentially dozens) -- letting memory pressure build
                -- across the whole batch is exactly what previously crashed
                -- KOReader mid-write and left a plugin's directory with only
                -- some of its files, which then failed to load at all afterward.
                collectgarbage("collect")
                -- Always advance, even after a failure above: one broken
                -- plugin must not stop the rest of a bulk run.
                step(i + 1)
            end)
        end)
    end

    if #lib_order > 0 then progress:update(_("Shared libraries\u{2026}")) end
    UIManager:scheduleIn(0.2, function()
        run_async(function()
            for _i, lib_key in ipairs(lib_order) do
                local ok, err = safe_call(function()
                    return self:ensureCommon(manifest, lib_key, opts.force_common)
                end)
                if not ok then
                    logger.warn("PluginManager: " .. lib_key .. " error:", err)
                    return false, err
                end
            end
            return true
        end, function(ok, err)
            if not ok then
                local text = _("Shared library error:") .. "\n" .. (err or "?")
                leave()
                -- A caller with more to do after the plugins (Import's GitHub
                -- installs, Install everything's patches) still gets to run it,
                -- with this error at the top of its summary.
                if opts.on_done then return opts.on_done({ text }, 0, false, false) end
                UIManager:show(InfoMessage:new{ text = text, timeout = 5 })
                return
            end
            if total == 0 then return nothing_to_do() end
            step(1)
        end)
    end)
end

function PluginManager:doFullUpdate()
    local ok, NetworkMgr = pcall(require, "ui/network/manager")
    if ok and NetworkMgr then
        NetworkMgr:runWhenOnline(function() self:_doFullUpdate() end)
    else
        self:_doFullUpdate()
    end
end

-- Refreshes the cached remote version of every Discover-linked plugin
-- that's still actually installed, piggybacked on the "Update" button
-- (already a network-required action the user takes periodically) so
-- showPluginList's "(GitHub)" section can show an update badge without
-- needing its own network call every time the list is opened. No failure
-- surfaced per item -- a plugin whose fetch fails just keeps its last known
-- cached version (or none) until the next Update.
function PluginManager:_refreshDiscoverLinkedVersions(installed, on_done)
    self:ensureSettings()
    local links = self.settings:readSetting("discover_installs") or {}
    local to_check = {}
    for id, repo in pairs(links) do
        if installed[id] then to_check[#to_check + 1] = { id = id, repo = repo } end
    end
    if #to_check == 0 then
        on_done()
        return
    end
    local notice = InfoMessage:new{ text = _("Checking linked plugins for updates\u{2026}") }
    UIManager:show(notice)
    local function step(i)
        if i > #to_check then
            UIManager:close(notice)
            on_done()
            return
        end
        local entry   = to_check[i]
        local body    = fetch_url(github_raw_base_url(entry.repo.owner, entry.repo.name) .. "_meta.lua")
        local version = body and parse_meta(body).version
        if version then self:setDiscoverUpdateCache(entry.id, version) end
        UIManager:scheduleIn(0, function() step(i + 1) end)
    end
    step(1)
end

-- What Update does with `manifest`: the updates (the same list the home
-- screen counts), plus every plugin not installed yet -- Update has always
-- installed the whole catalogue. Anything needing a newer KOReader is
-- skipped and named. Shared with Install everything, which runs exactly
-- this before its patches.
function PluginManager:_planFullUpdate(manifest)
    local installed        = self:scanInstalled()
    local updates, blocked = self:pendingUpdates(manifest, installed)
    local candidates       = {}
    for _i, p in ipairs(manifest.plugins) do
        if not installed[p.id] then candidates[#candidates + 1] = p end
    end
    local new_ok, new_skipped = self:_splitCompatible(candidates)
    local to_process = {}
    for _i, p in ipairs(updates) do to_process[#to_process + 1] = p end
    for _i, p in ipairs(new_ok)  do to_process[#to_process + 1] = p end
    local _ok, skipped = self:_splitCompatible(blocked)
    for _i, name in ipairs(new_skipped) do skipped[#skipped + 1] = name end
    return {
        installed  = installed,
        to_process = to_process,
        skipped    = skipped,
        n_update   = #updates,
        n_new      = #new_ok,
    }
end

function PluginManager:_doFullUpdate()
    local notice = InfoMessage:new{ text = _("Fetching plugin list\u{2026}") }
    UIManager:show(notice)
    UIManager:scheduleIn(0.2, function()
        UIManager:close(notice)
        local manifest = self:_fetchManifest()
        if not manifest then return end

        local plan = self:_planFullUpdate(manifest)
        self:_refreshDiscoverLinkedVersions(plan.installed, function()
            -- Started without the home screen (Dashboard's "Update plugins"):
            -- no screen will close to give Wi-Fi back, so the run does it.
            self:_runBulkInstall(manifest, plan.to_process, {
                skipped      = plan.skipped,
                release_wifi = not self._home_menu,
            })
        end)
    end)
end
