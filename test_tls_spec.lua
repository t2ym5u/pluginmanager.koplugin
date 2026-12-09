-- tls.lua: which addresses Plugin Manager downloads from, and the host-name
-- check it adds where LuaSec does not make one (KOReader v2026.07.2 and
-- older). Up to 1.7.7 every request skipped certificate checks
-- (verify = "none"): audit 2026-12-08. The same paths were also run against
-- the real LuaSec of two emulator builds, on GitHub and on badssl.com's
-- wrong-host, self-signed and expired servers.
local DIR = debug.getinfo(1, "S").source:sub(2):match("(.*[/\\])") or "./"
local TLS = dofile(DIR .. "tls.lua")

-- A certificate with these SAN DNS names and this subject CN.
local function cert(dns, cn)
    return {
        extensions = function() return { ["2.5.29.17"] = dns and { dNSName = dns } or nil } end,
        subject = function() return cn and { { name = "commonName", value = cn } } or {} end,
    }
end

describe("tls.allowedUrl", function()
    it("accepts the GitHub hosts the plugin downloads from, over https", function()
        for _, u in ipairs({
            "https://raw.githubusercontent.com/t2ym5u/koreader-plugins/master/manifest.json",
            "https://api.github.com/repos/a/b/zipball",
            "https://codeload.github.com/a/b/legacy.zip/refs/heads/main",
            "https://github.com/a/b",
            "HTTPS://RAW.GITHUBUSERCONTENT.COM/x",
        }) do
            assert.is_true(TLS.allowedUrl(u), u)
        end
    end)

    it("refuses plain http, other hosts and look-alikes", function()
        for _, u in ipairs({
            "http://raw.githubusercontent.com/x",
            "https://example.com/manifest.json",
            "https://raw.githubusercontent.com.evil.net/x",
            "https://evil.net/raw.githubusercontent.com/x",
            "https://raw.githubusercontent.com@evil.net/x",
            "https://raw.githubusercontent.com:8443/x",
            "file:///etc/passwd",
            "",
        }) do
            assert.is_false(TLS.allowedUrl(u), u)
        end
        assert.is_false(TLS.allowedUrl(nil))
    end)
end)

describe("tls.certMatchesHost", function()
    it("matches a SAN name, case-insensitively", function()
        assert.is_true(TLS.certMatchesHost(cert({ "github.com", "www.github.com" }), "GitHub.com"))
    end)

    it("matches a wildcard on exactly one label", function()
        local c = cert({ "*.github.io", "*.githubusercontent.com" })
        assert.is_true(TLS.certMatchesHost(c, "raw.githubusercontent.com"))
        assert.is_false(TLS.certMatchesHost(c, "githubusercontent.com"))
        assert.is_false(TLS.certMatchesHost(c, "a.b.githubusercontent.com"))
    end)

    it("refuses a wildcard on a whole top-level domain", function()
        assert.is_false(TLS.certMatchesHost(cert({ "*.com" }), "github.com"))
    end)

    it("falls back to the common name", function()
        assert.is_true(TLS.certMatchesHost(cert(nil, "api.github.com"), "api.github.com"))
    end)

    it("refuses a certificate for another host", function()
        assert.is_false(TLS.certMatchesHost(cert({ "evil.net" }, "evil.net"), "raw.githubusercontent.com"))
        assert.is_false(TLS.certMatchesHost(nil, "raw.githubusercontent.com"))
    end)
end)

describe("tls.secure", function()
    it("checks certificates when a CA list is found", function()
        local req = {}
        assert.are.equal("peer", TLS.secure(req, "data/ca-bundle.crt"))
        assert.are.equal("peer", req.verify)
        assert.are.equal("data/ca-bundle.crt", req.cafile)
        assert.are.equal("tlsv1_2", req.protocol)
    end)

    it("finds the first readable CA list, KOReader's own first", function()
        local seen = {}
        local open = function(p)
            seen[#seen + 1] = p
            if p == "/etc/ssl/certs/ca-certificates.crt" then return { close = function() end } end
        end
        assert.are.equal("/etc/ssl/certs/ca-certificates.crt", TLS.caFile(open))
        assert.are.equal("data/ca-bundle.crt", seen[1])
        assert.is_nil(TLS.caFile(function() end))
    end)
end)

describe("tls.withHostCheck", function()
    -- A stand-in for LuaSec's SSL:Connection methods.
    local function methods(peer_cert)
        local m = {}
        m.sni = function(sock, host) sock.sni_host = host; return true end
        m.dohandshake = function() return true end
        m.getpeercertificate = function() return peer_cert end
        return m
    end

    local function connect(m, host)
        local sock = setmetatable({}, { __index = m })
        sock:sni(host)
        return sock:dohandshake()
    end

    it("lets a connection through when the certificate names its host", function()
        local m = methods(cert({ "raw.githubusercontent.com" }))
        local ok = TLS.withHostCheck(m, function() return connect(m, "raw.githubusercontent.com") end)
        assert.is_true(ok)
    end)

    it("fails the handshake when the certificate names another host", function()
        local m = methods(cert({ "evil.net" }))
        local ok, err = TLS.withHostCheck(m, function() return connect(m, "raw.githubusercontent.com") end)
        assert.is_nil(ok)
        assert.are.equal("hostname does not match certificate", err)
    end)

    it("checks each connection against its own host (redirects)", function()
        local m = methods(cert({ "api.github.com" }))
        local first, second
        TLS.withHostCheck(m, function()
            first = connect(m, "api.github.com")
            second = connect(m, "codeload.github.com")
        end)
        assert.is_true(first)
        assert.is_nil(second)
    end)

    it("puts LuaSec's methods back, even when the request raises", function()
        local m = methods(cert({ "x" }))
        local sni, hs = m.sni, m.dohandshake
        assert.has_error(function() TLS.withHostCheck(m, function() error("boom") end) end)
        assert.are.equal(sni, m.sni)
        assert.are.equal(hs, m.dohandshake)
        TLS.withHostCheck(m, function() return true end)
        assert.are.equal(sni, m.sni)
    end)
end)

describe("tls.request", function()
    it("never sends a request to an address outside the list", function()
        local sent = 0
        local https = { request = function() sent = sent + 1; return 1, 200 end }
        local r, err = TLS.request(https, { url = "https://evil.net/manifest.json" }, { checkhostname = function() end })
        assert.is_nil(r)
        assert.truthy(err:find("blocked address", 1, true))
        assert.are.equal(0, sent)
    end)

    it("passes the request on with certificate checks where LuaSec checks host names", function()
        local got
        local https = { request = function(req) got = req; return 1, 200 end }
        local r, code = TLS.request(https, { url = "https://raw.githubusercontent.com/a" }, { checkhostname = function() end })
        assert.are.equal(1, r)
        assert.are.equal(200, code)
        if TLS.caFile() then assert.are.equal("peer", got.verify) end
    end)
end)

describe("tls.describe", function()
    it("turns transport errors into messages a reader can act on", function()
        assert.truthy(TLS.describe("certificate verify failed"):find("date and time", 1, true))
        assert.truthy(TLS.describe("hostname does not match certificate"):find("not the one expected", 1, true))
        assert.truthy(TLS.describe("blocked address: http://x"):find("not one Plugin Manager", 1, true))
        assert.is_nil(TLS.describe("timeout"))
        assert.is_nil(TLS.describe(404))
    end)
end)
