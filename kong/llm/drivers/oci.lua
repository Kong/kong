local _M = {}

-- imports
local cjson = require("cjson.safe")
local fmt = string.format
local ai_shared = require("kong.llm.drivers.shared")
local openai_driver = require("kong.llm.drivers.openai")
local oci_auth = require("kong.llm.auth.oci")
local socket_url = require "socket.url"
local string_gsub = string.gsub
local ai_plugin_ctx = require("kong.llm.plugin.ctx")
local uuid = require("kong.tools.uuid").uuid
--

-- globals
local DRIVER_NAME = "oci"
--

-- Oracle Cloud Infrastructure (OCI) Generative AI.
--
-- OCI serves a model in one of two ways, and the model says which:
--
--   * its OpenAI-compatible endpoint (/openai/v1/chat/completions), for the
--     OpenAI, Meta, xAI, Google and Mistral models. The request and the
--     response are OpenAI's, so the format is the openai driver's.
--   * its native chat API (/20231130/actions/chat), for the Cohere models
--     (`cohere.*`), which the OpenAI-compatible endpoint does not serve, and
--     for an endpoint of a Dedicated AI Cluster (the model is the endpoint's
--     OCID, `ocid1.generativeaiendpoint...`). The request and the response are
--     translated from and to OpenAI's here, in OCI's GENERIC or COHERE format.
--
-- `model.options.oci.transport` (`openai` or `native`) overrides the choice.
--
-- With route_type `preserve` the request is sent as it is to the operation of
-- the OpenAI-compatible endpoint the client asked for, which is how the
-- Responses API (/openai/v1/responses) is reached.
--
-- What is OCI's own is also who the request is from: either an OCI Generative
-- AI API key, sent as any provider's key (auth.header_name, auth.header_value),
-- or an OCI identity that signs the request (auth.oci_auth_type;
-- kong.llm.auth.oci), in which case the compartment the model is used in is
-- named in a header.

-- the compartment, as the chat completions and as the Responses operation read it
local COMPARTMENT_HEADERS = { "CompartmentId", "opc-compartment-id" }
-- the OCI Generative AI project, which the Responses API needs for some models
local PROJECT_HEADERS = { "OpenAI-Project", "opc-project-id" }

local OPENAI_COMPATIBLE_PATH = "/openai/v1"
local NATIVE_CHAT_PATH = "/20231130/actions/chat"
local DEDICATED_ENDPOINT_PREFIX = "ocid1.generativeaiendpoint"


local function oci_options(model)
  return model.options and model.options.oci or {}
end


