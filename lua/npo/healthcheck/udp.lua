-- NPO Active Health Check - UDP Probe
-- Performs UDP checks against upstream servers

local _M = {}

function _M.check(server, config)
    local host = server.host or server.addr
    local port = server.port or 80
    local udp_config = config.udp or {}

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

    -- Override port if specified in UDP config
    if udp_config.port then
        port = udp_config.port
    end

    local sock = ngx.socket.udp()
    sock:settimeout(config.timeout * 1000)  -- convert to ms

    local ok, err = sock:setpeername(host, port)
    if not ok then
        return false, "udp connect failed: " .. (err or "unknown"), nil
    end

    -- Optionally send data and check response
    if udp_config.send then
        local ok, err = sock:send(udp_config.send)
        if not ok then
            sock:close()
            return false, "udp send failed: " .. (err or "unknown"), nil
        end

        if udp_config.expect then
            local data, err = sock:receive()
            if not data then
                sock:close()
                return false, "udp receive failed: " .. (err or "unknown"), nil
            end
            if data ~= udp_config.expect then
                sock:close()
                return false, "udp response mismatch: got '" .. data .. "'", nil
            end
        end
    end

    sock:close()
    return true, nil, nil
end

return _M
