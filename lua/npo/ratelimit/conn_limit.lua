-- NPO Connection Limit
-- Tracks concurrent connections per key with configurable limits

local cjson = require("cjson.safe")
local _M = {}

local kv_dict = ngx.shared.npo_kv
local metrics_dict = ngx.shared.npo_metrics
local zones = {}

local function resolve_key(key_template)
    if not key_template or key_template == "" then
        return ngx.var.remote_addr
    end
    return string.gsub(key_template, "%$([%w_]+)", function(var_name)
        return ngx.var[var_name] or ""
    end)
end

function _M.configure(config)
    if not config or not config.zone then
        return false, "zone name required"
    end
    zones[config.zone] = {
        zone = config.zone,
        key = config.key or "$remote_addr",
        limit = config.limit or 10,
        reject_status = config.reject_status or 503,
        reject_body = config.reject_body or '{"error":"connection limit exceeded"}',
    }
    return true
end

function _M.access(zone_name, custom_key)
    local zone = zones[zone_name]
    if not zone then return end

    local key = custom_key or resolve_key(zone.key)
    local conn_key = "conn_limit:" .. zone_name .. ":" .. key

    local current = kv_dict:incr(conn_key, 1, 0)
    if current > zone.limit then
        kv_dict:incr(conn_key, -1)
        if metrics_dict then
            metrics_dict:incr("conn_limit:" .. zone_name .. ":rejected", 1, 0)
        end
        ngx.status = zone.reject_status
        ngx.header["Content-Type"] = "application/json"
        ngx.say(zone.reject_body)
        return ngx.exit(zone.reject_status)
    end

    ngx.ctx.npo_conn_limit_key = conn_key
    ngx.ctx.npo_conn_limit_zone = zone_name
    if metrics_dict then
        metrics_dict:incr("conn_limit:" .. zone_name .. ":accepted", 1, 0)
    end
end

function _M.log()
    local key = ngx.ctx.npo_conn_limit_key
    if key then
        local val = kv_dict:incr(key, -1, 0)
        if val and val < 0 then kv_dict:set(key, 0) end
    end
end

function _M.get_zone(zone_name)
    return zones[zone_name]
end

function _M.get_metrics(zone_name)
    return {
        accepted = metrics_dict and (metrics_dict:get("conn_limit:" .. zone_name .. ":accepted") or 0) or 0,
        rejected = metrics_dict and (metrics_dict:get("conn_limit:" .. zone_name .. ":rejected") or 0) or 0,
    }
end

return _M
