-- manager.lua -- everything the Plugin Manager does once it is used:
-- its screens, installs and updates, Discover, patches, export / import.
--
-- main.lua keeps only what KOReader needs at startup (menu entry, settings /
-- manifest cache, daily background check) and loads this file the first
-- time one of its methods is called. Loaded once per session; it adds its
-- methods to the PluginManager class main.lua passes in.
--
-- This file holds the home screen and what it needs to open (installed scan,
-- update count, ignored updates, retired plugins). The rest lives in parts,
-- each loaded the first time one of its methods is called (PARTS below):
--   pminstall.lua     installs, updates, removal, roll back, the Update run
--   pmlist.lua        the plugin list and per-plugin screens
--   pmdiscover.lua    Discover plugins (GitHub search, zipball installs)
--   pmpatches.lua     patches
--   pmmaintenance.lua Install everything, Reinstall / Remove all, Export / Import
-- with the shared helpers in pmutil.lua (and pmgithub.lua for the two
-- Discover parts).

local _dir = debug.getinfo(1, "S").source:sub(2):match("(.*[/\\])") or "./"

local function lrequire(name)
    local key = _dir .. name
    if not package.loaded[key] then
        package.loaded[key] = assert(loadfile(_dir .. name .. ".lua"))()
    end
    return package.loaded[key]
end

local PluginManager = ...

-- ---------------------------------------------------------------------------
-- Parts, loaded on demand
-- ---------------------------------------------------------------------------

-- Each method of a part is a stub until then, like main.lua's stubs for this
-- file. test_lazy_parts_spec.lua checks each list against its file.
local PARTS = {
    pminstall = {
        "ensureCommon", "getBackupVersion", "backupPlugin", "restoreBackup",
        "installPlugin", "_doInstall", "_doRemove", "_cleanupRenamed", "showUnwantedDialog",
        "removeUnwanted", "_doRestore", "_fetchManifest", "_showSummary",
        "_splitCompatible", "_openProgress", "_runBulkInstall", "doFullUpdate",
        "_refreshDiscoverLinkedVersions", "_planFullUpdate", "_doFullUpdate",
    },
    pmlist = {
        "_displayReadme", "_fetchAndShowReadme", "showReadme", "showWhatsNew",
        "showScreenshot", "showInstalledDialog", "showAvailableDialog", "getListSort",
        "cycleListSort", "showCategoryFilterDialog", "showPluginListFilterDialog",
        "_pluginListItems", "_pluginListView", "showPluginList",
    },
    pmdiscover = {
        "searchGithubPlugins", "listGithubOwnerPlugins", "describeExistingInstall",
        "installFromGithubRepo", "installAllFromGithub", "getDiscoverSort",
        "cycleDiscoverSort", "showDiscoverFilterDialog", "showDiscoveredRepoDialog",
        "showDiscoverDialog", "confirmInstallAll", "confirmLinkRepo", "_showDiscoverDialog",
        "checkDiscoverUpdate", "verifyAndLinkRepo", "showLinkRepoDialog",
        "showLocalOnlyDialog",
    },
    pmpatches = {
        "listGithubOwnerPatchRepos", "searchGithubPatchRepos", "listRepoPatchFiles",
        "getPatchInstall", "recordPatchInstall", "forgetPatchInstall",
        "scanInstalledPatches", "installPatchFile", "_doInstallPatch", "setPatchDisabled",
        "_installPatchBatch", "installAllPatches", "confirmInstallAllPatches",
        "patchStates", "_listManifestPatches", "checkPatchUpdate", "getDiscoverPatchesSort",
        "cycleDiscoverPatchesSort", "showDiscoverPatchesFilterDialog",
        "showDiscoveredPatchDialog", "showPatchRepoDialog", "showDiscoverPatchesDialog",
        "_showDiscoverPatchesDialog", "showInstalledPatchDialog",
        "showInstalledPatchesList", "showPatchesMainDialog",
    },
    pmmaintenance = {
        "doFullReinstall", "doRemoveAll", "_doRemoveAll", "_doFullReinstall",
        "doInstallEverything", "_doInstallEverything", "_runInstallEverything",
        "exportInstalled", "confirmImport", "_runImport",
    },
}

