-- NPO Metrics - Prometheus Exporter
-- Exports metrics in Prometheus text format

local upstream_mod = require("npo.upstream")
local store = require("npo.metrics.store")
local state = require("npo.healthcheck.state")

local _M = {}

local function fmt_metric(name, labels, value)
    local label_str = ""
    if labels and next(labels) then
        local parts = {}
        for k, v in pairs(labels) do
            table.insert(parts, k .. '="' .. tostring(v) .. '"')
        end
        label_str = "{" .. table.concat(parts, ",") .. "}"
    end
    return name .. label_str .. " " .. tostring(value)
end

function _M.export()
    local lines = {}

    -- Header
    table.insert(lines, "# HELP npo_upstream_requests_total Total requests per upstream server")
    table.insert(lines, "# TYPE npo_upstream_requests_total counter")

    table.insert(lines, "# HELP npo_upstream_response_time_avg Average response time (EWMA)")
    table.insert(lines, "# TYPE npo_upstream_response_time_avg gauge")

    table.insert(lines, "# HELP npo_upstream_health Server health status (1=healthy, 0=unhealthy)")
    table.insert(lines, "# TYPE npo_upstream_health gauge")

    table.insert(lines, "# HELP npo_upstream_backup Server backup status (1=backup, 0=primary)")
    table.insert(lines, "# TYPE npo_upstream_backup gauge")

    table.insert(lines, "# HELP npo_upstream_active_connections Active connections to server")
    table.insert(lines, "# TYPE npo_upstream_active_connections gauge")

    local balancer_base = require("npo.balancer.base")
    local all = upstream_mod.get_all_upstreams()

    for upstream_name, servers in pairs(all) do
        for _, server in ipairs(servers) do
            local addr = server.addr or (server.host .. ":" .. server.port)
            local labels = { upstream = upstream_name, server = addr }
            local m = store.get_server_metrics(upstream_name, addr)

            table.insert(lines, fmt_metric("npo_upstream_requests_total", labels, m.requests))
            table.insert(lines, fmt_metric("npo_upstream_status_2xx_total", labels, m.status_2xx))
            table.insert(lines, fmt_metric("npo_upstream_status_3xx_total", labels, m.status_3xx))
            table.insert(lines, fmt_metric("npo_upstream_status_4xx_total", labels, m.status_4xx))
            table.insert(lines, fmt_metric("npo_upstream_status_5xx_total", labels, m.status_5xx))
            table.insert(lines, fmt_metric("npo_upstream_response_time_avg", labels, m.response_time_avg))
            table.insert(lines, fmt_metric("npo_upstream_bytes_sent_total", labels, m.bytes_sent))
            table.insert(lines, fmt_metric("npo_upstream_bytes_received_total", labels, m.bytes_received))

            -- Health status
            local healthy = state.is_healthy(upstream_name, addr)
            table.insert(lines, fmt_metric("npo_upstream_health", labels, healthy and 1 or 0))

            -- Backup status
            table.insert(lines, fmt_metric("npo_upstream_backup", labels, server.backup and 1 or 0))

            -- Active connections
            local active = balancer_base.get_active_conn(upstream_name, addr)
            table.insert(lines, fmt_metric("npo_upstream_active_connections", labels, active))
        end
    end

    -- Status zone metrics
    table.insert(lines, "")
    table.insert(lines, "# HELP npo_server_zone_requests_total Total requests per server zone")
    table.insert(lines, "# TYPE npo_server_zone_requests_total counter")
    local zones_mod = require("npo.metrics.zones")
    local server_zones = zones_mod.get_server_zones()
    for zone_name, stats in pairs(server_zones) do
        local labels = { zone = zone_name }
        table.insert(lines, fmt_metric("npo_server_zone_requests_total", labels, stats.requests or 0))
        table.insert(lines, fmt_metric("npo_server_zone_status_2xx_total", labels, stats.status_2xx or 0))
        table.insert(lines, fmt_metric("npo_server_zone_status_3xx_total", labels, stats.status_3xx or 0))
        table.insert(lines, fmt_metric("npo_server_zone_status_4xx_total", labels, stats.status_4xx or 0))
        table.insert(lines, fmt_metric("npo_server_zone_status_5xx_total", labels, stats.status_5xx or 0))
    end

    -- SSL metrics
    table.insert(lines, "")
    table.insert(lines, "# HELP npo_ssl_handshakes_total Total SSL handshakes")
    table.insert(lines, "# TYPE npo_ssl_handshakes_total counter")
    local ssl_mod = require("npo.metrics.ssl")
    local ssl_stats = ssl_mod.get_stats()
    table.insert(lines, fmt_metric("npo_ssl_handshakes_total", {}, ssl_stats.handshakes or 0))
    table.insert(lines, fmt_metric("npo_ssl_session_reuses_total", {}, ssl_stats.session_reuses or 0))
    if ssl_stats.protocols then
        for version, count in pairs(ssl_stats.protocols) do
            table.insert(lines, fmt_metric("npo_ssl_protocols", { version = version }, count))
        end
    end

    -- Resolver metrics
    table.insert(lines, "")
    table.insert(lines, "# HELP npo_resolver_queries_total Total DNS queries")
    table.insert(lines, "# TYPE npo_resolver_queries_total counter")
    local resolver_mod = require("npo.metrics.resolver")
    local resolver_stats = resolver_mod.get_stats()
    table.insert(lines, fmt_metric("npo_resolver_queries_total", {}, resolver_stats.queries or 0))
    table.insert(lines, fmt_metric("npo_resolver_successes_total", {}, resolver_stats.successes or 0))
    table.insert(lines, fmt_metric("npo_resolver_failures_total", {}, resolver_stats.failures or 0))

    -- Cache metrics
    table.insert(lines, "")
    table.insert(lines, "# HELP npo_cache_responses_total Cache responses by status")
    table.insert(lines, "# TYPE npo_cache_responses_total counter")
    local cache_mod = require("npo.metrics.cache")
    local cache_stats = cache_mod.get_stats()
    for status_name, count in pairs(cache_stats) do
        if status_name ~= "total" then
            table.insert(lines, fmt_metric("npo_cache_responses_total", { status = status_name }, count))
        end
    end

    -- Slab/shared memory metrics
    table.insert(lines, "")
    table.insert(lines, "# HELP npo_shared_dict_capacity_bytes Shared dict total capacity")
    table.insert(lines, "# TYPE npo_shared_dict_capacity_bytes gauge")
    table.insert(lines, "# HELP npo_shared_dict_free_bytes Shared dict free space")
    table.insert(lines, "# TYPE npo_shared_dict_free_bytes gauge")
    local slab_mod = require("npo.metrics.slab")
    local slab_stats = slab_mod.collect_stats()
    for dict_name, stats in pairs(slab_stats) do
        local labels = { dict = dict_name }
        table.insert(lines, fmt_metric("npo_shared_dict_capacity_bytes", labels, stats.capacity or 0))
        table.insert(lines, fmt_metric("npo_shared_dict_free_bytes", labels, stats.free_space or 0))
    end

    -- Worker metrics
    table.insert(lines, "")
    table.insert(lines, "# HELP npo_worker_requests_total Requests processed per worker")
    table.insert(lines, "# TYPE npo_worker_requests_total counter")
    local workers_mod = require("npo.metrics.workers")
    local worker_data = workers_mod.get_stats()
    if worker_data.workers then
        for wid, stats in pairs(worker_data.workers) do
            table.insert(lines, fmt_metric("npo_worker_requests_total", { worker = tostring(wid) }, stats.requests or 0))
        end
    end

    return table.concat(lines, "\n") .. "\n"
end

return _M
