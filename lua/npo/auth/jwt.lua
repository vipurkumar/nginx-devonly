-- NPO JWT Authentication
-- Validates JWT tokens (HS256, RS256) using OpenResty primitives.
-- Supports claim extraction, claim-based access control, and token blacklisting.

local cjson = require("cjson.safe")

local _M = {
    _VERSION = "0.1.0",
}

local kv_dict = ngx.shared.npo_kv

-- Module-level configuration
local config = {
    secret = nil,              -- HMAC secret for HS256
    public_key = nil,          -- PEM public key for RS256
    algorithm = "HS256",
    claims_to_headers = {},    -- claim_name -> header_name mapping
    required_claims = {},      -- list of claims that must be present
    claim_validators = {},     -- claim_name -> expected_value (for access control)
    blacklist_enabled = false,
    clock_skew = 5,            -- seconds of leeway for exp/nbf
}

---------------------------------------------------------------------
-- Base64url helpers
---------------------------------------------------------------------

local b64_decode = ngx.decode_base64

-- Convert base64url to standard base64
local function base64url_to_base64(input)
    -- Replace URL-safe characters
    local s = input:gsub("-", "+"):gsub("_", "/")
    -- Add padding
    local pad = 4 - (#s % 4)
    if pad < 4 then
        s = s .. string.rep("=", pad)
    end
    return s
end

local function base64url_decode(input)
    if not input then
        return nil
    end
    local std = base64url_to_base64(input)
    return b64_decode(std)
end

---------------------------------------------------------------------
-- DER / JWK-to-PEM helpers
---------------------------------------------------------------------

local function der_length(len)
    if len < 128 then return string.char(len) end
    if len < 256 then return string.char(0x81, len) end
    return string.char(0x82, bit.rshift(len, 8), bit.band(len, 0xff))
end

local function jwk_to_pem(jwk)
    local n_bytes = base64url_decode(jwk.n)
    local e_bytes = base64url_decode(jwk.e)
    if not n_bytes or not e_bytes then return nil, "invalid JWK" end

    local function der_integer(bytes)
        if string.byte(bytes, 1) >= 128 then bytes = "\x00" .. bytes end
        return "\x02" .. der_length(#bytes) .. bytes
    end
    local function der_sequence(content)
        return "\x30" .. der_length(#content) .. content
    end

    local rsa_key = der_sequence(der_integer(n_bytes) .. der_integer(e_bytes))
    local rsa_oid = "\x30\x0d\x06\x09\x2a\x86\x48\x86\xf7\x0d\x01\x01\x01\x05\x00"
    local bit_string = "\x03" .. der_length(#rsa_key + 1) .. "\x00" .. rsa_key
    local spki = der_sequence(rsa_oid .. bit_string)

    local b64 = ngx.encode_base64(spki)
    local pem = "-----BEGIN PUBLIC KEY-----\n"
    for i = 1, #b64, 64 do
        pem = pem .. b64:sub(i, i + 63) .. "\n"
    end
    pem = pem .. "-----END PUBLIC KEY-----\n"
    return pem
end

---------------------------------------------------------------------
-- JWKS URI fetching
---------------------------------------------------------------------

local function fetch_and_cache_jwks(uri)
    local cache_key = "jwt:jwks:" .. uri
    local cached = kv_dict:get(cache_key)
    if cached then
        local jwks = cjson.decode(cached)
        if jwks then return jwks end
    end
    local http = require("resty.http")
    local httpc = http.new()
    httpc:set_timeout(5000)
    local res, err = httpc:request_uri(uri, { method = "GET", ssl_verify = false })
    if not res or res.status ~= 200 then return nil, "JWKS fetch failed" end
    local jwks = cjson.decode(res.body)
    if not jwks or not jwks.keys then return nil, "invalid JWKS" end
    kv_dict:set(cache_key, res.body, config.jwks_cache_ttl or 300)
    return jwks
end

local function base64url_encode(input)
    local b64 = ngx.encode_base64(input)
    if not b64 then
        return nil
    end
    -- Convert to URL-safe and strip padding
    return b64:gsub("+", "-"):gsub("/", "_"):gsub("=+$", "")
end

---------------------------------------------------------------------
-- HMAC-SHA256 signing / verification
---------------------------------------------------------------------

local function hmac_sha256_sign(secret, message)
    -- ngx.hmac_sha256 is available in OpenResty
    return ngx.hmac_sha256(secret, message)
end

local function verify_hs256(header_b64, payload_b64, signature_b64, secret)
    local signing_input = header_b64 .. "." .. payload_b64
    local expected_sig = hmac_sha256_sign(secret, signing_input)
    local actual_sig = base64url_decode(signature_b64)

    if not expected_sig or not actual_sig then
        return false, "signature decode failed"
    end

    -- Constant-time comparison
    if #expected_sig ~= #actual_sig then
        return false, "signature length mismatch"
    end

    local diff = 0
    for i = 1, #expected_sig do
        diff = bit.bor(diff, bit.bxor(
            string.byte(expected_sig, i),
            string.byte(actual_sig, i)
        ))
    end

    if diff ~= 0 then
        return false, "invalid signature"
    end

    return true
end

---------------------------------------------------------------------
-- RSA / ECDSA / PSS verification via resty.openssl or resty.rsa
---------------------------------------------------------------------

-- Try to get an OpenSSL pkey verifier (resty.openssl preferred, resty.rsa fallback)
local function get_openssl()
    local ok, openssl_pkey = pcall(require, "resty.openssl.pkey")
    if ok then return openssl_pkey, "openssl" end
    local ok2, rsa = pcall(require, "resty.rsa")
    if ok2 then return rsa, "rsa" end
    return nil, nil
end

-- Map JWT algorithm names to digest algorithms and key types
local ALG_MAP = {
    RS256  = { digest = "sha256", ktype = "rsa", padding = "pkcs1" },
    RS384  = { digest = "sha384", ktype = "rsa", padding = "pkcs1" },
    RS512  = { digest = "sha512", ktype = "rsa", padding = "pkcs1" },
    PS256  = { digest = "sha256", ktype = "rsa", padding = "pss" },
    PS384  = { digest = "sha384", ktype = "rsa", padding = "pss" },
    PS512  = { digest = "sha512", ktype = "rsa", padding = "pss" },
    ES256  = { digest = "sha256", ktype = "ec" },
    ES384  = { digest = "sha384", ktype = "ec" },
    ES512  = { digest = "sha512", ktype = "ec" },
}

local function verify_asymmetric(alg, header_b64, payload_b64, signature_b64, public_key_pem)
    local signing_input = header_b64 .. "." .. payload_b64
    local sig = base64url_decode(signature_b64)
    if not sig then
        return false, "failed to decode signature"
    end

    local alg_info = ALG_MAP[alg]
    if not alg_info then
        return false, "unsupported algorithm: " .. alg
    end

    -- Try resty.openssl.pkey first (supports RSA, ECDSA, PSS)
    local ok, openssl_pkey = pcall(require, "resty.openssl.pkey")
    if ok then
        local pkey, err = openssl_pkey.new(public_key_pem)
        if not pkey then
            return false, "failed to load public key: " .. (err or "unknown")
        end

        -- For ECDSA, JWT uses raw R||S format. Convert to DER for OpenSSL.
        if alg_info.ktype == "ec" then
            local r_len = math.ceil(#sig / 2)
            local r = sig:sub(1, r_len)
            local s = sig:sub(r_len + 1)
            -- Build DER SEQUENCE { INTEGER r, INTEGER s }
            local function der_integer(bytes)
                -- Add leading zero if high bit set
                if string.byte(bytes, 1) >= 128 then
                    bytes = "\x00" .. bytes
                end
                -- Strip leading zeros (keep at least one byte)
                while #bytes > 1 and string.byte(bytes, 1) == 0 and string.byte(bytes, 2) < 128 do
                    bytes = bytes:sub(2)
                end
                return "\x02" .. string.char(#bytes) .. bytes
            end
            local der_r = der_integer(r)
            local der_s = der_integer(s)
            local seq_content = der_r .. der_s
            sig = "\x30" .. string.char(#seq_content) .. seq_content
        end

        local digest = require("resty.openssl.digest")
        local md, derr = digest.new(alg_info.digest)
        if not md then
            return false, "digest error: " .. (derr or "unknown")
        end
        md:update(signing_input)

        local verified, verr
        if alg_info.padding == "pss" then
            verified, verr = pkey:verify(sig, md, "rsa", alg_info.digest, { rsa_padding = "pss" })
        else
            verified, verr = pkey:verify(sig, md)
        end

        if not verified then
            return false, alg .. " verification failed: " .. (verr or "unknown")
        end
        return true
    end

    -- Fallback: resty.rsa for RS256 only
    if alg == "RS256" then
        local ok2, rsa = pcall(require, "resty.rsa")
        if ok2 and rsa then
            local pub, err = rsa:new({ public_key = public_key_pem, algorithm = "SHA256" })
            if not pub then
                return false, "failed to load public key: " .. (err or "unknown")
            end
            local verified, verify_err = pub:verify(signing_input, sig)
            if not verified then
                return false, "RS256 verification failed: " .. (verify_err or "unknown")
            end
            return true
        end
    end

    return false, alg .. " verification requires lua-resty-openssl or lua-resty-rsa"
end

-- Backward compatibility alias
local function verify_rs256(header_b64, payload_b64, signature_b64, public_key_pem)
    return verify_asymmetric("RS256", header_b64, payload_b64, signature_b64, public_key_pem)
end

---------------------------------------------------------------------
-- Token parsing
---------------------------------------------------------------------

--- Parse a raw JWT string into its parts.
-- @param token string the raw JWT
-- @return header table, payload table, header_b64, payload_b64, sig_b64, or nil+error
local function parse_token(token)
    if not token or token == "" then
        return nil, nil, nil, nil, nil, "empty token"
    end

    local header_b64, payload_b64, sig_b64 = token:match("^([^%.]+)%.([^%.]+)%.([^%.]+)$")
    if not header_b64 then
        return nil, nil, nil, nil, nil, "malformed JWT: expected three dot-separated parts"
    end

    local header_json = base64url_decode(header_b64)
    if not header_json then
        return nil, nil, nil, nil, nil, "failed to decode header"
    end

    local header = cjson.decode(header_json)
    if not header then
        return nil, nil, nil, nil, nil, "invalid header JSON"
    end

    local payload_json = base64url_decode(payload_b64)
    if not payload_json then
        return nil, nil, nil, nil, nil, "failed to decode payload"
    end

    local payload = cjson.decode(payload_json)
    if not payload then
        return nil, nil, nil, nil, nil, "invalid payload JSON"
    end

    return header, payload, header_b64, payload_b64, sig_b64
end

---------------------------------------------------------------------
-- Claim validation
---------------------------------------------------------------------

local function validate_claims(payload)
    local now = ngx.time()

    -- Check expiration
    if payload.exp then
        if type(payload.exp) ~= "number" then
            return false, "exp claim must be numeric"
        end
        if now > payload.exp + config.clock_skew then
            return false, "token expired"
        end
    end

    -- Check not-before
    if payload.nbf then
        if type(payload.nbf) ~= "number" then
            return false, "nbf claim must be numeric"
        end
        if now < payload.nbf - config.clock_skew then
            return false, "token not yet valid"
        end
    end

    -- Check issued-at is not in the future (with skew)
    if payload.iat then
        if type(payload.iat) ~= "number" then
            return false, "iat claim must be numeric"
        end
        if payload.iat > now + config.clock_skew then
            return false, "token issued in the future"
        end
    end

    -- Check required claims
    for _, claim_name in ipairs(config.required_claims) do
        if payload[claim_name] == nil then
            return false, "missing required claim: " .. claim_name
        end
    end

    -- Check claim validators (exact value match)
    for claim_name, expected_value in pairs(config.claim_validators) do
        local actual = payload[claim_name]
        if actual == nil then
            return false, "missing claim for validation: " .. claim_name
        end
        -- Support table of allowed values
        if type(expected_value) == "table" then
            local found = false
            for _, v in ipairs(expected_value) do
                if actual == v then
                    found = true
                    break
                end
            end
            if not found then
                return false, "claim '" .. claim_name .. "' value not in allowed set"
            end
        elseif actual ~= expected_value then
            return false, "claim '" .. claim_name .. "' mismatch"
        end
    end

    return true
end

---------------------------------------------------------------------
-- Blacklist check
---------------------------------------------------------------------

local function is_blacklisted(token_id)
    if not config.blacklist_enabled then
        return false
    end

    -- Check by jti (JWT ID) if present
    if token_id then
        local bl = kv_dict:get("jwt_blacklist:" .. token_id)
        if bl then
            return true
        end
    end

    return false
end

---------------------------------------------------------------------
-- Public API
---------------------------------------------------------------------

--- Configure the JWT module.
-- @param opts table with secret, public_key, algorithm, claims_to_headers, etc.
function _M.configure(opts)
    if not opts then
        return false, "configuration required"
    end

    if opts.secret then
        config.secret = opts.secret
    end
    if opts.public_key then
        config.public_key = opts.public_key
    end
    if opts.algorithm then
        config.algorithm = opts.algorithm
    end
    if opts.claims_to_headers then
        config.claims_to_headers = opts.claims_to_headers
    end
    if opts.required_claims then
        config.required_claims = opts.required_claims
    end
    if opts.claim_validators then
        config.claim_validators = opts.claim_validators
    end
    if opts.blacklist_enabled ~= nil then
        config.blacklist_enabled = opts.blacklist_enabled
    end
    if opts.clock_skew then
        config.clock_skew = opts.clock_skew
    end
    if opts.jwks_uri then config.jwks_uri = opts.jwks_uri end
    if opts.jwks_cache_ttl then config.jwks_cache_ttl = opts.jwks_cache_ttl end
    if opts.private_key then config.private_key = opts.private_key end

    ngx.log(ngx.INFO, "[npo:auth:jwt] configured: algorithm=", config.algorithm,
            " blacklist=", tostring(config.blacklist_enabled))
    return true
end

--- Validate a JWT token string.
-- @param token string the raw JWT
-- @return payload table on success, or nil + error string
function _M.validate(token)
    -- Detect and decrypt JWE tokens (5 parts) before JWS validation
    local jwe = require("npo.auth.jwe")
    if jwe.is_jwe(token) then
        if not config.private_key then
            return nil, "JWE token requires private_key configuration"
        end
        local plaintext, jwe_err = jwe.decrypt(token, config.private_key)
        if not plaintext then
            return nil, "JWE decryption failed: " .. (jwe_err or "unknown")
        end
        token = plaintext
    end

    local header, payload, header_b64, payload_b64, sig_b64, err = parse_token(token)
    if not header then
        return nil, err
    end

    -- Check algorithm matches configuration
    local alg = header.alg
    if alg ~= config.algorithm then
        return nil, "algorithm mismatch: expected " .. config.algorithm .. " got " .. (alg or "none")
    end

    -- Verify signature
    if alg == "HS256" then
        if not config.secret then
            return nil, "no HMAC secret configured"
        end
        local ok, sig_err = verify_hs256(header_b64, payload_b64, sig_b64, config.secret)
        if not ok then
            return nil, sig_err
        end
    elseif ALG_MAP[alg] then
        -- RSA, ECDSA, or PSS algorithm
        if config.public_key then
            local ok, sig_err = verify_asymmetric(alg, header_b64, payload_b64, sig_b64, config.public_key)
            if not ok then
                return nil, sig_err
            end
        elseif config.jwks_uri then
            local jwks, jwks_err = fetch_and_cache_jwks(config.jwks_uri)
            if not jwks then return nil, "JWKS: " .. (jwks_err or "unknown") end
            local kid = header.kid
            local matching_key
            for _, k in ipairs(jwks.keys) do
                if k.kid == kid then matching_key = k; break end
            end
            if not matching_key then return nil, "no key for kid=" .. (kid or "nil") end
            local pem, pem_err = jwk_to_pem(matching_key)
            if not pem then return nil, pem_err end
            local ok, sig_err = verify_asymmetric(alg, header_b64, payload_b64, sig_b64, pem)
            if not ok then return nil, sig_err end
        else
            return nil, "no public key configured for " .. alg
        end
    else
        return nil, "unsupported algorithm: " .. tostring(alg)
    end

    -- Validate claims (exp, nbf, iat, required, validators)
    local claims_ok, claims_err = validate_claims(payload)
    if not claims_ok then
        return nil, claims_err
    end

    -- Check blacklist
    if is_blacklisted(payload.jti) then
        return nil, "token has been revoked"
    end

    return payload
end

--- Extract the Bearer token from the Authorization header.
-- @return token string, or nil + error
function _M.extract_token()
    local auth_header = ngx.var.http_authorization
    if not auth_header then
        return nil, "missing Authorization header"
    end

    local token = auth_header:match("^[Bb]earer%s+(.+)$")
    if not token then
        return nil, "invalid Authorization header format (expected Bearer scheme)"
    end

    return token
end

--- Access phase handler.
-- Extracts and validates JWT, sets claim headers, rejects on failure.
function _M.access()
    local token, extract_err = _M.extract_token()
    if not token then
        ngx.status = 401
        ngx.header["Content-Type"] = "application/json"
        ngx.header["WWW-Authenticate"] = 'Bearer realm="api"'
        ngx.say(cjson.encode({ error = extract_err }))
        return ngx.exit(401)
    end

    local payload, validate_err = _M.validate(token)
    if not payload then
        ngx.log(ngx.WARN, "[npo:auth:jwt] validation failed: ", validate_err)
        ngx.status = 401
        ngx.header["Content-Type"] = "application/json"
        ngx.header["WWW-Authenticate"] = 'Bearer realm="api", error="invalid_token"'
        ngx.say(cjson.encode({ error = validate_err }))
        return ngx.exit(401)
    end

    -- Store full payload in ngx.ctx for downstream use
    ngx.ctx.jwt_payload = payload

    -- Map claims to upstream headers
    for claim_name, header_name in pairs(config.claims_to_headers) do
        local val = payload[claim_name]
        if val ~= nil then
            if type(val) == "table" then
                val = cjson.encode(val)
            else
                val = tostring(val)
            end
            ngx.req.set_header(header_name, val)
            -- Also store in ngx.ctx for access by other modules
            ngx.ctx["jwt_claim_" .. claim_name] = val
        end
    end

    -- Track in metrics
    local metrics_dict = ngx.shared.npo_metrics
    if metrics_dict then
        metrics_dict:incr("auth:jwt:passed", 1, 0)
    end
end

--- Blacklist a token by its jti claim.
-- @param jti string the JWT ID
-- @param ttl number optional TTL in seconds (default: 86400)
function _M.blacklist_token(jti, ttl)
    if not jti then
        return false, "jti required"
    end
    ttl = ttl or 86400
    local ok, err = kv_dict:set("jwt_blacklist:" .. jti, true, ttl)
    if not ok then
        return false, err
    end
    ngx.log(ngx.INFO, "[npo:auth:jwt] blacklisted token jti=", jti, " ttl=", ttl)
    return true
end

--- Remove a token from the blacklist.
-- @param jti string the JWT ID
function _M.unblacklist_token(jti)
    if not jti then
        return false, "jti required"
    end
    kv_dict:delete("jwt_blacklist:" .. jti)
    return true
end

_M.verify_asymmetric = verify_asymmetric

return _M