local function starts_with(s, prefix)
  return type(s) == "string" and s:sub(1, #prefix) == prefix
end


-- how OCI serves the model: "openai" (its OpenAI-compatible endpoint) or
-- "native" (its own chat API)
local function transport_of(model)
  local transport = oci_options(model).transport
  if transport and transport ~= "auto" then
    return transport
  end

  if starts_with(model.name, "cohere.") or starts_with(model.name, DEDICATED_ENDPOINT_PREFIX) then
    return "native"
  end

  return "openai"
end


-- the format of a native chat request: COHERE for a Cohere model, GENERIC for any other
local function native_format_of(model)
  local api_format = oci_options(model).api_format
  if api_format then
    return string.upper(api_format)
  end

  return starts_with(model.name, "cohere.") and "COHERE" or "GENERIC"
end


-- the full URL of the operation
local function operation_url(conf, model)
  if model.options and model.options.upstream_url then
    return model.options.upstream_url
  end

  local region = oci_options(model).region or oci_auth.ENV.region
  if not region then
    return nil, "no OCI region: set model.options.oci.region or OCI_REGION"
  end

  local base = fmt(ai_shared.upstream_url_format[DRIVER_NAME], region)

  if conf.route_type == "preserve" then
    -- the operation is the one the client asked for (configure_request)
    return base .. OPENAI_COMPATIBLE_PATH
  end

  if transport_of(model) == "native" then
    return base .. NATIVE_CHAT_PATH
  end

  local operation = ai_shared.operation_map[DRIVER_NAME][conf.route_type]
  if not operation then
    return nil, fmt("no operation for %s://%s", DRIVER_NAME, conf.route_type)
  end

  return base .. operation.path
end


-- the operation of the OpenAI-compatible endpoint a request path asks for:
-- /anything/v1/responses and /anything/responses are /openai/v1/responses
local PRESERVED_OPERATIONS = {
  "/v1/(.+)$",
  "/(responses/?.*)$",
  "/(chat/completions)$",
  "/(embeddings)$",
}

local function preserved_path(request_path)
  for _, pattern in ipairs(PRESERVED_OPERATIONS) do
    local operation = request_path:match(pattern)
    if operation then
      return OPENAI_COMPATIBLE_PATH .. "/" .. operation
    end
  end

  return nil, "cannot tell the operation from the request path '" .. request_path ..
              "': set model.options.upstream_path"
end


-- the host as it is sent and signed: with the port when it is not the scheme's own
local function host_header(parsed_url)
  local port = tonumber(parsed_url.port)
  if not port or (parsed_url.scheme == "https" and port == 443) or (parsed_url.scheme == "http" and port == 80) then
    return parsed_url.host
  end

  return parsed_url.host .. ":" .. port
end


-- the headers an OCI identity adds to a request: its signature and the compartment
local function signed_headers(identity, model, parsed_url, body)
  local compartment_id = oci_options(model).compartment_id or oci_auth.ENV.compartment_id
  if not compartment_id then
    return nil, "no OCI compartment: set model.options.oci.compartment_id or OCI_COMPARTMENT_ID"
  end

  local path = parsed_url.path
  if parsed_url.query then
    path = path .. "?" .. parsed_url.query
  end

  local headers, err = identity:sign({
    method = "POST",
    path = path,
    host = host_header(parsed_url),
    body = body,
    content_type = "application/json",
  })
  if not headers then
    return nil, "failed to sign OCI request: " .. (err or "NONE")
  end

  for _, name in ipairs(COMPARTMENT_HEADERS) do
    headers[name] = compartment_id
  end

  local project_id = oci_options(model).project_id
  if project_id then
    for _, name in ipairs(PROJECT_HEADERS) do
      headers[name] = project_id
    end
  end

  return headers
end


--
-- OCI's native chat API: the request and the response, from and to OpenAI's
--

local GENERIC_ROLES = {
  system = "SYSTEM",
  developer = "SYSTEM",
  user = "USER",
  assistant = "ASSISTANT",
  tool = "TOOL",
}

local TOOL_CHOICES = {
  auto = { type = "AUTO" },
  none = { type = "NONE" },
  required = { type = "REQUIRED" },
}

-- the types of a Cohere tool's parameters, from JSON Schema's
local COHERE_TYPES = {
  string = "str",
  integer = "int",
  number = "float",
  boolean = "bool",
  array = "list",
  object = "dict",
}

local COHERE_DEFAULT_MAX_TOKENS = 4000

local COHERE_FINISH_REASONS = {
  COMPLETE = "stop",
  MAX_TOKENS = "length",
  ERROR = "error",
  ERROR_TOXIC = "content_filter",
  ERROR_LIMIT = "length",
  USER_CANCEL = "stop",
}


-- the text of an OpenAI message's content, which is a string or a list of parts
local function text_of(content)
  if type(content) == "string" then
    return content
  end

  if type(content) ~= "table" then
    return ""
  end

  local texts = {}
  for _, part in ipairs(content) do
    if type(part) == "table" and part.type == "text" and part.text then
      texts[#texts + 1] = part.text
    end
  end

  return table.concat(texts, "\n")
end


local function to_generic_content(content)
  if type(content) == "string" then
    return { { type = "TEXT", text = content } }
  end

  if type(content) ~= "table" then
    return nil
  end

  local parts = {}
  for _, part in ipairs(content) do
    if type(part) == "table" then
      if part.type == "text" then
        parts[#parts + 1] = { type = "TEXT", text = part.text }

      elseif part.type == "image_url" and part.image_url then
        local url = type(part.image_url) == "table" and part.image_url.url or part.image_url
        parts[#parts + 1] = { type = "IMAGE", imageUrl = { url = url } }
      end
    end
  end

  return #parts > 0 and parts or nil
end


local function to_generic_chat(request_table)
  local messages = {}
  for _, message in ipairs(request_table.messages or {}) do
    local out = {
      role = GENERIC_ROLES[message.role] or string.upper(message.role or "user"),
      content = to_generic_content(message.content),
    }

    if message.role == "assistant" and type(message.tool_calls) == "table" then
      out.toolCalls = {}
      for i, tool_call in ipairs(message.tool_calls) do
        local fn = tool_call["function"] or {}
        out.toolCalls[i] = {
          id = tool_call.id,
          type = "FUNCTION",
          name = fn.name,
          arguments = fn.arguments,
        }
      end
    end

    if message.role == "tool" then
      out.toolCallId = message.tool_call_id
    end

    messages[#messages + 1] = out
  end

  local chat = {
    apiFormat = "GENERIC",
    messages = messages,
    maxTokens = request_table.max_tokens or request_table.max_completion_tokens,
    temperature = request_table.temperature,
    topP = request_table.top_p,
    topK = request_table.top_k,
    frequencyPenalty = request_table.frequency_penalty,
    presencePenalty = request_table.presence_penalty,
    seed = request_table.seed,
  }

  if request_table.stop then
    chat.stop = type(request_table.stop) == "table" and request_table.stop or { request_table.stop }
  end

  if request_table.stream then
    chat.isStream = true
    chat.streamOptions = { isIncludeUsage = true }
  end

  if type(request_table.tools) == "table" and #request_table.tools > 0 then
    chat.tools = {}
    for i, tool in ipairs(request_table.tools) do
      local fn = tool["function"] or {}
      chat.tools[i] = {
        type = "FUNCTION",
        name = fn.name,
        description = fn.description,
        parameters = fn.parameters,
      }
    end

    local tool_choice = request_table.tool_choice
    if type(tool_choice) == "string" then
      chat.toolChoice = TOOL_CHOICES[tool_choice]

    elseif type(tool_choice) == "table" and tool_choice["function"] then
      chat.toolChoice = { type = "FUNCTION", name = tool_choice["function"].name }
    end
  end

  return chat
end


local function to_cohere_tool_call(tool_call)
  local fn = tool_call["function"] or {}
  local parameters = fn.arguments
  if type(parameters) == "string" then
    parameters = cjson.decode(parameters)
  end

  return {
    name = fn.name,
    parameters = type(parameters) == "table" and parameters or {},
  }
end


local function to_cohere_chat(request_table)
  local messages = request_table.messages or {}

  -- a tool's answer names its call by id: Cohere's names it by what was called
  local calls = {}
  for _, message in ipairs(messages) do
    if message.role == "assistant" and type(message.tool_calls) == "table" then
      for _, tool_call in ipairs(message.tool_calls) do
        if tool_call.id then
          calls[tool_call.id] = to_cohere_tool_call(tool_call)
        end
      end
    end
  end

  local function tool_result(message)
    return {
      call = calls[message.tool_call_id] or { name = "", parameters = {} },
      outputs = { { output = text_of(message.content) } },
    }
  end

  -- When the conversation ends with the answers of tools, they are the
  -- request's tool results and there is no message: what is before them is the
  -- history. Otherwise the message is the last thing the user said.
  local last_user, tool_results
  local history_end = #messages
  if #messages > 0 and messages[#messages].role == "tool" then
    tool_results = {}
    while history_end > 0 and messages[history_end].role == "tool" do
      table.insert(tool_results, 1, tool_result(messages[history_end]))
      history_end = history_end - 1
    end

  else
    for i = #messages, 1, -1 do
      if messages[i].role == "user" then
        last_user = i
        break
      end
    end
  end

  local history, preamble = {}, {}
  for i = 1, history_end do
    local message = messages[i]
    local text = text_of(message.content)
    -- the message itself is not in the history
    local role = i ~= last_user and message.role or nil

    if role == "system" or role == "developer" then
      preamble[#preamble + 1] = text

    elseif role == "user" then
      history[#history + 1] = { role = "USER", message = text }

    elseif role == "assistant" then
      local entry = { role = "CHATBOT", message = text }
      if type(message.tool_calls) == "table" and #message.tool_calls > 0 then
        entry.toolCalls = {}
        for j, tool_call in ipairs(message.tool_calls) do
          entry.toolCalls[j] = to_cohere_tool_call(tool_call)
        end
      end
      history[#history + 1] = entry

    elseif role == "tool" then
      -- the answers to the calls of one turn are one entry of the history
      local last = history[#history]
      if last and last.role == "TOOL" then
        last.toolResults[#last.toolResults + 1] = tool_result(message)
      else
        history[#history + 1] = { role = "TOOL", toolResults = { tool_result(message) } }
      end
    end
  end

  local chat = {
    apiFormat = "COHERE",
    message = last_user and text_of(messages[last_user].content) or "",
    -- OCI's own default for a Cohere model is a few tokens: an answer is cut short
    maxTokens = request_table.max_tokens or request_table.max_completion_tokens or COHERE_DEFAULT_MAX_TOKENS,
    temperature = request_table.temperature,
    topP = request_table.top_p,
    topK = request_table.top_k,
    frequencyPenalty = request_table.frequency_penalty,
    presencePenalty = request_table.presence_penalty,
    seed = request_table.seed,
  }

  if #history > 0 then
    chat.chatHistory = history
  end

  if tool_results then
    chat.toolResults = tool_results
  end

  if #preamble > 0 then
    chat.preambleOverride = table.concat(preamble, "\n")
  end

  if request_table.stop then
    chat.stopSequences = type(request_table.stop) == "table" and request_table.stop or { request_table.stop }
  end

  if request_table.stream then
    chat.isStream = true
  end

  if type(request_table.tools) == "table" and #request_table.tools > 0 then
    chat.tools = {}
    for i, tool in ipairs(request_table.tools) do
      local fn = tool["function"] or {}
      local schema = type(fn.parameters) == "table" and fn.parameters or {}

      local required = {}
      for _, name in ipairs(type(schema.required) == "table" and schema.required or {}) do
        required[name] = true
      end

      local definitions = {}
      for name, property in pairs(type(schema.properties) == "table" and schema.properties or {}) do
        definitions[name] = {
          type = COHERE_TYPES[property.type] or "str",
          description = property.description,
          isRequired = required[name] or false,
        }
      end

      chat.tools[i] = {
        name = fn.name,
        description = fn.description or fn.name,
        parameterDefinitions = definitions,
      }
    end
  end

  return chat
end


local function to_native_chat(request_table, model_info)
  local compartment_id = oci_options(model_info).compartment_id or oci_auth.ENV.compartment_id
  if not compartment_id then
    return nil, nil, "no OCI compartment: set model.options.oci.compartment_id or OCI_COMPARTMENT_ID"
  end

  local model = model_info.name or request_table.model
  if not model then
    return nil, nil, "no model: set model.name"
  end

  local serving_mode
  if starts_with(model, DEDICATED_ENDPOINT_PREFIX) then
    serving_mode = { servingType = "DEDICATED", endpointId = model }
  else
    serving_mode = { servingType = "ON_DEMAND", modelId = model }
  end

  local chat
  if native_format_of(model_info) == "COHERE" then
    chat = to_cohere_chat(request_table)
  else
    chat = to_generic_chat(request_table)
  end

  return {
    compartmentId = compartment_id,
    servingMode = serving_mode,
    chatRequest = chat,
  }, "application/json", nil
end


local function openai_usage(usage)
  if type(usage) ~= "table" then
    return nil
  end

  return {
    prompt_tokens = usage.promptTokens,
    completion_tokens = usage.completionTokens,
    total_tokens = usage.totalTokens,
  }
end


local function from_generic_tool_calls(tool_calls)
  local out = {}
  for i, tool_call in ipairs(tool_calls) do
    out[i] = {
      id = tool_call.id,
      type = "function",
      ["function"] = {
        name = tool_call.name,
        arguments = tool_call.arguments,
      },
    }
  end

  return out
end


local function from_cohere_tool_calls(tool_calls)
  local out = {}
  for i, tool_call in ipairs(tool_calls) do
    out[i] = {
      id = "call_" .. uuid(),
      type = "function",
      ["function"] = {
        name = tool_call.name,
        arguments = cjson.encode(tool_call.parameters or {}),
      },
    }
  end

  return out
end


local function cohere_finish_reason(chat)
  if type(chat.toolCalls) == "table" and #chat.toolCalls > 0 then
    return "tool_calls"
  end

  return COHERE_FINISH_REASONS[chat.finishReason] or "stop"
end


local function generic_text(message)
  local texts = {}
  for _, part in ipairs(type(message.content) == "table" and message.content or {}) do
    if part.text then
      texts[#texts + 1] = part.text
    end
  end

  return table.concat(texts)
end


local function from_native_chat(response, model_info)
  local err
  if type(response) == "string" then
    response, err = cjson.decode(response)
  end

  if err or type(response) ~= "table" then
    return nil, "failed to decode response from OCI"
  end

  local chat = response.chatResponse
  if type(chat) ~= "table" then
    return nil, "no chat response received from OCI: " .. tostring(response.message or "unexpected response")
  end

  local out = {
    id = "chatcmpl-" .. uuid(),
    object = "chat.completion",
    created = ngx.time(),
    model = response.modelId or model_info.name,
    choices = {},
    usage = openai_usage(chat.usage),
  }

  if chat.apiFormat == "COHERE" then
    local message = { role = "assistant", content = chat.text }
    if type(chat.toolCalls) == "table" and #chat.toolCalls > 0 then
      message.tool_calls = from_cohere_tool_calls(chat.toolCalls)
    end

    out.choices[1] = { index = 0, message = message, finish_reason = cohere_finish_reason(chat) }

  else
    for i, choice in ipairs(type(chat.choices) == "table" and chat.choices or {}) do
      local from = type(choice.message) == "table" and choice.message or {}
      local message = { role = "assistant" }

      local text = generic_text(from)
      if text ~= "" then
        message.content = text
      end

      if type(from.toolCalls) == "table" and #from.toolCalls > 0 then
        message.tool_calls = from_generic_tool_calls(from.toolCalls)
      end

      out.choices[i] = { index = choice.index or (i - 1), message = message, finish_reason = choice.finishReason }
    end

    if #out.choices == 0 then
      return nil, "no choices received from OCI"
    end
  end

  return cjson.encode(out)
end


-- what is kept from one event of a stream to the next
local function stream_state()
  local state = ngx.ctx.ai_oci_stream
  if not state then
    state = { id = "chatcmpl-" .. uuid(), created = ngx.time(), tool_index = -1 }
    ngx.ctx.ai_oci_stream = state
  end

  return state
end


local function stream_chunk(state, model_info, delta, finish_reason)
  return cjson.encode({
    id = state.id,
    object = "chat.completion.chunk",
    created = state.created,
    model = model_info.name,
    choices = {
      { index = 0, delta = delta, finish_reason = finish_reason },
    },
  })
end


local function from_native_stream_event(event_t, model_info)
  -- discard empty frames, it should either be a random new line, or comment
  if (not event_t.data) or (#event_t.data < 1) then
    return
  end

  if event_t.data == ai_shared._CONST.SSE_TERMINATOR then
    return ai_shared._CONST.SSE_TERMINATOR, nil, nil
  end

  local event, err = cjson.decode(event_t.data)
  if err or type(event) ~= "table" then
    ngx.log(ngx.WARN, "failed to decode stream event frame from oci: ", err)
    return nil, "failed to decode stream event frame from oci", nil
  end

  local state = stream_state()

  if event.apiFormat == "COHERE" then
    -- the last event repeats the whole text, and so does the one with the tool calls
    if event.finishReason then
      return stream_chunk(state, model_info, {}, cohere_finish_reason(event)), nil, {
        prompt_tokens = type(event.usage) == "table" and event.usage.promptTokens or nil,
        completion_tokens = type(event.usage) == "table" and event.usage.completionTokens or nil,
      }
    end

    if type(event.toolCalls) == "table" and #event.toolCalls > 0 then
      local tool_calls = from_cohere_tool_calls(event.toolCalls)
      for i, tool_call in ipairs(tool_calls) do
        tool_call.index = i - 1
      end

      return stream_chunk(state, model_info, { role = "assistant", tool_calls = tool_calls }), nil, nil
    end

    return stream_chunk(state, model_info, { role = "assistant", content = event.text or "" }), nil, nil
  end

  -- GENERIC: the tokens the request used are an event of their own, which is
  -- not one of OpenAI's: it is counted and not sent
  if type(event.usage) == "table" then
    return nil, nil, {
      prompt_tokens = event.usage.promptTokens,
      completion_tokens = event.usage.completionTokens,
    }
  end

  local message = type(event.message) == "table" and event.message or {}

  if event.finishReason then
    return stream_chunk(state, model_info, {}, event.finishReason), nil, nil
  end

  if type(message.toolCalls) == "table" and #message.toolCalls > 0 then
    local tool_calls = {}
    for i, tool_call in ipairs(message.toolCalls) do
      -- a call is named by one event, and its arguments follow in the next ones
      if tool_call.id or tool_call.name then
        state.tool_index = state.tool_index + 1
      end

      tool_calls[i] = {
        index = state.tool_index < 0 and 0 or state.tool_index,
        id = tool_call.id,
        type = (tool_call.id or tool_call.name) and "function" or nil,
        ["function"] = {
          name = tool_call.name,
          arguments = tool_call.arguments or "",
        },
      }
    end

    return stream_chunk(state, model_info, { role = "assistant", tool_calls = tool_calls }), nil, nil
  end

  return stream_chunk(state, model_info, { role = "assistant", content = generic_text(message) }), nil, nil
end


local native_transformers_to = {
  ["llm/v1/chat"] = to_native_chat,
}

local native_transformers_from = {
  ["llm/v1/chat"] = from_native_chat,
  ["stream/llm/v1/chat"] = from_native_stream_event,
}


function _M.from_format(response_string, model_info, route_type)
  if transport_of(model_info) ~= "native" then
    return openai_driver.from_format(response_string, model_info, route_type)
  end

  ngx.log(ngx.DEBUG, "converting from ", model_info.provider, "://", route_type, " type to kong")

  -- MUST return a string, to set as the response body
  if not native_transformers_from[route_type] then
    return nil, fmt("no transformer available from format %s://%s", model_info.provider, route_type)
  end

  local ok, response_string, err, metadata = pcall(native_transformers_from[route_type], response_string, model_info, route_type)
  if not ok then
    err = response_string
  end
  if err then
    return nil, fmt("transformation failed from type %s://%s: %s",
                    model_info.provider,
                    route_type,
                    err or "unexpected_error"
                  )
  end

  return response_string, nil, metadata
end


function _M.to_format(request_table, model_info, route_type)
  if route_type == "preserve" then
    -- do nothing
    return request_table, nil, nil
  end

  if transport_of(model_info) ~= "native" then
    return openai_driver.to_format(request_table, model_info, route_type)
  end

  ngx.log(ngx.DEBUG, "converting from kong type to ", model_info.provider, "/", route_type)

  if not native_transformers_to[route_type] then
    return nil, nil, fmt("no transformer for %s://%s", model_info.provider, route_type)
  end

  request_table = ai_shared.merge_config_defaults(request_table, model_info.options, model_info.route_type)

  local ok, response_object, content_type, err = pcall(
    native_transformers_to[route_type],
    request_table,
    model_info
  )
  if err or (not ok) then
    return nil, nil, fmt("error transforming to %s://%s: %s", model_info.provider, route_type, err or response_object)
  end

  return response_object, content_type, nil
end


function _M.subrequest(body, conf, http_opts, return_res_table, identity_interface)
  -- use shared/standard subrequest routine
  local body_string, err

  if type(body) == "table" then
    body_string, err = cjson.encode(body)
    if err then
      return nil, nil, "failed to parse body to json: " .. err
    end
  elseif type(body) == "string" then
    body_string = body
  else
    return nil, nil, "body must be table or string"
  end

  local url
  url, err = operation_url(conf, conf.model)
  if not url then
    return nil, nil, err
  end

  local method = "POST"

  local headers = {
    ["Accept"] = "application/json",
    ["Content-Type"] = "application/json",
  }

  local identity = identity_interface and identity_interface.interface
  if identity then
    local signed
    signed, err = signed_headers(identity, conf.model, socket_url.parse(url), body_string)
    if not signed then
      return nil, nil, err
    end

    for k, v in pairs(signed) do
      headers[k] = v
    end

  elseif conf.auth and conf.auth.header_name then
    headers[conf.auth.header_name] = conf.auth.header_value
  end

  local res, err, httpc = ai_shared.http_request(url, body_string, method, headers, http_opts, return_res_table)
  if err then
    return nil, nil, "request to ai service failed: " .. err
  end

  if return_res_table then
    return res, res.status, nil, httpc
  else
    -- At this point, the entire request / response is complete and the connection
    -- will be closed or back on the connection pool.
    local status = res.status
    local body   = res.body

    if status > 299 then
      return body, res.status, "status code " .. status
    end

    return body, res.status, nil
  end
end


function _M.header_filter_hooks(body)
  -- nothing to parse in header_filter phase
end


function _M.post_request(conf)
  if ai_shared.clear_response_headers[DRIVER_NAME] then
    for i, v in ipairs(ai_shared.clear_response_headers[DRIVER_NAME]) do
      kong.response.clear_header(v)
    end
  end
end


function _M.pre_request(conf, body)
  -- OCI compresses a streamed answer for a client that takes compression, and
  -- a compressed stream is not read frame by frame: ask for the answer as it is
  kong.service.request.set_header("Accept-Encoding", "identity")

  return true, nil
end


-- returns err or nil
function _M.configure_request(conf, identity)
  local model = ai_plugin_ctx.get_request_model_table_inuse()
  if not model or type(model) ~= "table" or model.provider ~= DRIVER_NAME then
    return nil, "invalid model parameter"
  end

  local url, err = operation_url(conf, model)
  if not url then
    return nil, err
  end

  local parsed_url = socket_url.parse(url)

  if model.options and model.options.upstream_path then
    -- upstream path override is set (or templated from request params)
    parsed_url.path = model.options.upstream_path
  end

  if conf.route_type == "preserve" and not (model.options and (model.options.upstream_path or model.options.upstream_url)) then
    -- the operation the client asked for, of the OpenAI-compatible endpoint
    parsed_url.path, err = preserved_path(kong.request.get_path())
    if not parsed_url.path then
      return nil, err
    end
  end

  -- if the path is read from a URL capture, ensure that it is valid
  parsed_url.path = string_gsub(parsed_url.path or "/", "^/*", "/")

  kong.service.request.set_path(parsed_url.path)
  -- the query string is part of what an OCI identity signs: send the upstream
  -- URL's own, not the client's
  kong.service.request.set_raw_query(parsed_url.query or "")
  kong.service.request.set_scheme(parsed_url.scheme)
  kong.service.set_target(parsed_url.host, (tonumber(parsed_url.port) or 443))

  if identity then
    -- sign what is sent: the body as the plugin wrote it. A body that was
    -- buffered to a file is read from it: an empty one must not be signed in its place
    local body
    body, err = kong.request.get_raw_body(conf.max_request_body_size)
    if not body then
      return nil, "failed to read the request body to sign: " .. (err or "NONE")
    end

    local signed
    signed, err = signed_headers(identity, model, parsed_url, body)
    if not signed then
      return nil, err
    end

    for k, v in pairs(signed) do
      if k ~= "Content-Length" then  -- the body's length is the proxy's to set, and is what was signed
        kong.service.request.set_header(k, v)
      end
    end

    return true, nil
  end

  -- an OCI Generative AI API key, sent as any provider's key
  local auth_header_name = conf.auth and conf.auth.header_name
  local auth_header_value = conf.auth and conf.auth.header_value

  if auth_header_name and auth_header_value then
    local exist_value = kong.request.get_header(auth_header_name)
    if exist_value == nil or not conf.auth.allow_override then
      kong.service.request.set_header(auth_header_name, auth_header_value)
    end
  end

  return true, nil
end


return _M
