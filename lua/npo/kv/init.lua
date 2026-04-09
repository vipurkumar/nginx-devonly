-- NPO Key-Value Store
-- REST API-accessible KV store backed by lua_shared_dict

local cjson = require("cjson.safe")

local _M = {}

local kv_dict = ngx.shared.npo_kv

function _M.get(key)
    return kv_dict:get(key)
end

function _M.set(key, value, ttl)
    if ttl and ttl > 0 then
        return kv_dict:set(key, value, ttl)
    end
    return kv_dict:set(key, value)
end

function _M.delete(key)
    kv_dict:delete(key)
    return true
end

function _M.list_keys(max_count)
    return kv_dict:get_keys(max_count or 1024)
end

---------------------------------------------------------------------
-- IP/CIDR matching for type=ip key-value stores
---------------------------------------------------------------------

-- Convert dotted IPv4 to 32-bit integer
local function ip_to_int(ip)
    local o1, o2, o3, o4 = ip:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
    if not o1 then return nil end
    return tonumber(o1) * 16777216 + tonumber(o2) * 65536 + tonumber(o3) * 256 + tonumber(o4)
end

-- Check if an IP matches a CIDR range (e.g. "10.0.0.0/24") or exact IP
local function ip_in_cidr(ip, cidr)
    local net_ip, prefix_len = cidr:match("^(.+)/(%d+)$")
    if not net_ip then
        return ip == cidr  -- exact match
    end
    prefix_len = tonumber(prefix_len)
    local ip_int = ip_to_int(ip)
    local net_int = ip_to_int(net_ip)
    if not ip_int or not net_int then return false end
    local shift = 32 - prefix_len
    if shift >= 32 then return true end  -- /0 matches everything
    local mask = math.floor(2^32 - 2^shift)
    return bit.band(ip_int, mask) == bit.band(net_int, mask)
end

-- Look up an IP address against all ip_acl: entries
-- Returns the value of the first matching CIDR, or nil
function _M.get_ip_match(ip_addr)
    local keys = kv_dict:get_keys(1024)
    for _, key in ipairs(keys) do
        local prefix = "ip_acl:"
        if key:sub(1, #prefix) == prefix then
            local cidr = key:sub(#prefix + 1)
            if ip_in_cidr(ip_addr, cidr) then
                return kv_dict:get(key), cidr
            end
        end
    end
    return nil
end

-- Set an IP ACL entry (CIDR -> value)
function _M.set_ip_acl(cidr, value, ttl)
    local key = "ip_acl:" .. cidr
    return _M.set(key, value, ttl)
end

-- Delete an IP ACL entry
function _M.delete_ip_acl(cidr)
    local key = "ip_acl:" .. cidr
    return _M.delete(key)
end

-- List all IP ACL entries
function _M.list_ip_acl()
    local result = {}
    local keys = kv_dict:get_keys(1024)
    for _, key in ipairs(keys) do
        local prefix = "ip_acl:"
        if key:sub(1, #prefix) == prefix then
            local cidr = key:sub(#prefix + 1)
            result[cidr] = kv_dict:get(key)
        end
    end
    return result
end

-- Handle internal API
function _M.handle_internal_api()
    local method = ngx.req.get_method()
    local args = ngx.req.get_uri_args()
    local key = args.key

    ngx.header["Content-Type"] = "application/json"

    local kv_type = args.type  -- "ip" for CIDR matching

    if method == "GET" then
        if kv_type == "ip" and key then
            -- IP lookup: match key (an IP addr) against stored CIDRs
            local value, matched_cidr = _M.get_ip_match(key)
            if value == nil then
                ngx.status = 404
                ngx.say(cjson.encode({ error = "no matching IP ACL entry" }))
            else
                ngx.say(cjson.encode({ ip = key, matched = matched_cidr, value = value }))
            end
        elseif kv_type == "ip" then
            -- List all IP ACL entries
            local acls = _M.list_ip_acl()
            ngx.say(cjson.encode({ type = "ip", entries = acls }))
        elseif key then
            local value = _M.get(key)
            if value == nil then
                ngx.status = 404
                ngx.say(cjson.encode({ error = "key not found" }))
            else
                ngx.say(cjson.encode({ key = key, value = value }))
            end
        else
            local keys = _M.list_keys()
            ngx.say(cjson.encode({ keys = keys }))
        end

    elseif method == "POST" or method == "PUT" then
        ngx.req.read_body()
        local body = ngx.req.get_body_data()
        local data = cjson.decode(body or "")
        if not data then
            ngx.status = 400
            ngx.say(cjson.encode({ error = "invalid JSON body" }))
            return
        end

        if kv_type == "ip" or data.type == "ip" then
            -- IP ACL entry: data.cidr -> data.value
            if not data.cidr then
                ngx.status = 400
                ngx.say(cjson.encode({ error = "cidr and value required for type=ip" }))
                return
            end
            local ok, err = _M.set_ip_acl(data.cidr, data.value or "1", data.ttl)
            if not ok then
                ngx.status = 500
                ngx.say(cjson.encode({ error = err }))
                return
            end
            ngx.status = 201
            ngx.say(cjson.encode({ status = "ok", type = "ip", cidr = data.cidr }))
        else
            if not data.key then
                ngx.status = 400
                ngx.say(cjson.encode({ error = "key and value required" }))
                return
            end
            local ok, err = _M.set(data.key, data.value, data.ttl)
            if not ok then
                ngx.status = 500
                ngx.say(cjson.encode({ error = err }))
                return
            end
            ngx.status = 201
            ngx.say(cjson.encode({ status = "ok", key = data.key }))
        end

    elseif method == "DELETE" then
        if kv_type == "ip" and key then
            _M.delete_ip_acl(key)
            ngx.say(cjson.encode({ status = "deleted", type = "ip", cidr = key }))
        elseif not key then
            ngx.status = 400
            ngx.say(cjson.encode({ error = "key required" }))
            return
        else
            _M.delete(key)
            ngx.say(cjson.encode({ status = "deleted", key = key }))
        end
    else
        ngx.status = 405
        ngx.say(cjson.encode({ error = "method not allowed" }))
    end
end

return _M
