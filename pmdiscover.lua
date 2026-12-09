-- pmdiscover.lua -- "Discover plugins": GitHub search, installs
-- from any GitHub repo (zipball), linking a local plugin to its repo and
-- checking it for updates.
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
local awake_guard         = U.awake_guard
local BACKUP_DIR          = U.BACKUP_DIR
local backup_path         = U.backup_path
local fetch_to_file       = U.fetch_to_file
local fetch_url           = U.fetch_url
local full_screen_menu    = U.full_screen_menu
local get_lfs             = U.get_lfs
local github_raw_base_url = U.github_raw_base_url
local is_newer            = U.is_newer
local is_own_dir          = U.is_own_dir
local json_str            = U.json_str
local mkdir_p             = U.mkdir_p
local parse_meta          = U.parse_meta
local read_meta           = U.read_meta
local rm_rf               = U.rm_rf
local safe_call           = U.safe_call

local G = lrequire("pmgithub")
local build_search_query = G.build_search_query
local github_api_get     = G.github_api_get
local github_config      = G.github_config
local github_headers     = G.github_headers
local json_num           = G.json_num
local list_owner_repos   = G.list_owner_repos
local repo_to_item       = G.repo_to_item

-- GitHub's topic tagging is self-reported and not curated: `topic:koreader-plugin`
-- reliably includes some completely unrelated repos that happen to carry the
-- tag (e.g. an ebook reader app whose maintainer tagged it once, with no
-- other mention of KOReader anywhere). A fake positive here is harmless --
-- Install still refuses it cleanly for lacking a _meta.lua -- but it's
-- confusing noise in a browsing list, so filter out anything that gives no
-- other sign of actually being a KOReader plugin.
local function looks_like_koreader_plugin(repo)
    local name = json_str(repo.name):lower()
    local desc = json_str(repo.description):lower()
    if PMLogic.isTemplate(name) then return false end  -- _skeleton.koplugin
    return name:match("%.koplugin$") ~= nil
        or desc:find("koreader", 1, true) ~= nil
        or desc:find("koplugin", 1, true) ~= nil
end

