-- NPO MQTT Protocol Support
-- Parses MQTT CONNECT packets in preread phase for client routing

local _M = {}

function _M.preread()
    local sock = ngx.req.socket(true)
    if not sock then return end

    local data, err = sock:peek(256)
    if not data then return end

    if #data < 2 then return end

    local byte1 = string.byte(data, 1)
    local packet_type = bit.rshift(byte1, 4)
    if packet_type ~= 1 then return end  -- Not CONNECT

    -- Parse remaining length (variable-length encoding)
    local offset = 2
    local remaining_length = 0
    local multiplier = 1
    repeat
        if offset > #data then return end
        local encoded_byte = string.byte(data, offset)
        remaining_length = remaining_length + bit.band(encoded_byte, 127) * multiplier
        multiplier = multiplier * 128
        offset = offset + 1
    until bit.band(encoded_byte, 128) == 0

    -- Skip protocol name (2-byte length + "MQTT" or "MQIsdp")
    if offset + 1 > #data then return end
    local proto_len = bit.lshift(string.byte(data, offset), 8) + string.byte(data, offset + 1)
    offset = offset + 2 + proto_len

    -- Skip protocol level (1 byte) + connect flags (1 byte) + keep alive (2 bytes)
    offset = offset + 4

    -- Parse client ID (2-byte length prefix + UTF-8 string)
    if offset + 1 > #data then return end
    local client_id_len = bit.lshift(string.byte(data, offset), 8) + string.byte(data, offset + 1)
    offset = offset + 2

    if offset + client_id_len - 1 > #data then return end
    local client_id = data:sub(offset, offset + client_id_len - 1)

    if client_id and client_id ~= "" then
        ngx.ctx.mqtt_client_id = client_id
        ngx.log(ngx.INFO, "[npo:mqtt] CONNECT from client: ", client_id)
    end
end

function _M.get_client_id()
    return ngx.ctx.mqtt_client_id
end

return _M