local function load_part(part)
    local key = _dir .. part
    if package.loaded[key] then return end
    package.loaded[key] = true
    local ok, err = pcall(function()
        assert(loadfile(_dir .. part .. ".lua"))(PluginManager)
    end)
    if not ok then
        package.loaded[key] = nil
        error(err, 0)
    end
end

for part, methods in pairs(PARTS) do
    for _i, name in ipairs(methods) do
        local stub
        stub = function(self, ...)
            load_part(part)
            local method = PluginManager[name]
            if method == stub then error(part .. ".lua does not define PluginManager:" .. name, 2) end
            return method(self, ...)
        end
        PluginManager[name] = stub
    end
end

-- Every part, loaded now. Plugin Manager calls this before it replaces or
-- deletes its own files: a part first loaded after that would be the new
-- version's file, run against this session's older code.
local function load_all_parts()
    for part in pairs(PARTS) do load_part(part) end
end

PluginManager.MANAGER_PARTS = PARTS
PluginManager.loadAllParts  = load_all_parts

local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox   = require("ui/widget/confirmbox")
local InfoMessage  = require("ui/widget/infomessage")
local UIManager    = require("ui/uimanager")
local _       = lrequire("i18n")
local PMLogic = lrequire("pmlogic")

local U = lrequire("pmutil")
local _plugins_dir       = U._plugins_dir
local fetch_url          = U.fetch_url
local full_screen_menu   = U.full_screen_menu
local get_lfs            = U.get_lfs
local is_plugin_disabled = U.is_plugin_disabled
local MANIFEST_URL       = U.MANIFEST_URL
local read_meta          = U.read_meta
local safe_call          = U.safe_call
local TIMEOUT_LARGE      = U.TIMEOUT_LARGE

-- ---------------------------------------------------------------------------
-- Ignored updates
-- ---------------------------------------------------------------------------

-- A plugin id can have at most one ignored version at a time: the one the
-- user last chose to skip. If the manifest later advances past it, is_newer()
-- against the *new* manifest version stops matching this stale entry on its
-- own, so the update reappears without needing any active cleanup.
function PluginManager:isVersionIgnored(id, version)
    self:ensureSettings()
    local ignored = self.settings:readSetting("ignored_versions") or {}
    return ignored[id] == version
end

function PluginManager:setIgnoredVersion(id, version)
    self:ensureSettings()
    local ignored = self.settings:readSetting("ignored_versions") or {}
    ignored[id] = version
    self.settings:saveSetting("ignored_versions", ignored)
    self.settings:flush()
end

-- ---------------------------------------------------------------------------
-- Restart prompt
-- ---------------------------------------------------------------------------

