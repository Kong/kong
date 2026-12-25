-- Unit tests for the bundled Akeyless vault schema validators.
-- Kong evaluates `match` with Lua patterns, so the security checks for
-- gateway_url, path_prefix and k8s_service_account_token_file are
-- custom_validator functions. These tests pin that behavior.

local schema = require "kong.vaults.akeyless.schema"


local function config_field(name)
  for _, outer in ipairs(schema.fields) do
    for _, entry in ipairs(outer.config.fields) do
      if entry[name] then
        return entry[name]
      end
    end
  end
  error("no config field named " .. name)
end


local function validator(name)
  local field = config_field(name)
  assert(type(field.custom_validator) == "function",
         name .. " must define a custom_validator")
  return field.custom_validator
end


describe("akeyless vault schema", function()

  it("is named akeyless", function()
    assert(schema.name == "akeyless")
  end)

  describe("gateway_url", function()
    local check = validator("gateway_url")

    it("accepts https URLs with and without a path", function()
      assert(check("https://api.akeyless.io") == true)
      assert(check("https://gateway.example.com/api/v2") == true)
    end)

    it("rejects non-https schemes", function()
      assert(check("http://api.akeyless.io") == nil)
      assert(check("ftp://api.akeyless.io") == nil)
    end)

    it("rejects userinfo, query, fragment and whitespace", function()
      assert(check("https://user:pass@api.akeyless.io") == nil)
      assert(check("https://api.akeyless.io?x=1") == nil)
      assert(check("https://api.akeyless.io#frag") == nil)
      assert(check("https://api.akeyless.io/ x") == nil)
    end)

    it("rejects an empty host", function()
      assert(check("https:///path") == nil)
    end)
  end)

  describe("path_prefix", function()
    local check = validator("path_prefix")

    it("accepts absolute prefixes", function()
      assert(check("/demo") == true)
      assert(check("/kong/prod") == true)
    end)

    it("rejects relative prefixes and traversal", function()
      assert(check("demo") == nil)
      assert(check("/demo/../etc") == nil)
      assert(check("/..") == nil)
    end)
  end)

  describe("k8s_service_account_token_file", function()
    local check = validator("k8s_service_account_token_file")

    it("accepts the default in-cluster token path", function()
      assert(check("/var/run/secrets/kubernetes.io/serviceaccount/token") == true)
    end)

    it("accepts /run/secrets paths", function()
      assert(check("/run/secrets/akeyless/token") == true)
    end)

    it("rejects paths outside the secrets directories", function()
      assert(check("/etc/passwd") == nil)
      assert(check("/var/run/other/token") == nil)
    end)

    it("rejects traversal out of the secrets directory", function()
      assert(check("/var/run/secrets/../../../etc/passwd") == nil)
    end)
  end)

  it("lets references override only caching and decoding fields", function()
    local overridable = require("kong.vaults.akeyless").reference_config
    local expected = { ttl = true, neg_ttl = true, resurrect_ttl = true, base64_decode = true }
    for _, entry in ipairs(schema.fields[1].config.fields) do
      local name = next(entry)
      assert(overridable[name] == expected[name], name)
    end
  end)

  it("defaults auth_method to api_key and the k8s token path", function()
    assert(config_field("auth_method").default == "api_key")
    assert(config_field("k8s_service_account_token_file").default ==
           "/var/run/secrets/kubernetes.io/serviceaccount/token")
  end)

end)
