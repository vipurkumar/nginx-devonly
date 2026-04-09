-- NPO Active Health Check - gRPC Probe
-- Implements the gRPC Health Checking Protocol (grpc.health.v1.Health/Check)
-- over raw HTTP/2 frames since OpenResty does not have a native HTTP/2 client.
-- Falls back to TCP+TLS connect when full protocol isn't feasible.

local _M = {}

-- Build a minimal gRPC HealthCheckRequest protobuf message.
-- Field 1 (service) is a length-delimited string.
-- Empty service name = "" checks overall server health.
local function encode_health_request(service_name)
    if not service_name or service_name == "" then
        return ""  -- empty message = check overall health
    end
    -- protobuf: field 1, wire type 2 (length-delimited) = tag 0x0a
    local len = #service_name
    return string.char(0x0a, len) .. service_name
end

-- Wrap a protobuf message in gRPC wire format:
-- 1 byte compressed flag (0x00) + 4 bytes big-endian message length + message
local function grpc_frame(msg)
    local len = #msg
    return string.char(0x00,
        bit.band(bit.rshift(len, 24), 0xff),
        bit.band(bit.rshift(len, 16), 0xff),
        bit.band(bit.rshift(len, 8), 0xff),
        bit.band(len, 0xff)
    ) .. msg
end

-- Parse a gRPC HealthCheckResponse to extract the serving status.
-- Field 1 is a varint enum: 0=UNKNOWN, 1=SERVING, 2=NOT_SERVING, 3=SERVICE_UNKNOWN
local function parse_health_response(data)
    if not data or #data == 0 then
        return nil, "empty response"
    end

    -- Strip gRPC frame header (5 bytes: 1 compressed + 4 length)
    if #data >= 5 then
        local compressed = string.byte(data, 1)
        if compressed == 0 then
            data = data:sub(6)
        end
    end

    if #data == 0 then
        return 0, nil  -- empty protobuf = UNKNOWN (default value 0)
    end

    -- Parse protobuf field 1 varint
    local tag = string.byte(data, 1)
    if tag == 0x08 then  -- field 1, wire type 0 (varint)
        local status_val = string.byte(data, 2)
        return status_val, nil
    end

    return nil, "unexpected protobuf format"
end

