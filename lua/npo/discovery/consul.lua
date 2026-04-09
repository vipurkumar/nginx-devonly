-- NPO Service Discovery - Consul Backend
-- Polls Consul catalog API for service instances
-- Supports blocking queries for efficient change detection

local cjson    = require("cjson.safe")
local upstream = require("npo.upstream")

local _M = {}

-- Default configuration values
local DEFAULTS = {
    host              = "127.0.0.1",
    port              = 8500,
    passing_only      = true,
    refresh_interval  = 10,
    tag               = "",
    token             = "",
}

-- Simple HTTP GET using ngx.socket.tcp
-- Returns status_code, body, headers_table
local function http_get(host, port, path, headers, timeout)
    local sock = ngx.socket.tcp()
    sock:settimeout(timeout or 35000)  -- 35s default (> 30s Consul wait)

    local ok, err = sock:connect(host, port)
    if not ok then
        return nil, nil, "connect failed: " .. (err or "unknown")
    end

    -- Build request
    local req_lines = {
        "GET " .. path .. " HTTP/1.1",
        "Host: " .. host .. ":" .. port,
        "Connection: close",
        "Accept: application/json",
    }

    if headers then
        for k, v in pairs(headers) do
            table.insert(req_lines, k .. ": " .. v)
        end
    end

    table.insert(req_lines, "")
    table.insert(req_lines, "")

    local request = table.concat(req_lines, "\r\n")

    local bytes, send_err = sock:send(request)
    if not bytes then
        sock:close()
        return nil, nil, "send failed: " .. (send_err or "unknown")
    end

    -- Read status line
    local status_line, read_err = sock:receive("*l")
    if not status_line then
        sock:close()
        return nil, nil, "failed to read status: " .. (read_err or "unknown")
    end

    local status_code = tonumber(status_line:match("HTTP/%d%.%d (%d+)"))

    -- Read headers
    local resp_headers = {}
    while true do
        local line, hdr_err = sock:receive("*l")
        if not line or line == "" then
            break
        end
        local name, value = line:match("^(.-):%s*(.*)")
        if name then
            resp_headers[name:lower()] = value
        end
    end

    -- Read body
    local body
    local content_length = resp_headers["content-length"]
    local transfer_encoding = resp_headers["transfer-encoding"]

    if transfer_encoding and transfer_encoding:find("chunked") then
        -- Read chunked body
        local chunks = {}
        while true do
            local chunk_size_line, chunk_err = sock:receive("*l")
            if not chunk_size_line then
                break
            end
            local chunk_size = tonumber(chunk_size_line, 16)
            if not chunk_size or chunk_size == 0 then
                break
            end
            local chunk_data, data_err = sock:receive(chunk_size)
            if not chunk_data then
                break
            end
            table.insert(chunks, chunk_data)
            -- Read trailing \r\n after chunk data
            sock:receive("*l")
        end
        body = table.concat(chunks)
    elseif content_length then
        body = sock:receive(tonumber(content_length))
    else
        -- Read until connection closes
        body = sock:receive("*a")
    end

    sock:close()
    return status_code, body, resp_headers
end

