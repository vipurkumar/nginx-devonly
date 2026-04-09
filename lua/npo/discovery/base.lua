-- NPO Service Discovery - Base Module
-- Supports: "dns", "consul"
-- Periodically resolves service addresses and updates the upstream registry

local cjson = require("cjson.safe")

local _M = {}

-- Registry of all configured discoveries keyed by upstream name
local discoveries = {}

-- Configure a new service discovery entry
-- config = {
--   upstream = "backend",
--   type = "dns" | "consul",
--   dns = { ... },      -- when type == "dns"
--   consul = { ... },   -- when type == "consul"
-- }
function _M.configure(config)
    if not config or not config.upstream or not config.type then
        return nil, "upstream and type are required"
    end

    local discovery_type = config.type

    if discovery_type ~= "dns" and discovery_type ~= "consul" then
        return nil, "unsupported discovery type: " .. tostring(discovery_type)
    end

    -- Load the appropriate backend module
    local backend, err = require("npo.discovery." .. discovery_type)
    if not backend then
        return nil, "failed to load discovery module: " .. (err or "unknown")
    end

    -- Stop any existing discovery for this upstream
    if discoveries[config.upstream] then
        local existing = discoveries[config.upstream]
        if existing.stop then
            existing.stop()
        end
    end

    -- Create and start the discovery instance
    local instance, start_err = backend.new(config)
    if not instance then
        return nil, "failed to create discovery: " .. (start_err or "unknown")
    end

    discoveries[config.upstream] = {
        config       = config,
        instance     = instance,
        type         = discovery_type,
        stop         = instance.stop,
        started_at   = ngx.now(),
        last_update  = 0,
        last_error   = nil,
        server_count = 0,
    }

    -- Start the discovery loop
    local ok, run_err = instance.start()
    if not ok then
        return nil, "failed to start discovery: " .. (run_err or "unknown")
    end

    ngx.log(ngx.INFO, "[npo:discovery] configured ", discovery_type,
        " discovery for upstream '", config.upstream, "'")

    return true
end

-- Get the status table for a configured discovery
function _M.get_status(upstream_name)
    local d = discoveries[upstream_name]
    if not d then
        return nil
    end
    return {
        upstream     = upstream_name,
        type         = d.type,
        started_at   = d.started_at,
        last_update  = d.last_update,
        last_error   = d.last_error,
        server_count = d.server_count,
    }
end

-- List all configured discoveries and their status
function _M.list()
    local result = {}
    for name, _ in pairs(discoveries) do
        table.insert(result, _M.get_status(name))
    end
    return result
end

-- Stop discovery for a given upstream
function _M.stop(upstream_name)
    local d = discoveries[upstream_name]
    if not d then
        return nil, "no discovery configured for upstream: " .. tostring(upstream_name)
    end

    if d.stop then
        d.stop()
    end

    discoveries[upstream_name] = nil
    ngx.log(ngx.INFO, "[npo:discovery] stopped discovery for upstream '", upstream_name, "'")
    return true
end

-- Called by backend modules to report state updates
function _M.report_update(upstream_name, server_count, err)
    local d = discoveries[upstream_name]
    if not d then
        return
    end
    d.last_update  = ngx.now()
    d.server_count = server_count or 0
    d.last_error   = err
end

-- Initialize discovery subsystem on worker start
function _M.init_worker()
    -- Discovery timers are started via configure() calls,
    -- which may come from the REST API or from config files.
    ngx.log(ngx.INFO, "[npo:discovery] worker ", ngx.worker.id(), " ready")
end

-- Handle internal API requests from the Go control plane
-- Routes:
--   GET  /api/discovery                — list all discoveries
--   GET  /api/discovery?upstream=X     — get status for one upstream
--   POST /api/discovery                — configure a new discovery
--   DELETE /api/discovery?upstream=X   — stop discovery for an upstream
function _M.handle_internal_api()
    local method = ngx.req.get_method()
    local args   = ngx.req.get_uri_args()

    ngx.header["Content-Type"] = "application/json"

    if method == "GET" then
        if args.upstream then
            local status = _M.get_status(args.upstream)
            if not status then
                ngx.status = 404
                ngx.say(cjson.encode({ error = "no discovery for upstream: " .. args.upstream }))
                return
            end
            ngx.say(cjson.encode(status))
        else
            local all = _M.list()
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

        local config = cjson.decode(body)
        if not config then
            ngx.status = 400
            ngx.say(cjson.encode({ error = "invalid JSON body" }))
            return
        end

        local ok, err = _M.configure(config)
        if not ok then
            ngx.status = 400
            ngx.say(cjson.encode({ error = err }))
            return
        end

        ngx.status = 201
        ngx.say(cjson.encode({ status = "configured", upstream = config.upstream, type = config.type }))

    elseif method == "DELETE" then
        if not args.upstream then
            ngx.status = 400
            ngx.say(cjson.encode({ error = "upstream parameter required" }))
            return
        end

        local ok, err = _M.stop(args.upstream)
        if not ok then
            ngx.status = 404
            ngx.say(cjson.encode({ error = err }))
            return
        end

        ngx.say(cjson.encode({ status = "stopped", upstream = args.upstream }))

    else
        ngx.status = 405
        ngx.say(cjson.encode({ error = "method not allowed" }))
    end
end

return _M
