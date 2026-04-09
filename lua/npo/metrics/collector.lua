-- NPO Metrics Collector
-- Runs in log_by_lua to collect per-request metrics and passive health checks

local cjson = require("cjson.safe")
local store = require("npo.metrics.store")
local passive = require("npo.healthcheck.passive")

local _M = {}

local upstream_state = ngx.shared.npo_upstream_state

function _M.collect()
    local upstream_addr = ngx.ctx.npo_upstream_addr
    local upstream_name = ngx.ctx.npo_upstream_name

    if not upstream_addr or not upstream_name then
        return
    end

    local status = ngx.status
    local request_time = ngx.var.request_time or 0
    local upstream_response_time = ngx.var.upstream_response_time or 0
    local bytes_sent = ngx.var.bytes_sent or 0
    local bytes_received = ngx.var.request_length or 0

    -- Convert to numbers
    request_time = tonumber(request_time) or 0
    upstream_response_time = tonumber(upstream_response_time) or 0
    bytes_sent = tonumber(bytes_sent) or 0
    bytes_received = tonumber(bytes_received) or 0

    -- Record metrics
    store.record_request(upstream_name, upstream_addr, {
        status = status,
        response_time = upstream_response_time,
        bytes_sent = bytes_sent,
        bytes_received = bytes_received,
    })

    -- Passive health check: track failures from real traffic
    local server = _M._find_server(upstream_name, upstream_addr)
    if server and server.max_fails and server.max_fails > 0 then
        if status >= 500 or status == 0 or ngx.ctx.npo_upstream_connect_error then
            passive.record_failure(upstream_name, upstream_addr,
                server.max_fails, server.fail_timeout or 10)
        else
            passive.record_success(upstream_name, upstream_addr)
        end
    end

    -- Track per-worker request stats
    local workers = require("npo.metrics.workers")
    workers.record_request()
end

-- Look up server config to get max_fails/fail_timeout
function _M._find_server(upstream_name, server_addr)
    local json = upstream_state:get("servers:" .. upstream_name)
    if not json then return nil end
    local servers = cjson.decode(json)
    if not servers then return nil end
    for _, s in ipairs(servers) do
        local addr = s.addr or (s.host .. ":" .. s.port)
        if addr == server_addr then
            return s
        end
    end
    return nil
end

return _M
