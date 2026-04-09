-- NPO Stream Balancer
-- balancer_by_lua handler for stream (TCP/UDP) proxying
-- Simpler than HTTP balancer — no sticky sessions, supports round_robin,
-- least_conn, and ip_hash algorithms.

local cjson = require("cjson.safe")
local balancer = require("ngx.balancer")
local state = require("npo.healthcheck.state")

local _M = {}

local stream_state = ngx.shared.npo_stream_state

-- Worker-local round-robin index
local rr_index = {}

-- Active connection tracking
function _M.incr_active_conn(upstream_name, addr)
    local key = "stream_active:" .. upstream_name .. ":" .. addr
    return stream_state:incr(key, 1, 0)
end

function _M.decr_active_conn(upstream_name, addr)
    local key = "stream_active:" .. upstream_name .. ":" .. addr
    local val = stream_state:incr(key, -1, 0)
    if val and val < 0 then
        stream_state:set(key, 0)
        return 0
    end
    return val
end

function _M.get_active_conn(upstream_name, addr)
    local key = "stream_active:" .. upstream_name .. ":" .. addr
    return stream_state:get(key) or 0
end

-- Get available servers (non-down, respecting backup/max_conns)
local function get_available_servers(upstream_name)
    local json = stream_state:get("servers:" .. upstream_name)
    if not json then
        return nil, "no servers configured for stream upstream: " .. upstream_name
    end

    local servers = cjson.decode(json)
    if not servers or #servers == 0 then
        return nil, "no servers configured for stream upstream: " .. upstream_name
    end

    local primary = {}
    local backup = {}

    for _, server in ipairs(servers) do
        if not server.down then
            local addr = server.addr or (server.host .. ":" .. server.port)
            local healthy = state.is_healthy("stream:" .. upstream_name, addr)
            if not healthy and not server.down then
                -- skip unhealthy servers (but still consider them in fallback)
            else
                local at_max = false
                if server.max_conns and server.max_conns > 0 then
                    local active = _M.get_active_conn(upstream_name, addr)
                    if active >= server.max_conns then at_max = true end
                end
                if not at_max then
                    if server.backup then
                        table.insert(backup, server)
                    else
                        table.insert(primary, server)
                    end
                end
            end
        end
    end

    if #primary > 0 then return primary end
    if #backup > 0 then return backup end

    -- Fallback: all non-down servers (including unhealthy ones)
    local fallback = {}
    for _, s in ipairs(servers) do
        if not s.down then table.insert(fallback, s) end
    end
    if #fallback == 0 then
        return nil, "all servers are down for stream upstream: " .. upstream_name
    end
    return fallback
end

-- Weighted round-robin
local function weighted_rr(upstream_name, servers)
    if not rr_index[upstream_name] then rr_index[upstream_name] = 0 end

    local total = 0
    for _, s in ipairs(servers) do total = total + (s.weight or 1) end

    rr_index[upstream_name] = (rr_index[upstream_name] % total) + 1
    local current = rr_index[upstream_name]
    local running = 0
    for _, s in ipairs(servers) do
        running = running + (s.weight or 1)
        if current <= running then return s end
    end
    return servers[1]
end

-- Least connections
local function least_conn(upstream_name, servers)
    local best, best_conn = nil, math.huge
    for _, s in ipairs(servers) do
        local addr = s.addr or (s.host .. ":" .. s.port)
        local conn = _M.get_active_conn(upstream_name, addr)
        if conn < best_conn then
            best_conn = conn
            best = s
        end
    end
    return best or servers[1]
end

-- IP hash
local function ip_hash(servers)
    local ip = ngx.var.remote_addr or "127.0.0.1"
    local hash = 5381
    for i = 1, #ip do
        hash = ((hash * 33) + ip:byte(i)) % 2147483647
    end
    return servers[(hash % #servers) + 1]
end

-- Resolve host and port, using DNS cache
local function resolve_host_port(server)
    local host = server.host or server.addr
    local port = server.port or 80
    if not server.host and server.addr then
        local h, p = server.addr:match("^(.+):(%d+)$")
        if h then host = h; port = tonumber(p) end
    end
    if host and not host:match("^%d+%.%d+%.%d+%.%d+$") then
        local cached = stream_state:get("dns:" .. host)
        if cached then host = cached end
    end
    return host, port
end

-- Main balancer entry point
function _M.balance()
    local upstream_name = ngx.ctx.npo_stream_upstream or "stream_backend"

    local servers, err = get_available_servers(upstream_name)
    if not servers then
        ngx.log(ngx.ERR, "[npo:stream:balancer] ", err)
        return ngx.exit(502)
    end

    -- Read algorithm config
    local algo_json = stream_state:get("balancer_config:" .. upstream_name)
    local algo = "round_robin"
    if algo_json then
        local cfg = cjson.decode(algo_json)
        if cfg and cfg.algorithm then algo = cfg.algorithm end
    end

    local server
    if algo == "least_conn" then
        server = least_conn(upstream_name, servers)
    elseif algo == "ip_hash" then
        server = ip_hash(servers)
    else
        server = weighted_rr(upstream_name, servers)
    end

    local host, port = resolve_host_port(server)
    local ok, set_err = balancer.set_current_peer(host, port)
    if not ok then
        ngx.log(ngx.ERR, "[npo:stream:balancer] failed to set peer: ", set_err)
        return ngx.exit(502)
    end

    local addr = server.addr or (host .. ":" .. port)
    ngx.ctx.npo_stream_addr = addr
    ngx.ctx.npo_stream_name = upstream_name

    _M.incr_active_conn(upstream_name, addr)
    ngx.ctx.npo_stream_tracked = true

    if #servers > 1 then
        balancer.set_more_tries(1)
    end
end

-- Log phase: decrement active connections
function _M.log()
    if not ngx.ctx.npo_stream_tracked then return end
    local name = ngx.ctx.npo_stream_name
    local addr = ngx.ctx.npo_stream_addr
    if name and addr then
        _M.decr_active_conn(name, addr)
    end
end

return _M
