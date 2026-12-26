---
-- Oracle Cloud Infrastructure (OCI) identity for the AI plugins.
--
-- Signs a request the way the OCI SDKs do (OCI request signature version 1:
-- RSA-SHA256 over the request line, the host, the date and, for a request
-- with a body, its length, type and SHA-256), as one of:
--
--   api_key                a user's API signing key: tenancy, user,
--                          fingerprint and the private key
--   security_token         a session (`oci session authenticate`): the
--                          session's token and private key, read from their
--                          files and read again when they are refreshed
--   oke_workload_identity  the pod's own service account on OKE. A key pair is
--                          made in memory and its public half is handed, with
--                          the service account's token, to the cluster's
--                          identity endpoint, which answers a security token
--                          for that key. The token is asked again, with a new
--                          key, when half its life is over.
--
-- Every setting may come from the plugin's configuration or, when it is not
-- there, from the environment (the variables below, read while they are
-- available, as the AWS and GCP identities do).

local cjson = require("cjson.safe")
local pkey = require("resty.openssl.pkey")
local digest = require("resty.openssl.digest")

local fmt = string.format
local encode_base64 = ngx.encode_base64
local decode_base64 = ngx.decode_base64

local _M = {}
local _MT = { __index = _M }

local ENV do
  ENV = {
    auth_type = os.getenv("OCI_AUTH_TYPE"),
    tenancy_id = os.getenv("OCI_TENANCY_ID"),
    user_id = os.getenv("OCI_USER_ID"),
    fingerprint = os.getenv("OCI_FINGERPRINT"),
    private_key = os.getenv("OCI_PRIVATE_KEY"),
    private_key_file = os.getenv("OCI_PRIVATE_KEY_FILE"),
    security_token_file = os.getenv("OCI_SECURITY_TOKEN_FILE"),
    region = os.getenv("OCI_REGION"),
    compartment_id = os.getenv("OCI_COMPARTMENT_ID"),
    kubernetes_host = os.getenv("KUBERNETES_SERVICE_HOST"),
  }
end
_M.ENV = ENV

_M.AUTH_TYPES = { "api_key", "security_token", "oke_workload_identity" }

local SA_TOKEN_FILE = "/var/run/secrets/kubernetes.io/serviceaccount/token"
local PROXYMUX_PORT = 12250
-- The identity endpoint is called by the cluster's address, and its certificate
-- names that address as an IP. nginx checks a certificate against DNS names only,
-- so an address is checked by the name every cluster's API certificate carries.
local KUBERNETES_TLS_NAME = "kubernetes.default.svc"
-- how long a key and a token read from a file are kept before the file is read again
local FILE_TTL = 30
-- the life assumed of a security token that does not say when it expires
local DEFAULT_TOKEN_TTL = 20 * 60

local SIGNED_HEADERS = "date (request-target) host"
local SIGNED_HEADERS_WITH_BODY = SIGNED_HEADERS .. " content-length content-type x-content-sha256"


local function read_file(path)
  local f, err = io.open(path, "r")
  if not f then
    return nil, err
  end
  local content = f:read("*a")
  f:close()
  return content
end


local function trim(s)
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end


