-- pmmaintenance.lua -- the bulk actions of the Maintenance
-- screen: Install everything, Reinstall all, Remove all, Export / Import.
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

local ConfirmBox  = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local InfoMessage = require("ui/widget/infomessage")
local UIManager   = require("ui/uimanager")
local _         = lrequire("i18n")
local PMLogic   = lrequire("pmlogic")
local PathGuard = lrequire("pathguard")

local U = lrequire("pmutil")
local _plugins_dir = U._plugins_dir
local awake_guard  = U.awake_guard
local backup_path  = U.backup_path
local read_file    = U.read_file
local rm_rf        = U.rm_rf
local safe_call    = U.safe_call
local when_online  = U.when_online
local write_file   = U.write_file

-- ---------------------------------------------------------------------------
-- Reinstall all / Remove all
-- ---------------------------------------------------------------------------

-- Forces a full reinstall of every currently-installed plugin, regardless
-- of whether its own version already matches the manifest. Complements
-- Update: a shared-lib-only fix bumps common_lib's version but not every
-- consuming plugin's own _meta.lua version, so those plugins never appear
-- in Update's to_process list and their common/ mirror is never refreshed by
-- it -- Reinstall All exists as the unconditional "just fetch everything
-- again" escape hatch for exactly that case (or any other local corruption).
function PluginManager:doFullReinstall()
    local ok, NetworkMgr = pcall(require, "ui/network/manager")
    if ok and NetworkMgr then
        NetworkMgr:runWhenOnline(function() self:_doFullReinstall() end)
    else
        self:_doFullReinstall()
    end
end

function PluginManager:doRemoveAll()
    local ok, NetworkMgr = pcall(require, "ui/network/manager")
    if ok and NetworkMgr then
        NetworkMgr:runWhenOnline(function() self:_doRemoveAll() end)
    else
        self:_doRemoveAll()
    end
end

