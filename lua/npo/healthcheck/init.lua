-- NPO Active Health Check - Orchestrator
-- Runs periodic health probes against upstream servers

local cjson = require("cjson.safe")
local http_checker = require("npo.healthcheck.http")
local tcp_checker = require("npo.healthcheck.tcp")
local grpc_checker = require("npo.healthcheck.grpc")
local state = require("npo.healthcheck.state")

local _M = {}

local upstream_state = ngx.shared.npo_upstream_state
local locks = ngx.shared.npo_locks

-- Health check configurations: { upstream_name = config_table }
local checkers = {}

-- Register a health check for an upstream group
function _M.configure(config)
    if not config.upstream then
        return nil, "upstream name is required"
    end

    local defaults = {
        type = "http",
        interval = 5,
        unhealthy_interval = 2,
        timeout = 3,
        fall = 3,
        rise = 2,
        jitter = 0,           -- random delay in ms added to interval
        mandatory = false,     -- mark servers unhealthy until first check passes
        mandatory_persistent = false,  -- persist health state across reloads
        http = {
            path = "/health",
            expected_statuses = { 200 },
            headers = {},
            match = nil,       -- { headers = { name = regex }, body = regex }
        },
        tcp = {
            port = nil,  -- uses upstream server port
        },
        grpc = {
            service = "",
            tls = false,
            tls_verify = false,
            strict = false,
        },
        udp = {
            port = nil,
            send = nil,
            expect = nil,
        },
    }

    -- Merge config with defaults
    local merged = {}
    for k, v in pairs(defaults) do
        merged[k] = v
    end
    for k, v in pairs(config) do
        if type(v) == "table" and type(defaults[k]) == "table" then
            merged[k] = {}
            for dk, dv in pairs(defaults[k]) do
                merged[k][dk] = dv
            end
            for ck, cv in pairs(v) do
                merged[k][ck] = cv
            end
        else
            merged[k] = v
        end
    end

    checkers[config.upstream] = merged

    -- Persist config to shared dict so other workers can read it
    local json_config = cjson.encode(merged)
    upstream_state:set("hc_config:" .. config.upstream, json_config)

    ngx.log(ngx.INFO, "[npo:healthcheck] configured health check for upstream '",
        config.upstream, "' type=", merged.type, " interval=", merged.interval, "s")

    -- Mandatory mode: mark all servers as unhealthy until first check passes
    if merged.mandatory then
        local servers_json = upstream_state:get("servers:" .. config.upstream)
        if servers_json then
            local servers = cjson.decode(servers_json)
            for _, s in ipairs(servers or {}) do
                local addr = s.addr or (s.host .. ":" .. s.port)
                local health = state.get_server_health(config.upstream, addr)
                if health.status == "unknown" then
                    health.status = "unhealthy"
                    health.fail_count = merged.fall
                    state.set_server_health(config.upstream, addr, health)
                    ngx.log(ngx.INFO, "[npo:healthcheck] mandatory: ", config.upstream,
                        "/", addr, " starts as unhealthy until first check passes")
                end
            end
        end
    end

    return true
end

-- Run a single health check probe against one server
local function check_server(config, server)
    local ok, err, status

    if config.type == "http" then
        ok, err, status = http_checker.check(server, config)
    elseif config.type == "tcp" then
        ok, err, status = tcp_checker.check(server, config)
    elseif config.type == "grpc" then
        ok, err, status = grpc_checker.check(server, config)
    elseif config.type == "udp" then
        local udp_checker = require("npo.healthcheck.udp")
        ok, err, status = udp_checker.check(server, config)
    else
        return nil, "unsupported check type: " .. config.type
    end

    return ok, err, status
end

-- Process health check result: update counters and determine health state
local function process_result(upstream_name, server_addr, ok, err)
    local current = state.get_server_health(upstream_name, server_addr)

    if ok then
        -- Success: increment success counter, reset fail counter
        current.success_count = (current.success_count or 0) + 1
        current.fail_count = 0
        current.last_check_time = ngx.now()
        current.last_error = nil

        local config = checkers[upstream_name]
        if current.success_count >= (config and config.rise or 2) then
            if current.status ~= "healthy" then
                ngx.log(ngx.NOTICE, "[npo:healthcheck] ", upstream_name, "/",
                    server_addr, " is now HEALTHY after ", current.success_count, " successes")
                current.recovered_at = ngx.now()  -- for slow start
            end
            current.status = "healthy"
        end
    else
        -- Failure: increment fail counter, reset success counter
        current.fail_count = (current.fail_count or 0) + 1
        current.success_count = 0
        current.last_check_time = ngx.now()
        current.last_error = err

        local config = checkers[upstream_name]
        if current.fail_count >= (config and config.fall or 3) then
            if current.status ~= "unhealthy" then
                ngx.log(ngx.WARN, "[npo:healthcheck] ", upstream_name, "/",
                    server_addr, " is now UNHEALTHY after ", current.fail_count,
                    " failures: ", err)
            end
            current.status = "unhealthy"
        end
    end

    state.set_server_health(upstream_name, server_addr, current)
end

