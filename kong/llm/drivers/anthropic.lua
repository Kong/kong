local _M = {}

-- imports
local cjson = require("cjson.safe")
local fmt = string.format
local ai_shared = require("kong.llm.drivers.shared")
local socket_url = require "socket.url"
local buffer = require("string.buffer")
local string_gsub = string.gsub
local string_find = string.find
local table_concat = table.concat
local ai_plugin_ctx = require("kong.llm.plugin.ctx")
--

-- globals
local DRIVER_NAME = "anthropic"

-- the OpenAI finish_reason of each Anthropic stop_reason that has one
-- https://docs.anthropic.com/en/api/handling-stop-reasons
local _OPENAI_STOP_REASON_MAPPING = {
  end_turn = "stop",
  stop_sequence = "stop",
  max_tokens = "length",
  tool_use = "tool_calls",
}
--


-- a stop_reason that OpenAI has no equivalent for is returned as it is
local function to_finish_reason(stop_reason)
  return _OPENAI_STOP_REASON_MAPPING[stop_reason] or stop_reason
end


local function kong_prompt_to_claude_prompt(prompt)
  return fmt("Human: %s\n\nAssistant:", prompt)
end

local function kong_messages_to_claude_prompt(messages)
  local buf = buffer.new()

  -- We need to flatten the messages into an assistant chat history for Claude
  for _, v in ipairs(messages) do
    if v.role == "assistant" then
      buf:put("Assistant: ")

    elseif v.role == "user" then
      buf:put("Human: ")

    end
    -- 'system' prompts don't have a role, and just start text streaming from the top
    -- https://docs.anthropic.com/claude/docs/how-to-use-system-prompts

    buf:put(v.content)
    buf:put("\n\n")
  end

  -- claude 2.x requests always end with an open prompt,
  -- telling the Assistant you are READY for its answer.
  -- https://docs.anthropic.com/claude/docs/introduction-to-prompt-design
  buf:put("Assistant:")

  return buf:get()
end

local inject_tool_calls = function(tool_calls)
  local tools
  for _, n in ipairs(tool_calls) do
    tools = tools or {}
    table.insert(tools, {
      type = "tool_use",
      id = n.id,
      name = n["function"].name,
      input = cjson.decode(n["function"].arguments)
    })
  end

  return tools
end


-- Anthropic rejects text blocks that are empty or only made of whitespace
local function has_text(str)
  return type(str) == "string" and string_find(str, "%S") ~= nil
end


-- Anthropic takes the system prompt in one top-level "system" field, so
-- the content of all the system messages is merged into a single value.
-- Strings are joined with a newline, which is what Anthropic's own OpenAI
-- compatibility layer does. As soon as one of the messages is a list of
-- content blocks, they are all sent as a list of text blocks instead.
local function to_claude_system(prompts, n_prompts)
  if n_prompts <= 1 then
    return prompts[1]
  end

  local only_strings = true
  for _, prompt in ipairs(prompts) do
    if type(prompt) ~= "string" then
      only_strings = false
      break
    end
  end

  if only_strings then
    return table_concat(prompts, "\n")
  end

  local blocks, n = {}, 0
  for _, prompt in ipairs(prompts) do
    if type(prompt) == "string" then
      n = n + 1
      blocks[n] = { type = "text", text = prompt }

    else
      for _, block in ipairs(prompt) do
        n = n + 1
        blocks[n] = block
      end
    end
  end

  return blocks
end


-- The content of an assistant message that has tool calls: the text that
-- came with them, if any, as text blocks ahead of the tool_use blocks.
local function to_claude_assistant_content(content, tool_calls)
  local blocks, n = {}, 0

  if has_text(content) then
    n = n + 1
    blocks[n] = { type = "text", text = content }

  elseif type(content) == "table" then
    for _, part in ipairs(content) do
      if type(part) == "table" and part.type == "text"
         and has_text(part.text)
      then
        n = n + 1
        blocks[n] = part
      end
    end
  end

  local tools = inject_tool_calls(tool_calls)
  if tools then
    for _, tool in ipairs(tools) do
      n = n + 1
      blocks[n] = tool
    end
  end

  if n == 0 then
    return nil
  end

  return blocks
