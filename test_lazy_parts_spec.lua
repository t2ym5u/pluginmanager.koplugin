-- manager.lua and its parts: manager.lua (the home screen) loads on the
-- first call of one of main.lua's stubs, and each part (pminstall, pmlist,
-- pmdiscover, pmpatches, pmmaintenance) on the first call of one of its own
-- methods. Every method main.lua advertises must exist once they are all
-- loaded, the home screen must open without loading any part, and a
-- self-update must load every part before it replaces Plugin Manager's files.
local _dir = debug.getinfo(1, "S").source:sub(2):match("(.*[/\\])") or "./"
package.path = _dir .. "?.lua;" .. package.path

local H = require("test_koreader_stubs")
local SRC  = _dir:gsub("/$", "")
local ROOT = (os.getenv("TMPDIR") or "/tmp"):gsub("/$", "") .. "/pluginmanager_parts_spec"
H.root = ROOT
local PLUGINS = ROOT .. "/plugins"
local DIR = PLUGINS .. "/pluginmanager.koplugin/"

local PARTS = { "pminstall", "pmlist", "pmdiscover", "pmpatches", "pmmaintenance" }

package.preload["ui/network/manager"] = function()
  return {
    isWifiOn        = function() return false end,
    isConnected     = function() return false end,
    isOnline        = function() return false end,
    runWhenOnline   = function(_, fn) fn() end,
    afterWifiAction = function() end,
  }
end
package.preload["device"] = function()
  return { screen = { getWidth = function() return 758 end, getHeight = function() return 1024 end } }
end
package.preload["ui/widget/menu"] = function()
  local Menu = {}
  function Menu:extend(o)
    o = o or {}; o.__index = o
    return setmetatable(o, { __index = self })
  end
  function Menu:new(o)
    o = setmetatable(o or {}, self)
    o.title_bar = { setSubTitle = function() end }
    return o
  end
  function Menu:switchItemTable(_, items) self.item_table = items end
  function Menu.updatePageInfo() end
  return Menu
end

local function sh(c) os.execute(c) end

local function load_pm()
  sh(("rm -rf %q && mkdir -p %q"):format(ROOT, PLUGINS))
  sh(("cp -R %q %q"):format(SRC, PLUGINS .. "/pluginmanager.koplugin"))
  for k in pairs(package.loaded) do
    if tostring(k):find("pluginmanager.koplugin") then package.loaded[k] = nil end
  end
  H.messages, H.queue, H.fetched, H.widgets = {}, {}, {}, {}
  H.server = {}
  local PM = assert(loadfile(DIR .. "main.lua"))()
  return PM:new{}, PM
end

local function loaded(name) return package.loaded[DIR .. name] ~= nil end

local function read(path)
  local f = assert(io.open(path, "rb")); local s = f:read("*a"); f:close(); return s
end

describe("manager.lua parts", function()
  it("each list in PARTS is exactly what its file defines, and nothing is defined twice", function()
    local pm, PM = load_pm()
    pm:isVersionIgnored("sudoku", "1.0")
    assert.is_true(PM.isManagerLoaded())
    local names = {}
    for part in pairs(PM.MANAGER_PARTS) do names[#names + 1] = part end
    table.sort(names)
    local expected = {}
    for i, part in ipairs(PARTS) do expected[i] = part end
    table.sort(expected)
    assert.are.same(expected, names)
    local seen = {}
    local files = { "manager", "pmutil", "pmgithub" }
    for _, part in ipairs(PARTS) do files[#files + 1] = part end
    for _, file in ipairs(files) do
      for name in read(DIR .. file .. ".lua"):gmatch("\nfunction PluginManager:([%w_]+)%(") do
        assert.is_nil(seen[name], name .. " defined in " .. tostring(seen[name]) .. " and " .. file)
        seen[name] = file
      end
    end
    for part, methods in pairs(PM.MANAGER_PARTS) do
      local defined, listed = {}, {}
      for name, file in pairs(seen) do if file == part then defined[#defined + 1] = name end end
      for _, name in ipairs(methods) do listed[#listed + 1] = name end
      table.sort(defined); table.sort(listed)
      assert.are.same(defined, listed, part)
    end
    -- pmutil.lua and pmgithub.lua are helper modules: no methods.
    for _, file in pairs(seen) do
      assert.are_not.equal("pmutil", file)
      assert.are_not.equal("pmgithub", file)
    end
  end)

  it("has a real method behind every name main.lua stubs, once every part is loaded", function()
    local pm, PM = load_pm()
    local main_stubs = {}
    for _, name in ipairs(PM.MANAGER_METHODS) do main_stubs[name] = PM[name] end
    pm:isVersionIgnored("sudoku", "1.0")
    local part_stubs = {}
    for _, name in ipairs(PM.MANAGER_METHODS) do part_stubs[name] = PM[name] end
    for _, part in ipairs(PARTS) do assert.is_false(loaded(part), part) end
    PM.loadAllParts()
    for _, part in ipairs(PARTS) do assert.is_true(loaded(part), part) end
    for _, name in ipairs(PM.MANAGER_METHODS) do
      assert.is_function(PM[name], name)
      assert.are_not.equal(main_stubs[name], PM[name], name)
    end
    for _, methods in pairs(PM.MANAGER_PARTS) do
      for _, name in ipairs(methods) do
        assert.are_not.equal(part_stubs[name], PM[name], name)
      end
    end
    -- What main.lua itself defines is still there.
    for _, name in ipairs({ "init", "addToMainMenu", "ensureSettings", "getManifest", "saveManifestCache",
                            "loadCachedManifest", "migrateManifestCache", "onNetworkConnected",
                            "onNetworkDisconnected" }) do
      assert.is_function(PM[name], name)
    end
  end)

  it("opens the home screen, and follows the network, without loading any part", function()
    local pm, PM = load_pm()
    pm:showMainDialog()
    assert.is_true(PM.isManagerLoaded())
    assert.is_true(loaded("pmutil"))
    pm:onNetworkConnected()   -- refreshHome, with the home screen open
    pm:refreshPluginList()    -- no list open: nothing to do
    for _, part in ipairs(PARTS) do assert.is_false(loaded(part), part) end
    assert.is_false(loaded("pmgithub"))
  end)

  it("loads Discover and patches only when they are used", function()
    local pm = load_pm()
    pm:showMainDialog()
    assert.is_string(pm:getDiscoverSort())
    assert.is_true(loaded("pmdiscover"))
    assert.is_true(loaded("pmgithub"))
    assert.is_false(loaded("pmpatches"))
    assert.is_false(loaded("pminstall"))
    assert.is_string(pm:getDiscoverPatchesSort())
    assert.is_true(loaded("pmpatches"))
    assert.is_false(loaded("pmmaintenance"))
  end)

  it("loads every part before restoring a previous version of itself", function()
    local pm = load_pm()
    local backup = PLUGINS .. "/.pluginmanager-backup/pluginmanager.koplugin"
    sh(("mkdir -p %q && cp -R %q/. %q"):format(backup, SRC, backup))
    local f = assert(io.open(backup .. "/_meta.lua", "w"))
    f:write('return { fullname = "Plugin Manager", version = "0.0.1" }\n'); f:close()
    local ok, version = pm:restoreBackup("pluginmanager.koplugin")
    assert.is_true(ok)
    assert.are.equal("0.0.1", version)
    for _, part in ipairs(PARTS) do assert.is_true(loaded(part), part) end
  end)
end)