-- KOReader loads plugin and patch Lua once, at startup, so every change this
-- plugin makes waits for a restart. Rather than only saying so, offer it:
-- UIManager:askForRestart shows KOReader's own "Restart now / Restart later"
-- box where the device can restart itself, and a plain notice where it
-- cannot. It needs the Restart handler the device layer installs; without
-- it (an older KOReader, or a test harness) the text is shown as a plain
-- notice. Both land on the next tick, so the box comes out on top of a
-- screen rebuilt in the same callback (showScreenMenu's `reopen`).
function PluginManager:askRestart(text)
    if UIManager.askForRestart and UIManager.event_handlers
       and UIManager.event_handlers.Restart and UIManager.event_handlers.PowerOff then
        UIManager:askForRestart(text)
        return
    end
    UIManager:nextTick(function()
        UIManager:show(InfoMessage:new{ text = text, timeout = 8 })
    end)
end

-- ---------------------------------------------------------------------------
-- KOReader version (manifest `min_koreader`)
-- ---------------------------------------------------------------------------

-- Normalised the way frontend/version.lua does it; nil when KOReader cannot
-- say (no version module, or a dev build), which PMLogic treats as
-- "compatible" -- the field warns, it never locks anyone out.
local function koreader_version()
    local ok, Version = pcall(require, "version")
    if not ok or type(Version) ~= "table" or not Version.getNormalizedCurrentVersion then return nil end
    local ok2, v = pcall(Version.getNormalizedCurrentVersion, Version)
    return ok2 and v or nil
end

local function koreader_short_version()
    local ok, Version = pcall(require, "version")
    if ok and type(Version) == "table" and Version.getShortVersion then
        local ok2, v = pcall(Version.getShortVersion, Version)
        if ok2 and v then return v end
    end
    return "?"
end

function PluginManager:isCompatible(plugin_info)
    local min = plugin_info and plugin_info.min_koreader
    return PMLogic.koreaderCompatible(type(min) == "string" and min or nil, koreader_version())
end

-- Runs `proceed` straight away for a compatible plugin; otherwise says what
-- it needs and lets the user install anyway (a plugin may well degrade
-- gracefully -- only its author's declared minimum is known here).
function PluginManager:confirmCompatible(plugin_info, proceed)
    if self:isCompatible(plugin_info) then return proceed() end
    UIManager:show(ConfirmBox:new{
        text        = string.format(
            _("%s v%s needs KOReader %s or newer (this is %s).\nIt may not work. Install anyway?"),
            plugin_info.fullname, plugin_info.version, plugin_info.min_koreader, koreader_short_version()
        ),
        ok_text     = _("Install anyway"),
        ok_callback = proceed,
    })
end

-- ---------------------------------------------------------------------------
-- Discover installs (plugin id -> source GitHub repo)
-- ---------------------------------------------------------------------------

-- manifest.json plugins carry their own raw_base_url, so the repo link is
-- already right there in the data pluginmanager already caches. A plugin
-- installed via "Discover plugins…" has no manifest entry at all, so
-- without this it would become indistinguishable from any other
-- third-party-installed plugin the moment it lands in plugins/ -- no way to
-- check it for updates ever again. This is the minimal fix: remember which
-- repo it came from, keyed by the same id scanInstalled() already uses.
function PluginManager:getDiscoverInstall(id)
    self:ensureSettings()
    local all = self.settings:readSetting("discover_installs") or {}
    return all[id]
end

function PluginManager:recordDiscoverInstall(id, repo)
    self:ensureSettings()
    local all = self.settings:readSetting("discover_installs") or {}
    all[id] = { owner = repo.owner, name = repo.name, full_name = repo.full_name }
    self.settings:saveSetting("discover_installs", all)
    self.settings:flush()
end

function PluginManager:forgetDiscoverInstall(id)
    self:ensureSettings()
    local all = self.settings:readSetting("discover_installs") or {}
    if all[id] == nil then return end
    all[id] = nil
    self.settings:saveSetting("discover_installs", all)
    self:setDiscoverUpdateCache(id, nil)
    self.settings:flush()
end

-- Last remote version seen for a Discover-linked plugin, refreshed by
-- _refreshDiscoverLinkedVersions (piggybacked on the "Update" button) so
-- showPluginList can flag an available update for it without a network call
-- on every list open, the same way the manifest section's badge is driven
-- by the already-cached manifest rather than a live check per open.
function PluginManager:getDiscoverUpdateCache(id)
    self:ensureSettings()
    local all = self.settings:readSetting("discover_update_cache") or {}
    return all[id]
end

function PluginManager:setDiscoverUpdateCache(id, version)
    self:ensureSettings()
    local all = self.settings:readSetting("discover_update_cache") or {}
    all[id] = version
    self.settings:saveSetting("discover_update_cache", all)
    self.settings:flush()
end


-- ---------------------------------------------------------------------------
-- Installed-plugin scan
-- ---------------------------------------------------------------------------

function PluginManager:scanInstalled()
    local lfs = get_lfs()
    if not lfs then return {} end
    local installed = {}
    local ok = pcall(function()
        for entry in lfs.dir(_plugins_dir) do
            -- KOReader's own PluginLoader derives a plugin's id from its
            -- directory name (stripping ".koplugin") and ignores/warns on
            -- any "name" field in _meta.lua -- match that here instead of
            -- trusting _meta.lua's own (now-removed) name field.
            local id = entry:match("^(.*)%.koplugin$")
            if id then
                local meta = read_meta(_plugins_dir .. "/" .. entry .. "/_meta.lua")
                if meta then
                    installed[id] = {
                        id       = id,
                        version  = meta.version or "?",
                        fullname = meta.fullname or id,
                        dir      = entry,
                        disabled = is_plugin_disabled(id),
                    }
                end
            end
        end
    end)
    if not ok then return {} end
    return installed
end

-- ---------------------------------------------------------------------------
-- Silent background check  (auto, called from init)
-- ---------------------------------------------------------------------------

-- The one definition of "an update is available", shared by the home
-- screen's count, the silent check and the Update button so the three never
-- disagree: an installed plugin whose manifest version is newer, not
-- ignored, and runnable on this KOReader. The second list holds the updates
-- held back by min_koreader. No network: `manifest` is whatever is cached.
function PluginManager:pendingUpdates(manifest, installed)
    if not manifest or type(manifest.plugins) ~= "table" then return {}, {} end
    return PMLogic.pendingUpdates(
        manifest.plugins,
        installed or self:scanInstalled(),
        function(id, version) return self:isVersionIgnored(id, version) end,
        function(p) return self:isCompatible(p) end
    )
end

function PluginManager:_silentCheck()
    -- Only run if already connected; never prompt the user.
    local ok, NetworkMgr = pcall(require, "ui/network/manager")
    if ok and NetworkMgr and not NetworkMgr:isConnected() then return end

    local body = fetch_url(MANIFEST_URL, TIMEOUT_LARGE)
    if not body then return end
    local manifest = parse_json(body)
    if not manifest or not manifest.plugins then return end
    self._manifest = manifest
    self:saveManifestCache(manifest)

    local n_update = #self:pendingUpdates(manifest)
    self:refreshHome()
    local n_unwanted = #self:scanUnwanted()
    if n_unwanted > 0 then
        UIManager:show(InfoMessage:new{
            text    = string.format(_("Plugin Manager: %d outdated plugin(s) should be removed. They can make other games crash."), n_unwanted),
            timeout = 8,
        })
    end
    if n_update > 0 then
        UIManager:show(InfoMessage:new{
            text    = string.format(_("Plugin Manager: %d update(s) available."), n_update),
            timeout = 5,
        })
    end
end

function PluginManager:showIgnoredDialog()
    self:ensureSettings()
    local ignored = self.settings:readSetting("ignored_versions") or {}
    local ids = {}
    for id, version in pairs(ignored) do
        if version then ids[#ids + 1] = id end
    end
    table.sort(ids)

    local dlg
    local buttons = {}

    if #ids == 0 then
        buttons[#buttons + 1] = {{ text = _("No ignored updates."), enabled = false }}
    else
        for _i, id in ipairs(ids) do
            local pid = id
            buttons[#buttons + 1] = {
                { text = pid .. "  v" .. ignored[id], enabled = false },
                {
                    text     = _("Un-ignore"),
                    callback = function()
                        UIManager:close(dlg)
                        self:setIgnoredVersion(pid, nil)
                        self:showIgnoredDialog()
                    end,
                },
            }
        end
    end

    buttons[#buttons + 1] = {{
        text     = _("Close"),
        callback = function() UIManager:close(dlg) end,
    }}

    dlg = ButtonDialog:new{ title = _("Ignored updates"), buttons = buttons }
    UIManager:show(dlg)
end

-- ---------------------------------------------------------------------------
-- Retired plugins and templates
-- ---------------------------------------------------------------------------

-- Installed plugins that must go (PMLogic.unwantedPlugins): ones retired from
-- the catalogue, which nothing else here ever touches again -- "Remove all"
-- and Update only act on manifest plugins, and the list shows them as
-- "(local)" like any third-party plugin -- and the _skeleton template. Every
-- *.koplugin directory counts, with or without a _meta.lua.
function PluginManager:scanUnwanted()
    local lfs = get_lfs()
    if not lfs then return {} end
    local dirs = {}
    pcall(function()
        for entry in lfs.dir(_plugins_dir) do
            if entry:match("%.koplugin$")
               and lfs.attributes(_plugins_dir .. "/" .. entry, "mode") == "directory" then
                dirs[#dirs + 1] = entry
            end
        end
    end)
    local list = PMLogic.unwantedPlugins(dirs, self:getManifest())
    for _i, u in ipairs(list) do
        local meta = read_meta(_plugins_dir .. "/" .. u.dir .. "/_meta.lua")
        u.fullname = (meta and meta.fullname) or u.id
        u.version  = meta and meta.version
    end
    return list
end

-- ---------------------------------------------------------------------------
-- Plugin list refresh (the list itself is pmlist.lua)
-- ---------------------------------------------------------------------------

-- Rows of the overview that open a group, by group id.
local function find_group_row(rows, id)
    for _i, row in ipairs(rows) do
        if row._group == id and row.sub_item_table then return row end
    end
end

-- Rebuilds the open plugin list in place (versions, updates, installed or
-- not) after an install, update, removal, ignore or (de)activation, staying
-- in the open group and on the same page. An error leaves the list as it
-- was and is logged (crash.log), like refreshHome.
function PluginManager:refreshPluginList()
    local menu = self._list_menu
    if not menu then return end
    safe_call(function()
        local items = self:_pluginListItems() or {}
        local rows, subtitle = self:_pluginListView(items)
        if menu.title_bar then menu.title_bar:setSubTitle(subtitle, true) end
        local row = menu._group and find_group_row(rows, menu._group)
        local title, list = nil, rows
        if row then
            rows.title = menu.item_table_stack[1] and menu.item_table_stack[1].title or _("Plugins")
            menu.item_table_stack = { rows }
            title, list = row.text, row.sub_item_table
        else
            menu.item_table_stack = {}
            menu._group = nil
            title = _("Plugins")
        end
        local per = menu.perpage or 1
        local last = math.max(1, math.ceil(#list / per))
        if (menu.page or 1) > last then menu.page = last end
        menu:switchItemTable(title, list, -1)
    end)
end

-- ---------------------------------------------------------------------------
-- Main dialog
-- ---------------------------------------------------------------------------

-- ✓/✗ Wi-Fi radio state, refreshed when the main dialog opens and whenever
-- KOReader reports the network going up or down (refreshHome).
-- isWifiOn() (as opposed to isConnected()) reflects the radio switch itself,
-- which is what a user checking "is Wi-Fi on" actually wants to know. On
-- devices without a Wi-Fi toggle it always returns true, so the line always
-- reads "on" there -- harmless, since network is effectively always available.
function PluginManager:wifiStatusLine()
    local ok, NetworkMgr = pcall(require, "ui/network/manager")
    if not ok or not NetworkMgr or not NetworkMgr.isWifiOn then return nil end
    if NetworkMgr:isWifiOn() then
        return _("\u{2713} Wi-Fi on")
    end
    return _("\u{2717} Wi-Fi off")
end

-- A full-screen menu, like the plugin list and like every game in the fleet,
-- rather than a pop-up. entries are { text, callback [, reopen] }. A chosen
-- entry opens on top of it, so closing a list comes back here instead of
-- dropping out to the book; an entry marked `reopen` changes this screen's own
-- labels, so the screen is closed and `rebuild` builds it afresh.
local function screen_menu_items(entries)
    local items = {}
    for _i, entry in ipairs(entries) do
        items[#items + 1] = { text = entry.text, entry = entry }
    end
    return items
end

function PluginManager:showScreenMenu(title, subtitle, entries, rebuild)

    local items = screen_menu_items(entries)

    local menu_instance = full_screen_menu{
        title      = title,
        subtitle   = subtitle,
        item_table = items,
    }
    function menu_instance:onMenuChoice(item)
        local entry = item.entry
        if entry.reopen then
            UIManager:close(self)
            entry.callback()
            if rebuild then rebuild() end
        else
            entry.callback()
        end
    end
    UIManager:show(menu_instance)
    return menu_instance
end

-- "Update", or "Update (3)" when the cached manifest already shows three
-- updates (the same count pendingUpdates gives the Update button). Read from
-- the cache and a local scan only: opening the home screen never touches
-- the network.
function PluginManager:updateEntryText()
    local n = #self:pendingUpdates(self:getManifest())
    if n > 0 then return string.format(_("Update (%d)"), n) end
    return _("Update")
end

-- Everyday actions first; the rare bulk ones (two of them destructive) sit
-- one level down, under Maintenance, away from a mis-tap on Update.
function PluginManager:homeEntries()
    local entries = {
        { text = self:updateEntryText(),             callback = function() self:doFullUpdate() end },
        { text = _("Plugin list"),                   callback = function() self:showPluginList() end },
        { text = _("Discover plugins\u{2026}"),       callback = function() self:showDiscoverDialog() end },
        { text = _("Patches\u{2026}"),                callback = function() self:showPatchesMainDialog() end },
        { text = _("Ignored updates\u{2026}"),        callback = function() self:showIgnoredDialog() end },
        { text = _("Maintenance\u{2026}"),            callback = function() self:showMaintenanceMenu() end },
    }
    -- Retired plugins / templates still on the device: offered first, and
    -- only while there are some (PluginManager:scanUnwanted).
    local unwanted = self:scanUnwanted()
    if #unwanted > 0 then
        table.insert(entries, 1, {
            text     = string.format(_("Remove outdated plugins (%d)\u{2026}"), #unwanted),
            callback = function() self:showUnwantedDialog() end,
        })
    end
    return entries
end

function PluginManager:maintenanceEntries()
    return {
        { text = _("Install everything\u{2026}"), callback = function() self:doInstallEverything() end },
        {
            text     = _("Reinstall all\u{2026}"),
            callback = function()
                UIManager:show(ConfirmBox:new{
                    text        = _("Reinstall every installed plugin?\nThis re-downloads all their files, including shared libraries."),
                    ok_text     = _("Reinstall all"),
                    ok_callback = function() self:doFullReinstall() end,
                })
            end,
        },
        {
            text     = _("Remove all\u{2026}"),
            callback = function()
                UIManager:show(ConfirmBox:new{
                    text        = _("Remove every plugin managed by Plugin Manager?\nAll their files will be deleted. Plugin Manager itself and any other plugin on your device (including KOReader's own) are left untouched."),
                    ok_text     = _("Remove all"),
                    ok_callback = function() self:doRemoveAll() end,
                })
            end,
        },
        { text = _("Export installed list"),           callback = function() self:exportInstalled() end },
        { text = _("Import list\u{2026}"),             callback = function() self:confirmImport() end },
    }
end

-- Ends a network session: if one of Plugin Manager's actions turned Wi-Fi
-- on (runWhenOnline -> beforeWifiAction), KOReader now applies the user's
-- "Action when done with Wi-Fi" setting (prompt by default, turn off, or
-- leave on). It does nothing when Wi-Fi was already on. On the next tick, so
-- a quit or restart in progress never gets a prompt. Called when the home
-- screen closes, and after an Update started from elsewhere (Dashboard).
function PluginManager:releaseWifi()
    UIManager:nextTick(function()
        local ok, NetworkMgr = pcall(require, "ui/network/manager")
        if ok and NetworkMgr and NetworkMgr.afterWifiAction then
            pcall(NetworkMgr.afterWifiAction, NetworkMgr)
        end
    end)
end

function PluginManager:showMaintenanceMenu()
    self:showScreenMenu(_("Maintenance"), nil, self:maintenanceEntries())
end

function PluginManager:showMainDialog()
    local menu = self:showScreenMenu(_("Plugin Manager"), self:wifiStatusLine(), self:homeEntries())
    -- Remembered while it is open, so an install, update, ignore or remove
    -- made from a screen above it can refresh its update count in place.
    self._home_menu = menu
    local pm = self
    local orig_close = menu.onCloseWidget
    function menu:onCloseWidget()
        if pm._home_menu == self then pm._home_menu = nil end
        -- Leaving Plugin Manager ends its network session.
        pm:releaseWifi()
        if orig_close then return orig_close(self) end
    end
end

-- Recounts updates on the home screen, if it is open, and re-reads the
-- Wi-Fi line under its title (it is also called on NetworkConnected and
-- NetworkDisconnected, see main.lua). Cheap -- cached manifest plus a local
-- scan -- and silent on any error: a stale label must never break the action
-- that triggered the refresh.
function PluginManager:refreshHome()
    self:refreshPluginList()
    local menu = self._home_menu
    if not menu then return end
    safe_call(function()
        local status = self:wifiStatusLine()
        if status and menu.title_bar then menu.title_bar:setSubTitle(status, true) end
        menu:switchItemTable(nil, screen_menu_items(self:homeEntries()), -1)
    end)
end
