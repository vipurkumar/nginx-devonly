-- NPO Metrics - Status Zones
-- Track per-server-zone and per-location-zone request statistics

local cjson = require("cjson.safe")

local _M = {}

local metrics_dict = ngx.shared.npo_metrics
local upstream_state = ngx.shared.npo_upstream_state

-- Register a zone with optional location pattern matching
-- opts: { type = "server"|"location", patterns = { "/api/.*", "/static/.*" } }
function _M.register(zone_name, opts)
    opts = opts or {}
    local zone_type = opts.type or "server"
    local config = {
        name = zone_name,
        type = zone_type,
        patterns = opts.patterns or {},
    }
    local key = "zone_config:" .. zone_name
    upstream_state:set(key, cjson.encode(config))
    ngx.log(ngx.INFO, "[npo:zones] registered ", zone_type, " zone: ", zone_name)
end

-- Increment a metric for a given zone type and name
local function incr_zone(zone_type, zone_name, metric, value)
    local key = "zone:" .. zone_type .. ":" .. zone_name .. ":" .. metric
    metrics_dict:incr(key, value or 1, 0)
end

-- Get a metric value for a given zone type and name
local function get_zone(zone_type, zone_name, metric)
    local key = "zone:" .. zone_type .. ":" .. zone_name .. ":" .. metric
    return metrics_dict:get(key) or 0
end

-- Update EWMA response time for a zone
local function update_response_time(zone_type, zone_name, rt)
    local key = "zone:" .. zone_type .. ":" .. zone_name .. ":response_time_avg"
    local current_avg = metrics_dict:get(key)
    if current_avg then
        local new_avg = current_avg * 0.7 + rt * 0.3
        metrics_dict:set(key, new_avg)
    else
        metrics_dict:set(key, rt)
    end
end

-- Determine the status bucket for a given HTTP status code
local function status_bucket(status)
    if status >= 100 and status < 200 then
        return "1xx"
    elseif status >= 200 and status < 300 then
        return "2xx"
    elseif status >= 300 and status < 400 then
        return "3xx"
    elseif status >= 400 and status < 500 then
        return "4xx"
    elseif status >= 500 then
        return "5xx"
    end
    return nil
end

-- Find matching location zone for a URI
local function find_location_zone(uri)
    -- Scan all zone configs looking for location zones with matching patterns
    local keys = upstream_state:get_keys(1024)
    for _, key in ipairs(keys) do
        if key:sub(1, 12) == "zone_config:" then
            local json = upstream_state:get(key)
            if json then
                local config = cjson.decode(json)
                if config and config.type == "location" and config.patterns then
                    for _, pattern in ipairs(config.patterns) do
                        if ngx.re.match(uri, pattern) then
                            return config.name
                        end
                    end
                end
            end
        end
    end
    return nil
end

-- Collect metrics for the current request (called from log_by_lua)
function _M.collect()
    local status = ngx.status
    local bytes_sent = tonumber(ngx.var.bytes_sent) or 0
    local bytes_received = tonumber(ngx.var.request_length) or 0
    local request_time = tonumber(ngx.var.request_time) or 0

    local bucket = status_bucket(status)

    -- Server zone: use server_name
    local server_name = ngx.var.server_name
    if server_name and server_name ~= "" then
        incr_zone("server", server_name, "requests")
        if bucket then
            incr_zone("server", server_name, bucket)
        end
        incr_zone("server", server_name, "bytes_sent", bytes_sent)
        incr_zone("server", server_name, "bytes_received", bytes_received)
        update_response_time("server", server_name, request_time)
    end

    -- Location zone: match URI against registered patterns
    local uri = ngx.var.uri
    local location_zone = find_location_zone(uri)
    if location_zone then
        incr_zone("location", location_zone, "requests")
        if bucket then
            incr_zone("location", location_zone, bucket)
        end
        incr_zone("location", location_zone, "bytes_sent", bytes_sent)
        incr_zone("location", location_zone, "bytes_received", bytes_received)
        update_response_time("location", location_zone, request_time)
    end
end

-- Build a stats table for a single zone
local function zone_stats(zone_type, zone_name)
    return {
        requests        = get_zone(zone_type, zone_name, "requests"),
        ["1xx"]         = get_zone(zone_type, zone_name, "1xx"),
        ["2xx"]         = get_zone(zone_type, zone_name, "2xx"),
        ["3xx"]         = get_zone(zone_type, zone_name, "3xx"),
        ["4xx"]         = get_zone(zone_type, zone_name, "4xx"),
        ["5xx"]         = get_zone(zone_type, zone_name, "5xx"),
        bytes_sent      = get_zone(zone_type, zone_name, "bytes_sent"),
        bytes_received  = get_zone(zone_type, zone_name, "bytes_received"),
        response_time_avg = get_zone(zone_type, zone_name, "response_time_avg"),
    }
end

-- Collect all registered zone names by type
local function get_zone_names(zone_type)
    local names = {}
    local keys = upstream_state:get_keys(1024)
    for _, key in ipairs(keys) do
        if key:sub(1, 12) == "zone_config:" then
            local json = upstream_state:get(key)
            if json then
                local config = cjson.decode(json)
                if config and config.type == zone_type then
                    names[#names + 1] = config.name
                end
            end
        end
    end
    return names
end

-- Get stats for all server zones
function _M.get_server_zones()
    local result = {}
    local names = get_zone_names("server")
    for _, name in ipairs(names) do
        result[name] = zone_stats("server", name)
    end
    return result
end

-- Get stats for all location zones
function _M.get_location_zones()
    local result = {}
    local names = get_zone_names("location")
    for _, name in ipairs(names) do
        result[name] = zone_stats("location", name)
    end
    return result
end

-- Internal API handler
function _M.handle_internal_api()
    if ngx.req.get_method() ~= "GET" then
        ngx.status = 405
        ngx.header["Content-Type"] = "application/json"
        ngx.say(cjson.encode({ error = "method not allowed" }))
        return
    end

    ngx.header["Content-Type"] = "application/json"
    ngx.say(cjson.encode({
        server_zones   = _M.get_server_zones(),
        location_zones = _M.get_location_zones(),
    }))
end

return _M
