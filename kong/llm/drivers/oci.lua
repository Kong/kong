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
--

-- globals
local DRIVER_NAME = "oci"
--

-- Oracle Cloud Infrastructure (OCI) Generative AI, by its OpenAI-compatible
-- endpoint: https://inference.generativeai.<region>.oci.oraclecloud.com/openai/v1
--
-- The request and the response are OpenAI's, so the format is the openai
-- driver's. What is OCI's own is where the request goes (the region) and who
-- it is from: either an OCI Generative AI API key, sent as any provider's key
-- (auth.header_name, auth.header_value), or an OCI identity that signs the
-- request (auth.oci_auth_type; kong.llm.auth.oci), in which case the
-- compartment the model is used in is named in a header.

local COMPARTMENT_HEADER = "CompartmentId"


local function oci_options(model)
  return model.options and model.options.oci or {}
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

  local operation = ai_shared.operation_map[DRIVER_NAME][conf.route_type]
  if not operation then
    return nil, fmt("no operation for %s://%s", DRIVER_NAME, conf.route_type)
  end

  return fmt(ai_shared.upstream_url_format[DRIVER_NAME], region) .. operation.path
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

  headers[COMPARTMENT_HEADER] = compartment_id

  return headers
end


function _M.from_format(response_string, model_info, route_type)
  return openai_driver.from_format(response_string, model_info, route_type)
end


function _M.to_format(request_table, model_info, route_type)
  return openai_driver.to_format(request_table, model_info, route_type)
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

  ai_shared.override_upstream_url(parsed_url, conf, model)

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
