-- NPO (Nginx Plus OSS) - Module Loader
-- Initializes all subsystems in init_worker_by_lua_block

local _M = {
    _VERSION = "0.1.0",
}

local healthcheck = require("npo.healthcheck")
local passive_hc = require("npo.healthcheck.passive")
local upstream = require("npo.upstream")
local metrics_store = require("npo.metrics.store")
local discovery = require("npo.discovery.base")
local ha = require("npo.ha")

function _M.init_worker()
    ngx.log(ngx.INFO, "[npo] initializing worker ", ngx.worker.id())

    -- Initialize upstream registry (loads persisted state)
    upstream.init_worker()

    -- Initialize metrics store
    metrics_store.init_worker()

    -- Initialize health checks (starts timers on worker 0)
    healthcheck.init_worker()

    -- Initialize passive health check recovery timer
    passive_hc.init_worker()

    -- Initialize service discovery (DNS/Consul)
    discovery.init_worker()

    -- Initialize HA / zone sync (if enabled)
    ha.init_worker()

    ngx.log(ngx.INFO, "[npo] worker ", ngx.worker.id(), " initialized")
end

return _M
