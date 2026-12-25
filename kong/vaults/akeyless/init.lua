--[[
  Akeyless vault strategy for Kong Gateway Secrets Management.

  Resolves {vault://<prefix>/<secret-path>[/<json-key>]} references by calling
  the Akeyless REST API (/auth, /get-secret-value).

  JSON secrets: store {"username":"u","password":"p"} in Akeyless and reference
  {vault://akeyless-vault/kong/pg/username} — Kong extracts the key from the JSON body.
]]

local kong_meta = require "kong.meta"
local cjson = require "cjson.safe"
local http = require "resty.http"

local ok_resty_sha256, resty_sha256 = pcall(require, "resty.sha256")
local ok_openssl_digest, openssl_digest = pcall(require, "openssl.digest")


local type = type
local gsub = string.gsub
local sub = string.sub
local ngx = ngx
local decode_base64 = ngx.decode_base64
local encode_base64 = ngx.encode_base64


local AUTH_CACHE = {}
local MAX_RESPONSE_BYTES = 1024 * 1024


local function trim_trailing_slash(url)
  if type(url) ~= "string" or url == "" then
    return url
  end

  return (gsub(url, "/+$", ""))
end


local function has_dot_segment(path)
  for segment in path:gmatch("[^/]+") do
    if segment == "." or segment == ".." then
      return true
    end
  end
  return false
end


local function validate_gateway_url(url)
  if type(url) ~= "string" or url == "" then
    return nil, "gateway_url is required"
  end

  local trimmed = trim_trailing_slash(url)
  if not trimmed:match("^https://") then
    return nil, "gateway_url must use https://"
  end

  if trimmed:find("[%s%c%?#@]") then
    return nil, "gateway_url must not contain whitespace, userinfo, query, or fragment"
  end

  local authority = trimmed:match("^https://([^/]+)")
  if not authority or authority == "" then
    return nil, "gateway_url must include a valid host"
  end

  return trimmed
end


local function validate_k8s_token_file(path)
  if type(path) ~= "string" or path == "" then
    return nil, "k8s_service_account_token_file is required"
  end

  if path:find("[%c\\]") or path:match("/$") then
    return nil, "k8s_service_account_token_file contains invalid characters"
  end

  if has_dot_segment(path) then
    return nil, "k8s_service_account_token_file must not contain path traversal segments"
  end

  if not (path:match("^/var/run/secrets/.+") or path:match("^/run/secrets/.+")) then
    return nil, "k8s_service_account_token_file must reside under /var/run/secrets/ or /run/secrets/"
  end

  return path
end


local function sha256_b64(input)
  if not input or input == "" then
    return ""
  end

  if ok_resty_sha256 and resty_sha256 then
    local sha = resty_sha256:new()
    if sha and sha:update(input) then
      local digest = sha:final()
      if digest and encode_base64 then
        return encode_base64(digest)
      end
    end
  end

  if ok_openssl_digest and openssl_digest then
    local d = openssl_digest.new("sha256")
    if d then
      local digest = d:final(input)
      if digest and encode_base64 then
        return encode_base64(digest)
      end
    end
  end

  return nil
end


local function join_path(prefix, resource)
  if type(resource) ~= "string" or resource == "" then
    return nil, "secret resource path is required"
  end

  if resource:find("[%c\\]") or has_dot_segment(resource) then
    return nil, "invalid secret resource path"
  end

  local path = resource
  if prefix and prefix ~= "" then
    if type(prefix) ~= "string" or prefix:find("[%c\\]") or has_dot_segment(prefix) then
      return nil, "invalid path_prefix"
    end

    local p = prefix
    if sub(p, 1, 1) ~= "/" then
      p = "/" .. p
    end
    if sub(path, 1, 1) == "/" then
      path = sub(path, 2)
    end
    path = p .. "/" .. path
  elseif sub(path, 1, 1) ~= "/" then
    path = "/" .. path
  end

  path = gsub(path, "/+", "/")
  return path
end


local function read_file(path)
  if not path or path == "" then
    return nil, "file path is empty"
  end

  local f, err = io.open(path, "r")
  if not f then
    return nil, "failed to open file: " .. tostring(err)
  end

  local content = f:read("*a")
  f:close()

  if not content or content == "" then
    return nil, "file is empty"
  end

  return content:gsub("%s+$", "")
end


local function cache_key(conf)
  local method = conf.auth_method or "api_key"
  local secret_material
  if method == "api_key" then
    secret_material = conf.access_key or ""
  elseif method == "universal_identity" then
    secret_material = conf.uid_token or ""
  end

  local secret_hash = ""
  if secret_material ~= nil then
    secret_hash = sha256_b64(secret_material)
    if not secret_hash then
      return nil
    end
  end

  return trim_trailing_slash(conf.gateway_url or "")
    .. "|" .. method
    .. "|" .. tostring(conf.access_id or "")
    .. "|" .. tostring(conf.k8s_auth_config_name or "")
    .. "|" .. tostring(conf.k8s_service_account_token_file or "")
    .. "|" .. tostring(conf.gcp_audience or "")
    .. "|" .. secret_hash
end


local function evict_expired_cache(now)
  for k, entry in pairs(AUTH_CACHE) do
    if not entry or entry.expires_at <= now then
      AUTH_CACHE[k] = nil
    end
  end
end


local CREDENTIAL_FIELDS = {
  "access-key", "token", "uid-token", "cloud-id", "k8s-service-account-token",
}


local function redact(text, request)
  for _, field in ipairs(CREDENTIAL_FIELDS) do
    local secret = request[field]
    if type(secret) == "string" and secret ~= "" then
      -- escape magic characters so the credential is matched literally
      text = gsub(text, (gsub(secret, "%p", "%%%0")), "[REDACTED]")
    end
  end
  return (gsub(text, "%f[%w][tu]%-[%w_%-%.]+", "[REDACTED]"))
end


local function sanitize_http_error(status, body, request)
  if type(body) == "string" and body ~= "" then
    local parsed = cjson.decode(body)
    local detail = type(parsed) == "table" and (parsed.error or parsed.message)
    if type(detail) == "string" and detail ~= "" then
      -- redact before truncating, so a cut-off credential cannot slip through
      detail = gsub(redact(detail, request), "%c", " ")
      return "akeyless HTTP " .. status .. ": " .. sub(detail, 1, 200)
    end
  end
  return "akeyless HTTP " .. status
end


local function read_limited_body(res)
  if not res.body_reader then
    return ""
  end

  local chunks, size = {}, 0
  while true do
    local chunk, err = res.body_reader(8192)
    if err then
      return nil, err
    end
    if not chunk then
      return table.concat(chunks)
    end
    size = size + #chunk
    if size > MAX_RESPONSE_BYTES then
      return nil, "response exceeds " .. MAX_RESPONSE_BYTES .. " bytes"
    end
    chunks[#chunks + 1] = chunk
  end
end


-- Returns the decoded response, or nil, an error and the HTTP status (if any).
local function http_request(conf, path, body)
  local base_url, url_err = validate_gateway_url(conf.gateway_url)
  if not base_url then
    return nil, url_err
  end

  local client = http.new()
  client:set_timeout(conf.timeout or 10000)

  local uri, uri_err = client:parse_uri(base_url .. path, false)
  if not uri then
    return nil, "invalid gateway_url: " .. tostring(uri_err)
  end

  local ok, err = client:connect({
    scheme = uri[1],
    host = uri[2],
    port = uri[3],
    ssl_verify = true,
    ssl_server_name = uri[2],
  })
  if not ok then
    return nil, "akeyless request failed: " .. tostring(err)
  end

  local res, req_err = client:request({
    method = "POST",
    path = uri[4],
    body = cjson.encode(body),
    headers = {
      ["Content-Type"] = "application/json",
      ["Accept"] = "application/json",
    },
  })
  if not res then
    client:close()
    return nil, "akeyless request failed: " .. tostring(req_err)
  end

  local res_body, read_err = read_limited_body(res)
  if not res_body then
    client:close()
    return nil, "akeyless request failed: " .. tostring(read_err)
  end
  client:set_keepalive()

  if res.status < 200 or res.status >= 300 then
    return nil, sanitize_http_error(res.status, res_body, body), res.status
  end

  local decoded = cjson.decode(res_body)
  if type(decoded) ~= "table" then
    return nil, "invalid JSON from akeyless"
  end

  return decoded
end


local function fetch_aws_cloud_id()
  local token_client = http.new()
  token_client:set_timeout(2000)
  local token_res, token_err = token_client:request_uri(
    "http://169.254.169.254/latest/api/token",
    {
      method = "PUT",
      headers = { ["X-aws-ec2-metadata-token-ttl-seconds"] = "60" },
    }
  )

  local headers = {}
  if token_res and token_res.status == 200 and token_res.body then
    headers["X-aws-ec2-metadata-token"] = token_res.body
  elseif token_err then
    return nil, "aws metadata token: " .. tostring(token_err)
  end

  local client = http.new()
  client:set_timeout(2000)
  local res, err = client:request_uri(
    "http://169.254.169.254/latest/dynamic/instance-identity/pkcs7",
    { method = "GET", headers = headers }
  )

  if not res then
    return nil, "aws metadata: " .. tostring(err)
  end

  if res.status ~= 200 or not res.body or res.body == "" then
    return nil, "aws metadata HTTP " .. tostring(res.status)
  end

  return res.body
end


local function fetch_azure_cloud_id()
  local client = http.new()
  client:set_timeout(2000)
  local res, err = client:request_uri(
    "http://169.254.169.254/metadata/identity/oauth2/token"
      .. "?api-version=2018-02-01&resource=https://vault.akeyless.io",
    {
      method = "GET",
      headers = { ["Metadata"] = "true" },
    }
  )

  if not res then
    return nil, "azure metadata: " .. tostring(err)
  end

  if res.status ~= 200 then
    return nil, "azure metadata HTTP " .. tostring(res.status)
  end

  local decoded = cjson.decode(res.body)
  if not decoded or not decoded.access_token then
    return nil, "azure metadata missing access_token"
  end

  return decoded.access_token
end


local function fetch_gcp_cloud_id(audience)
  local client = http.new()
  client:set_timeout(2000)
  local res, req_err = client:request_uri(
    "http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/identity"
      .. "?audience=" .. ngx.escape_uri(audience or "akeyless.io"),
    {
      method = "GET",
      headers = { ["Metadata-Flavor"] = "Google" },
    }
  )

  if not res then
    return nil, "gcp metadata: " .. tostring(req_err)
  end

  if res.status ~= 200 or not res.body or res.body == "" then
    return nil, "gcp metadata HTTP " .. tostring(res.status)
  end

  return res.body
end


local function build_auth_body(conf)
  local method = conf.auth_method or "api_key"
  local body = {}

  if method == "token" then
    if not conf.token or conf.token == "" then
      return nil, "token auth requires config.token"
    end
    return { token = conf.token }, conf.token
  end

  if method == "universal_identity" then
    if not conf.uid_token or conf.uid_token == "" then
      return nil, "universal_identity auth requires config.uid_token"
    end
    body["access-type"] = "universal_identity"
    body["uid-token"] = conf.uid_token
    return body
  end

  if not conf.access_id or conf.access_id == "" then
    return nil, "access_id is required for auth_method " .. method
  end

  body["access-id"] = conf.access_id

  if method == "api_key" then
    if not conf.access_key or conf.access_key == "" then
      return nil, "api_key auth requires config.access_key"
    end
    body["access-type"] = "api_key"
    body["access-key"] = conf.access_key
    return body
  end

  if method == "kubernetes" then
    if not conf.k8s_auth_config_name or conf.k8s_auth_config_name == "" then
      return nil, "kubernetes auth requires config.k8s_auth_config_name"
    end
    local token_file, path_err = validate_k8s_token_file(conf.k8s_service_account_token_file)
    if not token_file then
      return nil, path_err
    end
    local jwt, jwt_err = read_file(token_file)
    if not jwt then
      return nil, jwt_err
    end
    body["access-type"] = "k8s"
    body["k8s-auth-config-name"] = conf.k8s_auth_config_name
    body["k8s-service-account-token"] = jwt
    return body
  end

  local cloud_id, cloud_err
  if method == "aws_iam" then
    cloud_id, cloud_err = fetch_aws_cloud_id()
    body["access-type"] = "aws_iam"
  elseif method == "azure_ad" then
    cloud_id, cloud_err = fetch_azure_cloud_id()
    body["access-type"] = "azure_ad"
  elseif method == "gcp" then
    cloud_id, cloud_err = fetch_gcp_cloud_id(conf.gcp_audience)
    body["access-type"] = "gcp"
    if conf.gcp_audience then
      body["gcp-audience"] = conf.gcp_audience
    end
  else
    return nil, "unsupported auth_method: " .. tostring(method)
  end

  if not cloud_id then
    return nil, cloud_err or "failed to obtain cloud identity"
  end

  body["cloud-id"] = cloud_id
  return body
end


-- Returns the token, or nil and an error. When the token came from the cache,
-- the third value is its cache key.
local function authenticate(conf)
  if conf.auth_method == "token" then
    if type(conf.token) ~= "string" or conf.token == "" then
      return nil, "token auth requires config.token"
    end
    return conf.token
  end

  local key = cache_key(conf)
  local now = ngx.time()
  if key then
    local cached = AUTH_CACHE[key]
    if cached and cached.expires_at > now then
      return cached.token, nil, key
    end
  end

  local body, err = build_auth_body(conf)
  if not body then
    return nil, err
  end

  if body.token then
    return body.token
  end

  local res, req_err = http_request(conf, "/auth", body)
  if not res then
    return nil, req_err
  end

  local token = res.token
  if type(token) ~= "string" or token == "" then
    return nil, "auth response missing token"
  end

  if key then
    evict_expired_cache(now)
    AUTH_CACHE[key] = {
      token = token,
      expires_at = now + 300,
    }
  end

  return token
end


local function extract_secret_value(response, path)
  if type(response) ~= "table" then
    return nil, "unexpected response type"
  end

  local value = response[path]
  if value == nil and response[path:sub(2)] then
    value = response[path:sub(2)]
  end

  if value == nil then
    for k, v in pairs(response) do
      if type(k) == "string" and (k == path or k == path:sub(2)) then
        value = v
        break
      end
    end
  end

  if value == nil then
    return nil, "secret not found in response for path " .. path
  end

  if type(value) == "table" then
    if value.value ~= nil then
      value = value.value
    else
      value = cjson.encode(value)
    end
  end

  if type(value) ~= "string" then
    return nil, "secret value is not a string"
  end

  return value
end


local function get(conf, resource, version)
  if version and version ~= 0 then
    return nil, "akeyless vault does not support secret version " .. tostring(version)
  end

  local path, path_err = join_path(conf.path_prefix, resource)
  if not path then
    return nil, path_err
  end

  local token, err, cached_key = authenticate(conf)
  if not token then
    return nil, err
  end

  local res, req_err, status = http_request(conf, "/get-secret-value", {
    token = token,
    names = { path },
  })

  if status == 401 and cached_key then
    -- the cached token was revoked or expired early: log in again, once
    AUTH_CACHE[cached_key] = nil
    token, err = authenticate(conf)
    if not token then
      return nil, err
    end
    res, req_err, status = http_request(conf, "/get-secret-value", {
      token = token,
      names = { path },
    })
  end

  if status == 401 then
    local key = cache_key(conf)
    if key then
      AUTH_CACHE[key] = nil
    end
  end

  if not res then
    return nil, req_err
  end

  local value, value_err = extract_secret_value(res, path)
  if not value then
    return nil, value_err
  end

  if conf.base64_decode then
    local decoded = decode_base64(value)
    if not decoded then
      return nil, "failed to base64-decode secret at " .. path
    end
    value = decoded
  end

  local ttl = conf.ttl
  if ttl == 0 then
    ttl = nil
  end

  return value, nil, ttl
end


return {
  name = "akeyless",
  VERSION = kong_meta.version,
  license_required = true,
  -- Allow per-reference overrides only for caching and decoding options.
  reference_config = {
    ttl = true,
    neg_ttl = true,
    resurrect_ttl = true,
    base64_decode = true,
  },
  get = get,
}
