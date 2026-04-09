-- NPO High Availability Module
-- Detects HA mode, initializes zone sync, provides keepalived health endpoint

local cjson = require("cjson.safe")

local _M = {
    _VERSION = "0.1.0",
}

local sync = require("npo.ha.sync")

local ha_enabled = false
local ha_role = "standalone"  -- standalone | primary | backup

-- Detect HA mode from environment variables
function _M.is_enabled()
    return ha_enabled
end

function _M.get_role()
    return ha_role
end

-- Initialize HA subsystem (call from init_worker_by_lua)
function _M.init_worker()
    local env_enabled = os.getenv("NPO_HA_ENABLED")
    if env_enabled ~= "true" then
        ngx.log(ngx.INFO, "[npo:ha] HA mode disabled")
        return
    end

    ha_enabled = true
    ha_role = os.getenv("NPO_HA_ROLE") or "backup"

    ngx.log(ngx.INFO, "[npo:ha] HA mode enabled, role=", ha_role)

    -- Configure zone sync from environment
    local redis_host = os.getenv("NPO_REDIS_HOST") or "127.0.0.1"
    local redis_port = tonumber(os.getenv("NPO_REDIS_PORT")) or 6379
    local redis_password = os.getenv("NPO_REDIS_PASSWORD") or ""
    local redis_db = tonumber(os.getenv("NPO_REDIS_DB")) or 0
    local sync_interval = tonumber(os.getenv("NPO_SYNC_INTERVAL")) or 2
    local node_id = os.getenv("NPO_NODE_ID") or os.getenv("HOSTNAME") or "unknown"

    sync.configure({
        redis_host = redis_host,
        redis_port = redis_port,
        redis_password = redis_password,
        redis_db = redis_db,
        sync_interval = sync_interval,
        node_id = node_id,
        sync_dicts = {
            "npo_upstream_state",
            "npo_kv",
        },
        key_prefix = "npo:sync:",
    })

    -- Only start sync timers from worker 0 to avoid duplicated work
    if ngx.worker.id() == 0 then
        sync.start()
        ngx.log(ngx.INFO, "[npo:ha] zone sync started on worker 0, node_id=", node_id)
    end
end

-- Health endpoint handler for keepalived VRRP check scripts.
-- Returns 200 if the node is healthy, 503 otherwise.
-- Called from a location block such as:
--   location = /ha/health { content_by_lua_block { require("npo.ha").handle_health() } }
function _M.handle_health()
    ngx.header["Content-Type"] = "application/json"

    -- Basic liveness: OpenResty is responding
    local healthy = true
    local details = {
        ha_enabled = ha_enabled,
        role = ha_role,
        node_id = os.getenv("NPO_NODE_ID") or os.getenv("HOSTNAME") or "unknown",
        worker_count = ngx.worker.count(),
    }

    -- Check that essential shared dicts are accessible
    local upstream_dict = ngx.shared.npo_upstream_state
    if not upstream_dict then
        healthy = false
        details.error = "npo_upstream_state dict unavailable"
    end

    -- If HA is enabled, report sync status
    if ha_enabled then
        details.sync = sync.status()
    end

    if healthy then
        ngx.status = 200
        ngx.say(cjson.encode({
            status = "healthy",
            details = details,
        }))
    else
        ngx.status = 503
        ngx.say(cjson.encode({
            status = "unhealthy",
            details = details,
        }))
    end
end

return _M
