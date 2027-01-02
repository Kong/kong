local cjson = require "cjson"

local COMPARTMENT = "ocid1.compartment.oc1..aaaaexample"
local DEDICATED_ENDPOINT = "ocid1.generativeaiendpoint.oc1.us-chicago-1.aaaaexample"

local TOOLS = {
  {
    type = "function",
    ["function"] = {
      name = "get_weather",
      description = "Get the weather of a city",
      parameters = {
        type = "object",
        properties = {
          city = { type = "string", description = "the city" },
          days = { type = "integer" },
        },
        required = { "city" },
      },
    },
  },
}

local function model(name, oci_options)
  oci_options = oci_options or {}
  oci_options.compartment_id = oci_options.compartment_id or COMPARTMENT

  return {
    provider = "oci",
    name = name,
    options = { oci = oci_options },
  }
end

describe("kong.llm.drivers.oci, OCI's native chat API", function()
  local driver

  lazy_setup(function()
    _G.kong = _G.kong or {}
    driver = require "kong.llm.drivers.oci"
  end)

  before_each(function()
    ngx.ctx.ai_oci_stream = nil
  end)

  describe("to_format()", function()
    it("leaves a model of the OpenAI-compatible endpoint in OpenAI's format", function()
      local body = assert(driver.to_format({
        messages = { { role = "user", content = "hi" } },
      }, model("meta.llama-3.3-70b-instruct"), "llm/v1/chat"))

      assert.equal("meta.llama-3.3-70b-instruct", body.model)
      assert.same({ { role = "user", content = "hi" } }, body.messages)
      assert.is_nil(body.chatRequest)
    end)

    it("sends the endpoint of a Dedicated AI Cluster a GENERIC chat request", function()
      local body, content_type = assert(driver.to_format({
        messages = {
          { role = "system", content = "Be brief." },
          { role = "user", content = {
            { type = "text", text = "What is in the picture?" },
            { type = "image_url", image_url = { url = "data:image/png;base64,AAAA" } },
          } },
          { role = "assistant", tool_calls = {
            { id = "call_1", type = "function", ["function"] = { name = "get_weather", arguments = '{"city":"Paris"}' } },
          } },
          { role = "tool", tool_call_id = "call_1", content = "rain" },
        },
        max_tokens = 100,
        temperature = 0.5,
        top_p = 0.9,
        stop = "END",
        stream = true,
        tools = TOOLS,
        tool_choice = "required",
      }, model(DEDICATED_ENDPOINT), "llm/v1/chat"))

      assert.equal("application/json", content_type)
      assert.equal(COMPARTMENT, body.compartmentId)
      assert.same({ servingType = "DEDICATED", endpointId = DEDICATED_ENDPOINT }, body.servingMode)

      local chat = body.chatRequest
      assert.equal("GENERIC", chat.apiFormat)
      assert.same({
        { role = "SYSTEM", content = { { type = "TEXT", text = "Be brief." } } },
        { role = "USER", content = {
          { type = "TEXT", text = "What is in the picture?" },
          { type = "IMAGE", imageUrl = { url = "data:image/png;base64,AAAA" } },
        } },
        { role = "ASSISTANT", toolCalls = {
          { id = "call_1", type = "FUNCTION", name = "get_weather", arguments = '{"city":"Paris"}' },
        } },
        { role = "TOOL", toolCallId = "call_1", content = { { type = "TEXT", text = "rain" } } },
      }, chat.messages)

      assert.equal(100, chat.maxTokens)
      assert.equal(0.5, chat.temperature)
      assert.equal(0.9, chat.topP)
      assert.same({ "END" }, chat.stop)
      assert.is_true(chat.isStream)
      assert.same({ isIncludeUsage = true }, chat.streamOptions)
      assert.same({ type = "REQUIRED" }, chat.toolChoice)
      assert.same({
        type = "FUNCTION",
        name = "get_weather",
        description = "Get the weather of a city",
        parameters = TOOLS[1]["function"].parameters,
      }, chat.tools[1])
    end)

    it("sends a Cohere model a COHERE chat request: the message, the history before it and the preamble", function()
      local body = assert(driver.to_format({
        messages = {
          { role = "system", content = "Be brief." },
          { role = "user", content = "My name is Ada." },
          { role = "assistant", content = "Hello." },
          { role = "user", content = "What is my name?" },
        },
        tools = TOOLS,
      }, model("cohere.command-a-03-2025"), "llm/v1/chat"))

      assert.same({ servingType = "ON_DEMAND", modelId = "cohere.command-a-03-2025" }, body.servingMode)

      local chat = body.chatRequest
      assert.equal("COHERE", chat.apiFormat)
      assert.equal("What is my name?", chat.message)
      assert.equal("Be brief.", chat.preambleOverride)
      assert.same({
        { role = "USER", message = "My name is Ada." },
        { role = "CHATBOT", message = "Hello." },
      }, chat.chatHistory)

      -- OCI's own default would cut the answer short
      assert.equal(4000, chat.maxTokens)

      assert.same({
        name = "get_weather",
        description = "Get the weather of a city",
        parameterDefinitions = {
          city = { type = "str", description = "the city", isRequired = true },
          days = { type = "int", isRequired = false },
        },
      }, chat.tools[1])
    end)

    it("sends a Cohere model the answers of tools as the request's tool results, with no message", function()
      local body = assert(driver.to_format({
        messages = {
          { role = "user", content = "What is the weather in Paris?" },
          { role = "assistant", content = "", tool_calls = {
            { id = "call_1", type = "function", ["function"] = { name = "get_weather", arguments = '{"city":"Paris"}' } },
          } },
          { role = "tool", tool_call_id = "call_1", content = "rain" },
        },
      }, model("cohere.command-a-03-2025"), "llm/v1/chat"))

      local chat = body.chatRequest
      assert.equal("", chat.message)
      assert.same({
        { role = "USER", message = "What is the weather in Paris?" },
        { role = "CHATBOT", message = "", toolCalls = { { name = "get_weather", parameters = { city = "Paris" } } } },
      }, chat.chatHistory)
      assert.same({
        { call = { name = "get_weather", parameters = { city = "Paris" } }, outputs = { { output = "rain" } } },
      }, chat.toolResults)
    end)

    it("takes the transport and the format that are configured over what the model's name tells", function()
      local body = assert(driver.to_format({
        messages = { { role = "user", content = "hi" } },
      }, model("meta.llama-3.3-70b-instruct", { transport = "native" }), "llm/v1/chat"))
      assert.equal("GENERIC", body.chatRequest.apiFormat)
      assert.same({ servingType = "ON_DEMAND", modelId = "meta.llama-3.3-70b-instruct" }, body.servingMode)

      body = assert(driver.to_format({
        messages = { { role = "user", content = "hi" } },
      }, model(DEDICATED_ENDPOINT, { api_format = "cohere" }), "llm/v1/chat"))
      assert.equal("COHERE", body.chatRequest.apiFormat)
      assert.same({ servingType = "DEDICATED", endpointId = DEDICATED_ENDPOINT }, body.servingMode)
    end)

    it("needs a compartment", function()
      local m = model("cohere.command-a-03-2025")
      m.options.oci.compartment_id = nil

      local body, _, err = driver.to_format({ messages = { { role = "user", content = "hi" } } }, m, "llm/v1/chat")
      assert.is_nil(body)
      assert.matches("no OCI compartment", err, nil, true)
    end)

    it("does not touch a preserved request", function()
      local request = { model = "openai.gpt-4.1-mini", input = "hi" }
      assert.equal(request, driver.to_format(request, model("openai.gpt-4.1-mini"), "preserve"))
    end)
  end)

  describe("from_format()", function()
    it("turns a GENERIC answer into OpenAI's", function()
      local out = cjson.decode((assert(driver.from_format(cjson.encode({
        modelId = "meta.llama-3.3-70b-instruct",
        chatResponse = {
          apiFormat = "GENERIC",
          choices = { {
            index = 0,
            message = { role = "ASSISTANT", content = { { type = "TEXT", text = "Ok." } } },
            finishReason = "stop",
          } },
          usage = { completionTokens = 3, promptTokens = 38, totalTokens = 41 },
        },
      }), model("meta.llama-3.3-70b-instruct", { transport = "native" }), "llm/v1/chat"))))

      assert.equal("chat.completion", out.object)
      assert.equal("meta.llama-3.3-70b-instruct", out.model)
      assert.same({ index = 0, message = { role = "assistant", content = "Ok." }, finish_reason = "stop" }, out.choices[1])
      assert.same({ prompt_tokens = 38, completion_tokens = 3, total_tokens = 41 }, out.usage)
    end)

    it("turns the tool calls of a GENERIC answer into OpenAI's", function()
      local out = cjson.decode((assert(driver.from_format(cjson.encode({
        chatResponse = {
          apiFormat = "GENERIC",
          choices = { {
            index = 0,
            message = { role = "ASSISTANT", toolCalls = {
              { type = "FUNCTION", id = "call_1", name = "get_weather", arguments = '{"city": "Paris"}' },
            } },
            finishReason = "tool_calls",
          } },
        },
      }), model(DEDICATED_ENDPOINT), "llm/v1/chat"))))

      assert.equal("tool_calls", out.choices[1].finish_reason)
      assert.same({
        { id = "call_1", type = "function", ["function"] = { name = "get_weather", arguments = '{"city": "Paris"}' } },
      }, out.choices[1].message.tool_calls)
    end)

    it("turns a COHERE answer and its tool calls into OpenAI's", function()
      local out = cjson.decode((assert(driver.from_format(cjson.encode({
        modelId = "cohere.command-a-03-2025",
        chatResponse = {
          apiFormat = "COHERE",
          text = "I will look up the weather in Paris.",
          finishReason = "COMPLETE",
          toolCalls = { { name = "get_weather", parameters = { city = "Paris" } } },
          usage = { completionTokens = 17, promptTokens = 19, totalTokens = 36 },
        },
      }), model("cohere.command-a-03-2025"), "llm/v1/chat"))))

      local choice = out.choices[1]
      assert.equal("tool_calls", choice.finish_reason)
      assert.equal("I will look up the weather in Paris.", choice.message.content)
      assert.equal("function", choice.message.tool_calls[1].type)
      assert.matches("^call_", choice.message.tool_calls[1].id)
      assert.equal("get_weather", choice.message.tool_calls[1]["function"].name)
      assert.same({ city = "Paris" }, cjson.decode(choice.message.tool_calls[1]["function"].arguments))
      assert.same({ prompt_tokens = 19, completion_tokens = 17, total_tokens = 36 }, out.usage)
    end)

    it("says so when OCI answers an error", function()
      local out, err = driver.from_format('{"code":"404","message":"Entity with key cohere.x not found"}',
                                          model("cohere.x"), "llm/v1/chat")
      assert.is_nil(out)
      assert.matches("Entity with key cohere.x not found", err, nil, true)
    end)
  end)

  describe("from_format() of a stream", function()
    local function event(m, data)
      local formatted, err, metadata = driver.from_format({ data = cjson.encode(data) }, m, "stream/llm/v1/chat")
      assert.is_nil(err)
      return formatted and cjson.decode(formatted), metadata
    end

    it("turns the events of a GENERIC stream into OpenAI's chunks", function()
      local m = model(DEDICATED_ENDPOINT)

      local first = event(m, { index = 0, message = { role = "ASSISTANT", content = { { type = "TEXT", text = "Ok" } } }, pad = "aaa" })
      assert.equal("chat.completion.chunk", first.object)
      assert.same({ role = "assistant", content = "Ok" }, first.choices[1].delta)

      local last = event(m, { message = { role = "ASSISTANT" }, finishReason = "stop" })
      assert.equal("stop", last.choices[1].finish_reason)
      assert.equal(first.id, last.id)

      -- the tokens are an event of their own: counted, and not sent
      local none, metadata = event(m, { usage = { completionTokens = 3, promptTokens = 38, totalTokens = 41 } })
      assert.is_nil(none)
      assert.same({ prompt_tokens = 38, completion_tokens = 3 }, metadata)
    end)

    it("gives a tool call of a GENERIC stream one index: its name, then its arguments", function()
      local m = model(DEDICATED_ENDPOINT)

      local named = event(m, { index = 0, message = { role = "ASSISTANT", toolCalls = { { type = "FUNCTION", id = "call_1", name = "get_weather" } } } })
      local call = named.choices[1].delta.tool_calls[1]
      assert.equal(0, call.index)
      assert.equal("call_1", call.id)
      assert.equal("get_weather", call["function"].name)

      local arguments = event(m, { index = 0, message = { role = "ASSISTANT", toolCalls = { { type = "FUNCTION", arguments = '{"city": "Paris"}' } } } })
      call = arguments.choices[1].delta.tool_calls[1]
      assert.equal(0, call.index)
      assert.is_nil(call.id)
      assert.equal('{"city": "Paris"}', call["function"].arguments)
    end)

    it("turns the events of a COHERE stream into OpenAI's chunks, without the text its last events repeat", function()
      local m = model("cohere.command-a-03-2025")

      local text = event(m, { apiFormat = "COHERE", text = "I will" })
      assert.same({ role = "assistant", content = "I will" }, text.choices[1].delta)

      local calls = event(m, { apiFormat = "COHERE", text = "I will look.", toolCalls = { { name = "get_weather", parameters = { city = "Paris" } } } })
      assert.is_nil(calls.choices[1].delta.content)
      assert.equal(0, calls.choices[1].delta.tool_calls[1].index)
      assert.equal("get_weather", calls.choices[1].delta.tool_calls[1]["function"].name)

      -- the last event is the last chunk and, as OCI does not send one, OpenAI's terminator
      local formatted, err = driver.from_format({ data = cjson.encode({
        apiFormat = "COHERE", text = "I will look.", finishReason = "COMPLETE",
        toolCalls = { { name = "get_weather", parameters = { city = "Paris" } } },
      }) }, m, "stream/llm/v1/chat")
      assert.is_nil(err)

      local chunk, terminator = formatted:match("^(.-)\n\ndata: (.+)$")
      assert.equal("[DONE]", terminator)

      local last = cjson.decode(chunk)
      assert.equal("tool_calls", last.choices[1].finish_reason)
      assert.is_nil(last.choices[1].delta.content)
    end)

    it("leaves a model of the OpenAI-compatible endpoint to the openai driver", function()
      local formatted = driver.from_format({ data = "[DONE]" }, model("meta.llama-3.3-70b-instruct"), "stream/llm/v1/chat")
      assert.equal("[DONE]", formatted)
    end)
  end)
end)


