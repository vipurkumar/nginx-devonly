-- NPO JWE (JSON Web Encryption) Support
-- Decrypts JWE compact serialization tokens (5-part format)
-- Supports RSA-OAEP + A256GCM (most common combination)

local cjson = require("cjson.safe")
local _M = {}

local function base64url_decode(input)
    if not input then return nil end
    local s = input:gsub("-", "+"):gsub("_", "/")
    local pad = 4 - (#s % 4)
    if pad < 4 then s = s .. string.rep("=", pad) end
    return ngx.decode_base64(s)
end

function _M.is_jwe(token)
    if not token then return false end
    local count = 0
    for _ in token:gmatch("[^%.]+") do count = count + 1 end
    return count == 5
end

function _M.decrypt(token, private_key_pem)
    -- Parse 5-part compact serialization
    local parts = {}
    for part in token:gmatch("[^%.]+") do table.insert(parts, part) end
    if #parts ~= 5 then return nil, "not a JWE token" end

    local header_json = base64url_decode(parts[1])
    if not header_json then return nil, "invalid JWE header" end
    local header = cjson.decode(header_json)
    if not header then return nil, "invalid JWE header JSON" end

    -- Validate algorithms
    local supported_alg = { ["RSA-OAEP"] = true, ["RSA-OAEP-256"] = true, ["RSA1_5"] = true }
    local supported_enc = { ["A256GCM"] = true, ["A128GCM"] = true, ["A128CBC-HS256"] = true, ["A256CBC-HS512"] = true }
    if not supported_alg[header.alg] then
        return nil, "unsupported JWE alg: " .. tostring(header.alg)
    end
    if not supported_enc[header.enc] then
        return nil, "unsupported JWE enc: " .. tostring(header.enc)
    end

    local encrypted_key = base64url_decode(parts[2])
    local iv = base64url_decode(parts[3])
    local ciphertext = base64url_decode(parts[4])
    local tag = base64url_decode(parts[5])

    if not encrypted_key or not iv or not ciphertext or not tag then
        return nil, "failed to decode JWE components"
    end

    -- Decrypt CEK using RSA
    local ok_pkey, pkey_mod = pcall(require, "resty.openssl.pkey")
    if not ok_pkey then
        return nil, "resty.openssl.pkey required for JWE decryption"
    end

    local pk, pk_err = pkey_mod.new(private_key_pem)
    if not pk then return nil, "failed to load private key: " .. (pk_err or "") end

    local padding = "oaep"
    if header.alg == "RSA1_5" then padding = "pkcs1" end

    local cek, dec_err = pk:decrypt(encrypted_key, "rsa", nil, { rsa_padding = padding })
    if not cek then return nil, "CEK decryption failed: " .. (dec_err or "") end

    -- Decrypt content using AES-GCM
    local ok_cipher, cipher_mod = pcall(require, "resty.openssl.cipher")
    if not ok_cipher then
        return nil, "resty.openssl.cipher required for JWE decryption"
    end

    local cipher_name
    if header.enc == "A256GCM" then cipher_name = "aes-256-gcm"
    elseif header.enc == "A128GCM" then cipher_name = "aes-128-gcm"
    else return nil, "unsupported content encryption: " .. header.enc end

    local c, c_err = cipher_mod.new(cipher_name)
    if not c then return nil, "cipher init failed: " .. (c_err or "") end

    local aad = parts[1]  -- Protected header is AAD
    local plaintext, final_err = c:decrypt(cek, iv, ciphertext, false, aad, tag)
    if not plaintext then
        return nil, "AES-GCM decryption failed: " .. (final_err or "")
    end

    return plaintext
end

return _M
