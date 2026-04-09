-- NPO Upstream Management
-- Dynamic upstream server registry with shared dict storage

local cjson = require("cjson.safe")

local _M = {}

local upstream_state = ngx.shared.npo_upstream_state

local STATE_FILE = "/var/lib/npo/upstreams.json"

-- Load persisted state from file
local function load_state()
    local f = io.open(STATE_FILE, "r")
    if not f then
        return
    end

    local content = f:read("*a")
    f:close()

    if not content or content == "" then
        return
    end

    local data = cjson.decode(content)
    if not data then
        return
    end

    for name, servers in pairs(data) do
        local json = cjson.encode(servers)
        upstream_state:set("servers:" .. name, json)
        ngx.log(ngx.INFO, "[npo:upstream] loaded ", #servers, " servers for '", name, "'")
    end
end

-- Persist state to file
local function save_state()
    local all = _M.get_all_upstreams()
    local json = cjson.encode(all)

    local f, err = io.open(STATE_FILE, "w")
    if not f then
        ngx.log(ngx.ERR, "[npo:upstream] failed to save state: ", err)
        return
    end

    f:write(json)
    f:close()
end

-- Initialize on worker start
function _M.init_worker()
    -- Only worker 0 loads persisted state
    if ngx.worker.id() == 0 then
        load_state()

        -- Periodic state persistence (every 30s)
        local function persist(premature)
            if premature then return end
            save_state()
            ngx.timer.at(30, persist)
        end
        ngx.timer.at(30, persist)
    end
end

-- Get all servers for an upstream
function _M.get_servers(upstream_name)
    local json = upstream_state:get("servers:" .. upstream_name)
    if not json then
        return {}
    end
    return cjson.decode(json) or {}
end

-- Get all upstream groups
function _M.get_all_upstreams()
    local result = {}
    local keys = upstream_state:get_keys(1024)

    for _, key in ipairs(keys) do
        local prefix = "servers:"
        if key:sub(1, #prefix) == prefix then
            local name = key:sub(#prefix + 1)
            local json = upstream_state:get(key)
            if json then
                result[name] = cjson.decode(json)
            end
        end
    end

    return result
end

-- Add a server to an upstream group
function _M.add_server(upstream_name, server)
    if not server.addr and not (server.host and server.port) then
        return nil, "server addr or host+port required"
    end

    -- Normalize addr
    if not server.addr then
        server.addr = server.host .. ":" .. server.port
    elseif not server.host then
        local h, p = server.addr:match("^(.+):(%d+)$")
        if h then
            server.host = h
            server.port = tonumber(p)
        end
    end

    -- Defaults
    server.weight = server.weight or 1
    server.down = server.down or false
    server.drain = server.drain or false
    server.backup = server.backup or false
    server.max_conns = server.max_conns or 0
    server.max_fails = server.max_fails or 0
    server.fail_timeout = server.fail_timeout or 10
    server.slow_start = server.slow_start or 0
    server.route = server.route or nil
    server.id = server.id or ngx.md5(server.addr):sub(1, 8)

    local servers = _M.get_servers(upstream_name)

    -- Check for duplicates
    for _, s in ipairs(servers) do
        if s.addr == server.addr then
            return nil, "server already exists: " .. server.addr
        end
    end

    table.insert(servers, server)

    local json = cjson.encode(servers)
    local ok, err = upstream_state:set("servers:" .. upstream_name, json)
    if not ok then
        return nil, "failed to save: " .. (err or "unknown")
    end

    ngx.log(ngx.INFO, "[npo:upstream] added server ", server.addr,
        " to upstream '", upstream_name, "'")

    save_state()
    return server
end

-- Remove a server from an upstream group
function _M.remove_server(upstream_name, server_id)
    local servers = _M.get_servers(upstream_name)
    local new_servers = {}
    local removed = false

    for _, s in ipairs(servers) do
        if s.id == server_id or s.addr == server_id then
            removed = true
            ngx.log(ngx.INFO, "[npo:upstream] removed server ", s.addr,
                " from upstream '", upstream_name, "'")
        else
            table.insert(new_servers, s)
        end
    end

    if not removed then
        return nil, "server not found: " .. server_id
    end

    local json = cjson.encode(new_servers)
    upstream_state:set("servers:" .. upstream_name, json)

    save_state()
    return true
end

-- Update a server in an upstream group
function _M.update_server(upstream_name, server_id, updates)
    local servers = _M.get_servers(upstream_name)
    local found = false

    for i, s in ipairs(servers) do
        if s.id == server_id or s.addr == server_id then
            for k, v in pairs(updates) do
                servers[i][k] = v
            end
            found = true
            break
        end
    end

    if not found then
        return nil, "server not found: " .. server_id
    end

    local json = cjson.encode(servers)
    upstream_state:set("servers:" .. upstream_name, json)

    save_state()
    return true
end

-- Handle internal API requests from control plane
function _M.handle_internal_api()
    local method = ngx.req.get_method()
    local args = ngx.req.get_uri_args()
    local upstream_name = args.upstream

    ngx.header["Content-Type"] = "application/json"

    if method == "GET" then
        if upstream_name then
            local servers = _M.get_servers(upstream_name)
            ngx.say(cjson.encode({ upstream = upstream_name, servers = servers }))
        else
            local all = _M.get_all_upstreams()
            ngx.say(cjson.encode(all))
        end

    elseif method == "POST" then
        ngx.req.read_body()
        local body = ngx.req.get_body_data()
        if not body then
            ngx.status = 400
            ngx.say(cjson.encode({ error = "missing request body" }))
            return
        end

        local data = cjson.decode(body)
        if not data or not data.upstream then
            ngx.status = 400
            ngx.say(cjson.encode({ error = "invalid JSON or missing upstream" }))
            return
        end

        local server, err = _M.add_server(data.upstream, data.server or data)
        if not server then
            ngx.status = 409
            ngx.say(cjson.encode({ error = err }))
            return
        end

        ngx.status = 201
        ngx.say(cjson.encode({ status = "added", server = server }))

    elseif method == "DELETE" then
        if not upstream_name or not args.server_id then
            ngx.status = 400
            ngx.say(cjson.encode({ error = "upstream and server_id required" }))
            return
        end

        local ok, err = _M.remove_server(upstream_name, args.server_id)
        if not ok then
            ngx.status = 404
            ngx.say(cjson.encode({ error = err }))
            return
        end

        ngx.say(cjson.encode({ status = "removed" }))

    elseif method == "PATCH" then
        ngx.req.read_body()
        local body = ngx.req.get_body_data()
        local data = cjson.decode(body or "")
        if not data or not upstream_name or not args.server_id then
            ngx.status = 400
            ngx.say(cjson.encode({ error = "upstream, server_id, and body required" }))
            return
        end

        local ok, err = _M.update_server(upstream_name, args.server_id, data)
        if not ok then
            ngx.status = 404
            ngx.say(cjson.encode({ error = err }))
            return
        end

        ngx.say(cjson.encode({ status = "updated" }))
    else
        ngx.status = 405
        ngx.say(cjson.encode({ error = "method not allowed" }))
    end
end

return _M