-- Create a new Consul discovery instance
function _M.new(config)
    if not config.consul then
        return nil, "consul configuration block is required"
    end

    local consul_conf = config.consul
    if not consul_conf.service then
        return nil, "consul.service is required"
    end

    -- Merge defaults
    local opts = {
        host              = consul_conf.host or DEFAULTS.host,
        port              = consul_conf.port or DEFAULTS.port,
        service           = consul_conf.service,
        tag               = consul_conf.tag or DEFAULTS.tag,
        passing_only      = consul_conf.passing_only,
        refresh_interval  = consul_conf.refresh_interval or DEFAULTS.refresh_interval,
        token             = consul_conf.token or DEFAULTS.token,
    }

    -- Default passing_only to true if not explicitly set
    if opts.passing_only == nil then
        opts.passing_only = DEFAULTS.passing_only
    end

    local upstream_name = config.upstream

    -- Instance state
    local running       = false
    local consul_index  = 0     -- Consul blocking query index
    local current_addrs = {}    -- keyed by "ip:port"

    -- Build the catalog query path
    local function build_path()
        local path = "/v1/catalog/service/" .. opts.service .. "?"

        local params = {}

        if opts.passing_only then
            table.insert(params, "passing=true")
        end

        if opts.tag and opts.tag ~= "" then
            table.insert(params, "tag=" .. ngx.escape_uri(opts.tag))
        end

        -- Blocking query: wait up to 30s for changes since last index
        if consul_index > 0 then
            table.insert(params, "index=" .. consul_index)
            table.insert(params, "wait=30s")
        end

        return path .. table.concat(params, "&")
    end

    -- Build request headers
    local function build_headers()
        local hdrs = {}
        if opts.token and opts.token ~= "" then
            hdrs["X-Consul-Token"] = opts.token
        end
        return hdrs
    end

    -- Parse Consul catalog response into server list
    local function parse_services(body)
        local services = cjson.decode(body)
        if not services or type(services) ~= "table" then
            return nil, "invalid JSON response from Consul"
        end

        local servers = {}
        for _, svc in ipairs(services) do
            -- Prefer ServiceAddress over Address
            local address = svc.ServiceAddress
            if not address or address == "" then
                address = svc.Address
            end

            local port = svc.ServicePort
            if not port or port == 0 then
                port = 80
            end

            if address and address ~= "" then
                local addr = address .. ":" .. port
                servers[addr] = {
                    host = address,
                    port = port,
                    addr = addr,
                    weight = 1,
                    source = "consul",
                    service_id   = svc.ServiceID or "",
                    node         = svc.Node or "",
                }
            end
        end

        return servers
    end

    -- Poll Consul and update upstream
    local function do_poll()
        local path = build_path()
        local headers = build_headers()

        -- Use a longer timeout for blocking queries
        local timeout = 5000  -- 5s for non-blocking
        if consul_index > 0 then
            timeout = 35000  -- 35s for blocking (30s wait + 5s margin)
        end

        local status, body, resp_headers = http_get(
            opts.host, opts.port, path, headers, timeout
        )

        if not status then
            -- body contains the error message when status is nil
            ngx.log(ngx.ERR, "[npo:consul] request failed: ", resp_headers)
            return nil, resp_headers
        end

        if status ~= 200 then
            ngx.log(ngx.ERR, "[npo:consul] unexpected status ", status,
                " from Consul for service '", opts.service, "'")
            return nil, "HTTP " .. tostring(status)
        end

        -- Update the blocking query index from X-Consul-Index header
        local new_index = resp_headers and resp_headers["x-consul-index"]
        if new_index then
            local idx = tonumber(new_index)
            if idx then
                -- Consul docs: if index goes backwards, reset to 0
                if idx < consul_index then
                    consul_index = 0
                else
                    consul_index = idx
                end
            end
        end

        -- Parse services
        local new_addrs, parse_err = parse_services(body)
        if not new_addrs then
            return nil, parse_err
        end

        -- Compare with current set and apply changes
        local changed = false

        -- Add new servers
        for addr, server in pairs(new_addrs) do
            if not current_addrs[addr] then
                changed = true
                local _, add_err = upstream.add_server(upstream_name, {
                    host       = server.host,
                    port       = server.port,
                    addr       = server.addr,
                    weight     = server.weight,
                    source     = "consul",
                })
                if add_err then
                    ngx.log(ngx.WARN, "[npo:consul] add_server failed for ",
                        addr, ": ", add_err)
                end
            end
        end

        -- Remove stale servers
        for addr, _ in pairs(current_addrs) do
            if not new_addrs[addr] then
                changed = true
                local _, rm_err = upstream.remove_server(upstream_name, addr)
                if rm_err then
                    ngx.log(ngx.WARN, "[npo:consul] remove_server failed for ",
                        addr, ": ", rm_err)
                end
            end
        end

        current_addrs = new_addrs

        if changed then
            local count = 0
            for _ in pairs(new_addrs) do count = count + 1 end
            ngx.log(ngx.INFO, "[npo:consul] updated upstream '", upstream_name,
                "' with ", count, " servers from service '", opts.service, "'")
        end

        -- Report status
        local base = require("npo.discovery.base")
        local count = 0
        for _ in pairs(new_addrs) do count = count + 1 end
        base.report_update(upstream_name, count, nil)

        return true
    end

    -- Timer callback for periodic polling
    local function poll_timer(premature)
        if premature or not running then
            return
        end

        local ok, err = do_poll()
        if not ok then
            local base = require("npo.discovery.base")
            base.report_update(upstream_name, nil, err)
        end

        -- Schedule next poll
        -- If we have a consul_index (blocking query), we can poll again immediately
        -- since the blocking query itself acts as the wait mechanism.
        -- Otherwise, wait the configured interval.
        local interval = opts.refresh_interval
        if consul_index > 0 then
            -- Blocking query returned (either with changes or timeout),
            -- re-poll immediately to start a new blocking query
            interval = 0.1
        end

        if running then
            local timer_ok, timer_err = ngx.timer.at(interval, poll_timer)
            if not timer_ok then
                ngx.log(ngx.ERR, "[npo:consul] failed to reschedule timer: ", timer_err)
            end
        end
    end

    -- Public interface
    local instance = {}

    function instance.start()
        if ngx.worker.id() ~= 0 then
            -- Only run discovery on worker 0
            return true
        end

        running = true
        -- Start immediately
        local ok, err = ngx.timer.at(0, poll_timer)
        if not ok then
            running = false
            return nil, "failed to start timer: " .. (err or "unknown")
        end

        ngx.log(ngx.INFO, "[npo:consul] started Consul discovery for '",
            upstream_name, "' service=", opts.service,
            " passing_only=", tostring(opts.passing_only))
        return true
    end

    function instance.stop()
        running = false
        ngx.log(ngx.INFO, "[npo:consul] stopped Consul discovery for '",
            upstream_name, "'")
    end

    return instance
end

return _M
