-- NPO Rate Limiter
-- Token bucket algorithm backed by ngx.shared.npo_kv
-- Provides per-key rate limiting with burst and delay support

local cjson = require("cjson.safe")

local _M = {
    _VERSION = "0.1.0",
}

local kv_dict = ngx.shared.npo_kv
local metrics_dict = ngx.shared.npo_metrics

-- Module-level configuration defaults
local default_config = {
    zone = "default",
    key = "$remote_addr",
    rate = "10r/s",
    burst = 0,
    delay = 0,               -- 0 means no delay, reject immediately on burst exceeded
    reject_status = 429,
    reject_body = '{"error":"rate limit exceeded"}',
}

-- Active zone configurations: zone_name -> config
local zones = {}

-- Parse rate string like "10r/s" or "60r/m" into requests per second
local function parse_rate(rate_str)
    local count, unit = string.match(rate_str, "^(%d+)r/([sm])$")
    if not count then
        ngx.log(ngx.ERR, "[npo:ratelimit] invalid rate format: ", rate_str)
        return nil
    end
    count = tonumber(count)
    if unit == "m" then
        return count / 60
    end
    return count  -- per second
end

-- Resolve a key template like "$remote_addr" or "$http_x_api_key" to an actual value
local function resolve_key(key_template)
    if not key_template or key_template == "" then
        return ngx.var.remote_addr
    end

    -- Replace all $variable references
    local resolved = string.gsub(key_template, "%$([%w_]+)", function(var_name)
        local val = ngx.var[var_name]
        return val or ""
    end)

    return resolved
end

-- Increment a metrics counter
local function incr_metric(name, delta)
    if metrics_dict then
        metrics_dict:incr(name, delta or 1, 0)
    end
end

--- Configure a rate limit zone.
-- @param config table with zone, key, rate, burst, delay, reject_status
function _M.configure(config)
    if not config or not config.zone then
        ngx.log(ngx.ERR, "[npo:ratelimit] configure requires a zone name")
        return false, "zone name required"
    end

    local rate_rps = parse_rate(config.rate or default_config.rate)
    if not rate_rps then
        return false, "invalid rate format"
    end

    zones[config.zone] = {
        zone        = config.zone,
        key         = config.key or default_config.key,
        rate        = rate_rps,
        rate_str    = config.rate or default_config.rate,
        burst       = config.burst or default_config.burst,
        delay       = config.delay or default_config.delay,
        reject_status = config.reject_status or default_config.reject_status,
        reject_body = config.reject_body or default_config.reject_body,
    }

    ngx.log(ngx.INFO, "[npo:ratelimit] zone '", config.zone,
            "' configured: rate=", config.rate or default_config.rate,
            " burst=", config.burst or default_config.burst)
    return true
end

--- Get configuration for a zone.
function _M.get_zone(zone_name)
    return zones[zone_name]
end

