-- NPO Upstream Balancer
-- balancer_by_lua handler - selects healthy upstream servers
-- Supports pluggable algorithms via npo.balancer.base

local cjson = require("cjson.safe")
local balancer = require("ngx.balancer")
local state = require("npo.healthcheck.state")
local balancer_base = require("npo.balancer.base")

-- Load algorithm modules so they self-register with base
require("npo.balancer.least_time")
require("npo.balancer.sticky")

local _M = {}

local upstream_state = ngx.shared.npo_upstream_state

-- Simple weighted round-robin index per upstream (worker-local)
local rr_index = {}

-- Calculate effective weight for slow start
local function calculate_effective_weight(server, upstream_name)
    local weight = server.weight or 1
    local slow_start = server.slow_start or 0
    if slow_start <= 0 then
        return weight
    end

    local addr = server.addr or (server.host .. ":" .. server.port)
    local health = state.get_server_health(upstream_name, addr)
    if health.recovered_at then
        local elapsed = ngx.now() - health.recovered_at
        if elapsed >= slow_start then
            return weight  -- ramp complete
        end
        -- Linear ramp: 1 to weight over slow_start seconds
        return math.max(1, math.floor(weight * elapsed / slow_start))
    end

    return weight
end

-- Get healthy servers for an upstream
-- Supports: backup servers, connection draining, max_conns, slow start
local function get_healthy_servers(upstream_name)
    local json = upstream_state:get("servers:" .. upstream_name)
    if not json then
        return nil, "no servers configured for upstream: " .. upstream_name
    end

    local servers = cjson.decode(json)
    if not servers or #servers == 0 then
        return nil, "no servers configured for upstream: " .. upstream_name
    end

    local primary_healthy = {}
    local backup_healthy = {}
    local draining_servers = {}  -- addr -> server (for sticky session drain)

    for _, server in ipairs(servers) do
        if server.down then
            -- Skip administratively down servers entirely
        elseif server.drain then
            -- Draining: exclude from normal pool, but available for sticky sessions
            local addr = server.addr or (server.host .. ":" .. server.port)
            draining_servers[addr] = server
        else
            local addr = server.addr or (server.host .. ":" .. server.port)
            local healthy = state.is_healthy(upstream_name, addr)

            -- max_conns enforcement
            local at_max = false
            local max_c = server.max_conns or 0
            if max_c > 0 and healthy then
                local active = balancer_base.get_active_conn(upstream_name, addr)
                if active >= max_c then
                    at_max = true
                end
            end

            if healthy and not at_max then
                -- Calculate effective weight for slow start
                server.effective_weight = calculate_effective_weight(server, upstream_name)

                if server.backup then
                    table.insert(backup_healthy, server)
                else
                    table.insert(primary_healthy, server)
                end
            end
        end
    end

    -- Store draining servers in context for sticky algorithms
    ngx.ctx.npo_draining_servers = draining_servers

    -- Use primary if available, otherwise backup
    local result = nil
    if #primary_healthy > 0 then
        result = primary_healthy
    elseif #backup_healthy > 0 then
        result = backup_healthy
    end

    if result and #result > 0 then
        return result
    end

    -- Fallback: if all servers are unhealthy/at-max, return all non-down, non-drain servers
    local fallback = {}
    for _, server in ipairs(servers) do
        if not server.down and not server.drain then
            server.effective_weight = server.weight or 1
            table.insert(fallback, server)
        end
    end

    if #fallback == 0 then
        return nil, "all servers are down for upstream: " .. upstream_name
    end

    return fallback
end

-- Weighted round-robin selection (the built-in default)
local function weighted_round_robin(upstream_name, servers)
    if not rr_index[upstream_name] then
        rr_index[upstream_name] = 0
    end

    -- Build weighted list (uses effective_weight from slow start, falls back to weight)
    local total_weight = 0
    for _, s in ipairs(servers) do
        total_weight = total_weight + (s.effective_weight or s.weight or 1)
    end

    rr_index[upstream_name] = (rr_index[upstream_name] % total_weight) + 1
    local current = rr_index[upstream_name]

    local running = 0
    for _, s in ipairs(servers) do
        running = running + (s.effective_weight or s.weight or 1)
        if current <= running then
            return s
        end
    end

    -- Fallback
    return servers[1]
end

-- Register the built-in round_robin algorithm
balancer_base.register("round_robin", {
    select = function(upstream_name, servers, _config)
        return weighted_round_robin(upstream_name, servers)
    end,
})

