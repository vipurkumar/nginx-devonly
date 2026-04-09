-- NPO Active Health Check - HTTP Probe
-- Sends HTTP requests to upstream servers to check health

local http = require("resty.http")

local _M = {}

function _M.check(server, config)
    local host = server.host or server.addr
    local port = server.port or 80
    local hc = config.http or {}
    local path = hc.path or "/health"
    local expected = hc.expected_statuses or { 200 }
    local headers = hc.headers or {}

    -- Parse addr if host:port format
    if not server.host and server.addr then
        local h, p = server.addr:match("^(.+):(%d+)$")
        if h then
            host = h
            port = tonumber(p)
        else
            host = server.addr
        end
    end

    local httpc = http.new()
    httpc:set_timeout(config.timeout * 1000)  -- convert to ms

    -- Connect to the upstream server
    local ok, err = httpc:connect(host, port)
    if not ok then
        return false, "connection failed: " .. (err or "unknown"), nil
    end

    -- Build request headers
    local req_headers = {
        ["Host"] = headers.Host or host,
        ["User-Agent"] = "NPO-HealthCheck/0.1",
    }
    for k, v in pairs(headers) do
        req_headers[k] = v
    end

    -- Send the health check request
    local res, err = httpc:request({
        method = hc.method or "GET",
        path = path,
        headers = req_headers,
    })

    if not res then
        httpc:close()
        return false, "request failed: " .. (err or "unknown"), nil
    end

    -- Read and discard the body
    local body, err = res:read_body()

    local status = res.status
    httpc:set_keepalive()

    -- Check if the status code matches expected
    local status_ok = false
    for _, expected_status in ipairs(expected) do
        if status == expected_status then
            status_ok = true
            break
        end
    end

    if not status_ok then
        httpc:set_keepalive()
        return false, "unexpected status: " .. tostring(status), status
    end

    -- Match block validation (headers and body regex)
    local match = hc.match or config.match
    if match then
        -- Check response headers
        if match.headers then
            for header_name, pattern in pairs(match.headers) do
                local header_val = res.headers and res.headers[header_name]
                if not header_val or not ngx.re.find(tostring(header_val), pattern, "jo") then
                    httpc:set_keepalive()
                    return false, "header match failed: " .. header_name .. " !~ " .. pattern, status
                end
            end
        end
        -- Check response body
        if match.body then
            if not body or not ngx.re.find(body, match.body, "jo") then
                httpc:set_keepalive()
                return false, "body match failed: " .. match.body, status
            end
        end
    end

    return true, nil, status
end

return _M
