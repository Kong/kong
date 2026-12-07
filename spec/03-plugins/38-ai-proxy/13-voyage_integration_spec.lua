local helpers = require "spec.helpers"
local cjson = require "cjson"
local kong_version = require("kong.meta").version


local PLUGIN_NAME = "ai-proxy"
local CLIENT_USER_AGENT = "voyage-spec-client/1.0"


for _, strategy in helpers.all_strategies() do
  describe(PLUGIN_NAME .. ": (voyage) [#" .. strategy .. "]", function()
    local client
    local MOCK_PORT

    lazy_setup(function()
      MOCK_PORT = helpers.get_available_port()

      local bp = helpers.get_db_utils(strategy == "off" and "postgres" or strategy, nil, { PLUGIN_NAME })

      -- the mock answers like Voyage does for a body without a `model`: 400,
      -- and echoes the headers it received
      local fixtures = {
        http_mock = {},
      }

      fixtures.http_mock.voyage = [[
        server {
            server_name voyage;
            listen ]]..MOCK_PORT..[[;

            default_type 'application/json';

            location = "/v1/embeddings" {
              content_by_lua_block {
                local json = require("cjson.safe")

                ngx.req.read_body()
                local body = json.decode(ngx.req.get_body_data() or "") or {}
                local headers = ngx.req.get_headers()

                if not body.model then
                  ngx.status = 400
                end

                ngx.print(json.encode({
                  voyage_model = headers["x-voyage-model"],
                  voyage_wrapper = headers["x-voyage-wrapper"],
                  user_agent = headers["user-agent"],
                }))
              }
            }
        }
      ]]

      local empty_service = assert(bp.services:insert {
        name = "empty_service",
        host = "localhost",
        port = 8080,
        path = "/",
      })

      local voyage_route = assert(bp.routes:insert {
        service = empty_service,
        protocols = { "http", "https" },
        paths = { "/v1/embeddings" },
      })

      bp.plugins:insert {
        name = PLUGIN_NAME,
        route = { id = voyage_route.id },
        config = {
          route_type = "preserve",
          auth = {
            header_name = "Authorization",
            header_value = "Bearer voyage-key",
          },
          model = {
            provider = "voyage",
            options = {
              upstream_url = "http://" .. helpers.mock_upstream_host .. ":" .. MOCK_PORT,
            },
          },
        },
      }

      assert(helpers.start_kong({
        database   = strategy,
        nginx_conf = "spec/fixtures/custom_nginx.template",
        plugins = "bundled," .. PLUGIN_NAME,
        declarative_config = strategy == "off" and helpers.make_yaml_file() or nil,
      }, nil, nil, fixtures))
    end)

    lazy_teardown(function()
      helpers.stop_kong()
    end)

    before_each(function()
      client = helpers.proxy_client()
    end)

    after_each(function()
      if client then client:close() end
    end)

    local function embeddings(body, extra_headers)
      local headers = {
        ["content-type"] = "application/json",
        ["accept"] = "application/json",
        ["user-agent"] = CLIENT_USER_AGENT,
      }
      for k, v in pairs(extra_headers or {}) do
        headers[k] = v
      end

      return client:post("/v1/embeddings", {
        headers = headers,
        body = cjson.encode(body),
      })
    end

    it("sends the model of the body and the gateway as wrapper", function()
      local r = embeddings({ model = "voyage-4-lite", input = { "hello" } })
      local json = cjson.decode(assert.res_status(200, r))

      assert.equals("voyage-4-lite", json.voyage_model)
      assert.equals("kong/" .. kong_version, json.voyage_wrapper)
    end)

    it("keeps the client User-Agent", function()
      local r = embeddings({ model = "voyage-4-lite", input = { "hello" } })
      local json = cjson.decode(assert.res_status(200, r))

      assert.equals(CLIENT_USER_AGENT, json.user_agent)
      assert.is_nil(json.user_agent:find("voyageai-", 1, true))
    end)

    it("never trusts a client supplied X-Voyage-Model", function()
      local r = embeddings({ model = "voyage-4-lite", input = { "hello" } }, {
        ["x-voyage-model"] = "voyage-4-large",
      })
      local json = cjson.decode(assert.res_status(200, r))

      assert.equals("voyage-4-lite", json.voyage_model)
    end)

    it("does not forward a client supplied X-Voyage-Model when the body has no model", function()
      local r = embeddings({ input = { "hello" } }, {
        ["x-voyage-model"] = "voyage-4-large",
      })
      local json = cjson.decode(assert.res_status(400, r))

      assert.is_nil(json.voyage_model)
    end)

    it("appends the gateway to the wrappers sent by the client", function()
      local r = embeddings({ model = "voyage-4-lite", input = { "hello" } }, {
        ["x-voyage-wrapper"] = "langchain/1.0",
      })
      local json = cjson.decode(assert.res_status(200, r))

      assert.equals("langchain/1.0|kong/" .. kong_version, json.voyage_wrapper)
    end)
  end)
end