-- Run health checks for all servers in an upstream group
local function run_checks(premature, upstream_name)
    if premature then
        return
    end

    local config = checkers[upstream_name]
    if not config then
        return
    end

    -- Get server list from upstream registry
    local servers_json = upstream_state:get("servers:" .. upstream_name)
    if not servers_json then
        -- Reschedule
        local interval = config.interval
        ngx.timer.at(interval, run_checks, upstream_name)
        return
    end

    local servers = cjson.decode(servers_json)
    if not servers then
        ngx.timer.at(config.interval, run_checks, upstream_name)
        return
    end

    -- Check each server
    for _, server in ipairs(servers) do
        local addr = server.addr or (server.host .. ":" .. server.port)

        -- Skip servers marked as administratively down
        if not server.down then
            local ok, err = check_server(config, server)
            process_result(upstream_name, addr, ok, err)
        end
    end

    -- Determine next check interval
    -- Use unhealthy_interval if any server is unhealthy
    local interval = config.interval
    local health_data = state.get_upstream_health(upstream_name)
    if health_data then
        for _, h in pairs(health_data) do
            if h.status == "unhealthy" then
                interval = config.unhealthy_interval or config.interval
                break
            end
        end
    end

    -- Add jitter to prevent thundering herd
    local jitter = config.jitter or 0
    if jitter > 0 then
        interval = interval + math.random() * jitter / 1000
    end

    -- Reschedule
    local ok, err = ngx.timer.at(interval, run_checks, upstream_name)
    if not ok then
        ngx.log(ngx.ERR, "[npo:healthcheck] failed to reschedule timer for '",
            upstream_name, "': ", err)
    end
end

-- Initialize health checks (called from init_worker_by_lua)
function _M.init_worker()
    -- Only worker 0 runs health checks to avoid duplicate probes
    if ngx.worker.id() ~= 0 then
        ngx.log(ngx.DEBUG, "[npo:healthcheck] skipping init on worker ", ngx.worker.id())
        return
    end

    ngx.log(ngx.INFO, "[npo:healthcheck] initializing on worker 0")

    -- Load persisted health state if any upstream has mandatory_persistent
    state.load_health_state()

    -- Load any persisted health check configs
    local keys = upstream_state:get_keys(1024)
    for _, key in ipairs(keys) do
        local prefix = "hc_config:"
        if key:sub(1, #prefix) == prefix then
            local name = key:sub(#prefix + 1)
            local json = upstream_state:get(key)
            if json then
                local config = cjson.decode(json)
                if config then
                    checkers[name] = config
                end
            end
        end
    end

    -- Start timers for all configured health checks
    local has_persistent = false
    for name, config in pairs(checkers) do
        ngx.log(ngx.INFO, "[npo:healthcheck] starting health check timer for '", name, "'")
        local ok, err = ngx.timer.at(0, run_checks, name)
        if not ok then
            ngx.log(ngx.ERR, "[npo:healthcheck] failed to start timer for '", name, "': ", err)
        end
        if config.mandatory_persistent then
            has_persistent = true
        end
    end

    -- Periodic health state persistence (every 30s) when any upstream has mandatory_persistent
    if has_persistent then
        local function persist_health(premature)
            if premature then return end
            state.save_health_state()
            ngx.timer.at(30, persist_health)
        end
        ngx.timer.at(30, persist_health)
    end
end

-- Handle internal API requests from control plane
function _M.handle_internal_api()
    local method = ngx.req.get_method()
    local uri = ngx.var.uri

    if method == "GET" then
        local args = ngx.req.get_uri_args()
        local upstream_filter = args.upstream

        if upstream_filter then
            -- Return health for a specific upstream
            local json = upstream_state:get("health:" .. upstream_filter)
            local health_data = json and cjson.decode(json) or {}
            -- Calculate overall status
            local overall = "healthy"
            for _, h in pairs(health_data) do
                if h.status == "unhealthy" then
                    overall = "unhealthy"
                    break
                end
            end
            ngx.header["Content-Type"] = "application/json"
            ngx.say(cjson.encode({
                upstream = upstream_filter,
                status = overall,
                servers = health_data,
            }))
        else
            -- Return all health check states
            local all_health = {}
            local keys = upstream_state:get_keys(1024)
            for _, key in ipairs(keys) do
                local prefix = "health:"
                if key:sub(1, #prefix) == prefix then
                    local name = key:sub(#prefix + 1)
                    local json = upstream_state:get(key)
                    if json then
                        all_health[name] = cjson.decode(json)
                    end
                end
            end
            ngx.header["Content-Type"] = "application/json"
            ngx.say(cjson.encode(all_health))
        end

    elseif method == "POST" then
        -- Configure a new health check
        ngx.req.read_body()
        local body = ngx.req.get_body_data()
        if not body then
            ngx.status = 400
            ngx.say(cjson.encode({ error = "missing request body" }))
            return
        end

        local config = cjson.decode(body)
        if not config then
            ngx.status = 400
            ngx.say(cjson.encode({ error = "invalid JSON" }))
            return
        end

        local ok, err = _M.configure(config)
        if not ok then
            ngx.status = 400
            ngx.say(cjson.encode({ error = err }))
            return
        end

        -- Start the timer if we're on worker 0
        if ngx.worker.id() == 0 then
            ngx.timer.at(0, run_checks, config.upstream)
        end

        ngx.status = 201
        ngx.header["Content-Type"] = "application/json"
        ngx.say(cjson.encode({ status = "configured", upstream = config.upstream }))
    else
        ngx.status = 405
        ngx.say(cjson.encode({ error = "method not allowed" }))
    end
end

-- Handle public health status API
function _M.handle_status_api()
    local all_health = state.get_all_health()
    ngx.header["Content-Type"] = "application/json"
    ngx.say(cjson.encode({
        status = "ok",
        upstreams = all_health,
    }))
end

return _M
