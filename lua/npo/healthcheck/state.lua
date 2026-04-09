-- NPO Health Check - State Management
-- Manages health state in lua_shared_dict for cross-worker access

local cjson = require("cjson.safe")

local _M = {}

local upstream_state = ngx.shared.npo_upstream_state

-- Get health state for a specific server
function _M.get_server_health(upstream_name, server_addr)
    local key = "health:" .. upstream_name
    local json = upstream_state:get(key)
    if not json then
        return {
            status = "unknown",
            fail_count = 0,
            success_count = 0,
            last_check_time = 0,
            last_error = nil,
        }
    end

    local health_map = cjson.decode(json)
    if not health_map or not health_map[server_addr] then
        return {
            status = "unknown",
            fail_count = 0,
            success_count = 0,
            last_check_time = 0,
            last_error = nil,
        }
    end

    return health_map[server_addr]
end

-- Set health state for a specific server
function _M.set_server_health(upstream_name, server_addr, health)
    local key = "health:" .. upstream_name
    local json = upstream_state:get(key)
    local health_map = {}

    if json then
        health_map = cjson.decode(json) or {}
    end

    health_map[server_addr] = health

    local new_json = cjson.encode(health_map)
    local ok, err = upstream_state:set(key, new_json)
    if not ok then
        ngx.log(ngx.ERR, "[npo:healthcheck:state] failed to set health state: ", err)
    end

    return ok, err
end

-- Get health state for all servers in an upstream group
function _M.get_upstream_health(upstream_name)
    local key = "health:" .. upstream_name
    local json = upstream_state:get(key)
    if not json then
        return {}
    end

    return cjson.decode(json) or {}
end

-- Get health state for all upstreams
function _M.get_all_health()
    local result = {}
    local keys = upstream_state:get_keys(1024)

    for _, key in ipairs(keys) do
        local prefix = "health:"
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

-- Check if a specific server is healthy (used by balancer)
-- Checks both active and passive health status
function _M.is_healthy(upstream_name, server_addr)
    local health = _M.get_server_health(upstream_name, server_addr)
    -- "unknown" is treated as healthy (server hasn't been checked yet)
    if health.status == "unhealthy" then
        return false
    end
    -- Also check passive health status
    if health.passive_status == "unhealthy" then
        return false
    end
    return true
end

-- Set passive health status for a server (from real traffic failures)
function _M.set_passive_unhealthy(upstream_name, server_addr)
    local health = _M.get_server_health(upstream_name, server_addr)
    health.passive_status = "unhealthy"
    health.passive_unhealthy_at = ngx.now()
    _M.set_server_health(upstream_name, server_addr, health)
end

-- Clear passive health status for a server (auto-recovery or success)
function _M.clear_passive_unhealthy(upstream_name, server_addr)
    local health = _M.get_server_health(upstream_name, server_addr)
    health.passive_status = nil
    health.passive_fail_count = 0
    health.passive_unhealthy_at = nil
    _M.set_server_health(upstream_name, server_addr, health)
end

-- Save health state to file for mandatory persistent mode
local HEALTH_STATE_FILE = "/var/lib/npo/health_state.json"

function _M.save_health_state()
    local all = _M.get_all_health()
    local json = cjson.encode(all)
    local f, err = io.open(HEALTH_STATE_FILE, "w")
    if not f then
        ngx.log(ngx.ERR, "[npo:healthcheck:state] failed to save health state: ", err)
        return
    end
    f:write(json)
    f:close()
end

function _M.load_health_state()
    local f = io.open(HEALTH_STATE_FILE, "r")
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
    for upstream_name, health_map in pairs(data) do
        local key = "health:" .. upstream_name
        local json = cjson.encode(health_map)
        upstream_state:set(key, json)
        ngx.log(ngx.INFO, "[npo:healthcheck:state] loaded persisted health state for '", upstream_name, "'")
    end
end

return _M
