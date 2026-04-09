-- NPO FIPS Compliance Module
-- Verifies FIPS mode and validates cryptographic algorithms

local _M = { fips_enabled = false }

function _M.init()
    local ok, openssl = pcall(require, "resty.openssl")
    if ok then
        if openssl.get_fips_mode then
            _M.fips_enabled = openssl.get_fips_mode()
        end
    end
    ngx.log(ngx.INFO, "[npo:fips] FIPS mode: ", _M.fips_enabled and "ACTIVE" or "inactive")
end

local FIPS_APPROVED = {
    HS256 = true, HS384 = true, HS512 = true,
    RS256 = true, RS384 = true, RS512 = true,
    ES256 = true, ES384 = true, ES512 = true,
    PS256 = true, PS384 = true, PS512 = true,
}

function _M.validate_algorithm(alg)
    if not _M.fips_enabled then return true end
    return FIPS_APPROVED[alg] == true
end

function _M.get_status()
    return {
        fips_enabled = _M.fips_enabled,
        openssl_available = pcall(require, "resty.openssl"),
    }
end

return _M