-- Removes every installed plugin *that Plugin Manager itself manages*,
-- except Plugin Manager (deleting its own directory mid-run would leave no
-- way to reinstall anything afterwards). scanInstalled() picks up any
-- "*.koplugin" directory with a _meta.lua -- which includes KOReader's own
-- built-in plugins and unrelated third-party plugins, not just ones this
-- fleet's manifest installed. The manifest is the only reliable membership
-- check, so it's fetched live (like doFullUpdate/doFullReinstall) rather
-- than trusting scanInstalled() alone, to avoid deleting plugins Plugin
-- Manager never put there.
function PluginManager:_doRemoveAll()
    local notice = InfoMessage:new{ text = _("Fetching plugin list\u{2026}") }
    UIManager:show(notice)
    UIManager:scheduleIn(0.2, function()
        UIManager:close(notice)
        local manifest = self:_fetchManifest()
        if not manifest then return end

        local managed_ids = {}
        for _, p in ipairs(manifest.plugins) do managed_ids[p.id] = true end

        local installed = self:scanInstalled()
        local to_remove = {}
        for id, inst in pairs(installed) do
            if id ~= "pluginmanager" and managed_ids[id] then
                to_remove[#to_remove + 1] = inst
            end
        end
        table.sort(to_remove, function(a, b) return a.fullname < b.fullname end)

        if #to_remove == 0 then
            UIManager:show(InfoMessage:new{
                text    = _("No plugins to remove."),
                timeout = 3,
            })
            return
        end

        local total = #to_remove
        local function step(i)
            if i > total then
                self:refreshHome()
                UIManager:show(InfoMessage:new{
                    text    = string.format(_("%d plugin(s) removed."), total),
                    timeout = 5,
                })
                return
            end
            local inst = to_remove[i]
            local inst_path = PathGuard.pluginPath(_plugins_dir, inst.dir)
            if inst_path then rm_rf(inst_path) end
            local backup = backup_path(inst.dir)
            if backup then rm_rf(backup) end
            UIManager:scheduleIn(0, function() step(i + 1) end)
        end
        step(1)
    end)
end

function PluginManager:_doFullReinstall()
    local notice = InfoMessage:new{ text = _("Fetching plugin list\u{2026}") }
    UIManager:show(notice)
    UIManager:scheduleIn(0.2, function()
        UIManager:close(notice)
        local manifest = self:_fetchManifest()
        if not manifest then return end

        local installed  = self:scanInstalled()
        local candidates = {}
        for _, p in ipairs(manifest.plugins) do
            if installed[p.id] then
                candidates[#candidates + 1] = p
            end
        end
        -- Reinstall fetches the manifest's (latest) version, so the same
        -- KOReader requirement applies as for an update.
        local to_process, skipped = self:_splitCompatible(candidates)

        self:_runBulkInstall(manifest, to_process, {
            nothing_to_do_text = _("No plugins installed."),
            done_text          = _("%d plugin(s) reinstalled."),
            progress_text      = _("Reinstalling %d plugin(s)\u{2026}"),
            force_common       = true,
            skipped            = skipped,
        })
    end)
end

-- ---------------------------------------------------------------------------
-- Install everything: Update, then the manifest's patches
-- ---------------------------------------------------------------------------

function PluginManager:doInstallEverything()
    when_online(function() self:_doInstallEverything() end)
end

-- Fetches the plugin list, works out what Update would do and which
-- patches the manifest's repositories would add or change, and confirms
-- with those numbers before touching anything.
function PluginManager:_doInstallEverything()
    local notice = InfoMessage:new{ text = _("Fetching plugin list\u{2026}") }
    UIManager:show(notice)
    UIManager:scheduleIn(0.2, function()
        UIManager:close(notice)
        local manifest = self:_fetchManifest()
        if not manifest then return end
        local plan = self:_planFullUpdate(manifest)

        local listing = InfoMessage:new{ text = _("Loading patches\u{2026}") }
        UIManager:show(listing)
        UIManager:scheduleIn(0.2, function()
            UIManager:close(listing)
            local repo_results = self:_listManifestPatches(manifest)
            local all_items = {}
            for _i, r in ipairs(repo_results) do
                for _j, it in ipairs(r.items or {}) do all_items[#all_items + 1] = it end
            end
            local patch_plan = PMLogic.planPatchInstalls(all_items, self:patchStates())
            local counts     = PMLogic.everythingCounts(plan.n_update, plan.n_new, repo_results, patch_plan)

            local lines = {}
            local function notes()
                if #plan.skipped > 0 then
                    lines[#lines + 1] = string.format(_("Skipped, needs a newer KOReader: %s"), table.concat(plan.skipped, ", "))
                end
                if counts.patches_disabled > 0 then
                    local names = {}
                    for _i, it in ipairs(patch_plan.disabled) do names[#names + 1] = it.name end
                    lines[#lines + 1] = string.format(_("Left disabled: %s"), table.concat(names, ", "))
                end
                for _i, r in ipairs(repo_results) do
                    if r.err then
                        lines[#lines + 1] = string.format(_("Could not list patches from %s: %s"), r.full_name, r.err)
                    end
                end
            end

            -- Nothing to confirm, but the run still happens: like Update
            -- with nothing outdated, it refreshes a shared library whose
            -- version moved on its own, and its summary says all is current.
            if counts.nothing_to_do then
                return self:_runInstallEverything(manifest, plan, patch_plan, repo_results)
            end

            lines[#lines + 1] = _("Install everything?")
            lines[#lines + 1] = string.format(_("Plugins: %d to install, %d to update."), counts.plugins_new, counts.plugins_update)
            if counts.repos > 0 then
                lines[#lines + 1] = string.format(_("Patches: %d to install from %d repositories."), counts.patches, counts.repos)
            end
            notes()
            UIManager:show(ConfirmBox:new{
                text        = table.concat(lines, "\n"),
                ok_text     = _("Install"),
                ok_callback = function()
                    self:_runInstallEverything(manifest, plan, patch_plan, repo_results)
                end,
            })
        end)
    end)
end

-- Update's own bulk run, then the patches, then one summary and one
-- restart prompt. The patch part runs whatever the plugin part did (even a
-- shared-library error), and its own failures are added to the plugin
-- results rather than replacing them.
function PluginManager:_runInstallEverything(manifest, plan, patch_plan, repo_results)
    -- Held across both halves, and one progress dialog for both.
    local release = awake_guard()
    self:_refreshDiscoverLinkedVersions(plan.installed, function()
        local progress = self:_openProgress(#plan.to_process == 0 and _("Checking for updates\u{2026}")
            or string.format(_("Updating %d plugin(s)\u{2026}"), #plan.to_process))
        local function summary(parts, needs_restart, has_self)
            progress:close()
            release()
            self:_showSummary(parts, needs_restart, has_self)
        end
        self:_runBulkInstall(manifest, plan.to_process, {
            skipped  = plan.skipped,
            progress = progress,
            on_done  = function(parts, succeeded, has_self, stopped)
                -- Stop ends the whole run: the patches are not started.
                if stopped then return summary(parts, succeeded > 0, has_self) end
                local function finish(p_succeeded, p_failed, p_stopped)
                    if #repo_results > 0 then
                        local total = #patch_plan.install
                        if p_stopped then
                            parts[#parts + 1] = string.format(_("Patches: stopped after %d/%d."), p_succeeded + #p_failed, total)
                            if #p_failed > 0 then
                                parts[#parts + 1] = _("Failures:")
                                for _i, f in ipairs(p_failed) do parts[#parts + 1] = f end
                            end
                        elseif total == 0 then
                            parts[#parts + 1] = _("All patches are up to date.")
                        elseif #p_failed > 0 then
                            parts[#parts + 1] = string.format(_("Patches: %d/%d installed. Failures:"), p_succeeded, total)
                            for _i, f in ipairs(p_failed) do parts[#parts + 1] = f end
                        else
                            parts[#parts + 1] = string.format(_("%d patch(es) installed."), p_succeeded)
                        end
                    end
                    if #patch_plan.disabled > 0 then
                        local names = {}
                        for _i, it in ipairs(patch_plan.disabled) do names[#names + 1] = it.name end
                        parts[#parts + 1] = string.format(_("Left disabled: %s"), table.concat(names, ", "))
                    end
                    for _i, r in ipairs(repo_results) do
                        if r.err then
                            parts[#parts + 1] = string.format(_("Could not list patches from %s: %s"), r.full_name, r.err)
                        end
                    end
                    summary(parts, succeeded + p_succeeded > 0, has_self)
                end
                progress.heading = _("Patches")
                local ok, err = safe_call(function()
                    self:_installPatchBatch(patch_plan.install, finish, progress)
                    return true
                end)
                if not ok then
                    parts[#parts + 1] = _("Install failed:") .. " " .. (err or "?")
                    summary(parts, succeeded > 0, has_self)
                end
            end,
        })
    end)
end

-- ---------------------------------------------------------------------------
-- Export / import of the installed list
-- ---------------------------------------------------------------------------

-- JSON, in KOReader's data directory (next to settings/ and plugins/), so it
-- is easy to find over USB and to copy to another reader: a person can read
-- it, and it holds no settings, only what to install (see PMLogic.buildExport).
local EXPORT_FILE = "pluginmanager-export.json"

local function export_path()
    return DataStorage:getDataDir() .. "/" .. EXPORT_FILE
end

function PluginManager:exportInstalled()
    if not self:getManifest() then
        UIManager:show(InfoMessage:new{
            text    = _("Press Update once first: the export needs the plugin list."),
            timeout = 5,
        })
        return
    end
    self:ensureSettings()
    local data = PMLogic.buildExport(
        self:scanInstalled(),
        self:getManifest().plugins,
        self.settings:readSetting("discover_installs") or {},
        os.date("%Y-%m-%d")
    )
    local ok, err = write_file(export_path(), PMLogic.encodeJson(data) .. "\n")
    if not ok then
        UIManager:show(InfoMessage:new{
            text    = _("Export failed:") .. "\n" .. tostring(err),
            timeout = 5,
        })
        return
    end
    UIManager:show(InfoMessage:new{
        text    = string.format(_("%d plugin(s) exported to:\n%s\nCopy this file to the same place on another reader, then use Import there."),
            #data.plugins + #data.github, export_path()),
        timeout = 10,
    })
end

-- Reads the export file, fetches the live manifest and shows what would be
-- installed before anything is. Installs go through the bulk path
-- (_runBulkInstall: per-plugin safe_call, one summary, one restart prompt),
-- then any GitHub-linked plugins through installAllFromGithub.
function PluginManager:confirmImport()
    local body = read_file(export_path())
    if not body then
        UIManager:show(InfoMessage:new{
            text    = string.format(_("No export file found at:\n%s\nUse \u{201c}Export installed list\u{201d} on the other reader and copy the file here."), export_path()),
            timeout = 8,
        })
        return
    end
    local data = parse_json(body)
    if type(data) ~= "table" or data.format ~= PMLogic.EXPORT_FORMAT then
        UIManager:show(InfoMessage:new{
            text    = string.format(_("%s is not a Plugin Manager export."), export_path()),
            timeout = 6,
        })
        return
    end
    when_online(function()
        local notice = InfoMessage:new{ text = _("Fetching plugin list\u{2026}") }
        UIManager:show(notice)
        UIManager:scheduleIn(0.2, function()
            UIManager:close(notice)
            local manifest = self:_fetchManifest()
            if not manifest then return end
            local plan = PMLogic.planImport(data, manifest.plugins, self:scanInstalled())
            if not plan then
                UIManager:show(InfoMessage:new{
                    text    = string.format(_("%s is not a Plugin Manager export."), export_path()),
                    timeout = 6,
                })
                return
            end
            local to_install, skipped = self:_splitCompatible(plan.install)
            if #to_install == 0 and #plan.github == 0 then
                local parts = { _("Nothing to import: every plugin in the list is already installed.") }
                if #plan.unknown > 0 then
                    parts[#parts + 1] = string.format(_("No longer in the repository: %s"), table.concat(plan.unknown, ", "))
                end
                if #skipped > 0 then
                    parts[#parts + 1] = string.format(_("Skipped, needs a newer KOReader: %s"), table.concat(skipped, ", "))
                end
                UIManager:show(InfoMessage:new{ text = table.concat(parts, "\n"), timeout = 6 })
                return
            end
            local names = {}
            for _i, p in ipairs(to_install) do names[#names + 1] = p.fullname end
            for _i, r in ipairs(plan.github) do names[#names + 1] = r.full_name .. " (GitHub)" end
            local parts = { string.format(_("Install %d plugin(s)?"), #names), table.concat(names, ", ") }
            if #plan.present > 0 then
                parts[#parts + 1] = string.format(_("Already installed, left as is: %d"), #plan.present)
            end
            if #plan.unknown > 0 then
                parts[#parts + 1] = string.format(_("No longer in the repository: %s"), table.concat(plan.unknown, ", "))
            end
            if #skipped > 0 then
                parts[#parts + 1] = string.format(_("Skipped, needs a newer KOReader: %s"), table.concat(skipped, ", "))
            end
            if #plan.github > 0 then
                parts[#parts + 1] = _("GitHub plugins are third-party code \u{2014} only install plugins you trust.")
            end
            UIManager:show(ConfirmBox:new{
                text        = table.concat(parts, "\n"),
                ok_text     = _("Install"),
                ok_callback = function() self:_runImport(manifest, to_install, plan.github, skipped) end,
            })
        end)
    end)
end

function PluginManager:_runImport(manifest, to_install, github, skipped)
    local release = awake_guard()  -- across both halves
    self:_runBulkInstall(manifest, to_install, {
        nothing_to_do_text = _("No plugin to install from the repository."),
        done_text          = _("%d plugin(s) installed."),
        progress_text      = _("Installing %d plugin(s)\u{2026}"),
        skipped            = skipped,
        on_done            = function(parts, succeeded, has_self, stopped)
            if #github == 0 or stopped then
                release()
                return self:_showSummary(parts, succeeded > 0, has_self)
            end
            self:installAllFromGithub(github, function(gparts, gsucceeded)
                for _i, line in ipairs(gparts) do parts[#parts + 1] = line end
                release()
                self:_showSummary(parts, succeeded + gsucceeded > 0, has_self)
            end)
        end,
    })
end
