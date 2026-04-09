-- NPO Balancer - Least-Time Algorithm
-- Nginx Plus exclusive feature: combines lowest average response time + fewest active connections
--
-- Score = alpha * ewma_response_time + (1 - alpha) * normalized_active_connections
-- The server with the lowest score is selected.
--
-- Modes:
--   "header"    - time to first byte (TTFB)
--   "last_byte" - full response time (default, since npo_metrics tracks full response time)
--
-- Configuration keys:
--   alpha  - weight between response time and active connections (default 0.5)
--   mode   - "header" or "last_byte" (default "last_byte")

local base = require("npo.balancer.base")

local _M = {}

local metrics_dict = ngx.shared.npo_metrics

--- Select a server using the least-time algorithm.
-- @param upstream_name  string
-- @param servers        table   Array of healthy server objects
-- @param config         table   Balancer config with optional alpha, mode fields
-- @return server table
function _M.select(upstream_name, servers, config)
    if #servers == 1 then
        return servers[1]
    end

    local alpha = tonumber(config.alpha) or 0.5
    -- Clamp alpha to [0, 1]
    if alpha < 0 then alpha = 0 end
    if alpha > 1 then alpha = 1 end

    -- Gather raw scores for each server
    local candidates = {}
    local max_rt = 0
    local max_conn = 0

    for i, server in ipairs(servers) do
        local addr = server.addr or (server.host .. ":" .. server.port)

        -- Read EWMA response time from metrics dict
        local rt_key = upstream_name .. ":" .. addr .. ":response_time_avg"
        local rt = metrics_dict:get(rt_key) or 0

        -- Read active connections from upstream_state
        local active = base.get_active_conn(upstream_name, addr)

        candidates[i] = {
            server = server,
            response_time = rt,
            active_conn = active,
        }

        if rt > max_rt then max_rt = rt end
        if active > max_conn then max_conn = active end
    end

    -- Normalize and score
    local best_idx = 1
    local best_score = math.huge

    for i, c in ipairs(candidates) do
        -- Normalize response time to [0, 1]
        local norm_rt = 0
        if max_rt > 0 then
            norm_rt = c.response_time / max_rt
        end

        -- Normalize active connections to [0, 1]
        local norm_conn = 0
        if max_conn > 0 then
            norm_conn = c.active_conn / max_conn
        end

        local score = alpha * norm_rt + (1 - alpha) * norm_conn

        -- Tie-breaking: add a tiny jitter based on index to avoid all workers
        -- hammering the same server when scores are identical
        score = score + (i * 1e-9)

        if score < best_score then
            best_score = score
            best_idx = i
        end
    end

    return candidates[best_idx].server
end

-- Register with the base module
base.register("least_time", _M)

return _M
