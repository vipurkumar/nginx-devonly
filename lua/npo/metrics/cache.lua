-- NPO Metrics - Cache Statistics
-- Track proxy cache hit/miss/bypass/expired/stale/updating/revalidated counts

local cjson = require("cjson.safe")

local _M = {}

local metrics_dict = ngx.shared.npo_metrics

-- Valid upstream_cache_status values (lowercased)
local VALID_STATUSES = {
    hit          = true,
    miss         = true,
    expired      = true,
    bypass       = true,
    stale        = true,
    updating     = true,
    revalidated  = true,
}

-- Collect cache metrics for the current request (called from log_by_lua)
function _M.collect()
    local cache_status = ngx.var.upstream_cache_status
    if not cache_status or cache_status == "" then
        return  -- no cache involvement
    end

    local status_lower = cache_status:lower()
    if not VALID_STATUSES[status_lower] then
        return
    end

    metrics_dict:incr("cache:" .. status_lower, 1, 0)
    metrics_dict:incr("cache:total", 1, 0)
end

-- Get aggregated cache stats
function _M.get_stats()
    return {
        hit         = metrics_dict:get("cache:hit") or 0,
        miss        = metrics_dict:get("cache:miss") or 0,
        expired     = metrics_dict:get("cache:expired") or 0,
        bypass      = metrics_dict:get("cache:bypass") or 0,
        stale       = metrics_dict:get("cache:stale") or 0,
        updating    = metrics_dict:get("cache:updating") or 0,
        revalidated = metrics_dict:get("cache:revalidated") or 0,
        total       = metrics_dict:get("cache:total") or 0,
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
