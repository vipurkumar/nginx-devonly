-- NPO Passive Health Check
-- Tracks real traffic failures per server (5xx, connection errors).
-- After max_fails within fail_timeout, marks server unhealthy.
-- Auto-recovers after fail_timeout expires.

local cjson = require("cjson.safe")
local state = require("npo.healthcheck.state")

local _M = {}

local upstream_state = ngx.shared.npo_upstream_state

-- Record a failure for a server from real traffic
function _M.record_failure(upstream_name, server_addr, max_fails, fail_timeout)
    if not max_fails or max_fails <= 0 then
        return
    end

    local health = state.get_server_health(upstream_name, server_addr)

    -- Initialize passive tracking
    health.passive_fail_count = (health.passive_fail_count or 0) + 1
    if not health.passive_first_fail_at then
        health.passive_first_fail_at = ngx.now()
    end

    -- Check if the failure window has expired — reset if so
    local elapsed = ngx.now() - health.passive_first_fail_at
    if elapsed > fail_timeout then
        health.passive_fail_count = 1
        health.passive_first_fail_at = ngx.now()
    end

    -- Mark unhealthy if threshold reached
    if health.passive_fail_count >= max_fails then
        if health.passive_status ~= "unhealthy" then
            ngx.log(ngx.WARN, "[npo:healthcheck:passive] ", upstream_name, "/",
                server_addr, " is now UNHEALTHY after ", health.passive_fail_count,
                " traffic failures")
        end
        health.passive_status = "unhealthy"
        health.passive_unhealthy_at = ngx.now()
    end

    state.set_server_health(upstream_name, server_addr, health)
end

-- Record a success for a server (resets fail counter)
function _M.record_success(upstream_name, server_addr)
    local health = state.get_server_health(upstream_name, server_addr)
    if health.passive_fail_count and health.passive_fail_count > 0 then
        health.passive_fail_count = 0
        health.passive_first_fail_at = nil
        state.set_server_health(upstream_name, server_addr, health)
    end
end

-- Check and auto-recover servers whose fail_timeout has expired
function _M.check_recovery(upstream_name, servers)
    for _, server in ipairs(servers) do
        local fail_timeout = server.fail_timeout or 10
        local addr = server.addr or (server.host .. ":" .. server.port)
        local health = state.get_server_health(upstream_name, addr)

        if health.passive_status == "unhealthy" and health.passive_unhealthy_at then
            local elapsed = ngx.now() - health.passive_unhealthy_at
            if elapsed >= fail_timeout then
                ngx.log(ngx.NOTICE, "[npo:healthcheck:passive] ", upstream_name, "/",
                    addr, " auto-recovered after fail_timeout=", fail_timeout, "s")
                state.clear_passive_unhealthy(upstream_name, addr)
            end
        end
    end
end

-- Timer-based recovery checker (runs periodically on worker 0)
local function recovery_timer(premature)
    if premature then
        return
    end

    -- Scan all upstreams for passive recovery
    local keys = upstream_state:get_keys(1024)
    for _, key in ipairs(keys) do
        local prefix = "servers:"
        if key:sub(1, #prefix) == prefix then
            local name = key:sub(#prefix + 1)
            local json = upstream_state:get(key)
            if json then
                local servers = cjson.decode(json)
                if servers then
                    _M.check_recovery(name, servers)
                end
            end
        end
    end

    -- Reschedule every second
    ngx.timer.at(1, recovery_timer)
end

-- Initialize passive health check recovery timer (worker 0 only)
function _M.init_worker()
    if ngx.worker.id() ~= 0 then
        return
    end
    ngx.log(ngx.INFO, "[npo:healthcheck:passive] starting recovery timer on worker 0")
    ngx.timer.at(1, recovery_timer)
end

return _M