--- Token bucket evaluation.
-- Returns: allowed (bool), remaining (int), delay_seconds (number), current_tokens (number)
-- The bucket stores tokens; each request consumes one token.
-- Tokens refill at `rate` tokens per second, up to `rate + burst`.
function _M.evaluate(zone_name, custom_key)
    local zone = zones[zone_name]
    if not zone then
        ngx.log(ngx.ERR, "[npo:ratelimit] unknown zone: ", zone_name)
        return true, 0, 0, 0  -- fail open
    end

    local key
    if custom_key then
        key = custom_key
    else
        key = resolve_key(zone.key)
    end

    local bucket_key = "rl:" .. zone_name .. ":" .. key
    local now = ngx.now()

    -- Capacity is rate + burst (tokens)
    local capacity = zone.rate + zone.burst

    -- Read current state from shared dict
    local state_json = kv_dict:get(bucket_key)
    local tokens, last_time

    if state_json then
        local state = cjson.decode(state_json)
        if state then
            tokens = state.tokens
            last_time = state.last_time
        end
    end

    if not tokens then
        -- First request: bucket starts full
        tokens = capacity
        last_time = now
    end

    -- Refill tokens based on elapsed time
    local elapsed = now - last_time
    if elapsed > 0 then
        tokens = math.min(capacity, tokens + elapsed * zone.rate)
        last_time = now
    end

    local remaining = math.floor(tokens)
    local delay_seconds = 0
    local allowed = true

    if tokens >= 1.0 then
        -- Consume one token
        tokens = tokens - 1.0
        remaining = math.floor(tokens)

        -- If tokens are in the burst zone (below rate threshold), consider delay
        if tokens < 0 then
            tokens = 0
        end

        -- Calculate how many excess requests are queued (burst used)
        local excess = capacity - 1 - tokens  -- how many tokens consumed beyond the base rate
        if zone.delay > 0 and excess > zone.rate then
            -- Requests beyond the base rate but within delay threshold get delayed
            local delay_excess = excess - zone.rate
            if delay_excess > 0 and delay_excess <= zone.delay then
                delay_seconds = delay_excess / zone.rate
            end
        end
    else
        -- No tokens available: reject
        allowed = false
        remaining = 0
    end

    -- Store updated state with TTL based on how long it takes to fully refill
    local refill_ttl = math.ceil(capacity / zone.rate) + 1
    local state = cjson.encode({
        tokens = tokens,
        last_time = last_time,
    })
    kv_dict:set(bucket_key, state, refill_ttl)

    -- Calculate reset time (seconds until bucket is full again)
    local reset_after = (capacity - tokens) / zone.rate

    return allowed, remaining, delay_seconds, capacity, reset_after
end

--- Main access phase handler.
-- Call this in access_by_lua for a given zone.
-- @param zone_name string the zone to evaluate
-- @param custom_key optional string override for the rate limit key
function _M.access(zone_name, custom_key)
    local allowed, remaining, delay_seconds, capacity, reset_after =
        _M.evaluate(zone_name, custom_key)

    -- Set rate limit response headers
    ngx.header["X-RateLimit-Limit"] = capacity
    ngx.header["X-RateLimit-Remaining"] = remaining
    ngx.header["X-RateLimit-Reset"] = math.ceil(reset_after)

    -- Store status in ngx.ctx for downstream use (logging, metrics)
    ngx.ctx.limit_req_status = allowed and "passed" or "rejected"
    ngx.ctx.ratelimit_zone = zone_name
    ngx.ctx.ratelimit_remaining = remaining

    local zone = zones[zone_name]
    local metric_prefix = "ratelimit:" .. zone_name

    if not allowed then
        -- Rejected
        incr_metric(metric_prefix .. ":rejected")
        ngx.ctx.limit_req_status = "rejected"

        ngx.status = zone.reject_status
        ngx.header["Content-Type"] = "application/json"
        ngx.header["Retry-After"] = math.ceil(reset_after)
        ngx.say(zone.reject_body)
        return ngx.exit(zone.reject_status)
    end

    if delay_seconds > 0 then
        -- Delayed (within burst + delay threshold)
        incr_metric(metric_prefix .. ":delayed")
        ngx.ctx.limit_req_status = "delayed"
        ngx.sleep(delay_seconds)
    else
        -- Passed normally
        incr_metric(metric_prefix .. ":passed")
    end

    -- Request proceeds
end

--- Log phase handler to record metrics.
-- Call in log_by_lua to finalize rate limit metrics for the request.
function _M.log()
    local status = ngx.ctx.limit_req_status
    local zone_name = ngx.ctx.ratelimit_zone
    if not status or not zone_name then
        return
    end

    local metric_prefix = "ratelimit:" .. zone_name
    incr_metric(metric_prefix .. ":total")
end

--- Get rate limit metrics for a zone.
function _M.get_metrics(zone_name)
    local prefix = "ratelimit:" .. zone_name
    return {
        total    = metrics_dict and (metrics_dict:get(prefix .. ":total") or 0) or 0,
        passed   = metrics_dict and (metrics_dict:get(prefix .. ":passed") or 0) or 0,
        rejected = metrics_dict and (metrics_dict:get(prefix .. ":rejected") or 0) or 0,
        delayed  = metrics_dict and (metrics_dict:get(prefix .. ":delayed") or 0) or 0,
    }
end

---------------------------------------------------------------------
-- Cluster-wide rate limiting via Redis
-- When HA is enabled, uses Redis as a shared counter so rate limits
-- apply globally across all NPO nodes, not per-instance.
---------------------------------------------------------------------

