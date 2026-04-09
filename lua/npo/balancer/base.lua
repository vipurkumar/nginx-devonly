-- NPO Balancer Base
-- Pluggable load balancing strategy pattern
-- Algorithms: "round_robin" (default), "least_time", "least_conn", "ip_hash",
--             "sticky_cookie", "sticky_route", "sticky_learn"
-- Configuration stored in npo_upstream_state shared dict as "balancer_config:{upstream}"

local cjson = require("cjson.safe")

local _M = {}

local upstream_state = ngx.shared.npo_upstream_state

-- Registry of algorithm implementations
local algorithms = {}

--- Register a balancer algorithm.
-- @param name string  Algorithm name (e.g. "least_time")
-- @param impl table   Must have impl.select(upstream_name, servers, config) -> server
function _M.register(name, impl)
    algorithms[name] = impl
end

--- Get the balancer configuration for an upstream.
-- Returns a table with at least { algorithm = "round_robin" }.
function _M.get_config(upstream_name)
    local json = upstream_state:get("balancer_config:" .. upstream_name)
    if not json then
        return { algorithm = "round_robin" }
    end

    local config = cjson.decode(json)
    if not config then
        return { algorithm = "round_robin" }
    end

    config.algorithm = config.algorithm or "round_robin"
    return config
end

--- Set the balancer configuration for an upstream.
function _M.set_config(upstream_name, config)
    local json = cjson.encode(config)
    local ok, err = upstream_state:set("balancer_config:" .. upstream_name, json)
    if not ok then
        ngx.log(ngx.ERR, "[npo:balancer:base] failed to set config: ", err)
    end
    return ok, err
end

--- Resolve a server selection through the configured algorithm.
-- @param upstream_name  string
-- @param servers        table   Array of healthy server objects
-- @param config         table   Balancer config (from get_config)
-- @return server table or nil, err string
function _M.select(upstream_name, servers, config)
    local algo_name = config.algorithm or "round_robin"
    local algo = algorithms[algo_name]

    if not algo then
        ngx.log(ngx.WARN, "[npo:balancer:base] unknown algorithm '", algo_name,
                "', falling back to round_robin")
        algo = algorithms["round_robin"]
    end

    if not algo then
        return nil, "no algorithm registered (not even round_robin)"
    end

    return algo.select(upstream_name, servers, config)
end

--- Get a registered algorithm by name (for direct access).
function _M.get_algorithm(name)
    return algorithms[name]
end

--- Increment active connection count for a server.
function _M.incr_active_conn(upstream_name, server_addr)
    local key = "active_conn:" .. upstream_name .. ":" .. server_addr
    local newval, err = upstream_state:incr(key, 1, 0)
    if not newval then
        ngx.log(ngx.ERR, "[npo:balancer:base] incr active_conn failed: ", err)
    end
    return newval
end

--- Decrement active connection count for a server.
function _M.decr_active_conn(upstream_name, server_addr)
    local key = "active_conn:" .. upstream_name .. ":" .. server_addr
    local newval, err = upstream_state:incr(key, -1, 0)
    if not newval then
        ngx.log(ngx.ERR, "[npo:balancer:base] decr active_conn failed: ", err)
    end
    -- Guard against going negative
    if newval and newval < 0 then
        upstream_state:set(key, 0)
        return 0
    end
    return newval
end

--- Get active connection count for a server.
function _M.get_active_conn(upstream_name, server_addr)
    local key = "active_conn:" .. upstream_name .. ":" .. server_addr
    return upstream_state:get(key) or 0
end

return _M
