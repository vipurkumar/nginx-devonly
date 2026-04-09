-- NPO Upstream Registry
-- Helper module for reading upstream server configuration
-- Used by other modules that need to enumerate servers

local cjson = require("cjson.safe")

local _M = {}

local upstream_state = ngx.shared.npo_upstream_state

-- List all registered upstream group names
function _M.list_upstreams()
    local names = {}
    local keys = upstream_state:get_keys(1024)

    for _, key in ipairs(keys) do
        local prefix = "servers:"
        if key:sub(1, #prefix) == prefix then
            table.insert(names, key:sub(#prefix + 1))
        end
    end

    return names
end

-- Get servers for an upstream (decoded from shared dict)
function _M.get_servers(upstream_name)
    local json = upstream_state:get("servers:" .. upstream_name)
    if not json then
        return {}
    end
    return cjson.decode(json) or {}
end

-- Get a specific server by id or addr
function _M.get_server(upstream_name, server_id)
    local servers = _M.get_servers(upstream_name)
    for _, s in ipairs(servers) do
        if s.id == server_id or s.addr == server_id then
            return s
        end
    end
    return nil
end

-- Count healthy servers in an upstream
function _M.count_healthy(upstream_name)
    local state_mod = require("npo.healthcheck.state")
    local servers = _M.get_servers(upstream_name)
    local healthy = 0
    local total = 0

    for _, s in ipairs(servers) do
        if not s.down then
            total = total + 1
            local addr = s.addr or (s.host .. ":" .. s.port)
            if state_mod.is_healthy(upstream_name, addr) then
                healthy = healthy + 1
            end
        end
    end

    return healthy, total
end

return _M
