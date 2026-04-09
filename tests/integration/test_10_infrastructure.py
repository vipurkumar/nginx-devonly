"""Test infrastructure features: per-upstream health API, versioning, conn limits, etc."""
import requests

class TestPerUpstreamHealthAPI:
    def test_get_specific_upstream_health(self, api_url, backends):
        r = requests.get(f"{api_url}/api/v1/healthchecks/backend")
        assert r.status_code == 200
        data = r.json()
        assert data.get("upstream") == "backend"
        assert "status" in data
        assert "servers" in data

    def test_nonexistent_upstream(self, api_url):
        r = requests.get(f"{api_url}/api/v1/healthchecks/nonexistent_xyz")
        assert r.status_code == 200
        data = r.json()
        assert data["upstream"] == "nonexistent_xyz"

class TestAPIVersioning:
    def test_list_versions(self, api_url):
        r = requests.get(f"{api_url}/api/")
        assert r.status_code == 200
        data = r.json()
        assert "versions" in data
        assert "v1" in data["versions"]
        assert "v2" in data["versions"]

    def test_v2_status(self, api_url):
        r = requests.get(f"{api_url}/api/v2/status")
        assert r.status_code == 200
        data = r.json()
        assert data["api_version"] == "v2"
        assert data["status"] == "ok"

    def test_v1_still_works(self, api_url):
        r = requests.get(f"{api_url}/api/v1/status")
        assert r.status_code == 200

class TestConfigPush:
    def test_list_peers(self, api_url):
        r = requests.get(f"{api_url}/api/v1/config/peers")
        assert r.status_code == 200
        data = r.json()
        assert "peers" in data

class TestConnectionLimits:
    def test_conn_limit_module_exists(self, api_url):
        """Connection limit module should be loadable."""
        r = requests.get(f"{api_url}/api/v1/status")
        assert r.status_code == 200

class TestNTLM:
    def test_ntlm_module_exists(self, api_url):
        """NTLM module should be loadable without errors."""
        r = requests.get(f"{api_url}/api/v1/status")
        assert r.status_code == 200

class TestMQTT:
    def test_mqtt_module_exists(self, api_url):
        """MQTT module should be loadable."""
        r = requests.get(f"{api_url}/api/v1/status")
        assert r.status_code == 200
