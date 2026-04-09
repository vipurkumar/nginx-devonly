"""Test stream health checks, UDP health, mandatory persistent, server route."""
import requests

class TestStreamHealthChecks:
    def test_stream_health_api(self, api_url):
        r = requests.get(f"{api_url}/api/v1/stream/upstreams")
        assert r.status_code == 200

class TestMandatoryPersistent:
    def test_configure_mandatory_persistent(self, api_url, backends):
        r = requests.post(
            f"{api_url}/api/v1/healthchecks",
            json={
                "upstream": "backend",
                "type": "http",
                "http": {"path": "/health", "expected_statuses": [200]},
                "interval": 5,
                "mandatory": True,
                "mandatory_persistent": True,
            },
        )
        assert r.status_code == 201

class TestUDPHealthCheck:
    def test_configure_udp_check(self, api_url, backends):
        r = requests.post(
            f"{api_url}/api/v1/healthchecks",
            json={
                "upstream": "backend",
                "type": "udp",
                "udp": {"port": 53},
                "interval": 10,
                "fall": 3,
                "rise": 2,
            },
        )
        assert r.status_code == 201

class TestServerRoute:
    def test_add_server_with_route(self, api_url, uid):
        r = requests.post(
            f"{api_url}/api/v1/upstreams/route_{uid}/servers",
            json={"addr": "backend1:80", "route": "zone-a"},
        )
        assert r.status_code == 201
        # Route field should be preserved
        r2 = requests.get(f"{api_url}/api/v1/upstreams/route_{uid}")
        servers = r2.json()["servers"]
        assert servers[0].get("route") == "zone-a"

    def test_server_without_route(self, api_url, uid):
        r = requests.post(
            f"{api_url}/api/v1/upstreams/noroute_{uid}/servers",
            json={"addr": "backend1:80"},
        )
        assert r.status_code == 201