end


-- reuse the messages structure of prompt
-- extract messages and system from kong request
local function kong_messages_to_claude_messages(messages)
  local msgs, n = {}, 1
  local system_prompts, n_system_prompts = {}, 0

  for _, v in ipairs(messages) do
    if v.role ~= "assistant" and v.role ~= "user" and v.role ~= "tool" then
      -- a system message without any text has nothing to add to the prompt
      local content = v.content
      if has_text(content)
         or (type(content) == "table" and content[1] ~= nil)
      then
        n_system_prompts = n_system_prompts + 1
        system_prompts[n_system_prompts] = content
      end

    else
      if v.role == "assistant" and v.tool_calls then
        msgs[n] = {
          role = v.role,
          content = to_claude_assistant_content(v.content, v.tool_calls),
        }
      elseif v.role == "tool" then
        msgs[n] = {
          role = "user",
          content = {{
            type = "tool_result",
            tool_use_id = v.tool_call_id,
            content = v.content
          }},
        }
      else
        msgs[n] = v
      end
      n = n + 1
    end
  end

  return msgs, to_claude_system(system_prompts, n_system_prompts)
end

local function to_claude_prompt(req)
  if req.prompt then
    return kong_prompt_to_claude_prompt(req.prompt)

  elseif req.messages then
    return kong_messages_to_claude_prompt(req.messages)

  end

  return nil, "request is missing .prompt and .messages commands"
end

local function to_claude_messages(req)
  if req.messages then
    return kong_messages_to_claude_messages(req.messages)
  end

  return nil, nil, "request is missing .messages command"
end

local function to_tools(in_tools)
  local out_tools = {}

  for i, v in ipairs(in_tools) do
    if v['function'] then
      v['function'].input_schema = v['function'].parameters
      v['function'].parameters = nil

      table.insert(out_tools, v['function'])
    end
  end

  return out_tools
end

local function to_tool_choice(openai_tool_choice)
  -- See https://docs.anthropic.com/en/api/messages#body-tool-choice and
  -- https://platform.openai.com/docs/api-reference/chat/create#chat-create-tool_choice
  if type(openai_tool_choice) == "string" then
    if openai_tool_choice == "required" then
      return {type = "any"}
    elseif openai_tool_choice == "none" or openai_tool_choice == "auto" then
      return {type = openai_tool_choice}
    else
      kong.log.warn("invalid tool choice string: ", openai_tool_choice, ", expected 'required', 'none', or 'auto'")
      return nil
    end
  end

  if type(openai_tool_choice) == "table" then
    if openai_tool_choice.type == "function" and openai_tool_choice["function"].name then
      return {type = "tool", name = openai_tool_choice["function"].name}
    end

    kong.log.warn("invalid tool choice table: ", cjson.encode(openai_tool_choice))
    return nil
  end

  kong.log.warn("invalid tool choice type: ", type(openai_tool_choice), ", expected string or table")
  return nil
end

local transformers_to = {
  ["llm/v1/chat"] = function(request_table, model)
    local messages = {}
    local err

    messages.messages, messages.system, err = to_claude_messages(request_table)
    if err then
      return nil, nil, err
    end

    messages.temperature = (model.options and model.options.temperature) or request_table.temperature
    messages.max_tokens = (model.options and model.options.max_tokens) or request_table.max_tokens
    messages.model = model.name or request_table.model
    messages.stream = request_table.stream or false  -- explicitly set this if nil

    -- handle function calling translation from OpenAI format
    messages.tools = request_table.tools and to_tools(request_table.tools)
    messages.tool_choice = request_table.tool_choice and to_tool_choice(request_table.tool_choice)

    return messages, "application/json", nil
  end,

  ["llm/v1/completions"] = function(request_table, model)
    local prompt = {}
    local err

    prompt.prompt, err = to_claude_prompt(request_table)
    if err then
      return nil, nil, err
    end

    prompt.temperature = (model.options and model.options.temperature) or request_table.temperature
    prompt.max_tokens_to_sample = (model.options and model.options.max_tokens) or request_table.max_tokens
    prompt.model = model.name or request_table.model
    prompt.stream = request_table.stream or false  -- explicitly set this if nil

    return prompt, "application/json", nil
  end,
}


