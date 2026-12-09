-- pmlist.lua -- the plugin list and the per-plugin screens
-- (installed / available dialogs, README, what's new, screenshot).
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
local InputDialog  = require("ui/widget/inputdialog")
local UIManager    = require("ui/uimanager")
local _         = lrequire("i18n")
local PMLogic   = lrequire("pmlogic")
local PathGuard = lrequire("pathguard")

local U = lrequire("pmutil")
local _plugins_dir        = U._plugins_dir
local fetch_to_file       = U.fetch_to_file
local fetch_url           = U.fetch_url
local full_screen_menu    = U.full_screen_menu
local get_lfs             = U.get_lfs
local is_newer            = U.is_newer
local json_str            = U.json_str
local mkdir_p             = U.mkdir_p
local read_file           = U.read_file
local set_plugin_disabled = U.set_plugin_disabled
local sha256              = U.sha256
local when_online         = U.when_online
local write_file          = U.write_file

-- A catalogue plugin's description in the reader's language: the manifest's
-- description_i18n (copied from the plugin's own i18n_fr.lua by
-- update_manifest.py) when it has that language, else the English one.
local function plugin_description(plugin_info)
    local tr = type(plugin_info.description_i18n) == "table"
        and plugin_info.description_i18n[_.lang()]
    if type(tr) == "string" and tr ~= "" then return tr end
    return json_str(plugin_info.description)
end

-- ---------------------------------------------------------------------------
-- README viewer
-- ---------------------------------------------------------------------------

-- TextViewer only gained Markdown rendering (text_format = "md") in KOReader
-- v2026.07 -- older versions still show the raw README fine, just unstyled.
local function textviewer_supports_md()
    local ok, Version = pcall(require, "version")
    if not ok then return false end
    local current = Version:getNormalizedCurrentVersion()
    local min     = Version:getNormalizedVersion("v2026.07")
    return current and min and current >= min
end

local function readme_cache_path(cache_key)
    return DataStorage:getDataDir() .. "/cache/pluginmanager/readme_" .. cache_key:gsub("[^%w%-%.]", "_") .. ".md"
end

local function load_readme_cache(cache_key)
    local f = io.open(readme_cache_path(cache_key), "r")
    if not f then return nil end
    local body = f:read("*a")
    f:close()
    return body ~= "" and body or nil
end

function PluginManager:_displayReadme(body, url, title, cache_key)
    local TextViewer = require("ui/widget/textviewer")
    UIManager:show(TextViewer:new{
        title                = title,
        text                 = body,
        text_format          = textviewer_supports_md() and "md" or nil,
        add_default_buttons  = true,
        buttons_table        = {{
            {
                text     = _("Refresh"),
                callback = function() self:_fetchAndShowReadme(url, title, cache_key) end,
            },
        }},
    })
end

function PluginManager:_fetchAndShowReadme(url, title, cache_key)
    local notice = InfoMessage:new{ text = _("Fetching README\u{2026}") }
    UIManager:show(notice)
    UIManager:scheduleIn(0.2, function()
        UIManager:close(notice)
        local body, err = fetch_url(url)
        if not body then
            UIManager:show(InfoMessage:new{
                text    = _("README download failed:") .. "\n" .. (err or "?"),
                timeout = 5,
            })
            return
        end
        local cache_path = readme_cache_path(cache_key)
        mkdir_p(cache_path:match("^(.*)/"))
        write_file(cache_path, body)
        self:_displayReadme(body, url, title, cache_key)
    end)
end

-- Shows `url`'s README, caching the result to disk so reopening the same
-- README later (or offline) is instant instead of re-downloading every
-- time. `cache_key` identifies the cache file (plugin id, or "owner_repo"
-- for a Discover result) and is sanitised for filesystem safety. A
-- "Refresh" button on the viewer lets the user force a re-download when
-- they actually want the latest copy.
function PluginManager:showReadme(url, title, cache_key)
    if not url then
        UIManager:show(InfoMessage:new{
            text    = _("No README available for this source."),
            timeout = 4,
        })
        return
    end

    local cached = load_readme_cache(cache_key)
    if cached then
        self:_displayReadme(cached, url, title, cache_key)
        return
    end
    self:_fetchAndShowReadme(url, title, cache_key)
end

-- ---------------------------------------------------------------------------
-- What's new (CHANGELOG.md between the installed and the offered version)
-- ---------------------------------------------------------------------------

local function cache_path(name)
    return DataStorage:getDataDir() .. "/cache/pluginmanager/" .. name:gsub("[^%w%-%.]", "_")
end

-- The changelog is cached per *offered* version, like a README but without
-- a Refresh button: the sections up to that version do not change once it
-- is released, and a newer manifest version is a new cache key anyway.
function PluginManager:showWhatsNew(plugin_info, inst_info)
    if not plugin_info.raw_base_url then
        UIManager:show(InfoMessage:new{ text = _("No changelog available for this plugin."), timeout = 4 })
        return
    end
    local path = cache_path("changelog_" .. plugin_info.id .. "_" .. plugin_info.version .. ".md")

    local function display(body)
        -- Only what changed since the installed version; the whole file
        -- when its headings cannot be read, or when none falls in range
        -- (a version bumped without a changelog line) -- something is
        -- always better than an empty viewer.
        local slice = PMLogic.changelogSlice(body, inst_info.version, plugin_info.version)
        local text  = (slice and slice ~= "") and slice or body
        local TextViewer = require("ui/widget/textviewer")
        local viewer
        viewer = TextViewer:new{
            title               = string.format(_("What's new: %s v%s \u{2192} v%s"),
                inst_info.fullname, inst_info.version, plugin_info.version),
            text                = text,
            text_format         = textviewer_supports_md() and "md" or nil,
            add_default_buttons = true,
            buttons_table       = {{
                {
                    text     = string.format(_("Update to v%s"), plugin_info.version),
                    callback = function()
                        UIManager:close(viewer)
                        self:confirmCompatible(plugin_info, function()
                            self:_doInstall(plugin_info, self:getManifest())
                        end)
                    end,
                },
            }},
        }
        UIManager:show(viewer)
    end

    local cached = read_file(path)
    if cached then return display(cached) end
    when_online(function()
        local notice = InfoMessage:new{ text = _("Fetching changelog\u{2026}") }
        UIManager:show(notice)
        UIManager:scheduleIn(0.2, function()
            UIManager:close(notice)
            local body, err = fetch_url(plugin_info.raw_base_url .. "CHANGELOG.md")
            if not body then
                UIManager:show(InfoMessage:new{
                    text    = _("Changelog download failed:") .. "\n" .. (err or "?"),
                    timeout = 5,
                })
                return
            end
            mkdir_p(path:match("^(.*)/"))
            write_file(path, body)
            display(body)
        end)
    end)
end

-- ---------------------------------------------------------------------------
-- Screenshot preview
-- ---------------------------------------------------------------------------

-- The README screenshot shipped in the plugin's own images/ (see
-- PMLogic.pickScreenshot), or nil when the manifest lists none.
local function screenshot_of(plugin_info)
    return PMLogic.pickScreenshot(plugin_info.id, plugin_info.files)