describe("kong.llm.drivers.oci, OCI's OpenAI-compatible endpoint", function()
  local driver

  lazy_setup(function()
    _G.kong = _G.kong or {}
    driver = require "kong.llm.drivers.oci"
  end)

  local function sent(name, request)
    return assert(driver.to_format(request, model(name), "llm/v1/chat"))
  end

  describe("to_format()", function()
    it("asks an OpenAI model for max_completion_tokens, which is what it takes", function()
      local body = sent("openai.gpt-5", { messages = {}, max_tokens = 64 })

      assert.equal(64, body.max_completion_tokens)
      assert.is_nil(body.max_tokens)
    end)

    it("keeps an OpenAI model's own max_completion_tokens over max_tokens", function()
      local body = sent("openai.gpt-5", { messages = {}, max_tokens = 64, max_completion_tokens = 32 })

      assert.equal(32, body.max_completion_tokens)
      assert.is_nil(body.max_tokens)
    end)

    it("leaves max_tokens for the models that take it", function()
      for _, name in ipairs({ "meta.llama-3.3-70b-instruct", "openai.gpt-oss-120b", "xai.grok-4" }) do
        local body = sent(name, { messages = {}, max_tokens = 64 })

        assert.equal(64, body.max_tokens)
        assert.is_nil(body.max_completion_tokens)
      end
    end)

    it("says the instructions at the top of the user's first message, for a Meta model with tools", function()
      local body = sent("meta.llama-4-scout-17b-16e-instruct", {
        tools = TOOLS,
        messages = {
          { role = "system", content = "Be brief." },
          { role = "developer", content = { { type = "text", text = "Use the tools." } } },
          { role = "user", content = "Say hello." },
          { role = "assistant", content = "Hello." },
        },
      })

      assert.same({
        { role = "user", content = "Be brief.\n\nUse the tools.\n\nSay hello." },
        { role = "assistant", content = "Hello." },
      }, body.messages)
    end)

    it("keeps the parts of the user's first message, the instructions before them", function()
      local body = sent("meta.llama-3.2-90b-vision-instruct", {
        tools = TOOLS,
        messages = {
          { role = "system", content = "Be brief." },
          { role = "user", content = {
            { type = "text", text = "What is this?" },
            { type = "image_url", image_url = { url = "https://example.com/a.png" } },
          } },
        },
      })

      assert.same({
        { role = "user", content = {
          { type = "text", text = "Be brief." },
          { type = "text", text = "What is this?" },
          { type = "image_url", image_url = { url = "https://example.com/a.png" } },
        } },
      }, body.messages)
    end)

    it("makes the instructions the user's first message when none of the user's follows", function()
      local body = sent("meta.llama-3.3-70b-instruct", {
        tools = TOOLS,
        messages = {
          { role = "system", content = "Be brief." },
          { role = "assistant", content = "Hello." },
        },
      })

      assert.same({
        { role = "user", content = "Be brief." },
        { role = "assistant", content = "Hello." },
      }, body.messages)
    end)

    it("sends a Meta model's turn of several tool calls as one turn for each call", function()
      local write = { id = "c1", type = "function", ["function"] = { name = "write", arguments = "{}" } }
      local read = { id = "c2", type = "function", ["function"] = { name = "read", arguments = "{}" } }
      local body = sent("meta.llama-4-scout-17b-16e-instruct", {
        tools = TOOLS,
        messages = {
          { role = "user", content = "Write a file and read another." },
          { role = "assistant", content = "On it.", tool_calls = { write, read } },
          { role = "tool", tool_call_id = "c2", content = "read" },
          { role = "tool", tool_call_id = "c1", content = "written" },
          { role = "assistant", content = "Done." },
        },
      })

      assert.same({
        { role = "user", content = "Write a file and read another." },
        { role = "assistant", content = "On it.", tool_calls = { write } },
        { role = "tool", tool_call_id = "c1", content = "written" },
        { role = "assistant", content = cjson.null, tool_calls = { read } },
        { role = "tool", tool_call_id = "c2", content = "read" },
        { role = "assistant", content = "Done." },
      }, body.messages)
    end)

    it("leaves a turn of one tool call, and any other model's turn of several", function()
      local write = { id = "c1", type = "function", ["function"] = { name = "write", arguments = "{}" } }
      local read = { id = "c2", type = "function", ["function"] = { name = "read", arguments = "{}" } }
      local one = {
        { role = "user", content = "Write a file." },
        { role = "assistant", tool_calls = { write } },
        { role = "tool", tool_call_id = "c1", content = "written" },
      }
      local several = {
        { role = "user", content = "Write a file and read another." },
        { role = "assistant", tool_calls = { write, read } },
        { role = "tool", tool_call_id = "c1", content = "written" },
        { role = "tool", tool_call_id = "c2", content = "read" },
      }

      assert.equal(one, sent("meta.llama-3.3-70b-instruct", { messages = one, tools = TOOLS }).messages)
      assert.equal(several, sent("openai.gpt-5", { messages = several, tools = TOOLS }).messages)
      assert.equal(several, sent("xai.grok-4", { messages = several, tools = TOOLS }).messages)
    end)

    it("leaves the messages without tools, and for any other model with them", function()
      local messages = {
        { role = "system", content = "Be brief." },
        { role = "user", content = "Say hello." },
      }

      assert.same(messages, sent("meta.llama-3.3-70b-instruct", { messages = messages }).messages)
      assert.same(messages, sent("xai.grok-4", { messages = messages, tools = TOOLS }).messages)
      assert.same(messages, sent("openai.gpt-5", { messages = messages, tools = TOOLS }).messages)
    end)

    it("does not touch a request that is sent as it is asked", function()
      local body = assert(driver.to_format({ max_tokens = 64 }, model("openai.gpt-5"), "preserve"))

      assert.equal(64, body.max_tokens)
    end)
  end)
end)