-- Register a built-in least_conn algorithm (simpler cousin of least_time)
balancer_base.register("least_conn", {
    select = function(upstream_name, servers, _config)
        if #servers == 1 then
            return servers[1]
        end

        local best = nil
        local best_conn = math.huge

        for _, s in ipairs(servers) do
            local addr = s.addr or (s.host .. ":" .. s.port)
            local conn = balancer_base.get_active_conn(upstream_name, addr)
            if conn < best_conn then
                best_conn = conn
                best = s
            end
        end

        return best or servers[1]
    end,
})

-- Register a built-in ip_hash algorithm
balancer_base.register("ip_hash", {
    select = function(_upstream_name, servers, _config)
        if #servers == 1 then
            return servers[1]
        end

        local ip = ngx.var.remote_addr or "127.0.0.1"
        local hash = 5381
        for i = 1, #ip do
            hash = ((hash * 33) + ip:byte(i)) % 2147483647
        end
        local idx = (hash % #servers) + 1
        return servers[idx]
    end,
})

--- Extract host and port from a server object, resolving hostnames to IPs
--- via the DNS cache in shared dict (populated by access_by_lua phase).
local function resolve_host_port(server)
    local host = server.host or server.addr
    local port = server.port or 80

    if not server.host and server.addr then
        local h, p = server.addr:match("^(.+):(%d+)$")
        if h then
            host = h
            port = tonumber(p)
        end
    end

    -- balancer_by_lua cannot use cosocket APIs, so look up cached DNS
    if host and not host:match("^%d+%.%d+%.%d+%.%d+$") then
        local cached_ip = upstream_state:get("dns:" .. host)
        if cached_ip then
            host = cached_ip
        end
    end

    return host, port
end

--- Resolve a hostname and cache the result in shared dict.
--- Must be called from a phase that allows cosocket (e.g. access, timer).
function _M.resolve_and_cache(hostname)
    if not hostname or hostname:match("^%d+%.%d+%.%d+%.%d+$") then
        return hostname
    end

    local resolver = require("resty.dns.resolver")
    local r, r_err = resolver:new({
        nameservers = { "127.0.0.11" },
        retrans = 2,
        timeout = 2000,
    })
    if not r then
        ngx.log(ngx.WARN, "[npo:balancer] failed to create resolver: ", r_err)
        return hostname
    end

    local answers, dns_err = r:query(hostname, nil, {})
    if answers and not answers.errcode then
        for _, ans in ipairs(answers) do
            if ans.address then
                upstream_state:set("dns:" .. hostname, ans.address, 30)  -- TTL 30s
                return ans.address
            end
        end
    else
        ngx.log(ngx.WARN, "[npo:balancer] DNS resolve failed for ", hostname, ": ", dns_err or (answers and answers.errstr))
    end

    return hostname
end

-- Main balancer entry point
function _M.balance()
    -- Determine which upstream group to use
    -- Default to "backend" unless set by a prior phase
    local upstream_name = ngx.ctx.npo_upstream or "backend"

    local servers, err = get_healthy_servers(upstream_name)
    if not servers then
        ngx.log(ngx.ERR, "[npo:balancer] ", err)
        return ngx.exit(502)
    end

    -- Read balancer configuration for this upstream
    local config = balancer_base.get_config(upstream_name)

    -- Select a server using the configured algorithm
    local server, select_err = balancer_base.select(upstream_name, servers, config)
    if not server then
        ngx.log(ngx.ERR, "[npo:balancer] algorithm selection failed: ",
                select_err or "unknown error")
        -- Ultimate fallback to first healthy server
        server = servers[1]
    end

    local host, port = resolve_host_port(server)

    -- Set the peer
    local ok, set_err = balancer.set_current_peer(host, port)
    if not ok then
        ngx.log(ngx.ERR, "[npo:balancer] failed to set peer ",
                host, ":", port, ": ", set_err)
        return ngx.exit(502)
    end

    -- Store selected server in context for metrics and active conn tracking
    local addr = host .. ":" .. port
    ngx.ctx.npo_upstream_addr = addr
    ngx.ctx.npo_upstream_name = upstream_name

    -- Track active connections (increment now, decrement in log phase)
    balancer_base.incr_active_conn(upstream_name, addr)
    ngx.ctx.npo_active_conn_tracked = true

    -- Configure retries
    local max_retries = #servers - 1
    if max_retries > 0 then
        balancer.set_more_tries(1)
    end
end

--- Called from log_by_lua to decrement active connection counters.
function _M.log()
    if not ngx.ctx.npo_active_conn_tracked then
        return
    end

    local upstream_name = ngx.ctx.npo_upstream_name
    local upstream_addr = ngx.ctx.npo_upstream_addr

    if upstream_name and upstream_addr then
        balancer_base.decr_active_conn(upstream_name, upstream_addr)
    end
end

return _M
