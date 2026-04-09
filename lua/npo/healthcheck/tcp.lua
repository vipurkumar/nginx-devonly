-- NPO Active Health Check - TCP Probe
-- Performs TCP connect checks against upstream servers

local _M = {}

function _M.check(server, config)
    local host = server.host or server.addr
    local port = server.port or 80
    local tcp_config = config.tcp or {}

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

    -- Override port if specified in TCP config
    if tcp_config.port then
        port = tcp_config.port
    end

    local sock = ngx.socket.tcp()
    sock:settimeout(config.timeout * 1000)  -- convert to ms

    local ok, err = sock:connect(host, port)
    if not ok then
        return false, "tcp connect failed: " .. (err or "unknown"), nil
    end

    -- Optionally send data and check response
    if tcp_config.send then
        local bytes, err = sock:send(tcp_config.send)
        if not bytes then
            sock:close()
            return false, "tcp send failed: " .. (err or "unknown"), nil
        end

        if tcp_config.expect then
            local data, err = sock:receive(#tcp_config.expect)
            if not data then
                sock:close()
                return false, "tcp receive failed: " .. (err or "unknown"), nil
            end
            if data ~= tcp_config.expect then
                sock:close()
                return false, "tcp response mismatch: got '" .. data .. "'", nil
            end
        end
    end

    sock:close()
    return true, nil, nil
end

return _M