-- OpenAI numbers the tool calls of a message from 0, while Anthropic numbers
-- all of its content blocks, text included. The tool call index given to
-- each tool_use block is kept in the plugin context, because the input of
-- the block comes in later events, which only carry the content block index.
local function get_tool_calls_state()
  local ctx = kong.ctx.plugin

  local state = ctx.ai_proxy_anthropic_tool_calls
  if not state then
    state = { count = 0, indexes = {} }
    ctx.ai_proxy_anthropic_tool_calls = state
  end

  return state
end


-- The delta of an OpenAI chunk for the event that starts a tool_use block,
-- or for an event with a part of its input. Returns nil for other events.
local function to_tool_call_delta(event_data)
  -- the content block index is what ties the events of a block together
  local block_index = event_data.index
  if not block_index then
    return nil
  end

  local block = event_data.content_block
  if block and block.type == "tool_use" then
    local state = get_tool_calls_state()

    local index = state.indexes[block_index]
    if not index then
      index = state.count
      state.count = index + 1
      state.indexes[block_index] = index
    end

    return {
      tool_calls = {
        {
          index = index,
          id = block.id,
          type = "function",
          ["function"] = {
            name = block.name,
            arguments = "",
          },
        },
      },
    }
  end

  local delta = event_data.delta
  if delta and delta.type == "input_json_delta" then
    -- only the input of a tool_use block is the arguments of a tool call
    local index = get_tool_calls_state().indexes[block_index]
    if index then
      return {
        tool_calls = {
          {
            index = index,
            ["function"] = {
              arguments = delta.partial_json,
            },
          },
        },
      }
    end
  end

  return nil
end


local function delta_to_event(delta, model_info)
  local data = {
    choices = {
      [1] = {
        delta = to_tool_call_delta(delta) or {
          content = (delta.delta
                 and delta.delta.text)
                 or (delta.content_block
                 and "")
                 or "",
        },
        index = 0,
        finish_reason = cjson.null,
        logprobs = cjson.null,
      },
    },
    id = kong
     and kong.ctx
     and kong.ctx.plugin
     and kong.ctx.plugin.ai_proxy_anthropic_stream_id,
    model = model_info.name,
    object = "chat.completion.chunk",
  }

  return cjson.encode(data), nil, nil
end

local function start_to_event(event_data, model_info)
  local meta = event_data.message or {}

  local metadata = {
    prompt_tokens = meta.usage
                    and meta.usage.input_tokens,
    completion_tokens = meta.usage
                    and meta.usage.output_tokens,
    model = meta.model,
    stop_reason = meta.stop_reason,
    stop_sequence = meta.stop_sequence,
  }

  local message = {
    choices = {
      [1] = {
        delta = {
          content = "",
          role = meta.role,
        },
        index = 0,
        logprobs = cjson.null,
      },
    },
    id = meta.id,
    model = model_info.name,
    object = "chat.completion.chunk",
    system_fingerprint = cjson.null,
  }

  message = cjson.encode(message)
  kong.ctx.plugin.ai_proxy_anthropic_stream_id = meta.id

  return message, nil, metadata
end


-- The last chunk of a stream in the OpenAI format: an empty delta, with
-- the reason why the model stopped.
local function stop_to_event(stop_reason, model_info)
  local data = {
    choices = {
      [1] = {
        delta = {},
        index = 0,
        finish_reason = to_finish_reason(stop_reason),
        logprobs = cjson.null,
      },
    },
    id = kong
     and kong.ctx
     and kong.ctx.plugin
     and kong.ctx.plugin.ai_proxy_anthropic_stream_id,
    model = model_info.name,
    object = "chat.completion.chunk",
  }

  return cjson.encode(data)
end