describe("kong.llm.drivers.oci, configure_request() target port", function()
  local driver
  local ai_plugin_ctx = require "kong.llm.plugin.ctx"
  local orig_kong, orig_get_model
  local target

  lazy_setup(function()
    orig_kong = _G.kong
    orig_get_model = ai_plugin_ctx.get_request_model_table_inuse
    driver = require "kong.llm.drivers.oci"
  end)

  lazy_teardown(function()
    _G.kong = orig_kong
    ai_plugin_ctx.get_request_model_table_inuse = orig_get_model
  end)

  local function configure(upstream_url)
    target = nil
    local m = model("meta.llama", {})
    m.options.upstream_url = upstream_url
    m.options.upstream_path = "/v1/chat/completions"
    ai_plugin_ctx.get_request_model_table_inuse = function() return m end
    _G.kong = {
      request = {},
      service = {
        request = {
          set_path = function() end,
          set_raw_query = function() end,
          set_scheme = function() end,
          set_header = function() end,
        },
        set_target = function(host, port) target = { host = host, port = port } end,
      },
    }
    return driver.configure_request({
      route_type = "llm/v1/chat", model = m, auth = {}, max_request_body_size = 8192,
    }, nil)
  end

  it("defaults an http URL to port 80", function()
    assert.is_true(configure("http://oci.example.com/x"))
    assert.same({ host = "oci.example.com", port = 80 }, target)
  end)

  it("defaults an https URL to port 443", function()
    assert.is_true(configure("https://oci.example.com/x"))
    assert.same({ host = "oci.example.com", port = 443 }, target)
  end)

  it("keeps an explicit port", function()
    assert.is_true(configure("http://oci.example.com:8080/x"))
    assert.equal(8080, target.port)
    assert.is_true(configure("https://oci.example.com:8443/x"))
    assert.equal(8443, target.port)
  end)
end)

