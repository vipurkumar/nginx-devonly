-- NPO Metrics - Worker Process Statistics
-- Track per-worker request counts using ngx.worker.id()

local cjson = require("cjson.safe")

local _M = {}

local metrics_dict = ngx.shared.npo_metrics

-- Record a request for the current worker (called from log_by_lua)
function _M.record_request()
    local worker_id = ngx.worker.id()
    metrics_dict:incr("worker:" .. worker_id .. ":requests", 1, 0)
end

-- Get per-worker stats
function _M.get_stats()
    local worker_count = ngx.worker.count()
    local workers = {}
    local total = 0

    for id = 0, worker_count - 1 do
        local requests = metrics_dict:get("worker:" .. id .. ":requests") or 0
        workers[id] = {
            requests = requests,
        }
        total = total + requests
    end

    return {
        worker_count = worker_count,
        total_requests = total,
        workers = workers,
    }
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
    ngx.say(cjson.encode(_M.get_stats()))
end

return _M