local function handle_stream_event(event_t, model_info, route_type)
  local event_id = event_t.event
  local event_data = cjson.decode(event_t.data)

  if not event_id or not event_data then
    return nil, "transformation to stream event failed or empty stream event received", nil
  end

  if event_id == "message_start" then
    -- message_start and contains the token usage and model metadata

    if event_data and event_data.message then
      return start_to_event(event_data, model_info)
    else
      return nil, "message_start is missing the metadata block", nil
    end

  elseif event_id == "message_delta" then
    -- message_delta contains and interim token count of the
    -- last few frames / iterations, and the reason why the model stopped
    if event_data
    and event_data.usage then
      local stop_reason = event_data.delta
                      and event_data.delta.stop_reason

      local message
      if type(stop_reason) == "string" then
        message = stop_to_event(stop_reason, model_info)
      end

      return message, nil, {
        prompt_tokens = nil,
        completion_tokens = event_data.usage.output_tokens,
        stop_reason = event_data.delta
                  and event_data.delta.stop_reason,
        stop_sequence = event_data.delta
                    and event_data.delta.stop_sequence,
      }
    else
      return nil, "message_delta is missing the metadata block", nil
    end

  elseif event_id == "content_block_start" then
    -- content_block_start is just an empty string and indicates
    -- that we're getting an actual answer, unless it starts a tool call
    return delta_to_event(event_data, model_info)

  elseif event_id == "content_block_delta" then
    return delta_to_event(event_data, model_info)

  elseif event_id == "message_stop" then
    return ai_shared._CONST.SSE_TERMINATOR, nil, nil

  elseif event_id == "ping" then
    return nil, nil, nil

  end
end

local transformers_from = {
  ["llm/v1/chat"] = function(response_string)
    local response_table, err = cjson.decode(response_string)
    if err then
      return nil, "failed to decode anthropic response"
    end

    local function extract_text_from_content(content)
      local buf = buffer.new()
      for i, v in ipairs(content) do
        if v.text then
          if i ~= 1 then
            buf:put("\n")
          end
          buf:put(v.text)
        end
      end

      return buf:tostring()
    end

    local function extract_tools_from_content(content)
      local tools
      for i, v in ipairs(content) do
        if v.type == "tool_use" then
          tools = tools or {}

          table.insert(tools, {
            id = v.id,
            type = "function",
            ['function'] = {
              name = v.name,
              arguments = cjson.encode(v.input),
            }
          })
        end
      end

      return tools
    end

    if response_table.content then
      local usage = response_table.usage

      if usage then
        usage = {
          prompt_tokens = usage.input_tokens,
          completion_tokens = usage.output_tokens,
          total_tokens = usage.input_tokens and usage.output_tokens and
            usage.input_tokens + usage.output_tokens,
        }

      else
        usage = "no usage data returned from upstream"
      end

      local res = {
        choices = {
          {
            index = 0,
            message = {
              role = "assistant",
              content = extract_text_from_content(response_table.content),
              tool_calls = extract_tools_from_content(response_table.content)
            },
            finish_reason = to_finish_reason(response_table.stop_reason),
          },
        },
        usage = usage,
        model = response_table.model,
        object = "chat.completion",
      }

      return cjson.encode(res)
    else
      -- it's probably an error block, return generic error
      return nil, "'content' not in anthropic://llm/v1/chat response"
    end
  end,

  ["llm/v1/completions"] = function(response_string)
    local response_table, err = cjson.decode(response_string)
    if err then
      return nil, "failed to decode anthropic response"
    end

    if response_table.completion then
      local res = {
        choices = {
          {
            index = 0,
            text = response_table.completion,
            finish_reason = to_finish_reason(response_table.stop_reason),
          },
        },
        model = response_table.model,
        object = "text_completion",
      }

      return cjson.encode(res)
    else
      -- it's probably an error block, return generic error
      return nil, "'completion' not in anthropic://llm/v1/chat response"
    end
  end,

  ["stream/llm/v1/chat"] = handle_stream_event,
}

