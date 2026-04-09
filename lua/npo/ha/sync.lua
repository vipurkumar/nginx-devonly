-- NPO Zone Sync via Redis
-- Synchronizes lua_shared_dict state between NPO nodes using Redis
-- Uses last-write-wins conflict resolution with timestamps

local cjson = require("cjson.safe")
local redis_mod = require("resty.redis")

local _M = {
    _VERSION = "0.1.0",
}

-- Module state
local config = nil
local running = false
local last_push_time = 0
local last_pull_time = 0
local push_errors = 0
local pull_errors = 0

-- Default configuration
local DEFAULT_CONFIG = {
    redis_host = "127.0.0.1",
    redis_port = 6379,
    redis_password = "",
    redis_db = 0,
    sync_interval = 2,
    node_id = "unknown",
    sync_dicts = {
        "npo_upstream_state",
        "npo_kv",
    },
    key_prefix = "npo:sync:",
    redis_timeout = 2000,       -- ms
    max_keys_per_dict = 1024,
    redis_keepalive_timeout = 10000,  -- ms
    redis_keepalive_pool = 10,
}

--- Configure the sync module.
-- @param opts table with configuration keys (see DEFAULT_CONFIG)
function _M.configure(opts)
    config = {}
    for k, v in pairs(DEFAULT_CONFIG) do
        config[k] = v
    end
    if opts then
        for k, v in pairs(opts) do
            config[k] = v
        end
    end
end

--- Return current sync status for health reporting.
function _M.status()
    return {
        running = running,
        node_id = config and config.node_id or "unconfigured",
        last_push_time = last_push_time,
        last_pull_time = last_pull_time,
        push_errors = push_errors,
        pull_errors = pull_errors,
    }
end

---------------------------------------------------------------------
-- Internal helpers
---------------------------------------------------------------------

-- Open a short-lived Redis connection, returns red object or nil+err
local function connect_redis()
    local red, err = redis_mod:new()
    if not red then
        return nil, "redis new failed: " .. (err or "")
    end

    red:set_timeout(config.redis_timeout)

    local ok, conn_err = red:connect(config.redis_host, config.redis_port)
    if not ok then
        return nil, "redis connect failed: " .. (conn_err or "")
    end

    if config.redis_password and config.redis_password ~= "" then
        local res, auth_err = red:auth(config.redis_password)
        if not res then
            red:close()
            return nil, "redis auth failed: " .. (auth_err or "")
        end
    end

    if config.redis_db and config.redis_db > 0 then
        local res, sel_err = red:select(config.redis_db)
        if not res then
            red:close()
            return nil, "redis select failed: " .. (sel_err or "")
        end
    end

    return red
end

-- Return the connection to the keepalive pool
local function release_redis(red)
    if not red then return end
    red:set_keepalive(config.redis_keepalive_timeout, config.redis_keepalive_pool)
end

-- Build the Redis key for a dict entry.
-- Format: <prefix><dict_name>:<key>
local function redis_key(dict_name, key)
    return config.key_prefix .. dict_name .. ":" .. key
end

-- Build the Redis key that stores the timestamp for a dict entry.
local function redis_ts_key(dict_name, key)
    return config.key_prefix .. dict_name .. ":__ts:" .. key
end

-- Current time in milliseconds for LWW comparison
local function now_ms()
    -- ngx.now() returns seconds with millisecond precision
    return math.floor(ngx.now() * 1000)
end

---------------------------------------------------------------------
-- Push: local shared dict -> Redis
---------------------------------------------------------------------

local function push_dict(red, dict_name)
    local dict = ngx.shared[dict_name]
    if not dict then
        ngx.log(ngx.WARN, "[npo:sync] shared dict not found: ", dict_name)
        return 0
    end

    local keys = dict:get_keys(config.max_keys_per_dict)
    local pushed = 0
    local ts = now_ms()

    for _, key in ipairs(keys) do
        local value = dict:get(key)
        if value ~= nil then
            local rk = redis_key(dict_name, key)
            local rtk = redis_ts_key(dict_name, key)

            -- Check remote timestamp; only overwrite if ours is newer or equal
            local remote_ts = red:get(rtk)
            if remote_ts and remote_ts ~= ngx.null then
                remote_ts = tonumber(remote_ts)
            else
                remote_ts = 0
            end

            if ts >= remote_ts then
                -- Store value and timestamp atomically via MULTI/EXEC
                red:multi()
                red:set(rk, value)
                red:set(rtk, ts)
                local res, err = red:exec()
                if not res then
                    ngx.log(ngx.ERR, "[npo:sync] push exec failed for ", rk, ": ", err)
                else
                    pushed = pushed + 1
                end
            end
        end
    end

    return pushed
