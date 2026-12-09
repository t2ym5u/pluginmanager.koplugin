-- ---------------------------------------------------------------------------
-- tls.lua — what every download of this plugin goes through: which addresses
-- it may fetch, and checking that the server really is that address.
--
-- Up to 1.7.7 every request passed verify = "none": anyone on the same Wi-Fi
-- could answer in GitHub's place and hand out a forged manifest.json with
-- matching files and hashes -- code KOReader then runs (audit 2026-12-08).
--
-- KOReader ships Mozilla's CA list as data/ca-bundle.crt (since mid-2026).
-- With it, LuaSec checks the certificate chain (verify = "peer"). The host
-- name in the certificate is checked by LuaSec only from KOReader's
-- October 2026 builds on; on older ones (v2026.07.2 among them) this module
-- checks it itself, for the duration of each request.
--
-- No KOReader dependency: specced on its own in test_tls_spec.lua.
-- ---------------------------------------------------------------------------

local TLS = {}

local function pack(...) return { n = select("#", ...), ... } end

-- Hosts the plugin downloads from: the manifest, plugin files and zips
-- (raw), Discover's search and zipballs (api, which redirects to codeload),
-- release assets (objects).
TLS.ALLOWED_HOSTS = {
    ["raw.githubusercontent.com"]     = true,
    ["github.com"]                    = true,
    ["codeload.github.com"]           = true,
    ["api.github.com"]                = true,
    ["objects.githubusercontent.com"] = true,
}

-- Where a CA list may be, in order. KOReader runs from its own directory, so
-- the relative path is its bundled list.
TLS.CA_FILES = {
    "data/ca-bundle.crt",
    "/etc/ssl/certs/ca-certificates.crt",
    "/etc/ssl/cert.pem",
}

-- Host of an https URL, lowercased, or nil for anything else (http, a
-- userinfo@ part, a port, no host).
function TLS.httpsHost(url)
    if type(url) ~= "string" then return nil end
    local authority = url:match("^[Hh][Tt][Tt][Pp][Ss]://([^/?#]+)")
    if not authority or authority:find("@", 1, true) or authority:find(":", 1, true) then
        return nil
    end
    return authority:lower()
end

-- true when the plugin may fetch `url`: https, on one of ALLOWED_HOSTS.
function TLS.allowedUrl(url)
    local host = TLS.httpsHost(url)
    return host ~= nil and TLS.ALLOWED_HOSTS[host] == true
end

-- The first readable CA list, or nil. `open` is io.open (injectable).
local _ca_file, _ca_looked
function TLS.caFile(open)
    if _ca_looked and not open then return _ca_file end
    open = open or io.open
    local found
    for _i, path in ipairs(TLS.CA_FILES) do
        local f = open(path, "r")
        if f then f:close(); found = path; break end
    end
    if open == io.open then _ca_file, _ca_looked = found, true end
    return found
end

-- Same rules as LuaSec's own check (ssl.lua, checkhostname): the subject's
-- common name, then the subjectAltName DNS names; "*.x.y" matches one label.
local function name_matches(host, name)
    if type(name) ~= "string" then return false end
    name = name:lower()
    if name:sub(1, 2) == "*." then
        local rest = host:match("^[^.]+%.(.+)$")
        return rest ~= nil and rest == name:sub(3) and rest:find(".", 1, true) ~= nil
    end
    return name == host
end

function TLS.certMatchesHost(cert, host)
    if not cert or type(host) ~= "string" or host == "" then return false end
    host = host:lower()
    local ok, ext = pcall(cert.extensions, cert)
    local san = ok and type(ext) == "table" and ext["2.5.29.17"]
    if san and type(san.dNSName) == "table" then
        for _i, n in ipairs(san.dNSName) do
            if name_matches(host, n) then return true end
        end
    end
    local ok2, subject = pcall(cert.subject, cert)
    if ok2 and type(subject) == "table" then
        for _i, v in ipairs(subject) do
            if v.name == "commonName" and name_matches(host, v.value) then return true end
        end
    end
    return false
