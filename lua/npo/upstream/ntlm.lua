-- NPO NTLM Upstream Support
-- Detects NTLM/Negotiate auth and pins connections during handshake

local _M = {}
local kv_dict = ngx.shared.npo_kv

function _M.is_ntlm_request()
    local auth = ngx.var.http_authorization or ""
    return auth:match("^NTLM") ~= nil or auth:match("^Negotiate") ~= nil
end

function _M.access()
    if _M.is_ntlm_request() then
        ngx.ctx.npo_ntlm = true
        -- Pin this client to a specific backend for the NTLM handshake duration
        local client_key = ngx.var.remote_addr .. ":" .. (ngx.var.remote_port or "0")
        local pinned = kv_dict:get("ntlm:" .. client_key)
        if pinned then
            ngx.ctx.npo_ntlm_pinned_server = pinned
        end
    end
end

function _M.pin_server(client_key, server_addr)
    -- Pin for 60 seconds (covers multi-round NTLM handshake)
    kv_dict:set("ntlm:" .. client_key, server_addr, 60)
end

function _M.header_filter()
    if ngx.ctx.npo_ntlm then
        local www_auth = ngx.header["WWW-Authenticate"] or ""
        if www_auth:match("NTLM") or www_auth:match("Negotiate") then
            local client_key = ngx.var.remote_addr .. ":" .. (ngx.var.remote_port or "0")
            local server_addr = ngx.ctx.npo_upstream_addr
            if server_addr then
                _M.pin_server(client_key, server_addr)
            end
        end
    end
end

return _M
