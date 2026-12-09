-- pmgithub.lua -- GitHub API helpers shared by Discover plugins
-- (pmdiscover.lua) and Discover patches (pmpatches.lua): the optional token,
-- search queries, an owner's repositories. Loaded only with one of them.

local _dir = debug.getinfo(1, "S").source:sub(2):match("(.*[/\\])") or "./"

local function lrequire(name)
    local key = _dir .. name
    if not package.loaded[key] then
        package.loaded[key] = assert(loadfile(_dir .. name .. ".lua"))()
    end
    return package.loaded[key]
end

local _   = lrequire("i18n")
local TLS = lrequire("tls")

local U = lrequire("pmutil")
local github_raw_base_url = U.github_raw_base_url
local json_str            = U.json_str

-- ---------------------------------------------------------------------------
-- GitHub API (repository discovery)
-- ---------------------------------------------------------------------------

-- Optional local config file (never committed -- see .gitignore) letting a
-- user supply a classic GitHub PAT to raise the search API's very low
-- unauthenticated rate limit (10 requests/minute). Mirrors the same pattern
-- appstore.koplugin uses, so anyone already familiar with that plugin's
-- config file recognises this one.
local function github_config()
    local ok, cfg = pcall(require, "pluginmanager_configuration")
    return ok and cfg or {}
end

local function github_headers()
    local headers = {
        ["User-Agent"] = "pluginmanager.koplugin",
        ["Accept"]     = "application/vnd.github+json",
    }
    local token = github_config().github_token
    if token and token ~= "" and token ~= "ghp_your_token_here" then
        headers["Authorization"] = "token " .. token
    end
    return headers
end

-- GET path (e.g. "/search/repositories") against api.github.com with query
-- already URL-encoded by the caller. Returns (parsed_json, nil) on success or
-- (nil, message) on failure -- a 403/429 is reported distinctly since it
-- almost always means the (usually unauthenticated) rate limit was hit.
local function github_api_get(path, query)
    local ok1, https = pcall(require, "ssl.https")
    if not ok1 then return nil, _("ssl.https not available") end
    local ok2, ltn12 = pcall(require, "ltn12")
    if not ok2 then return nil, _("ltn12 not available") end

    local url = "https://api.github.com" .. path
    if query and query ~= "" then url = url .. "?" .. query end

    local chunks = {}
    local okr, result, status = pcall(TLS.request, https, {
        url      = url,
        sink     = ltn12.sink.table(chunks),
        headers  = github_headers(),
    })
    if not okr then result, status = nil, tostring(result) end
    local body = table.concat(chunks)
    if not result and TLS.describe(status, _) then
        return nil, TLS.describe(status, _)
    end
    if not result or status ~= 200 then
        if status == 403 or status == 429 then
            return nil, _("GitHub API rate limit reached. Try again later, or set a GitHub token in pluginmanager_configuration.lua.")
        end
        return nil, string.format(_("HTTP %s"), tostring(status or "?"))
    end
    local data, jerr = parse_json(body)
    if not data then return nil, jerr end
    return data
end

local function url_encode(s)
    local ok, url = pcall(require, "socket.url")
    if ok and url.escape then return url.escape(s) end
    return (s:gsub("[^%w%-%.%_%~]", function(c)
        return string.format("%%%02X", c:byte())
    end))
end

local function json_num(v)
    return type(v) == "number" and v or 0
end

local function repo_to_item(repo, fallback_owner)
    local owner = (repo.owner and repo.owner.login) or fallback_owner
    return {
        owner        = owner,
        name         = json_str(repo.name),
        full_name    = json_str(repo.full_name),
        description  = json_str(repo.description),
        stars        = json_num(repo.stargazers_count),
        updated_at   = json_str(repo.updated_at),
        raw_base_url = github_raw_base_url(owner, repo.name),
    }
end

-- The koreader-plugin topic is self-tagged and plenty of real plugins never
-- set it -- every repo in this very fleet included (verified: none of them
-- carry it). Topic search alone would never surface those. appstore.koplugin
-- works around exactly this by running a *second*, independent search for
-- repo names containing ".koplugin" and merging both result sets; this does
-- the same, just fetched live per search rather than into a local cache.
local function build_search_query(q, sort, page)
    return string.format(
        "q=%s&sort=%s&order=desc&page=%d&per_page=30",
        url_encode(q), sort, page
    )
end

-- Every public repo `owner` owns whose raw API entry passes keep(repo), as
-- Discover items. Shared by the plugin and patch `user:NAME` modes: the
-- listing is the general API (60 requests/hour unauthenticated), one
-- request per 100 repos, never one per repo.
local function list_owner_repos(owner, keep)
    local items, seen_any = {}, false
    for page = 1, 5 do
        local query = string.format("type=owner&per_page=100&page=%d", page)
        local data, err = github_api_get("/users/" .. url_encode(owner) .. "/repos", query)
        if not data then
            if not seen_any then return nil, err end
            break
        end
        if type(data) ~= "table" or #data == 0 then break end
        seen_any = true
        for _i, repo in ipairs(data) do
            if keep(repo) then items[#items + 1] = repo_to_item(repo, owner) end
        end
        if #data < 100 then break end
    end
    return items
end

return {
    build_search_query = build_search_query,
    github_api_get     = github_api_get,
    github_config      = github_config,
    github_headers     = github_headers,
    json_num           = json_num,
    list_owner_repos   = list_owner_repos,
    repo_to_item       = repo_to_item,
    url_encode         = url_encode,
}
