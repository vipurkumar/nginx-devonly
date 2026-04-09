-- NPO Balancer - Sticky Sessions (Session Persistence)
-- Three methods:
--   1. sticky_cookie  - Set/read NPO_ROUTE cookie to pin client to a server
--   2. sticky_route   - Extract route identifier and hash to a consistent server
--   3. sticky_learn   - Learn session IDs from upstream response and map to servers
--
-- All methods fall back to the configured base algorithm if the sticky target
-- is unavailable (unhealthy or removed).

local base = require("npo.balancer.base")

local _M = {}

local upstream_state = ngx.shared.npo_upstream_state
local kv_dict = ngx.shared.npo_kv

-- ─────────────────────────────────────────────────────────────────────────────
-- Helpers
-- ─────────────────────────────────────────────────────────────────────────────

--- Find server by addr among the healthy list; returns server or nil.
local function find_server(servers, addr)
    for _, s in ipairs(servers) do
        local sa = s.addr or (s.host .. ":" .. s.port)
        if sa == addr then
            return s
        end
    end
    return nil
end

--- Generate a server id suitable for a cookie value (no special chars).
-- We use the addr with ":" replaced by "_".
local function server_id(server)
    local addr = server.addr or (server.host .. ":" .. server.port)
    return addr:gsub(":", "_")
end

--- Decode a server id back to addr.
local function decode_server_id(id)
    return id:gsub("_", ":", 1)
end

--- Parse cookies from the Cookie header. Returns table { name = value, ... }.
local function parse_cookies()
    local header = ngx.var.http_cookie
    if not header then
        return {}
    end
    local cookies = {}
    for pair in header:gmatch("[^;]+") do
        local k, v = pair:match("^%s*([^=]+)%s*=%s*(.+)%s*$")
        if k then
            cookies[k] = v
        end
    end
    return cookies
end

--- Consistent hash that is stable when servers are removed.
-- Uses a simple jump-hash style approach: hash the key with each server addr
-- and pick the server with the highest combined hash. When a server is removed,
-- only keys that mapped to it get redistributed.
local function consistent_hash_stable(key, servers)
    if #servers == 0 then return nil end
    if #servers == 1 then return servers[1] end

    local best_server = servers[1]
    local best_hash = -1

    for _, s in ipairs(servers) do
        local addr = s.addr or (s.host .. ":" .. s.port)
        local combined = key .. ":" .. addr
        local h = 5381
        for i = 1, #combined do
            h = ((h * 33) + combined:byte(i)) % 2147483647
        end
        if h > best_hash then
            best_hash = h
            best_server = s
        end
    end

    return best_server
end

--- Fallback selection: use round_robin or whatever non-sticky algo is configured.
local function fallback_select(upstream_name, servers, config)
    -- Use round_robin as the fallback algorithm for sticky methods
    local rr = base.get_algorithm("round_robin")
    if rr then
        return rr.select(upstream_name, servers, config)
    end
    -- Ultimate fallback: first server
    return servers[1]
end

-- ─────────────────────────────────────────────────────────────────────────────
-- 1. Sticky Cookie
-- ─────────────────────────────────────────────────────────────────────────────
-- On first request: select via fallback algorithm, set NPO_ROUTE cookie.
-- On subsequent requests: read cookie, pin to that server if healthy.
-- Config options:
--   cookie_name   - cookie name (default "NPO_ROUTE")
--   cookie_path   - cookie path (default "/")
--   cookie_httponly - boolean (default true)
--   cookie_secure  - boolean (default false)
--   cookie_ttl     - max-age in seconds (default: session cookie, no max-age)

local sticky_cookie = {}

function sticky_cookie.select(upstream_name, servers, config)
    local cookie_name = config.cookie_name or "NPO_ROUTE"

    -- Try to read existing cookie
    local cookies = parse_cookies()
    local route_id = cookies[cookie_name]

    if route_id then
        local addr = decode_server_id(route_id)
        local server = find_server(servers, addr)
        if server then
            -- Server exists and is in the healthy list, use it
            return server
        end
        -- Check draining servers (existing sessions continue during drain)
        local draining = ngx.ctx.npo_draining_servers
        if draining and draining[addr] then
            return draining[addr]
        end
        -- Server not found or unhealthy - fall through to select new one
        ngx.log(ngx.INFO, "[npo:balancer:sticky_cookie] pinned server ",
                addr, " unavailable, selecting new server")
    end

    -- Select a new server
    local server = fallback_select(upstream_name, servers, config)
    if not server then
        return nil, "no server available"
    end

    -- Schedule cookie to be set in header_filter phase via ngx.ctx
    local sid = server_id(server)
    local cookie_val = cookie_name .. "=" .. sid .. "; Path=" ..
                       (config.cookie_path or "/")

    if config.cookie_httponly ~= false then
        cookie_val = cookie_val .. "; HttpOnly"
    end
    if config.cookie_secure then
        cookie_val = cookie_val .. "; Secure"
    end
    if config.cookie_ttl then
        cookie_val = cookie_val .. "; Max-Age=" .. tostring(config.cookie_ttl)
    end

    -- Store in ngx.ctx so header_filter can set it
    ngx.ctx.npo_set_cookie = cookie_val

    return server
end

