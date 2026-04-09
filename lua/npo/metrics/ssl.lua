-- NPO Metrics - SSL/TLS Statistics
-- Track TLS version, cipher suite, and session reuse counters

local cjson = require("cjson.safe")

local _M = {}

local metrics_dict = ngx.shared.npo_metrics

-- Collect SSL metrics for the current request (called from log_by_lua)
function _M.collect()
    local protocol = ngx.var.ssl_protocol
    if not protocol or protocol == "" then
        return  -- not an SSL connection
    end

    -- Total handshakes
    metrics_dict:incr("ssl:handshakes", 1, 0)

    -- Per-protocol version counter (e.g. TLSv1.2, TLSv1.3)
    metrics_dict:incr("ssl:protocol:" .. protocol, 1, 0)

    -- Per-cipher counter
    local cipher = ngx.var.ssl_cipher
    if cipher and cipher ~= "" then
        metrics_dict:incr("ssl:cipher:" .. cipher, 1, 0)
    end

    -- Session reuse
    local reused = ngx.var.ssl_session_reused
    if reused == "r" then
        metrics_dict:incr("ssl:session_reuses", 1, 0)
    end
end

-- Get aggregated SSL stats
function _M.get_stats()
    local stats = {
        handshakes     = metrics_dict:get("ssl:handshakes") or 0,
        session_reuses = metrics_dict:get("ssl:session_reuses") or 0,
        protocols      = {},
        ciphers        = {},
    }

    -- Scan for protocol and cipher keys
    local keys = metrics_dict:get_keys(1024)
    for _, key in ipairs(keys) do
        local proto = key:match("^ssl:protocol:(.+)$")
        if proto then
            stats.protocols[proto] = metrics_dict:get(key) or 0
        end

        local cipher = key:match("^ssl:cipher:(.+)$")
        if cipher then
            stats.ciphers[cipher] = metrics_dict:get(key) or 0
        end
    end

    return stats
end

-- Internal API handler
function _M.handle_internal_api()
    if ngx.req.get_method() ~= "GET" then
        ngx.status = 405
        ngx.header["Content-Type"] = "application/json"
        ngx.say(cjson.encode({ error = "method not allowed" }))
        return
    end

    ngx.header["Content-Type"] = "application/json"
    ngx.say(cjson.encode(_M.get_stats()))
end

return _M