describe("kong.llm.drivers.shared, OCI identity with auth.allow_override", function()
  local shared = require "kong.llm.drivers.shared"
  local OCI = require "kong.llm.auth.oci"
  local orig_kong, orig_env

  lazy_setup(function()
    orig_kong = _G.kong
    orig_env = OCI.ENV.auth_type
    _G.kong = { plugin = { get_id = function() return "id" end } }
  end)

  lazy_teardown(function()
    OCI.ENV.auth_type = orig_env
    _G.kong = orig_kong
  end)

  local function identity(auth, env_type)
    OCI.ENV.auth_type = env_type
    return shared.cloud_identity_function({}, {
      model = { provider = "oci" }, auth = auth,
    })
  end

  it("rejects an environment identity when allow_override is true", function()
    local r = identity({ allow_override = true }, "api_key")
    assert.is_nil(r.interface)
    assert.equal("an OCI identity only supports auth.allow_override = false", r.error)
  end)

  for _, env_type in ipairs({ "security_token", "oke_workload_identity" }) do
    it("rejects an environment " .. env_type .. " identity when allow_override is true", function()
      local r = identity({ allow_override = true }, env_type)
      assert.is_nil(r.interface)
      assert.equal("an OCI identity only supports auth.allow_override = false", r.error)
    end)
  end

  it("rejects a configured identity when allow_override is true", function()
    local r = identity({ allow_override = true, oci_auth_type = "security_token" })
    assert.is_nil(r.interface)
    assert.matches("allow_override = false", r.error, nil, true)
  end)

  it("keeps the unsigned API-key mode", function()
    assert.is_nil(identity({ allow_override = true }, nil))
  end)
end)
