-- NPO Rate Limiter - Dry Run Mode
-- Evaluates rate limits but does NOT reject requests.
-- Sets headers indicating what would have happened.
-- Useful for testing rate limit configurations before enforcement.

local ratelimit = require("npo.ratelimit")

local _M = {
    _VERSION = "0.1.0",
}

--- Dry-run access phase handler.
-- Evaluates the rate limit for the given zone but never rejects.
-- Sets X-RateLimit-DryRun header to indicate what would have happened.
-- @param zone_name string the zone to evaluate
-- @param custom_key optional string override for the rate limit key
function _M.access(zone_name, custom_key)
    local allowed, remaining, delay_seconds, capacity, reset_after =
        ratelimit.evaluate(zone_name, custom_key)

    -- Set standard rate limit headers so operators can observe
    ngx.header["X-RateLimit-Limit"] = capacity
    ngx.header["X-RateLimit-Remaining"] = remaining
    ngx.header["X-RateLimit-Reset"] = math.ceil(reset_after)

    -- Set dry-run indicator header
    if not allowed then
        ngx.header["X-RateLimit-DryRun"] = "would-reject"
        ngx.log(ngx.WARN, "[npo:ratelimit:dryrun] zone=", zone_name,
                " would reject request",
                " remaining=", remaining,
                " key=", custom_key or "(resolved)")

        ngx.ctx.limit_req_status = "dryrun-rejected"
    elseif delay_seconds > 0 then
        ngx.header["X-RateLimit-DryRun"] = "would-delay"
        ngx.log(ngx.INFO, "[npo:ratelimit:dryrun] zone=", zone_name,
                " would delay request by ", delay_seconds, "s",
                " remaining=", remaining)

        ngx.ctx.limit_req_status = "dryrun-delayed"
    else
        ngx.header["X-RateLimit-DryRun"] = "passed"
        ngx.ctx.limit_req_status = "dryrun-passed"
    end

    ngx.ctx.ratelimit_zone = zone_name
    ngx.ctx.ratelimit_remaining = remaining

    -- Record metrics under dryrun namespace
    local metrics_dict = ngx.shared.npo_metrics
    if metrics_dict then
        local prefix = "ratelimit_dryrun:" .. zone_name
        metrics_dict:incr(prefix .. ":total", 1, 0)
        if not allowed then
            metrics_dict:incr(prefix .. ":would_reject", 1, 0)
        elseif delay_seconds > 0 then
            metrics_dict:incr(prefix .. ":would_delay", 1, 0)
        else
            metrics_dict:incr(prefix .. ":passed", 1, 0)
        end
    end

    -- Request always proceeds in dry-run mode
end

--- Get dry-run metrics for a zone.
function _M.get_metrics(zone_name)
    local metrics_dict = ngx.shared.npo_metrics
    local prefix = "ratelimit_dryrun:" .. zone_name
    return {
        total        = metrics_dict and (metrics_dict:get(prefix .. ":total") or 0) or 0,
        passed       = metrics_dict and (metrics_dict:get(prefix .. ":passed") or 0) or 0,
        would_reject = metrics_dict and (metrics_dict:get(prefix .. ":would_reject") or 0) or 0,
        would_delay  = metrics_dict and (metrics_dict:get(prefix .. ":would_delay") or 0) or 0,
    }
end

return _M