end

-- Decodes first, so a damaged file gives a message instead of an ImageViewer
-- failing half-built. Returns false when the image cannot be shown.
local function view_image(path, title)
    local ok_r, RenderImage = pcall(require, "ui/renderimage")
    local ok_v, ImageViewer = pcall(require, "ui/widget/imageviewer")
    if not ok_r or not ok_v then return false end
    local ok_bb, bb = pcall(RenderImage.renderImageFile, RenderImage, path, false)
    if not ok_bb or not bb then return false end
    local ok_new, viewer = pcall(ImageViewer.new, ImageViewer, {
        image            = bb,
        image_disposable = true,
        fullscreen       = true,
        with_title_bar   = true,
        title_text       = title,
    })
    if not ok_new or not viewer then
        bb:free()
        return false
    end
    UIManager:show(viewer)
    return true
end

-- An installed plugin already has the image on disk (it is one of its
-- files); otherwise it is downloaded once into the cache, next to the
-- READMEs, keyed by plugin and version.
function PluginManager:showScreenshot(plugin_info)
    local rel = screenshot_of(plugin_info)
    if not rel then return end
    local title = plugin_info.fullname

    local plugin_dir = PathGuard.pluginPath(_plugins_dir, plugin_info.dir or "")
    local on_disk    = plugin_dir and PathGuard.filePath(plugin_dir, rel)
    local lfs        = get_lfs()
    if on_disk and lfs and lfs.attributes(on_disk, "mode") == "file" and view_image(on_disk, title) then
        return
    end

    local path = cache_path("shot_" .. plugin_info.id .. "_" .. tostring(plugin_info.version) .. ".png")
    if lfs and lfs.attributes(path, "mode") == "file" then
        if view_image(path, title) then return end
        os.remove(path)  -- damaged: fetch it again below
    end
    if not plugin_info.raw_base_url then return end
    when_online(function()
        local notice = InfoMessage:new{ text = _("Fetching screenshot\u{2026}") }
        UIManager:show(notice)
        UIManager:scheduleIn(0.2, function()
            UIManager:close(notice)
            mkdir_p(path:match("^(.*)/"))
            local ok, err = fetch_to_file(plugin_info.raw_base_url .. rel, path)
            if not ok or not view_image(path, title) then
                os.remove(path)
                UIManager:show(InfoMessage:new{
                    text    = _("Screenshot download failed:") .. "\n" .. (err or "?"),
                    timeout = 5,
                })
            end
        end)
    end)