--- Evaluate rate limit using Redis sliding window counter.
-- Falls back to local evaluation if Redis is unavailable.
function _M.evaluate_cluster(zone_name, custom_key)
    local zone = zones[zone_name]
    if not zone then
        return _M.evaluate(zone_name, custom_key)
    end

    local key
    if custom_key then
        key = custom_key
    else
        key = resolve_key(zone.key)
    end

    local redis_key = "npo:rl:" .. zone_name .. ":" .. key
    local capacity = zone.rate + zone.burst

    -- Try Redis
    local ok_redis, redis_mod = pcall(require, "resty.redis")
    if not ok_redis then
        return _M.evaluate(zone_name, custom_key)  -- fallback to local
    end

    local red = redis_mod:new()
    if not red then
        return _M.evaluate(zone_name, custom_key)
    end

    red:set_timeout(1000)  -- 1s timeout for rate limiting

    -- Read Redis connection from env (same as HA sync)
    local redis_host = os.getenv("NPO_REDIS_HOST") or "127.0.0.1"
    local redis_port = tonumber(os.getenv("NPO_REDIS_PORT") or "6379")

    local conn_ok, conn_err = red:connect(redis_host, redis_port)
    if not conn_ok then
        ngx.log(ngx.WARN, "[npo:ratelimit] Redis unavailable, falling back to local: ", conn_err)
        return _M.evaluate(zone_name, custom_key)
    end

    local redis_pass = os.getenv("NPO_REDIS_PASSWORD")
    if redis_pass and redis_pass ~= "" then
        red:auth(redis_pass)
    end

    -- Sliding window counter: INCR + EXPIRE
    local window = math.ceil(1 / zone.rate)  -- window size in seconds
    if window < 1 then window = 1 end

    local current, incr_err = red:incr(redis_key)
    if not current then
        red:set_keepalive(10000, 10)
        ngx.log(ngx.WARN, "[npo:ratelimit] Redis INCR failed: ", incr_err)
        return _M.evaluate(zone_name, custom_key)
    end

    if tonumber(current) == 1 then
        red:expire(redis_key, window)
    end

    red:set_keepalive(10000, 10)

    current = tonumber(current)
    local remaining = math.max(0, capacity - current)
    local allowed = current <= capacity
    local reset_after = window

    return allowed, remaining, 0, capacity, reset_after
end

--- Cluster-aware access phase handler.
-- Uses cluster evaluation when HA is enabled, local otherwise.
function _M.access_cluster(zone_name, custom_key)
    local ha_enabled = os.getenv("NPO_HA_ENABLED")
    if ha_enabled == "true" or ha_enabled == "1" then
        local allowed, remaining, delay_seconds, capacity, reset_after =
            _M.evaluate_cluster(zone_name, custom_key)

        ngx.header["X-RateLimit-Limit"] = capacity
        ngx.header["X-RateLimit-Remaining"] = remaining
        ngx.header["X-RateLimit-Reset"] = math.ceil(reset_after)

        ngx.ctx.limit_req_status = allowed and "passed" or "rejected"
        ngx.ctx.ratelimit_zone = zone_name

        local zone = zones[zone_name]
        local metric_prefix = "ratelimit:" .. zone_name

        if not allowed then
            incr_metric(metric_prefix .. ":rejected")
            ngx.status = zone.reject_status
            ngx.header["Content-Type"] = "application/json"
            ngx.header["Retry-After"] = math.ceil(reset_after)
            ngx.say(zone.reject_body)
            return ngx.exit(zone.reject_status)
        end

        incr_metric(metric_prefix .. ":passed")
    else
        return _M.access(zone_name, custom_key)
    end
end

--- Get all zone configurations and their metrics.
function _M.get_all_zones()
    local result = {}
    for name, zone in pairs(zones) do
        result[name] = { config = zone, metrics = _M.get_metrics(name) }
    end
    return result
end

--- Handle internal API requests from control plane.
function _M.handle_internal_api()
    ngx.header["Content-Type"] = "application/json"
    local cjson_local = require("cjson.safe")
    ngx.say(cjson_local.encode(_M.get_all_zones()))
end

return _M
