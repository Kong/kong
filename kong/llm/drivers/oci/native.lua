-- OCI Generative AI's native chat API (/20231130/actions/chat): the request
-- and the response, translated from and to OpenAI's chat completions.
--
-- The API has two formats, and the model says which:
--
--   * GENERIC, for every model but Cohere's: messages with roles and typed
--     content, close to OpenAI's.
--   * COHERE, for the Cohere models: one message, the history before it, a
--     preamble, and tools described by their parameters, not by a JSON Schema.
--
-- The model is served on demand (the request names the model) or by an
-- endpoint of a Dedicated AI Cluster (the request names the endpoint).
--
-- This module only translates: where the request goes and who signs it is the
-- driver's (kong.llm.drivers.oci).

local cjson = require("cjson.safe")
local ai_shared = require("kong.llm.drivers.shared")
local uuid = require("kong.tools.uuid").uuid


local _M = {}


-- what ends an OpenAI stream, as the frame that follows the one it is appended to
local LAST_FRAME_TERMINATOR = "\n\ndata: " .. ai_shared._CONST.SSE_TERMINATOR

local COHERE_MODEL_PREFIX = "cohere."
local DEDICATED_ENDPOINT_PREFIX = "ocid1.generativeaiendpoint"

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


-- OpenAI's `stop` is a string or a list of them: OCI's is a list
local function as_list(value)
  if value == nil then
    return nil
  end

  return type(value) == "table" and value or { value }
end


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

  chat.stop = as_list(request_table.stop)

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

  chat.stopSequences = as_list(request_table.stop)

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


local function starts_with(s, prefix)
  return type(s) == "string" and s:sub(1, #prefix) == prefix
end


--- Whether a model name is a Cohere model's.
function _M.is_cohere_model(name)
  return starts_with(name, COHERE_MODEL_PREFIX)
end


--- Whether a model name is the OCID of an endpoint of a Dedicated AI Cluster.
function _M.is_dedicated_endpoint(name)
  return starts_with(name, DEDICATED_ENDPOINT_PREFIX)
end


--- The format of a model's native chat request: `model.options.oci.api_format`,
-- or else COHERE for a Cohere model and GENERIC for any other.
-- @tparam table model_info the model of the plugin's configuration
-- @treturn string "GENERIC" or "COHERE"
function _M.format_of(model_info)
  local api_format = model_info.options and model_info.options.oci and model_info.options.oci.api_format
  if api_format then
    return string.upper(api_format)
  end

  return _M.is_cohere_model(model_info.name) and "COHERE" or "GENERIC"
end


--- An OpenAI chat completions request, as a native chat request.
-- @tparam table request_table the OpenAI request
-- @tparam table model_info the model of the plugin's configuration
-- @tparam string compartment_id the OCID of the compartment the model is used in
-- @treturn[1] table the native chat request
-- @treturn[2] nil
-- @treturn[2] string what is missing
function _M.to_chat(request_table, model_info, compartment_id)
  local model = model_info.name or request_table.model
  if not model then
    return nil, "no model: set model.name"
  end

  local serving_mode
  if _M.is_dedicated_endpoint(model) then
    serving_mode = { servingType = "DEDICATED", endpointId = model }
  else
    serving_mode = { servingType = "ON_DEMAND", modelId = model }
  end

  local chat
  if _M.format_of(model_info) == "COHERE" then
    chat = to_cohere_chat(request_table)
  else
    chat = to_generic_chat(request_table)
  end

  return {
    compartmentId = compartment_id,
    servingMode = serving_mode,
    chatRequest = chat,
  }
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


--- The answer of a native chat request, as an OpenAI chat completion.
-- @tparam string|table response the body of OCI's answer
-- @tparam table model_info the model of the plugin's configuration
-- @treturn[1] string the chat completion, in JSON
-- @treturn[2] nil
-- @treturn[2] string what is wrong with the answer
function _M.from_chat(response, model_info)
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


-- the tokens a stream's event counts, as the plugin's metadata
local function stream_usage(usage)
  if type(usage) ~= "table" then
    return nil
  end

  return {
    prompt_tokens = usage.promptTokens,
    completion_tokens = usage.completionTokens,
  }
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


--- One event of a native chat stream, as an OpenAI chat completion chunk.
-- @tparam table event_t the event: its `data` is OCI's JSON
-- @tparam table model_info the model of the plugin's configuration
-- @treturn string|nil the chunk, in JSON; nil when the event is not one of OpenAI's
-- @treturn string|nil what is wrong with the event
-- @treturn table|nil the tokens the request used, when the event says so
function _M.from_stream_event(event_t, model_info)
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
      -- A COHERE stream ends with this event, not with a terminator of its
      -- own: OpenAI's follows the last chunk, as a frame of the same event
      local last = stream_chunk(state, model_info, {}, cohere_finish_reason(event))
      return last .. LAST_FRAME_TERMINATOR, nil, stream_usage(event.usage)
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
    return nil, nil, stream_usage(event.usage)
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


return _M