end

-- ---------------------------------------------------------------------------
-- Per-plugin dialogs
-- ---------------------------------------------------------------------------

function PluginManager:showInstalledDialog(plugin_info, inst_info, has_update)
    local dlg
    local buttons = {}

    buttons[#buttons + 1] = {{
        text     = _("README\u{2026}"),
        callback = function()
            UIManager:close(dlg)
            self:showReadme(
                plugin_info.raw_base_url and (plugin_info.raw_base_url .. "README.md") or nil,
                string.format(_("README: %s"), plugin_info.fullname),
                plugin_info.id
            )
        end,
    }}

    local shot = screenshot_of(plugin_info)
    if shot then
        buttons[#buttons + 1] = {{
            text     = _("Screenshot"),
            callback = function()
                UIManager:close(dlg)
                self:showScreenshot(plugin_info)
            end,
        }}
    end

    if has_update then
        local pref = plugin_info
        buttons[#buttons + 1] = {
            {
                text     = string.format(_("Update to v%s"), plugin_info.version),
                callback = function()
                    UIManager:close(dlg)
                    self:confirmCompatible(pref, function() self:_doInstall(pref, self:getManifest()) end)
                end,
            },
            {
                text     = _("What's new"),
                callback = function()
                    UIManager:close(dlg)
                    self:showWhatsNew(pref, inst_info)
                end,
            },
        }
        buttons[#buttons + 1] = {{
            text     = string.format(_("Ignore v%s"), plugin_info.version),
            callback = function()
                UIManager:close(dlg)
                self:setIgnoredVersion(pref.id, pref.version)
                self:refreshHome()
                UIManager:show(InfoMessage:new{
                    text    = string.format(
                        _("v%s will be hidden from updates until a newer version is released.\nSee \u{201c}Ignored updates\u{2026}\u{201d} in the main menu to undo."),
                        pref.version
                    ),
                    timeout = 5,
                })
            end,
        }}
    end

    -- Reinstall (force, even when up to date)
    local pref = plugin_info
    buttons[#buttons + 1] = {{
        text     = has_update and _("Reinstall current") or _("Reinstall"),
        callback = function()
            UIManager:close(dlg)
            -- install with the installed version, not the manifest version
            local current = {
                id           = pref.id,
                dir          = pref.dir,
                fullname     = inst_info.fullname,
                version      = inst_info.version,
                files        = pref.files,
                sha256       = pref.sha256,
                min_koreader = pref.min_koreader,
                common_lib   = pref.common_lib,
                raw_base_url = pref.raw_base_url,
            }
            self:confirmCompatible(current, function() self:_doInstall(current, self:getManifest()) end)
        end,
    }}

    -- Roll back to the version the last update replaced, when one is kept.
    local backup_version = self:getBackupVersion(plugin_info.dir)
    if backup_version then
        buttons[#buttons + 1] = {{
            text     = string.format(_("Restore previous version (v%s)"), backup_version),
            callback = function()
                UIManager:close(dlg)
                UIManager:show(ConfirmBox:new{
                    text        = string.format(
                        _("Replace %s v%s with the previous version, v%s?"),
                        inst_info.fullname, inst_info.version, backup_version
                    ),
                    ok_text     = _("Restore"),
                    ok_callback = function() self:_doRestore(plugin_info, inst_info) end,
                })
            end,
        }}
    end

    local iref = inst_info
    local pid  = plugin_info.id
    if pid ~= "pluginmanager" then
        -- Disabling Plugin Manager itself would lock the user out of the
        -- only UI that could re-enable it.
        buttons[#buttons + 1] = {{
            text     = iref.disabled and _("Enable") or _("Disable"),
            callback = function()
                UIManager:close(dlg)
                set_plugin_disabled(pid, not iref.disabled)
                self:refreshPluginList()
                self:askRestart(iref.disabled
                    and string.format(_("%s enabled.\nRestart KOReader to apply."), iref.fullname)
                    or  string.format(_("%s disabled.\nRestart KOReader to apply."), iref.fullname))
            end,
        }}
    end

    buttons[#buttons + 1] = {{
        text     = _("Remove"),
        callback = function()
            UIManager:close(dlg)
            UIManager:show(ConfirmBox:new{
                text        = string.format(
                    _("Remove %s?\nAll plugin files will be deleted."),
                    iref.fullname
                ),
                ok_text     = _("Remove"),
                ok_callback = function()
                    self:_doRemove(iref.fullname, iref.dir)
                end,
            })
        end,
    }}

    buttons[#buttons + 1] = {{
        text     = _("Cancel"),
        callback = function() UIManager:close(dlg) end,
    }}

    -- Title: name + version arrow + description
    local title = inst_info.fullname .. "  v" .. inst_info.version
    if iref.disabled then title = title .. "  " .. _("[DISABLED]") end
    if has_update then
        title = title .. "  \u{2192}  v" .. plugin_info.version
    end
    if plugin_description(plugin_info) ~= "" then
        title = title .. "\n" .. plugin_description(plugin_info)
    end
    if not self:isCompatible(plugin_info) then
        title = title .. "\n" .. string.format(_("v%s needs KOReader %s or newer."), plugin_info.version, plugin_info.min_koreader)
    end

    dlg = ButtonDialog:new{ title = title, buttons = buttons }
    UIManager:show(dlg)