function _M.from_format(response_string, model_info, route_type)
  -- MUST return a string, to set as the response body
  ngx.log(ngx.DEBUG, "converting from ", model_info.provider, "://", route_type, " type to kong")

  local transform = transformers_from[route_type]
  if not transform then
    return nil, fmt("no transformer available from format %s://%s", model_info.provider, route_type)
  end

  local ok, response_string, err, metadata = pcall(transform, response_string, model_info, route_type)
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
  ngx.log(ngx.DEBUG, "converting from kong type to ", model_info.provider, "/", route_type)

  if route_type == "preserve" then
    -- do nothing
    return request_table, nil, nil
  end

  request_table = ai_shared.merge_config_defaults(request_table, model_info.options, model_info.route_type)

  if not transformers_to[route_type] then
    return nil, nil, fmt("no transformer for %s://%s", model_info.provider, route_type)
  end

  local ok, request_object, content_type, err = pcall(
    transformers_to[route_type],
    request_table,
    model_info
  )
  if err or (not ok) then
    return nil, nil, fmt("error transforming to %s://%s", model_info.provider, route_type)
  end

  return request_object, content_type, nil
end

function _M.subrequest(body, conf, http_opts, return_res_table)
  -- use shared/standard subrequest routine with custom header
  local body_string, err

  if type(body) == "table" then
    body_string, err = cjson.encode(body)
    if err then 
      return nil, nil, "failed to parse body to json: " .. err
    end
  elseif type(body) == "string" then
    body_string = body
  else
    error("body must be table or string")
  end

  -- may be overridden
  local url = (conf.model.options and conf.model.options.upstream_url)
    or fmt(
    "%s%s",
    ai_shared.upstream_url_format[DRIVER_NAME],
    ai_shared.operation_map[DRIVER_NAME][conf.route_type].path
  )

  local method = ai_shared.operation_map[DRIVER_NAME][conf.route_type].method

  local headers = {
    ["Accept"] = "application/json",
    ["Content-Type"] = "application/json",
    ["anthropic-version"] = conf.model.options.anthropic_version,
  }

  if conf.auth and conf.auth.header_name then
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
  return true
end

-- returns err or nil
function _M.configure_request(conf)
  local model = ai_plugin_ctx.get_request_model_table_inuse()
  if not model or type(model) ~= "table" or model.provider ~= DRIVER_NAME then
    return nil, "invalid model parameter"
  end

  local parsed_url

  if model.options.upstream_url then
    parsed_url = socket_url.parse(model.options.upstream_url)
  else
    parsed_url = socket_url.parse(ai_shared.upstream_url_format[DRIVER_NAME])
    parsed_url.path = (model.options and
                        model.options.upstream_path)
                      or (ai_shared.operation_map[DRIVER_NAME][conf.route_type] and
                        ai_shared.operation_map[DRIVER_NAME][conf.route_type].path)
                      or "/"
  end

  ai_shared.override_upstream_url(parsed_url, conf, model)

  -- if the path is read from a URL capture, ensure that it is valid
  parsed_url.path = (parsed_url.path and string_gsub(parsed_url.path, "^/*", "/")) or "/"

  kong.service.request.set_path(parsed_url.path)
  kong.service.request.set_scheme(parsed_url.scheme)
  kong.service.set_target(parsed_url.host, (tonumber(parsed_url.port) or 443))



  kong.service.request.set_header("anthropic-version", model.options.anthropic_version)

  local auth_header_name = conf.auth and conf.auth.header_name
  local auth_header_value = conf.auth and conf.auth.header_value
  local auth_param_name = conf.auth and conf.auth.param_name
  local auth_param_value = conf.auth and conf.auth.param_value
  local auth_param_location = conf.auth and conf.auth.param_location

  if auth_header_name and auth_header_value then
    local exist_value = kong.request.get_header(auth_header_name)
    if exist_value == nil or not conf.auth.allow_override then
      kong.service.request.set_header(auth_header_name, auth_header_value)
    end
  end

  if auth_param_name and auth_param_value and auth_param_location == "query" then
    local query_table = kong.request.get_query()
    if query_table[auth_param_name] == nil or not conf.auth.allow_override then
      query_table[auth_param_name] = auth_param_value
      kong.service.request.set_query(query_table)
    end
  end

  -- if auth_param_location is "body", it will have already been set in a pre-request hook
  return true, nil
end


return _M
