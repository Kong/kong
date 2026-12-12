local helpers = require "spec.helpers"
local cjson = require "cjson"
local pl_file = require "pl.file"

local PLUGIN_NAME = "ai-proxy"
local MOCK_PORT = helpers.get_available_port()

local KEY_FILE = "spec/fixtures/ai-proxy/oci/signing_key.pem"
local COMPARTMENT = "ocid1.compartment.oc1..aaaaexample"
local PROJECT = "ocid1.generativeaiproject.oc1..aaaaexample"
local DEDICATED_ENDPOINT = "ocid1.generativeaiendpoint.oc1.us-chicago-1.aaaaexample"
local KEY_ID = "ocid1.tenancy.oc1..aaaatenancy/ocid1.user.oc1..aaaauser/aa:bb:cc:dd"

for _, strategy in helpers.all_strategies() do
  describe(PLUGIN_NAME .. ": (access) [#" .. strategy .. "]", function()
    local client

    lazy_setup(function()
      local bp = helpers.get_db_utils(strategy == "off" and "postgres" or strategy, nil, { PLUGIN_NAME })

      -- set up oci mock fixtures: OCI Generative AI's OpenAI-compatible endpoint, which
      -- answers a request that carries a Generative AI API key, or one whose OCI request
      -- signature is the test key's over what was received
      local fixtures = {
        http_mock = {},
      }

      fixtures.http_mock.oci = [[
        server {
          server_name oci;
          listen ]]..MOCK_PORT..[[;

          default_type 'application/json';

          location / {
            content_by_lua_block {
              local pl_file = require "pl.file"
              local json = require("cjson.safe")
              local pkey = require("resty.openssl.pkey")
              local digest = require("resty.openssl.digest")

              ngx.req.read_body()
              local raw = ngx.req.get_body_data() or ""
              local headers = ngx.req.get_headers()
              local authorization = headers["authorization"] or ""

              local function signed()
                local key_id, covered, signature = authorization:match(
                  '^Signature version="1",keyId="([^"]+)",algorithm="rsa%-sha256",headers="([^"]+)",signature="([^"]+)"$')
                if key_id ~= "]]..KEY_ID..[[" then
                  return false
                end
                if covered ~= "date (request-target) host content-length content-type x-content-sha256" then
                  return false
                end
                if headers["x-content-sha256"] ~= ngx.encode_base64(digest.new("sha256"):final(raw)) then
                  return false
                end
                if headers["compartmentid"] ~= "]]..COMPARTMENT..[[" then
                  return false
                end

                local signing_string = table.concat({
                  "date: " .. (headers["date"] or ""),
                  "(request-target): post " .. ngx.var.request_uri,
                  "host: " .. (headers["host"] or ""),
                  "content-length: " .. (headers["content-length"] or ""),
                  "content-type: " .. (headers["content-type"] or ""),
                  "x-content-sha256: " .. (headers["x-content-sha256"] or ""),
                }, "\n")

                local key = pkey.new(pl_file.read("]]..KEY_FILE..[["))
                return key:verify(ngx.decode_base64(signature), signing_string, "sha256")
              end

              local uri = ngx.var.uri

              if not (authorization == "Bearer oci-genai-api-key" or signed()) then
                ngx.status = 401
                ngx.print(pl_file.read("spec/fixtures/ai-proxy/openai/llm-v1-chat/responses/unauthorized.json"))

              elseif uri == "/20231130/actions/chat" then
                -- OCI's native chat API: the Cohere models and the endpoints of a Dedicated AI Cluster
                local body = json.decode(raw) or {}
                local serving, chat = body.servingMode or {}, body.chatRequest or {}

                if body.compartmentId ~= "]]..COMPARTMENT..[[" then
                  ngx.status = 400
                  ngx.print('{"code":"400","message":"no compartment"}')

                elseif serving.servingType == "ON_DEMAND" and serving.modelId == "cohere.command-a-03-2025"
                       and chat.apiFormat == "COHERE" and chat.message == "What is 1 + 1?" then
                  ngx.status = 200
                  ngx.print(pl_file.read("spec/fixtures/ai-proxy/oci/llm-v1-chat/responses/good_cohere.json"))

                elseif serving.servingType == "DEDICATED" and serving.endpointId == "]]..DEDICATED_ENDPOINT..[["
                       and chat.apiFormat == "GENERIC" and chat.messages[2].role == "USER"
                       and chat.messages[2].content[1].text == "What is 1 + 1?" then
                  ngx.status = 200
                  ngx.print(pl_file.read("spec/fixtures/ai-proxy/oci/llm-v1-chat/responses/good_generic.json"))

                else
                  ngx.status = 400
                  ngx.print('{"code":"400","message":"not the request that was expected: ' .. ngx.escape_uri(raw) .. '"}')
                end

              elseif uri == "/openai/v1/responses" then
                -- the Responses API reads the compartment in a header of its own
                if headers["opc-compartment-id"] ~= "]]..COMPARTMENT..[[" or headers["openai-project"] ~= "]]..PROJECT..[[" then
                  ngx.status = 400
                  ngx.print('{"code":"400","message":"Compartment ID must be provided."}')
                else
                  ngx.status = 200
                  ngx.print('{"id":"resp_1","object":"response","status":"completed","model":"' ..
                            (json.decode(raw) or {}).model .. '","output":[{"type":"message","role":"assistant",' ..
                            '"content":[{"type":"output_text","text":"The sum of 1 + 1 is 2."}]}]}')
                end

              elseif uri ~= "/openai/v1/chat/completions" then
                ngx.status = 404
                ngx.print('{"code":"404","message":"no such operation"}')

              else
                local body, err = json.decode(raw)

                if err or (body.messages == ngx.null) then
                  ngx.status = 400
                  ngx.print(pl_file.read("spec/fixtures/ai-proxy/openai/llm-v1-chat/responses/bad_request.json"))
                elseif headers["accept-encoding"] ~= "identity" then
                  -- OCI compresses for a client that takes compression, which breaks a stream
                  ngx.status = 400
                  ngx.print('{"error":{"message":"the request asked for a compressed answer"}}')
                else
                  ngx.status = 200
                  ngx.header["X-OCI-Model"] = body.model
                  ngx.print(pl_file.read("spec/fixtures/ai-proxy/openai/llm-v1-chat/responses/good.json"))
                end
              end
            }
          }
        }
      ]]

      local empty_service = assert(bp.services:insert {
        name = "empty_service",
        host = "localhost", --helpers.mock_upstream_host,
        port = 8080, --MOCK_PORT,
        path = "/",
      })

      local upstream_url = "http://"..helpers.mock_upstream_host..":"..MOCK_PORT.."/openai/v1/chat/completions"

      local mock_url = "http://"..helpers.mock_upstream_host..":"..MOCK_PORT

      local function route(path, auth, oci_options, model_name, route_type, url)
        local r = assert(bp.routes:insert {
          service = empty_service,
          protocols = { "http" },
          strip_path = true,
          paths = { path }
        })
        bp.plugins:insert {
          name = PLUGIN_NAME,
          route = { id = r.id },
          config = {
            route_type = route_type or "llm/v1/chat",
            auth = auth,
            model = {
              name = model_name or "meta.llama-3.3-70b-instruct",
              provider = "oci",
              options = {
                max_tokens = 256,
                temperature = 1.0,
                upstream_url = url or upstream_url,
                oci = oci_options,
              },
            },
          },
        }
      end

      local api_key_identity = {
        oci_auth_type = "api_key",
        oci_tenancy_id = "ocid1.tenancy.oc1..aaaatenancy",
        oci_user_id = "ocid1.user.oc1..aaaauser",
        oci_fingerprint = "aa:bb:cc:dd",
        oci_private_key_file = KEY_FILE,
      }

      -- 200 chat good, signed by a user's API signing key read from a file
      route("/oci/llm/v1/chat/signed", api_key_identity, { region = "us-chicago-1", compartment_id = COMPARTMENT })

      -- 200 chat good, signed by a user's API signing key given in the configuration
      route("/oci/llm/v1/chat/signed-inline-key", {
        oci_auth_type = "api_key",
        oci_tenancy_id = "ocid1.tenancy.oc1..aaaatenancy",
        oci_user_id = "ocid1.user.oc1..aaaauser",
        oci_fingerprint = "aa:bb:cc:dd",
        oci_private_key = pl_file.read(KEY_FILE),
      }, { compartment_id = COMPARTMENT })

      -- 200 chat good, with an OCI Generative AI API key
      route("/oci/llm/v1/chat/api-key", {
        header_name = "Authorization",
        header_value = "Bearer oci-genai-api-key",
      })

      -- 401 unauthorized: a signature by another user
      route("/oci/llm/v1/chat/bad-identity", {
        oci_auth_type = "api_key",
        oci_tenancy_id = "ocid1.tenancy.oc1..aaaatenancy",
        oci_user_id = "ocid1.user.oc1..someoneelse",
        oci_fingerprint = "aa:bb:cc:dd",
        oci_private_key_file = KEY_FILE,
      }, { compartment_id = COMPARTMENT })

      -- 401 unauthorized: a wrong API key
      route("/oci/llm/v1/chat/bad-api-key", {
        header_name = "Authorization",
        header_value = "Bearer wrong",
      })

      -- 500: an identity and no compartment to use the model in
      route("/oci/llm/v1/chat/no-compartment", api_key_identity, { region = "us-chicago-1" })

      -- 500: an identity whose key cannot be read
      route("/oci/llm/v1/chat/no-key", {
        oci_auth_type = "api_key",
        oci_tenancy_id = "ocid1.tenancy.oc1..aaaatenancy",
        oci_user_id = "ocid1.user.oc1..aaaauser",
        oci_fingerprint = "aa:bb:cc:dd",
        oci_private_key_file = "/nonexistent/key.pem",
      }, { compartment_id = COMPARTMENT })

      -- 200 chat good, a Cohere model: OCI's native chat API, in its COHERE format
      route("/oci/llm/v1/chat/cohere", api_key_identity, { compartment_id = COMPARTMENT },
            "cohere.command-a-03-2025", nil, mock_url .. "/20231130/actions/chat")

      -- 200 chat good, the endpoint of a Dedicated AI Cluster: OCI's native chat API, in its GENERIC format
      route("/oci/llm/v1/chat/dedicated", api_key_identity, { compartment_id = COMPARTMENT },
            DEDICATED_ENDPOINT, nil, mock_url .. "/20231130/actions/chat")

      -- 200 the Responses API, as the client sent it
      route("/oci/openai/v1/responses", api_key_identity, { compartment_id = COMPARTMENT, project_id = PROJECT },
            "openai.gpt-4.1-mini", "preserve", mock_url .. "/openai/v1/responses")

      -- start kong
      assert(helpers.start_kong({
        -- set the strategy
        database   = strategy,
        -- use the custom test template to create a local mock server
        nginx_conf = "spec/fixtures/custom_nginx.template",
        -- make sure our plugin gets loaded
        plugins = "bundled," .. PLUGIN_NAME,
        -- write & load declarative config, only if 'strategy=off'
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

    local function chat(path, body)
      return client:get(path, {
        headers = {
          ["content-type"] = "application/json",
          ["accept"] = "application/json",
        },
        body = body or pl_file.read("spec/fixtures/ai-proxy/openai/llm-v1-chat/requests/good.json"),
      })
    end

    describe("oci llm/v1/chat", function()
      for _, path in ipairs({ "signed", "signed-inline-key", "api-key" }) do
        it("good request: " .. path, function()
          local r = chat("/oci/llm/v1/chat/" .. path)

          -- validate that the request succeeded, response status 200
          local body = assert.res_status(200 , r)
          local json = cjson.decode(body)

          -- check this is in the 'kong' response format
          assert.equals(json.id, "chatcmpl-8T6YwgvjQVVnGbJ2w8hpOA17SeNy2")
          assert.equals(json.object, "chat.completion")
          assert.equals(r.headers["X-Kong-LLM-Model"], "oci/meta.llama-3.3-70b-instruct")

          -- the model of the plugin is the one OCI was asked for
          assert.equals(r.headers["X-OCI-Model"], "meta.llama-3.3-70b-instruct")

          assert.is_table(json.choices)
          assert.is_table(json.choices[1].message)
          assert.same({
            content = "The sum of 1 + 1 is 2.",
            role = "assistant",
          }, json.choices[1].message)
        end)
      end

      it("the client's query string is not sent: the signature is of the request OCI receives", function()
        local r = chat("/oci/llm/v1/chat/signed?x=1&y=2")
        assert.res_status(200 , r)
      end)

      for _, path in ipairs({ "cohere", "dedicated" }) do
        it("good request by OCI's native chat API: " .. path, function()
          local r = chat("/oci/llm/v1/chat/" .. path)

          local body = assert.res_status(200 , r)
          local json = cjson.decode(body)

          -- the answer is in OpenAI's format
          assert.equals("chat.completion", json.object)
          assert.is_table(json.choices)
          assert.same({
            content = "The sum of 1 + 1 is 2.",
            role = "assistant",
          }, json.choices[1].message)
          assert.equals("stop", json.choices[1].finish_reason)
          assert.same({ prompt_tokens = 25, completion_tokens = 12, total_tokens = 37 }, json.usage)
        end)
      end

      it("the Responses API is reached as the client asked for it (preserve)", function()
        local r = client:post("/oci/openai/v1/responses", {
          headers = {
            ["content-type"] = "application/json",
            ["accept"] = "application/json",
          },
          body = cjson.encode({ model = "openai.gpt-4.1-mini", input = "What is 1 + 1?" }),
        })

        local body = assert.res_status(200 , r)
        local json = cjson.decode(body)

        assert.equals("response", json.object)
        assert.equals("openai.gpt-4.1-mini", json.model)
        assert.equals("The sum of 1 + 1 is 2.", json.output[1].content[1].text)
      end)

      it("a signature by an identity OCI does not know is unauthorized", function()
        local r = chat("/oci/llm/v1/chat/bad-identity")

        local body = assert.res_status(401 , r)
        local json = cjson.decode(body)

        assert.is_truthy(json.error)
        assert.equals(json.error.code, "invalid_api_key")
      end)

      it("a wrong API key is unauthorized", function()
        local r = chat("/oci/llm/v1/chat/bad-api-key")

        local body = assert.res_status(401 , r)
        local json = cjson.decode(body)

        assert.is_truthy(json.error)
        assert.equals(json.error.code, "invalid_api_key")
      end)

      it("bad request", function()
        local r = chat("/oci/llm/v1/chat/signed", pl_file.read("spec/fixtures/ai-proxy/openai/llm-v1-chat/requests/bad_request.json"))

        local body = assert.res_status(400 , r)
        local json = cjson.decode(body)

        assert.equals(json.error.message, "request body doesn't contain valid prompts")
      end)

      it("an identity with no compartment does not proxy", function()
        local r = chat("/oci/llm/v1/chat/no-compartment")
        assert.res_status(500 , r)
      end)

      it("an identity whose key cannot be read does not proxy", function()
        local r = chat("/oci/llm/v1/chat/no-key")
        assert.res_status(500 , r)
      end)
    end)
  end)
end