end

function PluginManager:showAvailableDialog(plugin_info)
    local dlg
    local title = plugin_info.fullname .. "  v" .. plugin_info.version
    if plugin_description(plugin_info) ~= "" then
        title = title .. "\n" .. plugin_description(plugin_info)
    end
    if not self:isCompatible(plugin_info) then
        title = title .. "\n" .. string.format(_("Needs KOReader %s or newer."), plugin_info.min_koreader)
    end
    local buttons = {
        {{
            text     = _("Install"),
            callback = function()
                UIManager:close(dlg)
                self:confirmCompatible(plugin_info, function()
                    self:_doInstall(plugin_info, self:getManifest())
                end)
            end,
        }},
        {{
            text     = _("README\u{2026}"),
            callback = function()
                UIManager:close(dlg)
                self:showReadme(
                    plugin_info.raw_base_url and (plugin_info.raw_base_url .. "README.md") or nil,
                    string.format(_("README: %s"), plugin_info.fullname),
                    plugin_info.id
                )
            end,
        }},
    }
    if screenshot_of(plugin_info) then
        buttons[#buttons + 1] = {{
            text     = _("Screenshot"),
            callback = function()
                UIManager:close(dlg)
                self:showScreenshot(plugin_info)
            end,
        }}
    end
    buttons[#buttons + 1] = {{
        text     = _("Cancel"),
        callback = function() UIManager:close(dlg) end,
    }}
    dlg = ButtonDialog:new{ title = title, buttons = buttons }
    UIManager:show(dlg)
end

-- ---------------------------------------------------------------------------
-- Plugin list popup (paginated)
-- ---------------------------------------------------------------------------

-- Sort groups for "status" sort mode: updates first, then plain installed,
-- then locally-installed-but-unknown, then not-yet-installed. "name" mode
-- ignores this and sorts purely alphabetically.
local SORT_GROUP_UPDATE       = 0
local SORT_GROUP_INSTALLED    = 1
local SORT_GROUP_LOCAL_ONLY   = 2
local SORT_GROUP_AVAILABLE    = 3

function PluginManager:getListSort()
    self:ensureSettings()
    return self.settings:readSetting("list_sort_mode") or "name"
end

function PluginManager:cycleListSort()
    local next_mode = self:getListSort() == "name" and "status" or "name"
    self:ensureSettings()
    self.settings:saveSetting("list_sort_mode", next_mode)
    self.settings:flush()
    return next_mode
