-- NPO OpenID Connect Authentication
-- Authorization code flow with discovery, JWKS validation, and session management.
-- Uses resty.http for HTTP requests and ngx.shared.npo_kv for session/cache storage.

local cjson = require("cjson.safe")
local http = require("resty.http")

local _M = {
    _VERSION = "0.1.0",
}

local kv_dict = ngx.shared.npo_kv

-- Module-level configuration
local config = {
    discovery_url = nil,
    client_id = nil,
    client_secret = nil,
    redirect_uri = "/callback",
    scope = "openid profile email",
    session_ttl = 3600,
    discovery_ttl = 300,        -- cache discovery doc for 5 minutes
    jwks_ttl = 300,             -- cache JWKS for 5 minutes
    logout_path = "/logout",
    post_login_redirect = "/",
    cookie_name = "npo_session",
    cookie_attrs = "; Path=/; HttpOnly; SameSite=Lax",
    pkce = true,
}

---------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------

local function random_string(len)
    len = len or 32
    local bytes = {}
    for i = 1, len do
        bytes[i] = string.char(math.random(65, 90) + math.random(0, 1) * 32)
    end
    -- Use more entropy from ngx.now()
    local seed = tostring(ngx.now()) .. tostring(ngx.worker.pid())
    return ngx.encode_base64(table.concat(bytes) .. seed):sub(1, len):gsub("[+/=]", "x")
end

local function generate_pkce_pair()
    local verifier = random_string(64)
    local ok_sha, resty_sha256 = pcall(require, "resty.sha256")
    if ok_sha then
        local sha = resty_sha256:new()
        sha:update(verifier)
        local digest = sha:final()
        local challenge = ngx.encode_base64(digest):gsub("+", "-"):gsub("/", "_"):gsub("=+$", "")
        return verifier, challenge
    end
    -- Fallback: plain method (less secure but functional)
    return verifier, verifier
end

