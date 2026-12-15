local cjson = require("cjson.safe")

local PLUGIN_NAME = "ai-proxy"

describe(PLUGIN_NAME .. ": usage.cost and streaming response_model (unit)", function()
  local orig_kong
  local orig_ngx
  local serialized

  local ai_plugin_ctx
  local ai_plugin_o11y
  local normalize_json_response
  local normalize_sse_chunk
  local serialize_analytics
  local set_global_ctx

  lazy_setup(function()
    orig_kong = _G.kong
    orig_ngx = _G.ngx

    -- Ensure parse-sse-chunk namespace is registered
    require("kong.llm.plugin.shared-filters.parse-sse-chunk")

    ai_plugin_ctx = require("kong.llm.plugin.ctx")
    ai_plugin_o11y = require("kong.llm.plugin.observability")
    normalize_json_response = require("kong.llm.plugin.shared-filters.normalize-json-response")
    normalize_sse_chunk = require("kong.llm.plugin.shared-filters.normalize-sse-chunk")
    serialize_analytics = require("kong.llm.plugin.shared-filters.serialize-analytics")
    local _, set_fn = ai_plugin_ctx.get_global_accessors("test-usage-cost")
    set_global_ctx = set_fn
  end)

  lazy_teardown(function()
    _G.kong = orig_kong
    _G.ngx = orig_ngx
  end)

  before_each(function()
    serialized = {}

    _G.ngx = {
      ctx = {},
      var = {},
      arg = {},
      DEBUG = 8,
      log = function() end,
      req = {
        get_body_data = function() return nil end,
      },
    }

    _G.kong = {
      ctx = {
        plugin = {},
      },
      response = {
        get_source = function() return "service" end,
        set_header = function() end,
        clear_header = function() end,
      },
      service = {
        response = {
          get_status = function() return 200 end,
        },
      },
      log = {
        debug = function() end,
        info = function() end,
        warn = function() end,
        err = function() end,
        set_serialize_value = function(k, v)
          serialized[k] = v
        end,
      },
    }
  end)

  describe("normalize-json-response", function()
    local function base_conf(options)
      return {
        __plugin_id = "test-plugin-id",
        route_type = "llm/v1/chat",
        llm_format = "openai",
        model = {
          provider = "openai",
          name = "auto",
          options = options or {},
        },
        logging = {
          log_statistics = true,
          log_payloads = false,
        },
      }
    end

    it("uses provider-reported usage.cost when static costs are unset", function()
      local body = cjson.encode({
        id = "chatcmpl-1",
        object = "chat.completion",
        model = "accounts/fireworks/models/deepseek-v3",
        choices = {
          {
            index = 0,
            message = { role = "assistant", content = "hi" },
            finish_reason = "stop",
          },
        },
        usage = {
          prompt_tokens = 100,
          completion_tokens = 50,
          total_tokens = 150,
          cost = 0.00042,
        },
      })

      set_global_ctx("response_body", body)
      local conf = base_conf({})

      assert.is_true(normalize_json_response:run(conf))
      assert.are.equal(0.00042, ai_plugin_o11y.metrics_get("llm_usage_cost"))
      assert.are.equal(100, ai_plugin_o11y.metrics_get("llm_prompt_tokens_count"))
      assert.are.equal(50, ai_plugin_o11y.metrics_get("llm_completion_tokens_count"))

      assert.is_true(serialize_analytics:run(conf))
      assert.are.equal(0.00042, serialized["ai.proxy.usage"].cost)
      assert.are.equal("accounts/fireworks/models/deepseek-v3", serialized["ai.proxy.meta"].response_model)
    end)

    it("prefers provider-reported usage.cost (including 0) over static costs", function()
      local body = cjson.encode({
        id = "chatcmpl-2",
        object = "chat.completion",
        model = "gpt-4o-mini",
        choices = {
          {
            index = 0,
            message = { role = "assistant", content = "cached" },
            finish_reason = "stop",
          },
        },
        usage = {
          prompt_tokens = 1000,
          completion_tokens = 500,
          total_tokens = 1500,
          cost = 0,
        },
      })

      set_global_ctx("response_body", body)
      local conf = base_conf({ input_cost = 10.0, output_cost = 20.0 })

      assert.is_true(normalize_json_response:run(conf))
      assert.are.equal(0, ai_plugin_o11y.metrics_get("llm_usage_cost"))
    end)

    it("falls back to static input_cost/output_cost when usage.cost is invalid", function()
      local body = cjson.encode({
        id = "chatcmpl-3",
        object = "chat.completion",
        model = "gpt-4o-mini",
        choices = {
          {
            index = 0,
            message = { role = "assistant", content = "ok" },
            finish_reason = "stop",
          },
        },
        usage = {
          prompt_tokens = 1000,
          completion_tokens = 500,
          total_tokens = 1500,
          cost = -1,
        },
      })

      set_global_ctx("response_body", body)
      local conf = base_conf({ input_cost = 10.0, output_cost = 20.0 })

      assert.is_true(normalize_json_response:run(conf))
      assert.are.equal(0.02, ai_plugin_o11y.metrics_get("llm_usage_cost"))
    end)
  end)

  describe("normalize-sse-chunk", function()
    local function base_conf(options)
      return {
        __plugin_id = "test-plugin-id",
        route_type = "llm/v1/chat",
        llm_format = "openai",
        model = {
          provider = "openai",
          name = "auto",
          options = options or {},
        },
        logging = {
          log_statistics = true,
          log_payloads = true,
        },
      }
    end

    local function run_chunk(conf, events, finished)
      ai_plugin_ctx.set_namespaced_ctx("parse-sse-chunk", "current_events", events)
      _G.ngx.arg = { "chunk", finished }
      assert.is_true(normalize_sse_chunk:run(conf))
    end

    it("extracts response_model, usage tokens, and usage.cost across SSE chunks", function()
      set_global_ctx("stream_mode", true)
      local conf = base_conf({})

      -- Chunk 1: carries model and content, usage is null
      run_chunk(conf, {
        {
          data = cjson.encode({
            id = "chatcmpl-stream-1",
            object = "chat.completion.chunk",
            model = "accounts/fireworks/models/glm-5p3-flash",
            choices = {
              { index = 0, delta = { role = "assistant", content = "Hello" }, finish_reason = cjson.null },
            },
            usage = cjson.null,
          }),
        },
      }, false)

      -- Chunk 2: final usage chunk (empty choices, carries tokens and cost)
      run_chunk(conf, {
        {
          data = cjson.encode({
            id = "chatcmpl-stream-1",
            object = "chat.completion.chunk",
            model = "accounts/fireworks/models/glm-5p3-flash",
            choices = {},
            usage = {
              prompt_tokens = 25,
              completion_tokens = 10,
              total_tokens = 35,
              cost = 0.000123,
            },
          }),
        },
      }, false)

      -- Chunk 3: [DONE] terminator
      run_chunk(conf, {
        { data = "[DONE]" },
      }, true)

      assert.are.equal(0.000123, ai_plugin_o11y.metrics_get("llm_usage_cost"))
      assert.are.equal(25, ai_plugin_o11y.metrics_get("llm_prompt_tokens_count"))
      assert.are.equal(10, ai_plugin_o11y.metrics_get("llm_completion_tokens_count"))

      assert.is_true(serialize_analytics:run(conf))
      assert.are.equal("accounts/fireworks/models/glm-5p3-flash", serialized["ai.proxy.meta"].response_model)
      assert.are.equal(0.000123, serialized["ai.proxy.usage"].cost)
      assert.are.equal(25, serialized["ai.proxy.usage"].prompt_tokens)
      assert.are.equal(10, serialized["ai.proxy.usage"].completion_tokens)
      assert.are.equal(35, serialized["ai.proxy.usage"].total_tokens)
    end)

    it("falls back to static input_cost/output_cost when SSE usage.cost is absent", function()
      set_global_ctx("stream_mode", true)
      local conf = base_conf({ input_cost = 10.0, output_cost = 10.0 })

      run_chunk(conf, {
        {
          data = cjson.encode({
            id = "chatcmpl-stream-2",
            object = "chat.completion.chunk",
            model = "gpt-4-0613",
            choices = {
              { index = 0, delta = { content = "Hello world" }, finish_reason = "stop" },
            },
            usage = {
              prompt_tokens = 20,
              completion_tokens = 10,
              total_tokens = 30,
            },
          }),
        },
        { data = "[DONE]" },
      }, true)

      assert.are.equal(0.0003, ai_plugin_o11y.metrics_get("llm_usage_cost"))

      assert.is_true(serialize_analytics:run(conf))
      assert.are.equal("gpt-4-0613", serialized["ai.proxy.meta"].response_model)
      assert.are.equal(0.0003, serialized["ai.proxy.usage"].cost)
    end)
  end)
end)
