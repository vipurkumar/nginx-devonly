-- NPO Metrics Store
-- Stores and retrieves per-upstream, per-server metrics in shared dict

local cjson = require("cjson.safe")

local _M = {}

local metrics_dict = ngx.shared.npo_metrics

function _M.init_worker()
    ngx.log(ngx.INFO, "[npo:metrics] metrics store initialized on worker ", ngx.worker.id())
end

-- Record a single request metric
function _M.record_request(upstream_name, server_addr, data)
    local prefix = upstream_name .. ":" .. server_addr

    -- Increment request count
    metrics_dict:incr(prefix .. ":requests", 1, 0)

    -- Increment status code bucket
    local status_bucket
    local status = data.status or 0
    if status >= 200 and status < 300 then
        status_bucket = "2xx"
    elseif status >= 300 and status < 400 then
        status_bucket = "3xx"
    elseif status >= 400 and status < 500 then
        status_bucket = "4xx"
    elseif status >= 500 then
        status_bucket = "5xx"
    else
        status_bucket = "other"
    end
    metrics_dict:incr(prefix .. ":" .. status_bucket, 1, 0)

    -- Update response time (EWMA with alpha=0.3)
    local rt = data.response_time or 0
    local current_avg = metrics_dict:get(prefix .. ":response_time_avg")
    if current_avg then
        local new_avg = current_avg * 0.7 + rt * 0.3
        metrics_dict:set(prefix .. ":response_time_avg", new_avg)
    else
        metrics_dict:set(prefix .. ":response_time_avg", rt)
    end

    -- Track max response time
    local current_max = metrics_dict:get(prefix .. ":response_time_max") or 0
    if rt > current_max then
        metrics_dict:set(prefix .. ":response_time_max", rt)
    end

    -- Accumulate bytes
    metrics_dict:incr(prefix .. ":bytes_sent", data.bytes_sent or 0, 0)
    metrics_dict:incr(prefix .. ":bytes_received", data.bytes_received or 0, 0)

    -- Track active timestamp
    metrics_dict:set(prefix .. ":last_request", ngx.now())
end

-- Get metrics for a specific server
function _M.get_server_metrics(upstream_name, server_addr)
    local prefix = upstream_name .. ":" .. server_addr

    return {
        requests = metrics_dict:get(prefix .. ":requests") or 0,
        status_2xx = metrics_dict:get(prefix .. ":2xx") or 0,
        status_3xx = metrics_dict:get(prefix .. ":3xx") or 0,
        status_4xx = metrics_dict:get(prefix .. ":4xx") or 0,
        status_5xx = metrics_dict:get(prefix .. ":5xx") or 0,
        response_time_avg = metrics_dict:get(prefix .. ":response_time_avg") or 0,
        response_time_max = metrics_dict:get(prefix .. ":response_time_max") or 0,
        bytes_sent = metrics_dict:get(prefix .. ":bytes_sent") or 0,
        bytes_received = metrics_dict:get(prefix .. ":bytes_received") or 0,
        last_request = metrics_dict:get(prefix .. ":last_request") or 0,
    }
end

-- Get metrics for all servers in an upstream
function _M.get_upstream_metrics(upstream_name)
    local upstream_mod = require("npo.upstream")
    local servers = upstream_mod.get_servers(upstream_name)
    local result = {}

    for _, s in ipairs(servers) do
        local addr = s.addr or (s.host .. ":" .. s.port)
        result[addr] = _M.get_server_metrics(upstream_name, addr)
    end

    return result
end

-- Handle internal API
function _M.handle_internal_api()
    local args = ngx.req.get_uri_args()
    local upstream_name = args.upstream

    -- Prometheus format export
    if args.format == "prometheus" then
        local prometheus = require("npo.metrics.prometheus")
        ngx.header["Content-Type"] = "text/plain; version=0.0.4"
        ngx.say(prometheus.export())
        return
    end

    ngx.header["Content-Type"] = "application/json"

    if upstream_name then
        local metrics = _M.get_upstream_metrics(upstream_name)
        ngx.say(cjson.encode({ upstream = upstream_name, servers = metrics }))
    else
        -- Return metrics for all upstreams
        local upstream_mod = require("npo.upstream")
        local all = upstream_mod.get_all_upstreams()
        local result = {}
        for name, _ in pairs(all) do
            result[name] = _M.get_upstream_metrics(name)
        end
        ngx.say(cjson.encode(result))
    end
end

return _M