end

-- Category labels, by the stable ids update_manifest.py writes from
-- .github/scripts/categories.json. A function, not a table built at load
-- time, so the labels follow the UI language. Anything else -- no category
-- (a manifest from before categories, a locally-installed plugin) or one
-- this version does not know yet -- goes under "Other".
local function category_label(id)
    local labels = {
        logic   = _("Logic puzzles"),
        sudoku  = _("Sudoku"),
        words   = _("Word games"),
        board   = _("Board games"),
        cards   = _("Card & dice games"),
        classic = _("Classic puzzles"),
        party   = _("Party & quiz"),
        duo     = _("Two readers"),
        tools   = _("Utilities"),
    }
    return labels[id] or _("Other")
end

local function category_of(id)
    for _i, known in ipairs(PMLogic.CATEGORY_ORDER) do
        if known == id then return id end
    end
    return "other"
end

-- Picks the category the list is narrowed to (nil = all), then reopens it.
function PluginManager:showCategoryFilterDialog()
    local dlg
    local function choose(id)
        return function()
            UIManager:close(dlg)
            self._list_category = id
            self:showPluginList()
        end
    end
    local buttons = {{{ text = _("All categories"), callback = choose(nil) }}}
    local ids = {}
    for _i, id in ipairs(PMLogic.CATEGORY_ORDER) do ids[#ids + 1] = id end
    ids[#ids + 1] = "other"
    -- Two per row: nine single rows would not fit a small screen.
    for i = 1, #ids, 2 do
        local row = {}
        for j = i, math.min(i + 1, #ids) do
            local id = ids[j]
            row[#row + 1] = {
                text     = (self._list_category == id and "\u{2713} " or "") .. category_label(id),
                callback = choose(id),
            }
        end
        buttons[#buttons + 1] = row
    end
    dlg = ButtonDialog:new{ title = _("Show category"), buttons = buttons }
    UIManager:show(dlg)
end

function PluginManager:showPluginListFilterDialog()
    local input
    input = InputDialog:new{
        title      = _("Filter plugins"),
        input      = self._list_filter or "",
        input_hint = _("Plugin name\u{2026}"),
        buttons    = {
            {
                {
                    text     = string.format(_("Category: %s"),
                        self._list_category and category_label(self._list_category) or _("All")),
                    callback = function()
                        -- Keep whatever was typed: picking a category is
                        -- part of the same filter, not a cancel.
                        local text = input:getInputText():match("^%s*(.-)%s*$")
                        UIManager:close(input)
                        self._list_filter = text ~= "" and text or nil
                        self:showCategoryFilterDialog()
                    end,
                },
            },
            {
                {
                    text     = _("Clear search"),
                    callback = function()
                        UIManager:close(input)
                        self._list_filter   = nil
                        self._list_category = nil
                        self:showPluginList()
                    end,
                },
                {
                    text     = _("Cancel"),
                    callback = function()
                        UIManager:close(input)
                        self:showPluginList()
                    end,
                },
                {
                    text             = _("Filter"),
                    is_enter_default = true,
                    callback         = function()
                        local text = input:getInputText():match("^%s*(.-)%s*$")
                        UIManager:close(input)
                        self._list_filter = text ~= "" and text or nil
                        self:showPluginList()
                    end,
                },
            },
        },
    }
    UIManager:show(input)
    input:onShowKeyboard()
end

-- One row per plugin: { text, mandatory, category, _sort_group, callback },
-- narrowed by the name and category filters and sorted by the sort mode.
-- Offline -- no manifest cached yet -- only the installed plugins, and nil
-- when there are none.
function PluginManager:_pluginListItems()

    local installed = self:scanInstalled()
    local items     = {}

    if not self:getManifest() then
        -- Offline: show only locally-installed plugins
        for _i, inst in pairs(installed) do
            local iref = inst
            items[#items + 1] = {
                text        = (iref.disabled and (_("[DISABLED]") .. " ") or "") .. iref.fullname,
                mandatory   = "v" .. iref.version,
                _sort_group = SORT_GROUP_INSTALLED,
                callback    = function() self:showLocalOnlyDialog(iref) end,
            }
        end
        if #items == 0 then return nil end
    else
        local known_ids = {}
        for _i, p in ipairs(self:getManifest().plugins) do
            known_ids[p.id] = true
            local inst       = installed[p.id]
            local compatible = self:isCompatible(p)
            local category   = category_of(json_str(p.category))
            if inst then
                local newer      = is_newer(inst.version, p.version) and not self:isVersionIgnored(p.id, p.version)
                -- An update this KOReader cannot run is shown, not offered
                -- as one: not bold, not sorted first, and the reason given.
                local has_update = newer and compatible
                local detail
                if has_update then
                    detail = "v" .. inst.version .. " \u{2192} v" .. p.version
                elseif newer then
                    detail = "v" .. inst.version .. "  " .. string.format(_("(v%s needs KOReader %s)"), p.version, p.min_koreader)
                else
                    detail = "v" .. inst.version
                end
                local entry = { plugin = p, inst = inst, has_update = has_update }
                items[#items + 1] = {
                    text        = (inst.disabled and (_("[DISABLED]") .. " ") or "") .. inst.fullname,
                    mandatory   = detail,
                    bold        = has_update,
                    category    = category,
                    _sort_group = has_update and SORT_GROUP_UPDATE or SORT_GROUP_INSTALLED,
                    callback    = function()
                        self:showInstalledDialog(entry.plugin, entry.inst, entry.has_update)
                    end,
                }
            else
                local pref = p
                items[#items + 1] = {
                    text        = p.fullname,
                    mandatory   = compatible and ("v" .. p.version)
                        or ("v" .. p.version .. "  " .. string.format(_("(needs KOReader %s)"), p.min_koreader)),
                    dim         = true,
                    category    = category,
                    _sort_group = SORT_GROUP_AVAILABLE,
                    callback    = function() self:showAvailableDialog(pref) end,
                }
            end
        end
        -- Locally installed but absent from manifest
        -- (retired ones and templates tagged as such: see scanUnwanted)
        local installed_dirs, unwanted = {}, {}
        for _id, inst in pairs(installed) do installed_dirs[#installed_dirs + 1] = inst.dir end
        for _i, u in ipairs(PMLogic.unwantedPlugins(installed_dirs, self:getManifest())) do
            unwanted[u.id] = u.reason
        end
        for id, inst in pairs(installed) do
            if not known_ids[id] then
                local iref          = inst
                local repo          = self:getDiscoverInstall(id)
                local tag           = (unwanted[id] == "retired" and _("(retired)"))
                    or (unwanted[id] == "template" and _("(template)"))
                    or (repo and _("(GitHub)") or _("(local)"))
                local remote_version = repo and self:getDiscoverUpdateCache(id)
                local has_update    = remote_version
                    and is_newer(inst.version, remote_version)
                    and not self:isVersionIgnored(id, remote_version)
                local detail = has_update
                    and ("v" .. inst.version .. " \u{2192} v" .. remote_version .. " " .. tag)
                    or  ("v" .. inst.version .. " " .. tag)
                items[#items + 1] = {
                    text        = (inst.disabled and (_("[DISABLED]") .. " ") or "") .. inst.fullname,
                    mandatory   = detail,
                    bold        = has_update,
                    category    = "other",
                    _sort_group = has_update and SORT_GROUP_UPDATE or SORT_GROUP_LOCAL_ONLY,
                    callback    = function() self:showLocalOnlyDialog(iref) end,
                }
            end
        end
    end

    local filter = (self._list_filter or ""):lower()
    if filter ~= "" or self._list_category then
        local filtered = {}
        for _, item in ipairs(items) do
            if (filter == "" or item.text:lower():find(filter, 1, true))
               and (not self._list_category or (item.category or "other") == self._list_category) then
                filtered[#filtered + 1] = item
            end
        end
        items = filtered
    end

    if self:getListSort() == "status" then
        table.sort(items, function(a, b)
            if a._sort_group ~= b._sort_group then return a._sort_group < b._sort_group end
            return a.text < b.text
        end)
    else
        table.sort(items, function(a, b) return a.text < b.text end)
    end

    return items
end

-- How the list is shown. With categories in the manifest and no filter, it
-- opens on an overview: one row per category (and one for the pending
-- updates, first), each opening its plugins in the same screen; the close
-- button there comes back to the overview (Menu's sub_item_table). A
-- filtered list -- by name or by category, from the magnifier -- is flat, with
-- section headers when the name filter spans several categories. Offline, or
-- with a manifest from before categories, it is flat too.
-- Returns rows, subtitle (plugin count, filters, pending updates).
function PluginManager:_pluginListView(items)
    local filter = self._list_filter or ""
    local has_categories = false
    for _i, p in ipairs(self:getManifest() and self:getManifest().plugins or {}) do
        if json_str(p.category) ~= "" then has_categories = true break end
    end

    local function count_updates(list)
        local n = 0
        for _i, item in ipairs(list) do
            if item._sort_group == SORT_GROUP_UPDATE then n = n + 1 end
        end
        return n
    end
    local updates = count_updates(items)
    local subtitle_parts = { string.format(_("%d plugin(s)"), #items) }
    if self._list_category then subtitle_parts[#subtitle_parts + 1] = category_label(self._list_category) end
    if filter ~= "" then subtitle_parts[#subtitle_parts + 1] = string.format(_("Filter: %s"), filter) end
    if updates > 0 then
        subtitle_parts[#subtitle_parts + 1] = string.format(_("%d update(s) available"), updates)
    end
    local subtitle = table.concat(subtitle_parts, " \u{00B7} ")

    if not has_categories or self._list_category then return items, subtitle end

    local groups = PMLogic.groupByCategory(items)
    if filter ~= "" then
        local rows = {}
        for _i, group in ipairs(groups) do
            rows[#rows + 1] = {
                text           = category_label(group.id),
                mandatory      = tostring(#group.items),
                bold           = true,
                select_enabled = false,
            }
            for _j, item in ipairs(group.items) do rows[#rows + 1] = item end
        end
        return rows, subtitle
    end

    local rows = {}
    if updates > 0 then
        local pending = {}
        for _i, item in ipairs(items) do
            if item._sort_group == SORT_GROUP_UPDATE then pending[#pending + 1] = item end
        end
        rows[#rows + 1] = {
            text           = _("Updates available"),
            mandatory      = tostring(updates),
            bold           = true,
            _group         = "updates",
            sub_item_table = pending,
        }
    end
    for _i, group in ipairs(groups) do
        local u = count_updates(group.items)
        rows[#rows + 1] = {
            text           = category_label(group.id),
            mandatory      = u > 0
                and string.format(_("%d to update \u{00B7} %d"), u, #group.items)
                or  tostring(#group.items),
            _group         = group.id,
            sub_item_table = group.items,
        }
    end
    return rows, subtitle
end

function PluginManager:showPluginList()
    local items = self:_pluginListItems()
    if not items then
        UIManager:show(InfoMessage:new{
            text    = _("No plugins installed.\nPress Update to fetch the list."),
            timeout = 3,
        })
        return
    end
    local rows, subtitle = self:_pluginListView(items)

    local pm = self
    local menu_instance
    menu_instance = full_screen_menu{
        title               = _("Plugins"),
        subtitle            = subtitle,
        item_table          = rows,
        title_bar_left_icon = "appbar.search",
        onLeftButtonTap     = function()
            UIManager:close(menu_instance)
            self:showPluginListFilterDialog()
        end,
        onLeftButtonHold    = function()
            local mode = self:cycleListSort()
            UIManager:close(menu_instance)
            UIManager:show(InfoMessage:new{
                text    = mode == "status"
                    and _("Sorted by status (updates first).")
                    or  _("Sorted by name."),
                timeout = 2,
            })
            self:showPluginList()
        end,
    }
    -- The open group (category, or "updates"), so a refresh after an
    -- install stays in it.
    local orig_select = menu_instance.onMenuSelect
    function menu_instance:onMenuSelect(item)
        if item.sub_item_table then self._group = item._group end
        return orig_select(self, item)
    end
    local orig_close = menu_instance.onClose
    function menu_instance:onClose()
        if #self.item_table_stack > 0 then self._group = nil end
        return orig_close(self)
    end
    -- A plugin's dialog opens over the list, which stays where it was;
    -- whatever the dialog changes, refreshPluginList redraws in place.
    function menu_instance:onMenuChoice(item)
        if item.callback then item.callback() end
    end
    local orig_close_widget = menu_instance.onCloseWidget
    function menu_instance:onCloseWidget()
        if pm._list_menu == self then pm._list_menu = nil end
        if orig_close_widget then return orig_close_widget(self) end
    end
    self._list_menu = menu_instance
    UIManager:show(menu_instance)
end
