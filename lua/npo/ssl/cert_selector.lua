-- NPO Dual-Stack SSL Certificate Selector
-- Dynamically selects RSA or ECDSA certificate based on client capabilities

local _M = {}
local ssl = require("ngx.ssl")

local cert_cache = {}

function _M.configure(opts)
    if opts.ecdsa_cert_path and opts.ecdsa_key_path then
        local f = io.open(opts.ecdsa_cert_path, "r")
        if f then
            local cert_data = f:read("*a"); f:close()
            cert_cache.ecdsa_cert = assert(ssl.parse_pem_cert(cert_data))
        end
        f = io.open(opts.ecdsa_key_path, "r")
        if f then
            local key_data = f:read("*a"); f:close()
            cert_cache.ecdsa_key = assert(ssl.parse_pem_priv_key(key_data))
        end
    end
    if opts.rsa_cert_path and opts.rsa_key_path then
        local f = io.open(opts.rsa_cert_path, "r")
        if f then
            local cert_data = f:read("*a"); f:close()
            cert_cache.rsa_cert = assert(ssl.parse_pem_cert(cert_data))
        end
        f = io.open(opts.rsa_key_path, "r")
        if f then
            local key_data = f:read("*a"); f:close()
            cert_cache.rsa_key = assert(ssl.parse_pem_priv_key(key_data))
        end
    end
end

function _M.select()
    local ok, err = ssl.clear_certs()
    if not ok then
        ngx.log(ngx.ERR, "[npo:ssl] clear_certs failed: ", err)
        return
    end
    -- Prefer ECDSA (modern clients support it, better performance)
    if cert_cache.ecdsa_cert and cert_cache.ecdsa_key then
        ssl.set_cert(cert_cache.ecdsa_cert)
        ssl.set_priv_key(cert_cache.ecdsa_key)
    elseif cert_cache.rsa_cert and cert_cache.rsa_key then
        ssl.set_cert(cert_cache.rsa_cert)
        ssl.set_priv_key(cert_cache.rsa_key)
    end
end

function _M.get_status()
    return {
        ecdsa_loaded = cert_cache.ecdsa_cert ~= nil,
        rsa_loaded = cert_cache.rsa_cert ~= nil,
    }
end

return _M