end

local function do_push()
    local red, err = connect_redis()
    if not red then
        ngx.log(ngx.ERR, "[npo:sync] push connect error: ", err)
        push_errors = push_errors + 1
        return
    end

    for _, dict_name in ipairs(config.sync_dicts) do
        local ok, perr = pcall(push_dict, red, dict_name)
        if not ok then
            ngx.log(ngx.ERR, "[npo:sync] push error for ", dict_name, ": ", perr)
            push_errors = push_errors + 1
        end
    end

    last_push_time = ngx.now()
    release_redis(red)
end

---------------------------------------------------------------------
-- Pull: Redis -> local shared dict
---------------------------------------------------------------------

local function pull_dict(red, dict_name)
    local dict = ngx.shared[dict_name]
    if not dict then
        ngx.log(ngx.WARN, "[npo:sync] shared dict not found: ", dict_name)
        return 0
    end

    -- Scan for all keys belonging to this dict, excluding timestamp keys
    local pattern = config.key_prefix .. dict_name .. ":*"
    local ts_marker = ":__ts:"
    local cursor = "0"
    local pulled = 0

    repeat
        local res, err = red:scan(cursor, "MATCH", pattern, "COUNT", 100)
        if not res then
            ngx.log(ngx.ERR, "[npo:sync] scan failed: ", err)
            return pulled
        end

        cursor = res[1]
        local keys = res[2]

        for _, rk in ipairs(keys) do
            -- Skip timestamp keys
            if not rk:find(ts_marker, 1, true) then
                local value = red:get(rk)
                if value and value ~= ngx.null then
                    -- Extract the dict key from the Redis key
                    -- rk = "<prefix><dict_name>:<actual_key>"
                    local prefix_len = #config.key_prefix + #dict_name + 1  -- +1 for ":"
                    local dict_key = rk:sub(prefix_len + 1)

                    -- Check timestamps for LWW
                    local rtk = redis_ts_key(dict_name, dict_key)
                    local remote_ts = red:get(rtk)
                    if remote_ts and remote_ts ~= ngx.null then
                        remote_ts = tonumber(remote_ts)
                    else
                        remote_ts = 0
                    end

                    -- We accept the remote value if its timestamp is >= our
                    -- last push time (meaning another node wrote it more recently).
                    -- To track per-key local timestamps we would need another dict;
                    -- instead we simply accept remote values -- the push side already
                    -- guards against overwriting newer data in Redis.
                    local ok, serr = dict:set(dict_key, value)
                    if ok then
                        pulled = pulled + 1
                    else
                        ngx.log(ngx.ERR, "[npo:sync] pull set failed for ",
                            dict_name, ":", dict_key, " - ", serr)
                    end
                end
            end
        end
    until cursor == "0"

    return pulled
end

local function do_pull()
    local red, err = connect_redis()
    if not red then
        ngx.log(ngx.ERR, "[npo:sync] pull connect error: ", err)
        pull_errors = pull_errors + 1
        return
    end

    for _, dict_name in ipairs(config.sync_dicts) do
        local ok, perr = pcall(pull_dict, red, dict_name)
        if not ok then
            ngx.log(ngx.ERR, "[npo:sync] pull error for ", dict_name, ": ", perr)
            pull_errors = pull_errors + 1
        end
    end

    last_pull_time = ngx.now()
    release_redis(red)
end

---------------------------------------------------------------------
-- Timer loop
---------------------------------------------------------------------

local function sync_loop(premature)
    if premature then
        running = false
        return
    end

    -- Push first, then pull
    do_push()
    do_pull()

    -- Reschedule
    local ok, err = ngx.timer.at(config.sync_interval, sync_loop)
    if not ok then
        ngx.log(ngx.ERR, "[npo:sync] failed to reschedule sync timer: ", err)
        running = false
    end
end

--- Start the periodic sync timer. Safe to call multiple times (no-op if
--- already running). Should only be called from worker 0.
function _M.start()
    if running then
        return
    end
    if not config then
        ngx.log(ngx.ERR, "[npo:sync] cannot start: not configured")
        return
    end

    running = true
    ngx.log(ngx.INFO, "[npo:sync] starting sync loop, interval=", config.sync_interval,
        "s, node=", config.node_id)

    local ok, err = ngx.timer.at(config.sync_interval, sync_loop)
    if not ok then
        ngx.log(ngx.ERR, "[npo:sync] failed to start sync timer: ", err)
        running = false
    end
end

--- Stop the sync loop. The current timer will finish but will not reschedule.
function _M.stop()
    running = false
end

return _M