-- ─────────────────────────────────────────────────────────────────────────────
-- 2. Sticky Route
-- ─────────────────────────────────────────────────────────────────────────────
-- Extract a route identifier from the request and consistently hash it to a
-- server. When a server is removed, only that session re-maps.
--
-- Config options:
--   route_source  - "cookie", "header", or "uri_var" (default "cookie")
--   route_key     - the cookie name, header name, or variable name
--                   (default "ROUTEID" for cookie, "X-Route-ID" for header)

local sticky_route = {}

function sticky_route.select(upstream_name, servers, config)
    local source = config.route_source or "cookie"
    local route_value = nil

    if source == "cookie" then
        local key = config.route_key or "ROUTEID"
        local cookies = parse_cookies()
        route_value = cookies[key]
    elseif source == "header" then
        local key = config.route_key or "X-Route-ID"
        route_value = ngx.req.get_headers()[key]
    elseif source == "uri_var" then
        local key = config.route_key or "route_id"
        route_value = ngx.var[key]
    end

    if route_value and route_value ~= "" then
        -- Try exact match against server route fields first
        for _, s in ipairs(servers) do
            if s.route and s.route == route_value then
                return s
            end
        end

        -- Fall through to consistent hashing that is stable when servers are removed
        local server = consistent_hash_stable(route_value, servers)
        if server then
            return server
        end
    end

    -- No route identifier found, fall back
    return fallback_select(upstream_name, servers, config)
end

-- ─────────────────────────────────────────────────────────────────────────────
-- 3. Sticky Learn
-- ─────────────────────────────────────────────────────────────────────────────
-- Learn session IDs from upstream response cookies (e.g., JSESSIONID).
-- Store mapping session_id -> server_addr in npo_kv shared dict.
-- On subsequent requests, look up and route accordingly.
--
-- Config options:
--   learn_cookie    - cookie name to learn from upstream response (default "JSESSIONID")
--   lookup_cookie   - cookie name to read from client request (default same as learn_cookie)
--   learn_ttl       - TTL for learned mappings in seconds (default 3600)

local sticky_learn = {}

function sticky_learn.select(upstream_name, servers, config)
    local lookup_cookie = config.lookup_cookie or config.learn_cookie or "JSESSIONID"

    -- Try to look up existing session mapping
    local cookies = parse_cookies()
    local session_id = cookies[lookup_cookie]

    if session_id and session_id ~= "" then
        local kv_key = "sticky_learn:" .. upstream_name .. ":" .. session_id
        local mapped_addr = kv_dict:get(kv_key)

        if mapped_addr then
            local server = find_server(servers, mapped_addr)
            if server then
                return server
            end
            -- Check draining servers (existing sessions continue during drain)
            local draining = ngx.ctx.npo_draining_servers
            if draining and draining[mapped_addr] then
                return draining[mapped_addr]
            end
            -- Mapped server unavailable, clear stale mapping
            kv_dict:delete(kv_key)
            ngx.log(ngx.INFO, "[npo:balancer:sticky_learn] learned server ",
                    mapped_addr, " unavailable, selecting new server")
        end
    end

    -- Select via fallback
    local server = fallback_select(upstream_name, servers, config)
    if not server then
        return nil, "no server available"
    end

    -- Store context so log phase or header_filter can learn the mapping
    ngx.ctx.npo_sticky_learn_config = {
        upstream_name = upstream_name,
        learn_cookie = config.learn_cookie or "JSESSIONID",
        learn_ttl = config.learn_ttl or 3600,
    }

    return server
end

--- Called from header_filter_by_lua to learn session mappings from upstream response.
-- Reads Set-Cookie headers from the upstream response to extract the session ID
-- and maps it to the server that produced the response.
function _M.header_filter_learn()
    -- Set sticky cookie if needed (for sticky_cookie method)
    local set_cookie = ngx.ctx.npo_set_cookie
    if set_cookie then
        ngx.header["Set-Cookie"] = set_cookie
        ngx.ctx.npo_set_cookie = nil
    end

    -- Learn session mapping from upstream response
    local learn_cfg = ngx.ctx.npo_sticky_learn_config
    if not learn_cfg then
        return
    end

    local upstream_addr = ngx.ctx.npo_upstream_addr
    if not upstream_addr then
        return
    end

    local learn_cookie_name = learn_cfg.learn_cookie
    local set_cookies = ngx.header["Set-Cookie"]
    if not set_cookies then
        return
    end

    -- Set-Cookie can be a string or a table of strings
    if type(set_cookies) == "string" then
        set_cookies = { set_cookies }
    end

    for _, sc in ipairs(set_cookies) do
        -- Parse "NAME=VALUE" from the Set-Cookie header
        local name, value = sc:match("^%s*([^=]+)%s*=%s*([^;]+)")
        if name == learn_cookie_name and value and value ~= "" then
            local kv_key = "sticky_learn:" .. learn_cfg.upstream_name .. ":" .. value
            local ok, err = kv_dict:set(kv_key, upstream_addr, learn_cfg.learn_ttl)
            if not ok then
                ngx.log(ngx.ERR, "[npo:balancer:sticky_learn] failed to store mapping: ", err)
            else
                ngx.log(ngx.DEBUG, "[npo:balancer:sticky_learn] learned ",
                        value, " -> ", upstream_addr)
            end
            break
        end
    end
end

-- Register all three sticky algorithms with the base module
base.register("sticky_cookie", sticky_cookie)
base.register("sticky_route", sticky_route)
base.register("sticky_learn", sticky_learn)

return _M