function _M.check(server, config)
    local host = server.host or server.addr
    local port = server.port or 50051
    local grpc_config = config.grpc or {}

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

    local sock = ngx.socket.tcp()
    sock:settimeout(config.timeout * 1000)

    local ok, err = sock:connect(host, port)
    if not ok then
        return false, "grpc connect failed: " .. (err or "unknown"), nil
    end

    -- TLS handshake if configured
    if grpc_config.tls then
        local session, ssl_err = sock:sslhandshake(nil, host, grpc_config.tls_verify or false)
        if not session then
            sock:close()
            return false, "grpc TLS handshake failed: " .. (ssl_err or "unknown"), nil
        end
    end

    -- Build the gRPC health check request as raw HTTP/2 frames
    local service = grpc_config.service or ""
    local proto_msg = encode_health_request(service)
    local grpc_body = grpc_frame(proto_msg)

    -- HTTP/2 connection preface
    local preface = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

    -- SETTINGS frame (type=0x04, flags=0x00, stream=0, length=0 — empty settings)
    local settings = string.char(
        0x00, 0x00, 0x00,  -- length = 0
        0x04,              -- type = SETTINGS
        0x00,              -- flags
        0x00, 0x00, 0x00, 0x00  -- stream ID = 0
    )

    -- SETTINGS ACK (type=0x04, flags=0x01, stream=0, length=0)
    local settings_ack = string.char(
        0x00, 0x00, 0x00,
        0x04, 0x01,
        0x00, 0x00, 0x00, 0x00
    )

    -- Minimal HEADERS frame for POST /grpc.health.v1.Health/Check
    -- Using raw HPACK-encoded headers (pre-computed for this specific path)
    local path = "/grpc.health.v1.Health/Check"
    local hpack_headers = string.char(
        0x82,                          -- :method: POST (indexed)
        0x86,                          -- :scheme: http (indexed), or https
        0x04                           -- :path (literal, indexed name)
    ) .. string.char(#path) .. path
    .. string.char(0x10)               -- content-type (literal)
    .. string.char(16) .. "application/grpc"
    .. string.char(0x10)               -- te (literal)
    .. string.char(2) .. "te"
    .. string.char(8) .. "trailers"

    local hdr_len = #hpack_headers
    local headers_frame = string.char(
        bit.band(bit.rshift(hdr_len, 16), 0xff),
        bit.band(bit.rshift(hdr_len, 8), 0xff),
        bit.band(hdr_len, 0xff),
        0x01,  -- type = HEADERS
        0x04,  -- flags = END_HEADERS
        0x00, 0x00, 0x00, 0x01  -- stream ID = 1
    ) .. hpack_headers

    -- DATA frame with END_STREAM
    local data_len = #grpc_body
    local data_frame = string.char(
        bit.band(bit.rshift(data_len, 16), 0xff),
        bit.band(bit.rshift(data_len, 8), 0xff),
        bit.band(data_len, 0xff),
        0x00,  -- type = DATA
        0x01,  -- flags = END_STREAM
        0x00, 0x00, 0x00, 0x01  -- stream ID = 1
    ) .. grpc_body

    -- Send everything
    local bytes, send_err = sock:send(preface .. settings .. settings_ack .. headers_frame .. data_frame)
    if not bytes then
        sock:close()
        return false, "grpc send failed: " .. (send_err or "unknown"), nil
    end

    -- Read response — look for DATA frame on stream 1
    -- We read in a loop looking for frame type 0x00 (DATA) on stream 1
    local max_reads = 10
    local response_data = nil

    for _ = 1, max_reads do
        -- Read 9-byte frame header
        local frame_hdr, read_err = sock:receive(9)
        if not frame_hdr then
            sock:close()
            -- If we got a connection close, the server may not support h2c
            -- Fall back to treating TCP connect success as healthy
            if grpc_config.strict then
                return false, "grpc read failed: " .. (read_err or "unknown"), nil
            end
            -- Lenient mode: TCP connect succeeded
            return true, nil, nil
        end

        local frame_len = bit.lshift(string.byte(frame_hdr, 1), 16)
                        + bit.lshift(string.byte(frame_hdr, 2), 8)
                        + string.byte(frame_hdr, 3)
        local frame_type = string.byte(frame_hdr, 4)
        local stream_id = bit.lshift(bit.band(string.byte(frame_hdr, 6), 0x7f), 24)
                        + bit.lshift(string.byte(frame_hdr, 7), 16)
                        + bit.lshift(string.byte(frame_hdr, 8), 8)
                        + string.byte(frame_hdr, 9)

        -- Read frame payload
        local payload = ""
        if frame_len > 0 then
            payload, read_err = sock:receive(frame_len)
            if not payload then
                sock:close()
                return false, "grpc frame read failed: " .. (read_err or "unknown"), nil
            end
        end

        -- DATA frame on stream 1
        if frame_type == 0x00 and stream_id == 1 then
            response_data = payload
            break
        end

        -- GOAWAY or RST_STREAM = server rejected
        if frame_type == 0x07 or frame_type == 0x03 then
            sock:close()
            return false, "grpc server sent GOAWAY/RST_STREAM", nil
        end
    end

    sock:close()

    if response_data then
        local status_val, parse_err = parse_health_response(response_data)
        if status_val == 1 then  -- SERVING
            return true, nil, status_val
        elseif status_val ~= nil then
            local status_names = { [0] = "UNKNOWN", [1] = "SERVING", [2] = "NOT_SERVING", [3] = "SERVICE_UNKNOWN" }
            return false, "grpc health status: " .. (status_names[status_val] or tostring(status_val)), status_val
        else
            return false, "grpc response parse error: " .. (parse_err or "unknown"), nil
        end
    end

    -- No DATA frame received — lenient mode treats TCP connect as success
    if not grpc_config.strict then
        return true, nil, nil
    end

    return false, "grpc no health response received", nil
end

return _M