local function base64url_decode(input)
    if not input then return nil end
    local s = input:gsub("-", "+"):gsub("_", "/")
    local pad = 4 - (#s % 4)
    if pad < 4 then
        s = s .. string.rep("=", pad)
    end
    return ngx.decode_base64(s)
end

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

--- Make an HTTP request.
local function http_request(url, opts)
    local httpc = http.new()
    httpc:set_timeout(5000)

    local res, err = httpc:request_uri(url, opts or {})
    if not res then
        return nil, "HTTP request failed: " .. (err or "unknown")
    end

    return res
end

---------------------------------------------------------------------
-- Discovery
---------------------------------------------------------------------

--- Fetch and cache the OpenID Connect discovery document.
local function get_discovery()
    if not config.discovery_url then
        return nil, "discovery_url not configured"
    end

    -- Check cache
    local cache_key = "oidc:discovery:" .. config.discovery_url
    local cached = kv_dict:get(cache_key)
    if cached then
        local doc = cjson.decode(cached)
        if doc then
            return doc
        end
    end

    ngx.log(ngx.INFO, "[npo:auth:oidc] fetching discovery document from ", config.discovery_url)

    local res, err = http_request(config.discovery_url, {
        method = "GET",
        headers = { ["Accept"] = "application/json" },
        ssl_verify = false,
    })

    if not res then
        return nil, err
    end

    if res.status ~= 200 then
        return nil, "discovery endpoint returned status " .. res.status
    end

    local doc = cjson.decode(res.body)
    if not doc then
        return nil, "failed to parse discovery document"
    end

    -- Validate required fields
    if not doc.authorization_endpoint or not doc.token_endpoint then
        return nil, "discovery document missing required endpoints"
    end

    -- Cache it
    kv_dict:set(cache_key, res.body, config.discovery_ttl)

    return doc
end

---------------------------------------------------------------------
-- JWKS
---------------------------------------------------------------------

--- Fetch and cache the JWKS from the provider.
local function get_jwks(jwks_uri)
    if not jwks_uri then
        return nil, "no jwks_uri"
    end

    local cache_key = "oidc:jwks:" .. jwks_uri
    local cached = kv_dict:get(cache_key)
    if cached then
        local jwks = cjson.decode(cached)
        if jwks then
            return jwks
        end
    end

    ngx.log(ngx.INFO, "[npo:auth:oidc] fetching JWKS from ", jwks_uri)

    local res, err = http_request(jwks_uri, {
        method = "GET",
        headers = { ["Accept"] = "application/json" },
        ssl_verify = false,
    })

    if not res then
        return nil, err
    end

    if res.status ~= 200 then
        return nil, "JWKS endpoint returned status " .. res.status
    end

    local jwks = cjson.decode(res.body)
    if not jwks or not jwks.keys then
        return nil, "invalid JWKS response"
    end

    kv_dict:set(cache_key, res.body, config.jwks_ttl)

    return jwks
end

---------------------------------------------------------------------
-- Token validation (ID token)
---------------------------------------------------------------------

--- Validate an ID token's structure and claims (basic validation).
-- Full cryptographic verification requires JWKS + RSA; this validates
-- structure, expiration, audience, and issuer.
local function validate_id_token(id_token, discovery)
    if not id_token or id_token == "" then
        return nil, "empty id_token"
    end

    -- Split the JWT
    local header_b64, payload_b64, sig_b64 = id_token:match("^([^%.]+)%.([^%.]+)%.([^%.]+)$")
    if not header_b64 then
        return nil, "malformed id_token"
    end

    -- Decode header
    local header_json = base64url_decode(header_b64)
    local header = cjson.decode(header_json or "")
    if not header then
        return nil, "invalid id_token header"
    end

    -- Decode payload
    local payload_json = base64url_decode(payload_b64)
    local payload = cjson.decode(payload_json or "")
    if not payload then
        return nil, "invalid id_token payload"
    end

    -- Validate issuer
    if discovery and discovery.issuer then
        if payload.iss ~= discovery.issuer then
            return nil, "issuer mismatch: expected " .. discovery.issuer .. " got " .. tostring(payload.iss)
        end
    end

    -- Validate audience
    if payload.aud then
        local aud = payload.aud
        if type(aud) == "string" then
            if aud ~= config.client_id then
                return nil, "audience mismatch"
            end
        elseif type(aud) == "table" then
            local found = false
            for _, a in ipairs(aud) do
                if a == config.client_id then
                    found = true
                    break
                end
            end
            if not found then
                return nil, "client_id not in audience list"
            end
        end
    end

    -- Validate expiration
    local now = ngx.time()
    if payload.exp and now > payload.exp + 5 then
        return nil, "id_token expired"
    end

    -- Attempt JWKS-based signature verification
    if discovery and discovery.jwks_uri and header.kid then
        local jwks, jwks_err = get_jwks(discovery.jwks_uri)
        if jwks then
            -- Find matching key
            local matching_key = nil
            for _, key in ipairs(jwks.keys) do
                if key.kid == header.kid then
                    matching_key = key
                    break
                end
            end

            if matching_key then
                -- Verify RSA signature using JWK-to-PEM conversion
                if matching_key.kty == "RSA" and matching_key.n and matching_key.e then
                    local pem, pem_err = jwk_to_pem(matching_key)
                    if not pem then
                        ngx.log(ngx.WARN, "[npo:auth:oidc] JWK-to-PEM conversion failed: ", pem_err)
                    else
                        local ok_pkey, openssl_pkey = pcall(require, "resty.openssl.pkey")
                        if ok_pkey then
                            local pkey, pk_err = openssl_pkey.new(pem)
                            if pkey then
                                local signing_input = header_b64 .. "." .. payload_b64
                                local sig = base64url_decode(sig_b64)
                                if sig then
                                    local digest_mod = require("resty.openssl.digest")
                                    local md, md_err = digest_mod.new("sha256")
                                    if md then
                                        md:update(signing_input)
                                        local verified, verr = pkey:verify(sig, md)
                                        if not verified then
                                            return nil, "JWKS signature verification failed: " .. (verr or "unknown")
                                        end
                                        ngx.log(ngx.INFO, "[npo:auth:oidc] JWKS signature verified for kid=", header.kid)
                                    else
                                        ngx.log(ngx.WARN, "[npo:auth:oidc] digest init failed: ", md_err)
                                    end
                                end
                            else
                                ngx.log(ngx.WARN, "[npo:auth:oidc] failed to load PEM key: ", pk_err)
                            end
                        else
                            -- Fallback to resty.rsa for RS256
                            if header.alg == "RS256" then
                                local rsa_ok, rsa = pcall(require, "resty.rsa")
                                if rsa_ok and rsa then
                                    local pub, rsa_err = rsa:new({ public_key = pem, algorithm = "SHA256" })
                                    if pub then
                                        local signing_input = header_b64 .. "." .. payload_b64
                                        local sig = base64url_decode(sig_b64)
                                        if sig then
                                            local verified, verify_err = pub:verify(signing_input, sig)
                                            if not verified then
                                                return nil, "JWKS RS256 verification failed: " .. (verify_err or "unknown")
                                            end
                                            ngx.log(ngx.INFO, "[npo:auth:oidc] JWKS RS256 signature verified for kid=", header.kid)
                                        end
                                    else
                                        ngx.log(ngx.WARN, "[npo:auth:oidc] resty.rsa init failed: ", rsa_err)
                                    end
                                end
                            end
                        end
                    end
                end
            else
                ngx.log(ngx.WARN, "[npo:auth:oidc] no matching JWKS key for kid=", header.kid)
            end
        else
            ngx.log(ngx.WARN, "[npo:auth:oidc] failed to fetch JWKS: ", jwks_err)
        end
    end

    return payload
end

---------------------------------------------------------------------
-- Session management
---------------------------------------------------------------------

local function create_session(claims)
    local session_id = random_string(48)
    local session_data = cjson.encode({
        claims = claims,
        created_at = ngx.time(),
    })

    local ok, err = kv_dict:set("oidc:session:" .. session_id, session_data, config.session_ttl)
    if not ok then
        return nil, "failed to create session: " .. (err or "unknown")
    end

    return session_id
end

local function get_session(session_id)
    if not session_id or session_id == "" then
        return nil
    end

    local data = kv_dict:get("oidc:session:" .. session_id)
    if not data then
        return nil
    end

    local session = cjson.decode(data)
    return session
end

local function destroy_session(session_id)
    if session_id then
        kv_dict:delete("oidc:session:" .. session_id)
    end
end

local function get_session_cookie()
    local cookie_header = ngx.var.http_cookie
    if not cookie_header then
        return nil
    end
    local pattern = config.cookie_name .. "=([^;%s]+)"
    return cookie_header:match(pattern)
end

local function set_session_cookie(session_id)
    local cookie = config.cookie_name .. "=" .. session_id .. config.cookie_attrs
    ngx.header["Set-Cookie"] = cookie
end

local function clear_session_cookie()
    local cookie = config.cookie_name .. "=deleted; Path=/; HttpOnly; Max-Age=0"
    ngx.header["Set-Cookie"] = cookie
end

---------------------------------------------------------------------
-- Authorization code flow
---------------------------------------------------------------------

--- Build the authorization URL for the code flow redirect.
local function build_auth_url(discovery, state, nonce, pkce_challenge)
    local params = {
        "response_type=code",
        "client_id=" .. ngx.escape_uri(config.client_id),
        "redirect_uri=" .. ngx.escape_uri(config.redirect_uri),
        "scope=" .. ngx.escape_uri(config.scope),
        "state=" .. ngx.escape_uri(state),
    }
    if nonce then
        params[#params + 1] = "nonce=" .. ngx.escape_uri(nonce)
    end
    if pkce_challenge then
        params[#params + 1] = "code_challenge=" .. ngx.escape_uri(pkce_challenge)
        params[#params + 1] = "code_challenge_method=S256"
    end

    return discovery.authorization_endpoint .. "?" .. table.concat(params, "&")
end

--- Exchange authorization code for tokens.
local function exchange_code(discovery, code, code_verifier)
    local token_params = {
        grant_type = "authorization_code",
        code = code,
        redirect_uri = config.redirect_uri,
        client_id = config.client_id,
        client_secret = config.client_secret,
    }
    if code_verifier then
        token_params.code_verifier = code_verifier
    end

    local res, err = http_request(discovery.token_endpoint, {
        method = "POST",
        headers = {
            ["Content-Type"] = "application/x-www-form-urlencoded",
            ["Accept"] = "application/json",
        },
        body = ngx.encode_args(token_params),
        ssl_verify = false,
    })

    if not res then
        return nil, err
    end

    if res.status ~= 200 then
        return nil, "token endpoint returned status " .. res.status .. ": " .. (res.body or "")
    end

    local token_response = cjson.decode(res.body)
    if not token_response then
        return nil, "failed to parse token response"
    end

    if token_response.error then
        return nil, "token error: " .. token_response.error ..
               (token_response.error_description and (" - " .. token_response.error_description) or "")
    end

    return token_response
end

---------------------------------------------------------------------
-- Public API
---------------------------------------------------------------------

--- Configure the OIDC module.
function _M.configure(opts)
    if not opts then
        return false, "configuration required"
    end

    if opts.discovery_url then config.discovery_url = opts.discovery_url end
    if opts.client_id then config.client_id = opts.client_id end
    if opts.client_secret then config.client_secret = opts.client_secret end
    if opts.redirect_uri then config.redirect_uri = opts.redirect_uri end
    if opts.scope then config.scope = opts.scope end
    if opts.session_ttl then config.session_ttl = opts.session_ttl end
    if opts.discovery_ttl then config.discovery_ttl = opts.discovery_ttl end
    if opts.jwks_ttl then config.jwks_ttl = opts.jwks_ttl end
    if opts.logout_path then config.logout_path = opts.logout_path end
    if opts.post_login_redirect then config.post_login_redirect = opts.post_login_redirect end
    if opts.cookie_name then config.cookie_name = opts.cookie_name end
    if opts.cookie_attrs then config.cookie_attrs = opts.cookie_attrs end
    if opts.pkce ~= nil then config.pkce = opts.pkce end

    ngx.log(ngx.INFO, "[npo:auth:oidc] configured: client_id=", config.client_id,
            " redirect_uri=", config.redirect_uri)
    return true
end

--- Handle the OIDC callback endpoint.
-- This processes the authorization code returned by the identity provider.
function _M.handle_callback()
    local args = ngx.req.get_uri_args()
    local code = args.code
    local state = args.state
    local error_param = args.error

    if error_param then
        ngx.log(ngx.ERR, "[npo:auth:oidc] callback error: ", error_param,
                " desc=", args.error_description or "")
        ngx.status = 403
        ngx.header["Content-Type"] = "application/json"
        ngx.say(cjson.encode({ error = error_param, description = args.error_description }))
        return ngx.exit(403)
    end

    if not code then
        ngx.status = 400
        ngx.header["Content-Type"] = "application/json"
        ngx.say(cjson.encode({ error = "missing authorization code" }))
        return ngx.exit(400)
    end

    -- Validate state parameter
    if state then
        local stored_state = kv_dict:get("oidc:state:" .. state)
        if not stored_state then
            ngx.log(ngx.WARN, "[npo:auth:oidc] invalid or expired state parameter")
            ngx.status = 403
            ngx.header["Content-Type"] = "application/json"
            ngx.say(cjson.encode({ error = "invalid state parameter" }))
            return ngx.exit(403)
        end
        kv_dict:delete("oidc:state:" .. state)
    end

    -- Fetch discovery document
    local discovery, disc_err = get_discovery()
    if not discovery then
        ngx.log(ngx.ERR, "[npo:auth:oidc] discovery failed: ", disc_err)
        ngx.status = 502
        ngx.header["Content-Type"] = "application/json"
        ngx.say(cjson.encode({ error = "failed to contact identity provider" }))
        return ngx.exit(502)
    end

    -- Retrieve PKCE verifier if present
    local code_verifier
    if state and config.pkce then
        code_verifier = kv_dict:get("oidc:pkce:" .. state)
        if code_verifier then
            kv_dict:delete("oidc:pkce:" .. state)
        end
    end

    -- Exchange code for tokens
    local token_response, token_err = exchange_code(discovery, code, code_verifier)
    if not token_response then
        ngx.log(ngx.ERR, "[npo:auth:oidc] token exchange failed: ", token_err)
        ngx.status = 502
        ngx.header["Content-Type"] = "application/json"
        ngx.say(cjson.encode({ error = "token exchange failed" }))
        return ngx.exit(502)
    end

    -- Validate ID token if present
    local claims = {}
    if token_response.id_token then
        local id_claims, id_err = validate_id_token(token_response.id_token, discovery)
        if not id_claims then
            ngx.log(ngx.ERR, "[npo:auth:oidc] id_token validation failed: ", id_err)
            ngx.status = 401
            ngx.header["Content-Type"] = "application/json"
            ngx.say(cjson.encode({ error = "invalid id_token" }))
            return ngx.exit(401)
        end
        claims = id_claims
    end

    -- Store access_token in claims for potential later use
    claims._access_token = token_response.access_token
    if token_response.refresh_token then
        claims._refresh_token = token_response.refresh_token
    end

    -- Create session
    local session_id, sess_err = create_session(claims)
    if not session_id then
        ngx.log(ngx.ERR, "[npo:auth:oidc] session creation failed: ", sess_err)
        ngx.status = 500
        ngx.header["Content-Type"] = "application/json"
        ngx.say(cjson.encode({ error = "session creation failed" }))
        return ngx.exit(500)
    end

    set_session_cookie(session_id)

    -- Determine redirect target
    local redirect_target = config.post_login_redirect
    if state then
        -- State may encode the original requested URL
        local state_data = kv_dict:get("oidc:state_redirect:" .. state)
        if state_data then
            redirect_target = state_data
            kv_dict:delete("oidc:state_redirect:" .. state)
        end
    end

    -- Track in metrics
    local metrics_dict = ngx.shared.npo_metrics
    if metrics_dict then
        metrics_dict:incr("auth:oidc:logins", 1, 0)
    end

    return ngx.redirect(redirect_target)
end

--- Handle logout.
function _M.handle_logout()
    local session_id = get_session_cookie()
    if session_id then
        destroy_session(session_id)
    end
    clear_session_cookie()

    -- Optionally redirect to provider's end_session_endpoint
    local discovery = get_discovery()
    if discovery and discovery.end_session_endpoint then
        local logout_url = discovery.end_session_endpoint ..
            "?client_id=" .. ngx.escape_uri(config.client_id) ..
            "&post_logout_redirect_uri=" .. ngx.escape_uri(config.post_login_redirect)
        return ngx.redirect(logout_url)
    end

    ngx.header["Content-Type"] = "application/json"
    ngx.say(cjson.encode({ status = "logged out" }))
end

--- Access phase handler.
-- Checks for a valid session. If none, initiates the authorization code flow.
function _M.access()
    local uri = ngx.var.uri

    -- Handle callback
    if uri == config.redirect_uri then
        return _M.handle_callback()
    end

    -- Handle logout
    if uri == config.logout_path then
        return _M.handle_logout()
    end

    -- Check for existing session
    local session_id = get_session_cookie()
    if session_id then
        local session = get_session(session_id)
        if session and session.claims then
            -- Valid session: store claims in ngx.ctx
            ngx.ctx.oidc_claims = session.claims

            -- Set upstream headers from claims
            if session.claims.sub then
                ngx.req.set_header("X-User-ID", session.claims.sub)
            end
            if session.claims.email then
                ngx.req.set_header("X-User-Email", session.claims.email)
            end
            if session.claims.name then
                ngx.req.set_header("X-User-Name", session.claims.name)
            end

            return  -- session valid, proceed with request
        end
        -- Session expired or invalid, clear cookie
        clear_session_cookie()
    end

    -- No valid session: redirect to authorization endpoint
    local discovery, disc_err = get_discovery()
    if not discovery then
        ngx.log(ngx.ERR, "[npo:auth:oidc] discovery failed: ", disc_err)
        ngx.status = 502
        ngx.header["Content-Type"] = "application/json"
        ngx.say(cjson.encode({ error = "identity provider unavailable" }))
        return ngx.exit(502)
    end

    -- Generate state and nonce
    local state = random_string(32)
    local nonce = random_string(32)

    -- Store state for CSRF validation (60 second TTL)
    kv_dict:set("oidc:state:" .. state, "1", 60)

    -- Store the original URI so we can redirect back after login
    kv_dict:set("oidc:state_redirect:" .. state, uri, 60)

    -- Generate PKCE pair if enabled
    local pkce_challenge
    if config.pkce then
        local verifier, challenge = generate_pkce_pair()
        kv_dict:set("oidc:pkce:" .. state, verifier, 60)
        pkce_challenge = challenge
    end

    local auth_url = build_auth_url(discovery, state, nonce, pkce_challenge)

    -- Track in metrics
    local metrics_dict = ngx.shared.npo_metrics
    if metrics_dict then
        metrics_dict:incr("auth:oidc:redirects", 1, 0)
    end

    return ngx.redirect(auth_url)
end

--- Get session data for the current request (if available).
function _M.get_session_claims()
    return ngx.ctx.oidc_claims
end

return _M