-- Searches GitHub for repositories tagged with the koreader-plugin topic
-- (the convention already used by appstore.koplugin, so third-party plugin
-- authors are likely to already have it set). `opts.text` narrows further
-- by name/description, `opts.sort` is "stars" or "updated", `opts.page` is
-- 1-based. Returns (items, nil, total_count) on success -- total_count is
-- GitHub's count *before* this function's own noise filtering, so callers
-- can tell "genuinely zero matches" apart from "everything on this page got
-- filtered out".
function PluginManager:searchGithubPlugins(opts)
    opts = opts or {}
    local text = opts.text
    local sort = opts.sort or "stars"
    local page = opts.page or 1

    local topic_q = "topic:koreader-plugin"
    if text and text ~= "" then topic_q = topic_q .. " " .. text .. " in:name,description" end

    local name_q = '".koplugin" in:name'
    if text and text ~= "" then name_q = text .. " " .. name_q end

    local by_topic, topic_err = github_api_get("/search/repositories", build_search_query(topic_q, sort, page))
    local by_name,  name_err  = github_api_get("/search/repositories", build_search_query(name_q, sort, page))
    if not by_topic and not by_name then
        return nil, topic_err or name_err
    end

    local seen, items = {}, {}
    local function add_all(data)
        if not data then return end
        for _, repo in ipairs(data.items or {}) do
            -- Noise reduction: a fork with zero stars is very unlikely to be
            -- a maintained, independent plugin worth surfacing.
            local looks_like_fork_spam = repo.fork and json_num(repo.stargazers_count) == 0
            if not looks_like_fork_spam and not seen[repo.full_name] and looks_like_koreader_plugin(repo) then
                seen[repo.full_name] = true
                items[#items + 1] = repo_to_item(repo)
            end
        end
    end
    add_all(by_topic)
    add_all(by_name)

    -- Merging two independently-sorted result sets breaks any single global
    -- order, so re-sort the combined list locally.
    if sort == "updated" then
        table.sort(items, function(a, b) return (a.updated_at or "") > (b.updated_at or "") end)
    else
        table.sort(items, function(a, b) return a.stars > b.stars end)
    end

    local total_count = json_num(by_topic and by_topic.total_count) + json_num(by_name and by_name.total_count)
    local has_more     = (by_topic and #(by_topic.items or {}) == 30) or (by_name and #(by_name.items or {}) == 30)
    return items, nil, total_count, has_more
end

-- Lists every public repo owned by `owner` whose name looks like a plugin
-- (".koplugin" suffix -- the convention this whole fleet, and most
-- third-party authors, follow). This is deliberately independent of the
-- koreader-plugin GitHub topic used by searchGithubPlugins above: many
-- authors -- including every repo in this very fleet -- never set that
-- topic at all, so browsing "everything user X made" needs a path that
-- doesn't depend on it. Paginates up to 500 repos (5 pages), which comfortably
-- covers even a very prolific account.
function PluginManager:listGithubOwnerPlugins(owner)
    return list_owner_repos(owner, function(repo)
        local name = json_str(repo.name)
        return name:match("%.koplugin$") ~= nil and not PMLogic.isTemplate(name)
    end)
end

-- ---------------------------------------------------------------------------
-- Discover: install a plugin from an arbitrary GitHub repo (zip archive)
-- ---------------------------------------------------------------------------

-- GitHub zipballs always wrap their contents in a single top folder named
-- "<owner>-<repo>-<sha>/", so a repo that IS a plugin (the convention used
-- across this whole fleet: a repo named e.g. "foo.koplugin" with _meta.lua
-- at its root) never actually has a path segment ending in ".koplugin" --
-- that only happens for a monorepo nesting a plugin in a subfolder. Handle
-- both: prefer a ".koplugin"-suffixed path segment when present, otherwise
-- fall back to deriving the name from the repo itself.
local function detect_plugin_layout(reader, repo_name)
    local plugin_root, meta_path
    for entry in reader:iterate() do
        if entry.mode == "file" and entry.path:match("/_meta%.lua$") then
            local candidate_root = entry.path:match("^(.*)/_meta%.lua$")
            -- Prefer the shallowest match, in case a monorepo nests more
            -- than one .koplugin folder.
            if not meta_path or #candidate_root < #plugin_root then
                plugin_root, meta_path = candidate_root, entry.path
            end
        end
    end
    if not plugin_root then
        return nil, _("No _meta.lua found in this repository's archive.")
    end
    local dirname = plugin_root:match("([^/]+%.koplugin)$")
    if not dirname then
        dirname = repo_name:match("%.koplugin$") and repo_name or (repo_name .. ".koplugin")
    end
    return { plugin_root = plugin_root, dirname = dirname }
end

-- Extracts every file entry under `plugin_root` into `dest_dir`, preserving
-- its relative path. Iterating fresh here (rather than reusing whatever
-- position detect_plugin_layout's own iterate() loop left the reader at)
-- matters: ffi/archiver's iterate() resets to the start of the archive on
-- every call unless told to keep position, so this is a clean second pass,
-- not a continuation.
local function extract_archive(reader, plugin_root, dest_dir)
    mkdir_p(dest_dir)
    local prefix = plugin_root .. "/"
    for entry in reader:iterate() do
        if entry.mode == "file" and entry.path:sub(1, #prefix) == prefix then
            local relative = entry.path:sub(#prefix + 1)
            -- The archive names its own entries, so "plugin/../../x" would
            -- pass the prefix test above and still land outside dest_dir.
            local dest_path = PathGuard.filePath(dest_dir, relative)
            if not dest_path then
                return false, string.format(_("Refused archive entry: %s"), relative)
            end
            local subdir = dest_path:match("^(.*)/[^/]+$")
            if subdir then mkdir_p(subdir) end
            if not reader:extractToPath(entry.path, dest_path) then
                return false, string.format(_("Failed to extract %s"), relative)
            end
        end
    end
    return true
end

-- Returns a human-readable description of whatever is already installed at
-- `dirname` (or nil if nothing is there, or if it's already tracked to this
-- exact `repo` -- that's just a normal reinstall/update, not a conflict).
-- The plugin's install directory is derived purely from the repo's own
-- name, so a same-named repo from a *different* owner -- or one of this
-- fleet's own manifest.json plugins -- can collide with an entirely
-- unrelated plugin already occupying that same plugins/<name>.koplugin
-- folder; without this check, installFromGithubRepo would silently
-- overwrite it.
function PluginManager:describeExistingInstall(dirname, repo)
    local lfs = get_lfs()
    if not lfs or lfs.attributes(_plugins_dir .. "/" .. dirname, "mode") ~= "directory" then
        return nil
    end
    local id            = dirname:match("^(.*)%.koplugin$") or dirname
    local existing_repo = self:getDiscoverInstall(id)
    if existing_repo and repo and existing_repo.owner == repo.owner and existing_repo.name == repo.name then
        return nil
    end

    local meta     = read_meta(_plugins_dir .. "/" .. dirname .. "/_meta.lua")
    local fullname = (meta and meta.fullname) or id
    local version  = (meta and meta.version) or "?"
    local source
    if existing_repo then
        source = existing_repo.full_name
    else
        local in_manifest = false
        if self:getManifest() then
            for _, p in ipairs(self:getManifest().plugins) do
                if p.id == id then in_manifest = true break end
            end
        end
        source = in_manifest and _("the koreader-plugins repository") or _("an untracked local install")
    end
    return string.format(_("%s v%s (from %s)"), fullname, version, source)
end

-- `on_done(ok, err)`, if given, is called exactly once at the very end of
-- the attempt (success or failure) -- lets installAllFromGithub chain
-- installs one at a time without duplicating any of this logic.
function PluginManager:installFromGithubRepo(repo, on_done)
    local ok_arc, Archiver = pcall(require, "ffi/archiver")
    if not ok_arc then
        UIManager:show(InfoMessage:new{ text = _("Archive support not available."), timeout = 4 })
        if on_done then on_done(false, _("Archive support not available.")) end
        return
    end

    local zip_url  = string.format("https://api.github.com/repos/%s/%s/zipball", repo.owner, repo.name)
    local zip_dir  = DataStorage:getDataDir() .. "/cache/pluginmanager"
    mkdir_p(zip_dir)
    local zip_path = string.format("%s/%s-%d.zip", zip_dir, repo.name, os.time())

    local progress = InfoMessage:new{ text = string.format(_("Downloading %s\u{2026}"), repo.full_name or repo.name) }
    UIManager:show(progress)
    UIManager:scheduleIn(0.2, function()
        local ok_dl, dl_err = safe_call(function() return fetch_to_file(zip_url, zip_path, github_headers()) end)
        UIManager:close(progress)
        if not ok_dl then
            UIManager:show(InfoMessage:new{
                text    = _("Download failed:") .. "\n" .. (dl_err or "?"),
                timeout = 5,
            })
            if on_done then on_done(false, dl_err) end
            return
        end

        local reader = Archiver.Reader:new()
        if not safe_call(function() return reader:open(zip_path) end) then
            os.remove(zip_path)
            UIManager:show(InfoMessage:new{ text = _("Failed to open downloaded archive."), timeout = 5 })
            if on_done then on_done(false, _("Failed to open downloaded archive.")) end
            return
        end

        local layout, derr = safe_call(function() return detect_plugin_layout(reader, repo.name) end)
        if not layout then
            reader:close()
            os.remove(zip_path)
            UIManager:show(InfoMessage:new{
                text    = derr or _("Could not detect a plugin inside this repository."),
                timeout = 5,
            })
            if on_done then on_done(false, derr) end
            return
        end

        if PMLogic.isTemplate(layout.dirname) then
            reader:close()
            os.remove(zip_path)
            local terr = string.format(_("Refused: %s is a template, not a plugin."), layout.dirname)
            UIManager:show(InfoMessage:new{ text = terr, timeout = 5 })
            if on_done then on_done(false, terr) end
            return
        end
        local dest_dir = _plugins_dir .. "/" .. layout.dirname

        local function proceed()
            if is_own_dir(layout.dirname) then PluginManager.loadAllParts() end
            -- An existing plugin in that folder (the user confirmed the
            -- overwrite) is moved to the backup folder first, as installPlugin
            -- does: restored if the extraction fails -- it used to be deleted
            -- along with the half-written one -- and kept as the previous
            -- version otherwise.
            local lfs = get_lfs()
            local backup = backup_path(layout.dirname)
            local moved = false
            if lfs and lfs.attributes(dest_dir, "mode") == "directory" then
                if backup then
                    rm_rf(backup)
                    mkdir_p(_plugins_dir .. "/" .. BACKUP_DIR)
                    moved = os.rename(dest_dir, backup) and true or false
                end
                if not moved then
                    reader:close()
                    os.remove(zip_path)
                    local merr = _("Could not set the installed version aside; nothing was changed.")
                    UIManager:show(InfoMessage:new{ text = _("Installation failed:") .. "\n" .. merr, timeout = 5 })
                    if on_done then on_done(false, merr) end
                    return
                end
            end
            local eok, eerr = safe_call(function() return extract_archive(reader, layout.plugin_root, dest_dir) end)
            reader:close()
            os.remove(zip_path)

            if not eok then
                -- Don't leave a half-written plugin directory behind:
                -- KOReader would try to load it at next startup and fail on
                -- missing files. The replaced version goes back in place.
                rm_rf(dest_dir)
                if moved then os.rename(backup, dest_dir) end
                UIManager:show(InfoMessage:new{
                    text    = _("Installation failed:") .. "\n" .. (eerr or "?"),
                    timeout = 5,
                })
                if on_done then on_done(false, eerr) end
                return
            end

            local meta = read_meta(dest_dir .. "/_meta.lua")
            local id   = layout.dirname:match("^(.*)%.koplugin$") or layout.dirname
            self:recordDiscoverInstall(id, repo)
            if on_done then
                -- Part of a batch: the batch asks for the restart once, at
                -- the end, instead of one prompt per plugin.
                on_done(true)
            else
                self:askRestart(string.format(
                    _("%s installed.\nPlease restart KOReader to load it."),
                    (meta and meta.fullname) or repo.name
                ))
            end
        end

        local conflict = self:describeExistingInstall(layout.dirname, repo)
        if conflict then
            UIManager:show(ConfirmBox:new{
                text        = string.format(
                    _("%s\nis already installed at %s.\nInstalling %s here will overwrite it. Continue?"),
                    conflict, layout.dirname, repo.full_name
                ),
                ok_text     = _("Overwrite"),
                ok_callback = proceed,
                cancel_callback = function()
                    reader:close()
                    os.remove(zip_path)
                    if on_done then on_done(false, _("Cancelled: a different plugin already occupies this folder.")) end
                end,
            })
            return
        end

        proceed()
    end)
end

-- Installs every repo in `repos` one at a time (never in parallel -- keeps
-- memory pressure and GitHub API usage predictable, same reasoning as the
-- manifest-driven bulk install in _runBulkInstall), then shows one summary
-- and asks for the restart once. `on_done(parts, succeeded)`, if given,
-- receives the summary lines instead (Import chains this after its own
-- batch and asks once for both).
function PluginManager:installAllFromGithub(repos, on_done)
    local release = awake_guard()
    local total  = #repos
    local failed = {}
    local function step(i)
        if i > total then
            release()
            local parts = {}
            if #failed > 0 then
                parts[#parts + 1] = string.format(_("%d/%d installed. Failures:"), total - #failed, total)
                for _, f in ipairs(failed) do parts[#parts + 1] = f end
            else
                parts[#parts + 1] = string.format(_("%d plugin(s) installed."), total)
            end
            local succeeded = total - #failed
            if on_done then return on_done(parts, succeeded) end
            self:_showSummary(parts, succeeded > 0)
            return
        end
        local repo = repos[i]
        -- safe_call: one malformed repo must not stop the batch (see the
        -- note on safe_call at the top of this file).
        local ok_call, call_err = safe_call(function()
            self:installFromGithubRepo(repo, function(ok, err)
                if not ok then
                    failed[#failed + 1] = repo.full_name .. ": " .. (err or "?")
                end
                step(i + 1)
            end)
            return true
        end)
        if not ok_call then
            failed[#failed + 1] = tostring(repo.full_name) .. ": " .. (call_err or "?")
            UIManager:scheduleIn(0, function() step(i + 1) end)
        end
    end
    step(1)
end

function PluginManager:getDiscoverSort()
    self:ensureSettings()
    return self.settings:readSetting("discover_sort_mode") or "stars"
end

function PluginManager:cycleDiscoverSort()
    local next_mode = self:getDiscoverSort() == "stars" and "updated" or "stars"
    self:ensureSettings()
    self.settings:saveSetting("discover_sort_mode", next_mode)
    self.settings:flush()
    return next_mode
end

function PluginManager:showDiscoverFilterDialog(link_target)
    local input
    input = InputDialog:new{
        title       = _("Search GitHub plugins"),
        description = _("Type user:NAME to browse every .koplugin repo from one GitHub account."),
        input       = self._discover_filter or "",
        input_hint  = _("Search text (optional)\u{2026}"),
        buttons    = {{
            {
                text     = _("Clear search"),
                callback = function()
                    UIManager:close(input)
                    self._discover_filter = nil
                    self:showDiscoverDialog(link_target)
                end,
            },
            {
                text     = _("Cancel"),
                callback = function()
                    UIManager:close(input)
                    self:showDiscoverDialog(link_target)
                end,
            },
            {
                text             = _("Search"),
                is_enter_default = true,
                callback         = function()
                    local text = input:getInputText():match("^%s*(.-)%s*$")
                    UIManager:close(input)
                    self._discover_filter = text ~= "" and text or nil
                    self:showDiscoverDialog(link_target)
                end,
            },
        }},
    }
    UIManager:show(input)
    input:onShowKeyboard()
end

function PluginManager:showDiscoveredRepoDialog(repo)
    local dlg
    local title = repo.full_name .. string.format("  \u{2605}%d", repo.stars)
    if repo._installed then
        if repo._remote_version and is_newer(repo._installed.version, repo._remote_version) then
            title = title .. "\n" .. string.format(_("Installed v%s \u{2014} update to v%s available"), repo._installed.version, repo._remote_version)
        else
            title = title .. "\n" .. string.format(_("Already installed (v%s)"), repo._installed.version)
        end
    end
    if repo.description and repo.description ~= "" then
        title = title .. "\n" .. repo.description
    end
    dlg = ButtonDialog:new{
        title   = title,
        buttons = {
            {{
                text     = _("Install"),
                callback = function()
                    UIManager:close(dlg)
                    UIManager:show(ConfirmBox:new{
                        text    = string.format(
                            _("Install %s from GitHub?\nThis downloads and runs third-party code \u{2014} only install plugins you trust."),
                            repo.full_name
                        ),
                        ok_text     = _("Install"),
                        ok_callback = function() self:installFromGithubRepo(repo) end,
                    })
                end,
            }},
            {{
                text     = _("README\u{2026}"),
                callback = function()
                    UIManager:close(dlg)
                    self:showReadme(
                        repo.raw_base_url .. "README.md",
                        string.format(_("README: %s"), repo.full_name),
                        repo.owner .. "_" .. repo.name
                    )
                end,
            }},
            {{
                text     = _("Cancel"),
                callback = function() UIManager:close(dlg) end,
            }},
        },
    }
    UIManager:show(dlg)
end

-- `link_target`, when given, switches the whole Discover flow from "browse
-- to install" into "browse to link" mode: tapping a result links it to
-- `link_target` (an installed-but-untracked plugin's inst_info, from
-- showLinkRepoDialog's "Search GitHub…") instead of opening the normal
-- install/README dialog. This is threaded through every function in this
-- flow (filter dialog, sort toggle, "Load more") so the mode survives
-- filtering/paging within the same browsing session.
function PluginManager:showDiscoverDialog(link_target)
    local ok, NetworkMgr = pcall(require, "ui/network/manager")
    if ok and NetworkMgr then
        NetworkMgr:runWhenOnline(function() self:_showDiscoverDialog(1, {}, link_target) end)
    else
        self:_showDiscoverDialog(1, {}, link_target)
    end
end

-- Confirms, then installs every repo currently shown, one at a time. Warns
-- about GitHub's unauthenticated rate limit up front for a large batch --
-- each install is a separate zipball download against the *core* API
-- (60 requests/hour unauthenticated, shared with everything else this
-- plugin does against api.github.com), easy to exceed with more than a
-- couple dozen repos in one go.
function PluginManager:confirmInstallAll(repos)
    local text = string.format(_("Install all %d plugins shown?"), #repos)
    if #repos > 20 and not github_config().github_token then
        text = text .. "\n" .. _("GitHub's unauthenticated rate limit is low (60 requests/hour) and this many installs may hit it partway through; see Configuration in the README to set a token first.")
    end
    UIManager:show(ConfirmBox:new{
        text        = text,
        ok_text     = _("Install all"),
        ok_callback = function() self:installAllFromGithub(repos) end,
    })
end

function PluginManager:confirmLinkRepo(link_target, repo)
    UIManager:show(ConfirmBox:new{
        text        = string.format(_("Link %s to %s?"), link_target.fullname, repo.full_name),
        ok_text     = _("Link"),
        ok_callback = function() self:verifyAndLinkRepo(link_target, repo.owner, repo.name) end,
    })
end

-- `accumulated` carries results from previous pages across "Load more" taps,
-- so paging in doesn't lose what was already fetched. `page`/`accumulated`
-- are meaningless in owner-browse mode (listGithubOwnerPlugins already
-- returns everything in one call), but are threaded through regardless to
-- keep this a single entry point for both modes.
function PluginManager:_showDiscoverDialog(page, accumulated, link_target)
    local owner_query = PMLogic.ownerQuery(self._discover_filter)

    local notice = InfoMessage:new{ text = _("Searching GitHub\u{2026}") }
    UIManager:show(notice)
    UIManager:scheduleIn(0.2, function()
        UIManager:close(notice)
        local results, err, total_count, has_more
        if owner_query then
            results, err = self:listGithubOwnerPlugins(owner_query)
        else
            results, err, total_count, has_more = self:searchGithubPlugins{
                text = self._discover_filter,
                sort = self:getDiscoverSort(),
                page = page,
            }
        end
        if not results then
            UIManager:show(InfoMessage:new{
                text    = _("Search failed:") .. "\n" .. (err or "?"),
                timeout = 5,
            })
            return
        end
        for _, r in ipairs(results) do accumulated[#accumulated + 1] = r end

        if #accumulated == 0 then
            if owner_query then
                UIManager:show(InfoMessage:new{
                    text    = string.format(_("No .koplugin repositories found for \u{201c}%s\u{201d}."), owner_query),
                    timeout = 4,
                })
            elseif self._discover_filter then
                -- A filter that's still set from a previous search is the
                -- most likely reason this comes back empty on a later
                -- attempt (the text must still match somewhere), so surface
                -- it and offer the fix directly rather than leaving the
                -- dialog looking like Discover has simply stopped working.
                UIManager:show(ConfirmBox:new{
                    text        = string.format(
                        _("No results for \u{201c}%s\u{201d} (%d repositories are candidates in total, before that filter).\nClear the filter and search again?"),
                        self._discover_filter, total_count or 0
                    ),
                    ok_text     = _("Clear filter"),
                    ok_callback = function()
                        self._discover_filter = nil
                        self:showDiscoverDialog(link_target)
                    end,
                    cancel_text = _("Close"),
                })
            else
                UIManager:show(InfoMessage:new{ text = _("No results."), timeout = 3 })
            end
            return
        end


        -- Cross-reference each result against what's on disk under the
        -- folder name a plain single-repo install would use (same fallback
        -- detect_plugin_layout uses), so already-installed repos are marked
        -- in the list instead of only surfacing a warning at Install time.
        -- Cached on the repo table itself so paging in more results or
        -- re-sorting doesn't re-fetch remote versions already checked.
        -- Skipped in link_target mode: that flow picks a repo to *link* an
        -- existing untracked install to, so "already installed" isn't a
        -- meaningful signal there.
        local to_check = {}
        if not link_target then
            local scanned = self:scanInstalled()
            for _, repo in ipairs(accumulated) do
                if repo._installed == nil then
                    local dirname = repo.name:match("%.koplugin$") and repo.name or (repo.name .. ".koplugin")
                    local id = dirname:match("^(.*)%.koplugin$")
                    repo._installed = scanned[id] or false
                    if repo._installed and repo._update_checked == nil then
                        to_check[#to_check + 1] = repo
                    end
                end
            end
        end

        local function build_menu()
            local items = {}
            if not link_target and #accumulated >= 2 then
                items[#items + 1] = {
                    text     = string.format(_("Install all %d shown\u{2026}"), #accumulated),
                    bold     = true,
                    callback = function() self:confirmInstallAll(accumulated) end,
                }
            end
            for _i, repo in ipairs(accumulated) do
                local pref = repo
                local status, bold
                if repo._installed then
                    if repo._remote_version and is_newer(repo._installed.version, repo._remote_version) then
                        status = string.format(_("v%s\u{2192}v%s"), repo._installed.version, repo._remote_version)
                        bold   = true
                    else
                        status = string.format(_("Installed v%s"), repo._installed.version)
                    end
                end
                items[#items + 1] = {
                    text      = repo.full_name,
                    mandatory = status
                        and string.format("%s  \u{2605}%d", status, repo.stars)
                        or  string.format("\u{2605}%d", repo.stars),
                    bold      = bold,
                    callback  = function()
                        if link_target then
                            self:confirmLinkRepo(link_target, pref)
                        else
                            self:showDiscoveredRepoDialog(pref)
                        end
                    end,
                }
            end
            if not owner_query and has_more then
                -- At least one of the two merged queries had a full page: there
                -- may well be more.
                items[#items + 1] = {
                    text     = _("Load more\u{2026}"),
                    callback = function() self:_showDiscoverDialog(page + 1, accumulated, link_target) end,
                }
            end

            local menu_instance
            menu_instance = full_screen_menu{
                title               = link_target
                    and string.format(_("Select repo for %s"), link_target.fullname)
                    or  _("Discover plugins"),
                subtitle            = self._discover_filter and string.format(_("Search: %s"), self._discover_filter) or nil,
                item_table          = items,
                title_bar_left_icon = "appbar.search",
                onLeftButtonTap     = function()
                    UIManager:close(menu_instance)
                    self:showDiscoverFilterDialog(link_target)
                end,
                onLeftButtonHold    = function()
                    local mode = self:cycleDiscoverSort()
                    UIManager:close(menu_instance)
                    UIManager:show(InfoMessage:new{
                        text    = mode == "updated" and _("Sorted by last updated.") or _("Sorted by stars."),
                        timeout = 2,
                    })
                    self:showDiscoverDialog(link_target)
                end,
            }
            function menu_instance:onMenuChoice(item)
                UIManager:close(self)
                if item.callback then item.callback() end
            end
            UIManager:show(menu_instance)
        end

        if #to_check == 0 then
            build_menu()
        else
            local check_notice = InfoMessage:new{ text = _("Checking installed plugins for updates\u{2026}") }
            UIManager:show(check_notice)
            local function check_step(i)
                if i > #to_check then
                    UIManager:close(check_notice)
                    build_menu()
                    return
                end
                local repo = to_check[i]
                local body = fetch_url(github_raw_base_url(repo.owner, repo.name) .. "_meta.lua")
                repo._remote_version = body and parse_meta(body).version or nil
                repo._update_checked = true
                UIManager:scheduleIn(0, function() check_step(i + 1) end)
            end
            check_step(1)
        end
    end)
end

-- Dialog for a plugin installed locally but absent from the manifest.
-- Fetches the current _meta.lua from `repo`'s default branch and offers to
-- update if its version is newer than `iref`'s installed one. Reuses the
-- exact same install path as a first install (installFromGithubRepo just
-- re-downloads and re-extracts over the existing directory).
function PluginManager:checkDiscoverUpdate(iref, repo)
    local ok, NetworkMgr = pcall(require, "ui/network/manager")
    local function run()
        local notice = InfoMessage:new{ text = _("Checking for updates\u{2026}") }
        UIManager:show(notice)
        UIManager:scheduleIn(0.2, function()
            UIManager:close(notice)
            local url = github_raw_base_url(repo.owner, repo.name) .. "_meta.lua"
            local body, err = fetch_url(url)
            if not body then
                UIManager:show(InfoMessage:new{
                    text    = _("Update check failed:") .. "\n" .. (err or "?"),
                    timeout = 5,
                })
                return
            end
            local remote_version = parse_meta(body).version
            if not remote_version then
                UIManager:show(InfoMessage:new{ text = _("Could not read the remote version."), timeout = 4 })
                return
            end
            if not is_newer(iref.version, remote_version) then
                UIManager:show(InfoMessage:new{ text = _("Already up to date."), timeout = 3 })
                return
            end
            if self:isVersionIgnored(iref.id, remote_version) then
                UIManager:show(InfoMessage:new{
                    text    = string.format(
                        _("v%s is available but ignored.\nSee \u{201c}Ignored updates\u{2026}\u{201d} in the main menu to undo."),
                        remote_version
                    ),
                    timeout = 5,
                })
                return
            end
            local dlg
            dlg = ButtonDialog:new{
                title   = string.format(_("%s: v%s \u{2192} v%s"), iref.fullname, iref.version, remote_version),
                buttons = {
                    {{
                        text     = string.format(_("Update to v%s"), remote_version),
                        callback = function()
                            UIManager:close(dlg)
                            self:installFromGithubRepo(repo)
                        end,
                    }},
                    {{
                        text     = string.format(_("Ignore v%s"), remote_version),
                        callback = function()
                            UIManager:close(dlg)
                            self:setIgnoredVersion(iref.id, remote_version)
                            UIManager:show(InfoMessage:new{
                                text    = string.format(
                                    _("v%s will be hidden from updates until a newer version is released.\nSee \u{201c}Ignored updates\u{2026}\u{201d} in the main menu to undo."),
                                    remote_version
                                ),
                                timeout = 5,
                            })
                        end,
                    }},
                    {{
                        text     = _("Cancel"),
                        callback = function() UIManager:close(dlg) end,
                    }},
                },
            }
            UIManager:show(dlg)
        end)
    end
    if ok and NetworkMgr then NetworkMgr:runWhenOnline(run) else run() end
end

-- Fetches _meta.lua from owner/name's default branch to confirm it's
-- actually a KOReader plugin before linking (mirrors appstore's "Match with
-- URL" -- same idea, minus its SQLite-backed match bookkeeping). If it can't
-- be verified (network hiccup, private repo, wrong owner/name typed), the
-- user can still choose to link anyway rather than being blocked outright.
function PluginManager:verifyAndLinkRepo(iref, owner, name)
    local repo = { owner = owner, name = name, full_name = owner .. "/" .. name }
    local function link()
        self:recordDiscoverInstall(iref.id, repo)
        UIManager:show(InfoMessage:new{
            text    = string.format(_("Linked %s to %s."), iref.fullname, repo.full_name),
            timeout = 4,
        })
    end
    local ok, NetworkMgr = pcall(require, "ui/network/manager")
    local function run()
        local notice = InfoMessage:new{ text = _("Verifying repository\u{2026}") }
        UIManager:show(notice)
        UIManager:scheduleIn(0.2, function()
            UIManager:close(notice)
            local body = fetch_url(github_raw_base_url(owner, name) .. "_meta.lua")
            if body and parse_meta(body).version then
                link()
            else
                UIManager:show(ConfirmBox:new{
                    text        = string.format(
                        _("Could not verify %s (no _meta.lua found on its default branch). Link anyway?"),
                        repo.full_name
                    ),
                    ok_text     = _("Link anyway"),
                    ok_callback = link,
                })
            end
        end)
    end
    if ok and NetworkMgr then NetworkMgr:runWhenOnline(run) else run() end
end

function PluginManager:showLinkRepoDialog(iref)
    local input
    input = InputDialog:new{
        title       = _("Link to GitHub repo"),
        description = string.format(
            _("Enter the owner/repo this plugin came from, e.g. t2ym5u/%s."), iref.dir
        ),
        input       = "",
        input_hint  = "owner/repo",
        buttons     = {{
            {
                text     = _("Cancel"),
                callback = function()
                    UIManager:close(input)
                    self:showLocalOnlyDialog(iref)
                end,
            },
            {
                text     = _("Search GitHub\u{2026}"),
                callback = function()
                    UIManager:close(input)
                    self:showDiscoverDialog(iref)
                end,
            },
            {
                text             = _("Link"),
                is_enter_default = true,
                callback         = function()
                    local text = input:getInputText():match("^%s*(.-)%s*$")
                    UIManager:close(input)
                    local owner, name = text:match("^([%w%-%_%.]+)/([%w%-%_%.]+)$")
                    if not owner then
                        UIManager:show(InfoMessage:new{
                            text    = _("Enter as owner/repo, e.g. t2ym5u/sudoku.koplugin."),
                            timeout = 4,
                        })
                        return
                    end
                    self:verifyAndLinkRepo(iref, owner, name)
                end,
            },
        }},
    }
    UIManager:show(input)
    input:onShowKeyboard()
end

function PluginManager:showLocalOnlyDialog(inst_info)
    local iref = inst_info
    local repo = self:getDiscoverInstall(iref.id)
    local dlg
    local buttons = {}

    if repo then
        buttons[#buttons + 1] = {{
            text     = _("Check for update"),
            callback = function()
                UIManager:close(dlg)
                self:checkDiscoverUpdate(iref, repo)
            end,
        }}
        buttons[#buttons + 1] = {{
            -- Unconditional re-download, regardless of version: for when the
            -- local install is suspect (corrupted, half-written) or the
            -- upstream repo doesn't bump _meta.lua's version between
            -- changes, so "Check for update" would never notice.
            text     = _("Reinstall"),
            callback = function()
                UIManager:close(dlg)
                self:installFromGithubRepo(repo)
            end,
        }}
        buttons[#buttons + 1] = {{
            text     = _("README\u{2026}"),
            callback = function()
                UIManager:close(dlg)
                self:showReadme(
                    github_raw_base_url(repo.owner, repo.name) .. "README.md",
                    string.format(_("README: %s"), repo.full_name),
                    repo.owner .. "_" .. repo.name
                )
            end,
        }}
        buttons[#buttons + 1] = {{
            text     = _("Unlink"),
            callback = function()
                UIManager:close(dlg)
                self:forgetDiscoverInstall(iref.id)
                self:showLocalOnlyDialog(iref)
            end,
        }}
    else
        -- No recorded source repo: this is a genuinely untracked
        -- third-party plugin (installed by hand, from Discover before it
        -- tracked sources, or removed from manifest.json). Offer to link it
        -- to a GitHub repo -- same idea as appstore's "Match with URL" --
        -- so it can get update checks and a README too.
        buttons[#buttons + 1] = {{
            text     = _("Link to GitHub repo\u{2026}"),
            callback = function()
                UIManager:close(dlg)
                self:showLinkRepoDialog(iref)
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

    local title = iref.fullname .. "  v" .. iref.version
    if repo then title = title .. "\n" .. repo.full_name end
    dlg = ButtonDialog:new{ title = title, buttons = buttons }
    UIManager:show(dlg)
end
