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
--     translated from and to OpenAI's by kong.llm.drivers.oci.native.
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

local _M = {}

-- imports
local cjson = require("cjson.safe")
local fmt = string.format
local ai_shared = require("kong.llm.drivers.shared")
local openai_driver = require("kong.llm.drivers.openai")
local oci_auth = require("kong.llm.auth.oci")
local oci_native = require("kong.llm.drivers.oci.native")
local socket_url = require "socket.url"
local string_gsub = string.gsub
local ai_plugin_ctx = require("kong.llm.plugin.ctx")
--

-- globals
local DRIVER_NAME = "oci"
--

-- the compartment, as the chat completions and as the Responses operation read it
local COMPARTMENT_HEADERS = { "CompartmentId", "opc-compartment-id" }
-- the OCI Generative AI project, which the Responses API needs for some models
local PROJECT_HEADERS = { "OpenAI-Project", "opc-project-id" }

local OPENAI_COMPATIBLE_PATH = "/openai/v1"
local NATIVE_CHAT_PATH = "/20231130/actions/chat"


local function oci_options(model)
  return model.options and model.options.oci or {}
end


-- the compartment the model is used in
local function compartment_of(model)
  local compartment_id = oci_options(model).compartment_id or oci_auth.ENV.compartment_id
  if not compartment_id then
    return nil, "no OCI compartment: set model.options.oci.compartment_id or OCI_COMPARTMENT_ID"
  end

  return compartment_id
end


