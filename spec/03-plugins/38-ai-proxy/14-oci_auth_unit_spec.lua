local cjson = require "cjson"
local pkey = require "resty.openssl.pkey"
local digest = require "resty.openssl.digest"
local pl_file = require "pl.file"

local oci_auth = require "kong.llm.auth.oci"

local KEY_FILE = "spec/fixtures/ai-proxy/oci/signing_key.pem"

local SIGNED_WITH_BODY = "date (request-target) host content-length content-type x-content-sha256"


-- a security token (a JWT) that expires at `exp`
local function token(exp)
  local function part(t)
    return (ngx.encode_base64(cjson.encode(t)):gsub("+", "-"):gsub("/", "_"):gsub("=", ""))
  end
  return part({ alg = "RS256" }) .. "." .. part({ exp = exp, sub = "ocid1.workload" }) .. ".c2ln"
end


-- the parts of an Authorization header made by the signer
local function parse(authorization)
  local key_id, headers, signature = authorization:match(
    '^Signature version="1",keyId="([^"]+)",algorithm="rsa%-sha256",headers="([^"]+)",signature="([^"]+)"$')
  return { key_id = key_id, headers = headers, signature = signature }
end


describe("kong.llm.auth.oci", function()
  local key_pem

  lazy_setup(function()
    key_pem = assert(pl_file.read(KEY_FILE))
  end)

  describe("signing_string()", function()
    it("covers the request line, the host and the date of a request without a body", function()
      local s, covered = oci_auth.signing_string({
        method = "GET", path = "/20231130/models?compartmentId=x", host = "example.com",
        date = "Thu, 05 Jan 2014 21:31:40 GMT",
      })
      assert.equal("date: Thu, 05 Jan 2014 21:31:40 GMT\n"
                .. "(request-target): get /20231130/models?compartmentId=x\n"
                .. "host: example.com", s)
      assert.equal("date (request-target) host", covered)
    end)

    it("covers the length, the type and the digest of a body", function()
      local s, covered = oci_auth.signing_string({
        method = "POST", path = "/openai/v1/chat/completions", host = "example.com:8443",
        date = "Thu, 05 Jan 2014 21:31:40 GMT",
        content_length = "2", content_type = "application/json", content_sha256 = "abc=",
      })
      assert.equal("date: Thu, 05 Jan 2014 21:31:40 GMT\n"
                .. "(request-target): post /openai/v1/chat/completions\n"
                .. "host: example.com:8443\n"
                .. "content-length: 2\n"
                .. "content-type: application/json\n"
                .. "x-content-sha256: abc=", s)
      assert.equal(SIGNED_WITH_BODY, covered)
    end)
  end)

  describe("token_expiry()", function()
    it("reads when a security token expires", function()
      assert.equal(1700000000, oci_auth.token_expiry(token(1700000000)))
    end)

    it("is nil for what is not a token", function()
      assert.is_nil(oci_auth.token_expiry("not-a-token"))
      assert.is_nil(oci_auth.token_expiry("a.b.c"))
    end)
  end)

  describe("new()", function()
    it("needs an auth type", function()
      local identity, err = oci_auth.new({})
      assert.is_nil(identity)
      assert.matches("no OCI auth type", err, nil, true)
    end)

    it("refuses an unknown auth type", function()
      local identity, err = oci_auth.new({ auth_type = "instance_principal" })
      assert.is_nil(identity)
      assert.matches("unknown OCI auth type 'instance_principal'", err, nil, true)
    end)

    it("says what an api_key identity lacks", function()
      local identity, err = oci_auth.new({ auth_type = "api_key", tenancy_id = "ocid1.tenancy.oc1..t" })
      assert.is_nil(identity)
      assert.equal("OCI auth type 'api_key' needs user_id, fingerprint, private_key", err)
    end)

    it("says what a security_token identity lacks", function()
      local identity, err = oci_auth.new({ auth_type = "security_token", private_key_file = KEY_FILE })
      assert.is_nil(identity)
      assert.equal("OCI auth type 'security_token' needs security_token_file", err)
    end)

    it("says what an oke_workload_identity identity lacks", function()
      local identity, err = oci_auth.new({ auth_type = "oke_workload_identity" })
      assert.is_nil(identity)
      assert.equal("OCI auth type 'oke_workload_identity' needs kubernetes_host", err)
    end)
  end)

  describe("sign()", function()
    local request = {
      method = "POST",
      path = "/openai/v1/chat/completions",
      host = "inference.generativeai.us-chicago-1.oci.oraclecloud.com",
      body = '{"model":"meta.llama-3.3-70b-instruct","messages":[]}',
      date = "Thu, 05 Jan 2014 21:31:40 GMT",
    }

    -- whether the signature is the key's, over what the headers say
    local function verified(headers, r)
      local auth = parse(headers["Authorization"])
      local s = oci_auth.signing_string({
        method = r.method, path = r.path, host = headers["Host"], date = headers["Date"],
        content_length = headers["Content-Length"], content_type = headers["Content-Type"],
        content_sha256 = headers["X-Content-SHA256"],
      })
      return assert(pkey.new(key_pem)):verify(ngx.decode_base64(auth.signature), s, "sha256")
    end

    it("signs as a user with an API signing key", function()
      local identity = assert(oci_auth.new({
        auth_type = "api_key", tenancy_id = "ocid1.tenancy.oc1..t", user_id = "ocid1.user.oc1..u",
        fingerprint = "aa:bb:cc", private_key = key_pem,
      }))

      local headers = assert(identity:sign(request))
      local auth = parse(headers["Authorization"])

      assert.equal("ocid1.tenancy.oc1..t/ocid1.user.oc1..u/aa:bb:cc", auth.key_id)
      assert.equal(SIGNED_WITH_BODY, auth.headers)
      assert.equal(request.date, headers["Date"])
      assert.equal(request.host, headers["Host"])
      assert.equal("application/json", headers["Content-Type"])
      assert.equal(tostring(#request.body), headers["Content-Length"])
      assert.equal(ngx.encode_base64(digest.new("sha256"):final(request.body)), headers["X-Content-SHA256"])
      assert.is_true(verified(headers, request))
    end)

    it("reads the private key from a file", function()
      local identity = assert(oci_auth.new({
        auth_type = "api_key", tenancy_id = "t", user_id = "u", fingerprint = "f", private_key_file = KEY_FILE,
      }))
      assert.is_true(verified(assert(identity:sign(request)), request))
    end)

    it("signs a request without a body over the request line, the host and the date", function()
      local identity = assert(oci_auth.new({
        auth_type = "api_key", tenancy_id = "t", user_id = "u", fingerprint = "f", private_key = key_pem,
      }))
      local r = { method = "GET", path = "/20231130/models", host = "example.com" }

      local headers = assert(identity:sign(r))

      assert.equal("date (request-target) host", parse(headers["Authorization"]).headers)
      assert.is_nil(headers["X-Content-SHA256"])
      assert.is_true(verified(headers, r))
    end)

    it("signs as a session, and reads the token again when it is refreshed", function()
      local token_file = os.tmpname()
      local now = 1000
      assert(pl_file.write(token_file, "first-token\n"))

      local identity = assert(oci_auth.new({
        auth_type = "security_token", security_token_file = token_file, private_key_file = KEY_FILE,
        now = function() return now end,
      }))

      local headers = assert(identity:sign(request))
      assert.equal("ST$first-token", parse(headers["Authorization"]).key_id)
      assert.is_true(verified(headers, request))

      -- the file is refreshed: the token held is used until it is read again
      assert(pl_file.write(token_file, "second-token\n"))
      assert.equal("ST$first-token", parse(assert(identity:sign(request))["Authorization"]).key_id)
      now = now + 31
      assert.equal("ST$second-token", parse(assert(identity:sign(request))["Authorization"]).key_id)

      os.remove(token_file)
    end)

    it("says so when a session's token has expired", function()
      local token_file = os.tmpname()
      assert(pl_file.write(token_file, token(900) .. "\n"))

      local identity = assert(oci_auth.new({
        auth_type = "security_token", security_token_file = token_file, private_key_file = KEY_FILE,
        now = function() return 1000 end,
      }))

      local headers, err = identity:sign(request)
      assert.is_nil(headers)
      assert.matches("the security token expired", err, nil, true)

      os.remove(token_file)
    end)

    it("fails when the key cannot be read", function()
      local identity = assert(oci_auth.new({
        auth_type = "api_key", tenancy_id = "t", user_id = "u", fingerprint = "f",
        private_key_file = "/nonexistent/key.pem",
      }))
      local headers, err = identity:sign(request)
      assert.is_nil(headers)
      assert.matches("failed to read the private key", err, nil, true)
    end)

    describe("as the pod's service account on OKE", function()
      local sa_token_file, asked, now, answer

      -- the cluster's identity endpoint, in the place of resty.http
      local http = {
        request_uri = function(_, url, opts)
          asked[#asked + 1] = { url = url, opts = opts }
          return answer(opts)
        end,
      }

      local function identity()
        return assert(oci_auth.new({
          auth_type = "oke_workload_identity", kubernetes_host = "10.96.0.1",
          service_account_token_file = sa_token_file, http = http,
          now = function() return now end,
        }))
      end

      before_each(function()
        sa_token_file = os.tmpname()
        assert(pl_file.write(sa_token_file, "sa-token\n"))
        asked = {}
        now = 1000
        answer = function()
          local body = ngx.encode_base64(cjson.encode({ token = "ST$" .. token(now + 1200) }))
          return { status = 200, body = '"' .. body .. '"' }
        end
      end)

      after_each(function()
        os.remove(sa_token_file)
      end)

      it("asks the cluster for a security token with a key made here, and signs with it", function()
        local headers = assert(identity():sign(request))

        assert.equal(1, #asked)
        assert.equal("https://10.96.0.1:12250/resourcePrincipalSessionTokens", asked[1].url)
        assert.equal("POST", asked[1].opts.method)
        assert.equal("Bearer sa-token", asked[1].opts.headers["Authorization"])
        assert.is_true(asked[1].opts.ssl_verify)
        -- an address is checked by the DNS name the cluster's certificate carries
        assert.equal("kubernetes.default.svc", asked[1].opts.ssl_server_name)

        -- the public half of the key that signs is what the cluster was handed
        local pod_key = cjson.decode(asked[1].opts.body).podKey
        assert.is_nil(pod_key:find("%s"))
        assert.is_nil(pod_key:find("BEGIN", 1, true))
        local public = assert(pkey.new("-----BEGIN PUBLIC KEY-----\n" .. pod_key .. "\n-----END PUBLIC KEY-----"))

        local auth = parse(headers["Authorization"])
        assert.equal("ST$" .. token(now + 1200), auth.key_id)
        local s = oci_auth.signing_string({
          method = request.method, path = request.path, host = headers["Host"], date = headers["Date"],
          content_length = headers["Content-Length"], content_type = headers["Content-Type"],
          content_sha256 = headers["X-Content-SHA256"],
        })
        assert.is_true(public:verify(ngx.decode_base64(auth.signature), s, "sha256"))
      end)

      it("checks the endpoint by its own name when it is called by one", function()
        local id = assert(oci_auth.new({
          auth_type = "oke_workload_identity", kubernetes_host = "kubernetes.example",
          service_account_token_file = sa_token_file, http = http,
          now = function() return now end,
        }))
        assert(id:sign(request))
        assert.equal("https://kubernetes.example:12250/resourcePrincipalSessionTokens", asked[1].url)
        assert.is_nil(asked[1].opts.ssl_server_name)
      end)

      it("keeps the token until half its life is over, then asks again", function()
        local id = identity()

        assert(id:sign(request))
        now = now + 599
        assert(id:sign(request))
        assert.equal(1, #asked)

        now = now + 2
        assert(id:sign(request))
        assert.equal(2, #asked)
        assert.not_equal(cjson.decode(asked[1].opts.body).podKey, cjson.decode(asked[2].opts.body).podKey)
      end)

      it("signs with a token that is still good when the cluster cannot be asked for another", function()
        local id = identity()
        local first = parse(assert(id:sign(request))["Authorization"]).key_id

        -- past half the token's life, and the endpoint is down
        now = now + 601
        answer = function() return nil, "connection refused" end
        assert.equal(first, parse(assert(id:sign(request))["Authorization"]).key_id)
        assert.equal(2, #asked)

        -- past its whole life, there is nothing to sign with
        now = now + 600
        local headers, err = id:sign(request)
        assert.is_nil(headers)
        assert.matches("did not answer: connection refused", err, nil, true)
      end)

      it("says why when the cluster refuses", function()
        answer = function() return { status = 403, body = "" } end
        local headers, err = identity():sign(request)
        assert.is_nil(headers)
        assert.matches("workload identity needs an enhanced cluster", err, nil, true)
      end)

      it("says so when the answer holds no token", function()
        answer = function() return { status = 200, body = '"' .. ngx.encode_base64('{"token":"nope"}') .. '"' } end
        local headers, err = identity():sign(request)
        assert.is_nil(headers)
        assert.matches("answered no security token", err, nil, true)
      end)

      it("says so when the endpoint does not answer", function()
        answer = function() return nil, "connection refused" end
        local headers, err = identity():sign(request)
        assert.is_nil(headers)
        assert.matches("did not answer: connection refused", err, nil, true)
      end)
    end)
  end)
end)
