--[[
  Akeyless vault configuration schema for Kong Gateway.

  Loaded by Kong as kong.vaults.akeyless.schema
  (file: kong/vaults/akeyless/schema.lua under the mounted package path).

  Note: Kong evaluates the `match` keyword with Lua string patterns, not PCRE.
  Security-sensitive format checks therefore use `custom_validator` functions.
]]

local typedefs = require "kong.db.schema.typedefs"


local function has_dot_segment(value)
  for segment in (value .. "/"):gmatch("([^/]*)/") do
    if segment == ".." then
      return true
    end
  end
  return false
end


local function validate_gateway_url(url)
  if type(url) ~= "string" or url:sub(1, 8) ~= "https://" then
    return nil, "must start with https://"
  end

  local authority = url:sub(9):match("^([^/?#]*)")
  if authority == "" or authority:find("@", 1, true) then
    return nil, "must have a host and must not contain userinfo"
  end

  if url:find("[?#]") or url:find("[%c%s]") then
    return nil, "must not contain a query, fragment, whitespace or control characters"
  end

  return true
end


local function validate_path_prefix(prefix)
  if type(prefix) ~= "string" or prefix:sub(1, 1) ~= "/" then
    return nil, "must start with /"
  end

  if has_dot_segment(prefix) then
    return nil, "must not contain .. segments"
  end

  return true
end


local function validate_k8s_token_file(path)
  if type(path) ~= "string" then
    return nil, "must be a string"
  end

  if path:sub(1, 17) ~= "/var/run/secrets/" and path:sub(1, 13) ~= "/run/secrets/" then
    return nil, "must be under /var/run/secrets/ or /run/secrets/"
  end

  if has_dot_segment(path) then
    return nil, "must not contain .. segments"
  end

  return true
end


return {
  name = "akeyless",
  fields = {
    {
      config = {
        type = "record",
        fields = {
          {
            gateway_url = {
              type = "string",
              required = true,
              custom_validator = validate_gateway_url,
              description = "Akeyless API or Gateway HTTPS URL (e.g. https://api.akeyless.io or https://gateway.example.com/api/v2).",
            },
          },
          {
            auth_method = {
              type = "string",
              required = true,
              default = "api_key",
              one_of = { "api_key", "token", "kubernetes", "aws_iam", "azure_ad", "gcp", "universal_identity" },
              description = "Authentication method for the Akeyless API.",
            },
          },
          {
            access_id = {
              type = "string",
              description = "Akeyless Access ID (required for all auth methods except token and universal_identity).",
            },
          },
          {
            access_key = {
              type = "string",
              encrypted = true,
              description = "Akeyless Access Key (api_key auth).",
            },
          },
          {
            token = {
              type = "string",
              encrypted = true,
              description = "Pre-authenticated Akeyless token (token auth). Skips /auth.",
            },
          },
          {
            uid_token = {
              type = "string",
              encrypted = true,
              description = "Universal Identity token (universal_identity auth).",
            },
          },
          {
            k8s_auth_config_name = {
              type = "string",
              description = "Kubernetes auth config name in Akeyless (kubernetes auth).",
            },
          },
          {
            k8s_service_account_token_file = {
              type = "string",
              default = "/var/run/secrets/kubernetes.io/serviceaccount/token",
              custom_validator = validate_k8s_token_file,
              description = "Path to the Kubernetes service account JWT under /var/run/secrets/ or /run/secrets/ (kubernetes auth).",
            },
          },
          {
            gcp_audience = {
              type = "string",
              default = "akeyless.io",
              description = "GCP audience for JWT auth (gcp auth).",
            },
          },
          {
            path_prefix = {
              type = "string",
              custom_validator = validate_path_prefix,
              description = "Optional path prefix prepended to every secret resource (e.g. /kong).",
            },
          },
          {
            timeout = {
              type = "integer",
              default = 10000,
              between = { 1000, 60000 },
              description = "HTTP timeout in milliseconds for Akeyless API calls.",
            },
          },
          {
            ttl = typedefs.ttl {
              default = 0,
              description = "Time-to-live (seconds) for cached secrets. 0 disables rotation.",
            },
          },
          {
            neg_ttl = typedefs.ttl {
              default = 0,
              description = "Time-to-live (seconds) for caching failed secret lookups.",
            },
          },
          {
            resurrect_ttl = typedefs.ttl {
              default = 30,
              description = "Seconds to keep using expired secrets while retrying after vault errors.",
            },
          },
          {
            base64_decode = {
              type = "boolean",
              default = false,
              description = "Decode all secrets in this vault as base64.",
            },
          },
        },
      },
    },
  },
}