-- how OCI serves the model: "openai" (its OpenAI-compatible endpoint) or
-- "native" (its own chat API)
local function transport_of(model)
  local transport = oci_options(model).transport
  if transport and transport ~= "auto" then
    return transport
  end

  if oci_native.is_cohere_model(model.name) or oci_native.is_dedicated_endpoint(model.name) then
    return "native"
  end

  return "openai"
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
  local compartment_id, err = compartment_of(model)
  if not compartment_id then
    return nil, err
  end

  local path = parsed_url.path
  if parsed_url.query then
    path = path .. "?" .. parsed_url.query
  end

  local headers
  headers, err = identity:sign({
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

-- an OpenAI chat request, as the native chat API's: (request, content type, error)
local function to_native_chat(request_table, model_info)
  local compartment_id, err = compartment_of(model_info)
  if not compartment_id then
    return nil, nil, err
  end

  local request
  request, err = oci_native.to_chat(request_table, model_info, compartment_id)
  if not request then
    return nil, nil, err
  end

  return request, "application/json", nil
end


local native_transformers_to = {
  ["llm/v1/chat"] = to_native_chat,
}

local native_transformers_from = {
  ["llm/v1/chat"] = oci_native.from_chat,
  ["stream/llm/v1/chat"] = oci_native.from_stream_event,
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


local OPENAI_MODEL_PREFIX = "openai."
local OPENAI_OPEN_WEIGHTS_PREFIX = "openai.gpt-oss"
local META_MODEL_PREFIX = "meta."


local function starts_with(s, prefix)
  return type(s) == "string" and s:sub(1, #prefix) == prefix
end


local function is_instruction(message)
  return type(message) == "table" and (message.role == "system" or message.role == "developer")
end


-- the text of a message's content, which is a string or a list of parts
local function text_of(content)
  if type(content) == "string" then
    return content
  end

  local texts = {}
  for _, part in ipairs(type(content) == "table" and content or {}) do
    if type(part) == "table" and part.type == "text" and part.text then
      texts[#texts + 1] = part.text
    end
  end

  return table.concat(texts, "\n")
end


-- A conversation in which the assistant made several tool calls in one turn, as
-- one turn for each call with the answer to it after it. The same table when no
-- turn has more than one call.
local function one_call_a_turn(messages)
  local out, split = {}, false
  local i = 1

  while i <= #messages do
    local message = messages[i]
    local calls = type(message) == "table" and message.role == "assistant" and message.tool_calls

    if type(calls) ~= "table" or #calls < 2 then
      out[#out + 1] = message
      i = i + 1

    else
      split = true

      -- the answers of the turn: the tool messages that follow it
      local last = i
      while type(messages[last + 1]) == "table" and messages[last + 1].role == "tool" do
        last = last + 1
      end

      local answered = {}
      for n, call in ipairs(calls) do
        out[#out + 1] = {
          role = "assistant",
          content = n == 1 and message.content or cjson.null,
          name = message.name,
          tool_calls = { call },
        }

        for j = i + 1, last do
          if not answered[j] and messages[j].tool_call_id == call.id then
            answered[j] = true
            out[#out + 1] = messages[j]
          end
        end
      end

      -- an answer that names no call of the turn stays, after them
      for j = i + 1, last do
        if not answered[j] then
          out[#out + 1] = messages[j]
        end
      end

      i = last + 1
    end
  end

  return split and out or messages
end


-- An OpenAI chat request that OCI's OpenAI-compatible endpoint answers for one
-- family of models and refuses for another is sent as the model takes it, so a
-- client (an agent's harness, most of all) sends one request to every model:
--
--   * OpenAI's own models take `max_completion_tokens` and refuse `max_tokens`.
--   * Meta's models refuse a request with tools whose first message is not the
--     user's: the instructions before it are said at the top of that message.
--   * Meta's models answer with several tool calls in one turn and refuse the
--     conversation that has them ("Parallel tool call is not supported yet"):
--     the turn is sent as one turn for each call, its answer after it.
local function as_the_model_takes_it(request, model_info)
  local model = model_info.name or request.model

  if starts_with(model, OPENAI_MODEL_PREFIX) and not starts_with(model, OPENAI_OPEN_WEIGHTS_PREFIX) then
    if request.max_tokens ~= nil then
      request.max_completion_tokens = request.max_completion_tokens or request.max_tokens
      request.max_tokens = nil
    end

    return
  end

  if not starts_with(model, META_MODEL_PREFIX) then
    return
  end

  if type(request.messages) ~= "table" then
    return
  end

  request.messages = one_call_a_turn(request.messages)

  local messages = request.messages
  if type(request.tools) ~= "table" or #request.tools == 0 or not is_instruction(messages[1]) then
    return
  end

  local instructions, rest = {}, {}
  for i, message in ipairs(messages) do
    if #rest == 0 and is_instruction(message) then
      instructions[#instructions + 1] = text_of(message.content)
    else
      rest[#rest + 1] = messages[i]
    end
  end

  local said = table.concat(instructions, "\n\n")
  local first = rest[1]
  if type(first) ~= "table" or first.role ~= "user" then
    -- nothing of the user's to say them in: they are the user's first message
    table.insert(rest, 1, { role = "user", content = said })

  elseif type(first.content) == "table" then
    local content = { { type = "text", text = said } }
    for _, part in ipairs(first.content) do
      content[#content + 1] = part
    end
    rest[1] = { role = "user", content = content, name = first.name }

  else
    rest[1] = { role = "user", content = said .. "\n\n" .. text_of(first.content), name = first.name }
  end

  request.messages = rest
end


function _M.to_format(request_table, model_info, route_type)
  if route_type == "preserve" then
    -- do nothing
    return request_table, nil, nil
  end

  if transport_of(model_info) ~= "native" then
    local request, content_type, err = openai_driver.to_format(request_table, model_info, route_type)
    if request and route_type == "llm/v1/chat" then
      as_the_model_takes_it(request, model_info)
    end

    return request, content_type, err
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
  local options = model.options or {}

  if options.upstream_path then
    -- upstream path override is set (or templated from request params)
    parsed_url.path = options.upstream_path

  elseif conf.route_type == "preserve" and not options.upstream_url then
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
  kong.service.set_target(parsed_url.host,
    tonumber(parsed_url.port) or (parsed_url.scheme == "http" and 80 or 443))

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