end

-- Fills in `req`'s TLS fields. Returns "peer" (certificates checked) or
-- "none" (no CA list on this device: KOReader older than mid-2026).
function TLS.secure(req, ca_file)
    ca_file = ca_file or TLS.caFile()
    req.protocol = req.protocol or "tlsv1_2"
    if ca_file then
        req.verify = "peer"
        req.cafile = ca_file
        return "peer"
    end
    req.verify = "none"
    return "none"
end

-- Does this LuaSec check host names itself? Its ssl module then has
-- `checkhostname` and its https.request calls it on every connection.
function TLS.nativeHostCheck(ssl)
    return type(ssl) == "table" and type(ssl.checkhostname) == "function"
end

-- Runs request() with LuaSec's connection methods wrapped so that, after the
-- handshake, the certificate must name the host the connection was opened
-- for (the one passed to sni(), which LuaSec's https sets on every
-- connection, redirects included). `methods` is the SSL:Connection method
-- table. Restored afterwards, whatever happens.
function TLS.withHostCheck(methods, request)
    local orig_sni, orig_hs = methods.sni, methods.dohandshake
    if type(orig_sni) ~= "function" or type(orig_hs) ~= "function" then
        return nil, "TLS: cannot check host names on this device"
    end
    local hosts = setmetatable({}, { __mode = "k" })
    methods.sni = function(sock, host, ...)
        hosts[sock] = host
        return orig_sni(sock, host, ...)
    end
    methods.dohandshake = function(sock, ...)
        local ok, err = orig_hs(sock, ...)
        if not ok then return ok, err end
        local host = hosts[sock]
        local okc, cert = pcall(sock.getpeercertificate, sock)
        if not host or not okc or not TLS.certMatchesHost(cert, host) then
            return nil, "hostname does not match certificate"
        end
        return ok, err
    end
    local res = pack(pcall(request))
    methods.sni, methods.dohandshake = orig_sni, orig_hs
    if not res[1] then error(res[2], 0) end
    return (table.unpack or unpack)(res, 2, res.n)
end

-- LuaSec's SSL:Connection method table, or nil.
function TLS.connectionMethods()
    local ok, reg = pcall(debug.getregistry)
    local mt = ok and reg and reg["SSL:Connection"]
    return type(mt) == "table" and type(mt.__index) == "table" and mt.__index or nil
end

-- https.request(req) with the address checked, certificates checked, and
-- host names checked where LuaSec does not. Returns https.request's own
-- results, or nil and a message.
function TLS.request(https, req, ssl)
    if not TLS.allowedUrl(req.url) then
        return nil, "blocked address: " .. tostring(req.url)
    end
    local mode = TLS.secure(req)
    if not ssl then
        local ok, mod = pcall(require, "ssl")
        ssl = ok and mod or nil
    end
    if mode == "peer" and not TLS.nativeHostCheck(ssl) then
        local methods = TLS.connectionMethods()
        if not methods then return nil, "TLS: cannot check host names on this device" end
        return TLS.withHostCheck(methods, function() return https.request(req) end)
    end
    return https.request(req)
end

-- A transport error, in words a reader can act on. nil when it is not one
-- of ours (the caller keeps its own message).
function TLS.describe(err, T)
    if type(err) ~= "string" then return nil end
    T = T or function(s) return s end
    if err:find("blocked address", 1, true) then
        return T("This address is not one Plugin Manager downloads from.")
    end
    local e = err:lower()
    if e:find("hostname does not match", 1, true) then
        return T("Secure connection refused: the server is not the one expected. Another network may be answering in its place.")
    end
    if e:find("certificate", 1, true) or e:find("verify", 1, true) then
        return T("Secure connection refused: the server's certificate could not be checked. Check the reader's date and time, then try again.")
    end
    if e:find("cannot check host names", 1, true) then
        return T("Secure connections cannot be checked on this KOReader version.")
    end
    return nil
end

return TLS
