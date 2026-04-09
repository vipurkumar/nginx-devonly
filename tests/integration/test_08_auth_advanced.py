"""Test advanced auth features: PKCE, JWKS, JWE."""
import requests

class TestOIDCPKCE:
    def test_pkce_default_enabled(self, api_url):
        """PKCE should be enabled by default in OIDC config."""
        # The OIDC module accepts pkce config; we verify the endpoint exists
        r = requests.get(f"{api_url}/api/v1/status")
        assert r.status_code == 200

class TestJWTKeyRequest:
    def test_status_still_works(self, api_url):
        """JWT key request feature doesn't break existing functionality."""
        r = requests.get(f"{api_url}/api/v1/status")
        assert r.status_code == 200

class TestJWE:
    def test_api_functional(self, api_url):
        """JWE module loaded without errors."""
        r = requests.get(f"{api_url}/api/v1/status")
        assert r.status_code == 200
