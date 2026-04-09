-- NPO Metrics - Shared Memory Slab Statistics
-- Report memory usage per shared dictionary (on-demand, no timer needed)

local cjson = require("cjson.safe")

local _M = {}

-- Shared dicts to monitor
local DICT_NAMES = {
    "npo_upstream_state",
    "npo_metrics",
    "npo_kv",
    "npo_locks",
    "npo_stream_state",
}

-- Collect stats for all monitored shared dicts
-- Uses dict:capacity() and dict:free_space() (OpenResty 1.25+)
function _M.collect_stats()
    local result = {}

    for _, name in ipairs(DICT_NAMES) do
        local dict = ngx.shared[name]
        if dict then
            local capacity = 0
            local free_space = 0

            if dict.capacity then
                capacity = dict:capacity()
            end
            if dict.free_space then
                free_space = dict:free_space()
            end

            local used = capacity - free_space
            local usage_pct = 0
            if capacity > 0 then
                usage_pct = (used / capacity) * 100
            end

            result[name] = {
                capacity   = capacity,
                free_space = free_space,
                used       = used,
                usage_pct  = math.floor(usage_pct * 100) / 100,  -- 2 decimal places
            }
        else
            result[name] = {
                capacity   = 0,
                free_space = 0,
                used       = 0,
                usage_pct  = 0,
                error      = "dict not found",
            }
        end
    end

    return result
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
    ngx.say(cjson.encode({ slabs = _M.collect_stats() }))
end

return _M
