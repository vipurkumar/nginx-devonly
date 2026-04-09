-- NPO Service Discovery - DNS Backend
-- Resolves upstream hostnames via resty.dns.resolver
-- Supports A, AAAA, and SRV records with TTL-aware caching

local resolver = require("resty.dns.resolver")
local cjson    = require("cjson.safe")
local upstream = require("npo.upstream")

local _M = {}

-- Default configuration values
local DEFAULTS = {
    port              = 80,
    nameservers       = { "127.0.0.1" },
    resolver_port     = 8600,
    record_type       = "A",
    refresh_interval  = 5,
}

-- Map record type strings to resty.dns.resolver type constants
local RECORD_TYPES = {
    A    = resolver.TYPE_A,
    AAAA = resolver.TYPE_AAAA,
    SRV  = resolver.TYPE_SRV,
}

-- Create a new DNS discovery instance
-- Returns a table with start() and stop() methods
function _M.new(config)
    if not config.dns then
        return nil, "dns configuration block is required"
    end

    local dns_conf = config.dns
    if not dns_conf.hostname then
        return nil, "dns.hostname is required"
    end

    -- Merge defaults
    local opts = {
        hostname          = dns_conf.hostname,
        port              = dns_conf.port or DEFAULTS.port,
        nameservers       = dns_conf.nameservers or DEFAULTS.nameservers,
        resolver_port     = dns_conf.resolver_port or DEFAULTS.resolver_port,
        record_type       = dns_conf.record_type or DEFAULTS.record_type,
        refresh_interval  = dns_conf.refresh_interval or DEFAULTS.refresh_interval,
    }

    local upstream_name = config.upstream

    -- Validate record type
    if not RECORD_TYPES[opts.record_type] then
        return nil, "unsupported record_type: " .. tostring(opts.record_type)
    end

    -- Instance state
    local running   = false
    local timer_id  = nil
    -- Track current set of addresses to detect changes
    local current_addrs = {}  -- keyed by "ip:port"

    -- Build nameserver list with port
    local ns_list = {}
    for _, ns in ipairs(opts.nameservers) do
        table.insert(ns_list, { ns, opts.resolver_port })
    end

    -- Perform DNS resolution and update upstream
    local function do_resolve()
        local r, err = resolver:new({
            nameservers = ns_list,
            retrans     = 3,
            timeout     = 2000,  -- 2 seconds
        })
        if not r then
            ngx.log(ngx.ERR, "[npo:dns] failed to create resolver: ", err)
            return nil, err
        end

        local qtype = RECORD_TYPES[opts.record_type]
        local answers, query_err = r:query(opts.hostname, { qtype = qtype })
        if not answers then
            ngx.log(ngx.ERR, "[npo:dns] query failed for ", opts.hostname, ": ", query_err)
            return nil, query_err
        end

        if answers.errcode then
            local msg = "DNS error " .. tostring(answers.errcode) .. ": "
                     .. tostring(answers.errstr)
            ngx.log(ngx.ERR, "[npo:dns] ", msg)
            return nil, msg
        end

        -- Parse answers into a normalized list of { addr, host, port }
        local new_addrs = {}  -- keyed by "ip:port"
        local min_ttl = opts.refresh_interval

        for _, ans in ipairs(answers) do
            if ans.type == resolver.TYPE_A or ans.type == resolver.TYPE_AAAA then
                local addr = ans.address .. ":" .. opts.port
                new_addrs[addr] = {
                    host = ans.address,
                    port = opts.port,
                    addr = addr,
                }
                if ans.ttl and ans.ttl > 0 and ans.ttl < min_ttl then
                    min_ttl = ans.ttl
                end

            elseif ans.type == resolver.TYPE_SRV then
                -- SRV records provide target + port; resolve the target
                local srv_port = ans.port or opts.port
                local target   = ans.target

                if target and target ~= "" then
                    -- SRV targets need A/AAAA resolution
                    local target_answers, terr = r:query(target, { qtype = resolver.TYPE_A })
                    if target_answers and not target_answers.errcode then
                        for _, ta in ipairs(target_answers) do
                            if ta.type == resolver.TYPE_A or ta.type == resolver.TYPE_AAAA then
                                local addr = ta.address .. ":" .. srv_port
                                new_addrs[addr] = {
                                    host   = ta.address,
                                    port   = srv_port,
                                    addr   = addr,
                                    weight = ans.weight or 1,
                                }
                                if ta.ttl and ta.ttl > 0 and ta.ttl < min_ttl then
                                    min_ttl = ta.ttl
                                end
                            end
                        end
                    else
                        ngx.log(ngx.WARN, "[npo:dns] SRV target resolution failed for ",
                            target, ": ", terr or "unknown")
                    end
                end

                if ans.ttl and ans.ttl > 0 and ans.ttl < min_ttl then
                    min_ttl = ans.ttl
                end
            end
        end

        -- Compare with current set and apply changes
        local changed = false

        -- Find addresses to add (in new but not in current)
        for addr, server in pairs(new_addrs) do
            if not current_addrs[addr] then
                changed = true
                local _, add_err = upstream.add_server(upstream_name, {
                    host   = server.host,
                    port   = server.port,
                    addr   = server.addr,
                    weight = server.weight or 1,
                    source = "dns",
                })
                if add_err then
                    ngx.log(ngx.WARN, "[npo:dns] add_server failed for ", addr, ": ", add_err)
                end
            end
        end

        -- Find addresses to remove (in current but not in new)
        for addr, _ in pairs(current_addrs) do
            if not new_addrs[addr] then
                changed = true
                local _, rm_err = upstream.remove_server(upstream_name, addr)
                if rm_err then
                    ngx.log(ngx.WARN, "[npo:dns] remove_server failed for ", addr, ": ", rm_err)
                end
            end
        end

        current_addrs = new_addrs

        if changed then
            local count = 0
            for _ in pairs(new_addrs) do count = count + 1 end
            ngx.log(ngx.INFO, "[npo:dns] updated upstream '", upstream_name,
                "' with ", count, " servers from ", opts.hostname)
        end

        -- Report status back to base module
        local base = require("npo.discovery.base")
        local count = 0
        for _ in pairs(new_addrs) do count = count + 1 end
        base.report_update(upstream_name, count, nil)

        return min_ttl
    end

    -- Timer callback for periodic resolution
    local function resolve_timer(premature)
        if premature or not running then
            return
        end

        local next_ttl, err = do_resolve()
        if err then
            local base = require("npo.discovery.base")
            base.report_update(upstream_name, nil, err)
        end

        -- Schedule next resolution: use the smaller of TTL or configured interval
        local interval = opts.refresh_interval
        if next_ttl and next_ttl > 0 and next_ttl < interval then
            interval = next_ttl
        end

        if running then
            local ok, timer_err = ngx.timer.at(interval, resolve_timer)
            if not ok then
                ngx.log(ngx.ERR, "[npo:dns] failed to reschedule timer: ", timer_err)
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
        -- Start immediately with a 0-delay timer
        local ok, err = ngx.timer.at(0, resolve_timer)
        if not ok then
            running = false
            return nil, "failed to start timer: " .. (err or "unknown")
        end

        ngx.log(ngx.INFO, "[npo:dns] started DNS discovery for '", upstream_name,
            "' hostname=", opts.hostname, " type=", opts.record_type)
        return true
    end

    function instance.stop()
        running = false
        ngx.log(ngx.INFO, "[npo:dns] stopped DNS discovery for '", upstream_name, "'")
    end

    return instance
end

return _M
