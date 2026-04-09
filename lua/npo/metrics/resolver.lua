-- NPO Metrics - DNS Resolver Statistics
-- Track DNS query success/failure counts and latency via EWMA

local cjson = require("cjson.safe")

local _M = {}

local metrics_dict = ngx.shared.npo_metrics

-- Record the result of a DNS query
-- hostname: the queried hostname (for logging/debugging)
-- success: boolean indicating whether the query succeeded
-- latency_ms: query latency in milliseconds
function _M.record_query(hostname, success, latency_ms)
    metrics_dict:incr("resolver:queries", 1, 0)

    if success then
        metrics_dict:incr("resolver:successes", 1, 0)
    else
        metrics_dict:incr("resolver:failures", 1, 0)
    end

    -- EWMA latency: current * 0.7 + new * 0.3 (same pattern as store.lua)
    latency_ms = tonumber(latency_ms) or 0
    local current_avg = metrics_dict:get("resolver:latency_avg")
    if current_avg then
        local new_avg = current_avg * 0.7 + latency_ms * 0.3
        metrics_dict:set("resolver:latency_avg", new_avg)
    else
        metrics_dict:set("resolver:latency_avg", latency_ms)
    end
end

-- Get aggregated resolver stats
function _M.get_stats()
    return {
        queries     = metrics_dict:get("resolver:queries") or 0,
        successes   = metrics_dict:get("resolver:successes") or 0,
        failures    = metrics_dict:get("resolver:failures") or 0,
        latency_avg = metrics_dict:get("resolver:latency_avg") or 0,
    }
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