--- When a security token (a JWT) expires, in seconds since the epoch.
-- @tparam string token
-- @treturn number|nil nil when the token does not say
function _M.token_expiry(token)
  local payload = token:match("^[^.]+%.([^.]+)%.")
  if not payload then
    return nil
  end

  payload = payload:gsub("-", "+"):gsub("_", "/")
  payload = payload .. string.rep("=", (4 - #payload % 4) % 4)

  local claims = cjson.decode(decode_base64(payload) or "")
  return type(claims) == "table" and tonumber(claims.exp) or nil
end


--- The string that is signed, and the headers it covers.
-- @tparam table r method, path (with the query string), host, date, and for
-- a request with a body: content_length, content_type, content_sha256
-- @treturn string the signing string
-- @treturn string the names of the headers it covers, in order
function _M.signing_string(r)
  local lines = {
    "date: " .. r.date,
    "(request-target): " .. r.method:lower() .. " " .. r.path,
    "host: " .. r.host,
  }

  if not r.content_sha256 then
    return table.concat(lines, "\n"), SIGNED_HEADERS
  end

  lines[#lines + 1] = "content-length: " .. r.content_length
  lines[#lines + 1] = "content-type: " .. r.content_type
  lines[#lines + 1] = "x-content-sha256: " .. r.content_sha256

  return table.concat(lines, "\n"), SIGNED_HEADERS_WITH_BODY
end


--- A new identity.
-- @tparam table opts auth_type, tenancy_id, user_id, fingerprint, private_key,
-- private_key_file, security_token_file, kubernetes_host; what is missing is
-- taken from the environment
-- @treturn table|nil the identity
-- @treturn string|nil what the identity lacks
function _M.new(opts)
  opts = opts or {}
  local self = {}
  for _, k in ipairs({ "auth_type", "tenancy_id", "user_id", "fingerprint", "private_key",
                       "private_key_file", "security_token_file", "kubernetes_host" }) do
    self[k] = opts[k] or ENV[k]
  end

  -- injectable, for the tests
  self.http = opts.http
  self.now = opts.now or ngx.now
  self.service_account_token_file = opts.service_account_token_file or SA_TOKEN_FILE
  self.proxymux_port = opts.proxymux_port or PROXYMUX_PORT
  local host = self.kubernetes_host
  if host and (host:find("^%d+%.%d+%.%d+%.%d+$") or host:find(":", 1, true)) then
    self.kubernetes_tls_name = KUBERNETES_TLS_NAME
  end

  if not self.auth_type then
    return nil, "no OCI auth type: set auth.oci_auth_type or OCI_AUTH_TYPE to one of "
                .. table.concat(_M.AUTH_TYPES, ", ")
  end

  local missing = {}
  local function need(...)
    for _, k in ipairs({ ... }) do
      if not self[k] then
        missing[#missing + 1] = k
      end
    end
  end

  if self.auth_type == "api_key" then
    need("tenancy_id", "user_id", "fingerprint")
    if not self.private_key and not self.private_key_file then
      missing[#missing + 1] = "private_key"
    end

  elseif self.auth_type == "security_token" then
    need("security_token_file", "private_key_file")

  elseif self.auth_type == "oke_workload_identity" then
    need("kubernetes_host")

  else
    return nil, fmt("unknown OCI auth type '%s': it is one of %s", self.auth_type,
                    table.concat(_M.AUTH_TYPES, ", "))
  end

  if #missing > 0 then
    return nil, fmt("OCI auth type '%s' needs %s", self.auth_type, table.concat(missing, ", "))
  end

  return setmetatable(self, _MT)
end


-- the pod's identity: a security token for a key made here
local function workload_credentials(self)
  local key, err = pkey.new({ type = "RSA", bits = 2048 })
  if not key then
    return nil, "failed to generate a key pair: " .. tostring(err)
  end

  -- the public key as the endpoint takes it: the PEM without its first and last line, on one line
  local public_key = key:to_PEM("public"):gsub("%-%-%-%-%-[^-]+%-%-%-%-%-", ""):gsub("%s+", "")

  local sa_token
  sa_token, err = read_file(self.service_account_token_file)
  if not sa_token then
    return nil, "failed to read the service account token: " .. tostring(err)
  end

  local httpc = self.http or require("resty.http").new()
  if httpc.set_timeout then
    httpc:set_timeout(60000)
  end

  local res
  res, err = httpc:request_uri(fmt("https://%s:%s/resourcePrincipalSessionTokens",
                                   self.kubernetes_host, self.proxymux_port), {
    method = "POST",
    body = cjson.encode({ podKey = public_key }),
    headers = {
      ["Authorization"] = "Bearer " .. trim(sa_token),
      ["Content-Type"] = "application/json",
    },
    -- the cluster's own certificate authority has to be trusted:
    -- lua_ssl_trusted_certificate = system,/var/run/secrets/kubernetes.io/serviceaccount/ca.crt
    ssl_verify = true,
    ssl_server_name = self.kubernetes_tls_name,
  })
  if not res then
    return nil, "the OKE identity endpoint did not answer: " .. tostring(err)
  end
  if res.status == 403 then
    return nil, "the OKE identity endpoint refused the pod (403): workload identity needs an enhanced cluster"
  end
  if res.status < 200 or res.status > 299 then
    return nil, "the OKE identity endpoint answered " .. res.status
  end

  -- the answer is a JSON string holding base64 of {"token": "ST$..."}
  local encoded = trim(res.body or ""):gsub('^"', ""):gsub('"$', "")
  local answer = cjson.decode(decode_base64(encoded) or "")
  local token = type(answer) == "table" and answer.token
  if type(token) ~= "string" or token:sub(1, 3) ~= "ST$" then
    return nil, "the OKE identity endpoint answered no security token"
  end
  token = token:sub(4)

  local now = self.now()
  local expires = _M.token_expiry(token) or (now + DEFAULT_TOKEN_TTL)

  return { key = key, key_id = "ST$" .. token, refresh_at = now + (expires - now) / 2, expires_at = expires }
end


local function file_credentials(self)
  local pem, err
  if self.private_key_file then
    pem, err = read_file(self.private_key_file)
    if not pem then
      return nil, "failed to read the private key: " .. tostring(err)
    end
  else
    pem = self.private_key
  end

  local key
  key, err = pkey.new(pem)
  if not key then
    return nil, "failed to load the private key: " .. tostring(err)
  end

  local key_id
  if self.auth_type == "security_token" then
    local token
    token, err = read_file(self.security_token_file)
    if not token then
      return nil, "failed to read the security token: " .. tostring(err)
    end
    token = trim(token)

    local expires = _M.token_expiry(token)
    if expires and expires <= self.now() then
      return nil, "the security token expired: " .. self.security_token_file
    end

    key_id = "ST$" .. token

  else
    key_id = fmt("%s/%s/%s", self.tenancy_id, self.user_id, self.fingerprint)
  end

  return { key = key, key_id = key_id, refresh_at = self.now() + FILE_TTL }
end


--- The key and the key id this identity signs with now.
function _M:credentials()
  local held = self.held
  if held and self.now() < held.refresh_at then
    return held
  end

  local err
  if self.auth_type == "oke_workload_identity" then
    held, err = workload_credentials(self)
  else
    held, err = file_credentials(self)
  end
  if not held then
    -- a token that is still good outlives a refresh that failed
    local last = self.held
    if last and last.expires_at and self.now() < last.expires_at then
      return last
    end

    return nil, err
  end

  self.held = held
  return held
end


--- Signs a request.
-- @tparam table r method, path (with the query string), host (with the port
-- when it is not the scheme's own), body (string, optional), content_type
-- (default application/json)
-- @treturn table|nil the headers to send: Date, Host, Authorization and, for
-- a request with a body, Content-Type, Content-Length and X-Content-SHA256
-- @treturn string|nil err
function _M:sign(r)
  local creds, err = self:credentials()
  if not creds then
    return nil, err
  end

  local headers = {
    ["Date"] = r.date or ngx.http_time(ngx.time()),
    ["Host"] = r.host,
  }
  local to_sign = { method = r.method, path = r.path, host = r.host, date = headers["Date"] }

  if r.body then
    local sha256 = digest.new("sha256")
    headers["Content-Type"] = r.content_type or "application/json"
    headers["Content-Length"] = tostring(#r.body)
    headers["X-Content-SHA256"] = encode_base64(sha256:final(r.body))
    to_sign.content_type = headers["Content-Type"]
    to_sign.content_length = headers["Content-Length"]
    to_sign.content_sha256 = headers["X-Content-SHA256"]
  end

  local signing_string, covered = _M.signing_string(to_sign)
  local signature
  signature, err = creds.key:sign(signing_string, "sha256")
  if not signature then
    return nil, "failed to sign: " .. tostring(err)
  end

  headers["Authorization"] = fmt('Signature version="1",keyId="%s",algorithm="rsa-sha256",headers="%s",signature="%s"',
                                 creds.key_id, covered, encode_base64(signature))

  return headers
end


return _M
