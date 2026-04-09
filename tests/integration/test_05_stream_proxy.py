"""Test stream (TCP/UDP) proxy support (Feature 8)."""

import requests
import time
import pytest


@pytest.fixture()
def stream_suffix():
    """Unique suffix for each test run to avoid conflicts."""
    return str(int(time.time() * 1000))[-6:]


class TestStreamUpstreamAPI:
    """Feature 8: Stream upstream management via file-based API."""

    def test_list_stream_upstreams(self, api_url):
        r = requests.get(f"{api_url}/api/v1/stream/upstreams")
        assert r.status_code == 200
        data = r.json()
        assert isinstance(data, dict)

    def test_add_stream_server(self, api_url, stream_suffix):
        name = f"tcp_add_{stream_suffix}"
        r = requests.post(
            f"{api_url}/api/v1/stream/upstreams/{name}/servers",
            json={"addr": "backend1:80", "weight": 1},
        )
        assert r.status_code == 201
        data = r.json()
        assert data["status"] == "added"
        assert data["server"]["addr"] == "backend1:80"

    def test_add_stream_server_with_backup(self, api_url, stream_suffix):
        name = f"tcp_bkp_{stream_suffix}"
        r = requests.post(
            f"{api_url}/api/v1/stream/upstreams/{name}/servers",
            json={"addr": "backend1:80", "backup": True},
        )
        assert r.status_code == 201
        assert r.json()["server"]["backup"] is True

    def test_add_duplicate_stream_server(self, api_url, stream_suffix):
        name = f"tcp_dup_{stream_suffix}"
        requests.post(
            f"{api_url}/api/v1/stream/upstreams/{name}/servers",
            json={"addr": "backend1:80"},
        )
        r = requests.post(
            f"{api_url}/api/v1/stream/upstreams/{name}/servers",
            json={"addr": "backend1:80"},
        )
        assert r.status_code == 409

    def test_get_stream_upstream(self, api_url, stream_suffix):
        name = f"tcp_get_{stream_suffix}"
        requests.post(
            f"{api_url}/api/v1/stream/upstreams/{name}/servers",
            json={"addr": "backend2:80"},
        )
        r = requests.get(f"{api_url}/api/v1/stream/upstreams/{name}")
        assert r.status_code == 200
        data = r.json()
        assert data["upstream"] == name
        assert len(data["servers"]) >= 1

    def test_delete_stream_server(self, api_url, stream_suffix):
        name = f"tcp_del_{stream_suffix}"
        resp = requests.post(
            f"{api_url}/api/v1/stream/upstreams/{name}/servers",
            json={"addr": "backend3:80"},
        )
        server_id = resp.json()["server"]["id"]

        r = requests.delete(
            f"{api_url}/api/v1/stream/upstreams/{name}/servers/{server_id}"
        )
        assert r.status_code == 200

    def test_list_stream_upstreams_has_entries(self, api_url, stream_suffix):
        name = f"tcp_list_{stream_suffix}"
        requests.post(
            f"{api_url}/api/v1/stream/upstreams/{name}/servers",
            json={"addr": "backend1:80"},
        )
        r = requests.get(f"{api_url}/api/v1/stream/upstreams")
        assert r.status_code == 200
        data = r.json()
        assert isinstance(data, dict)
        assert len(data) > 0

    def test_stream_server_requires_addr(self, api_url, stream_suffix):
        name = f"tcp_bad_{stream_suffix}"
        r = requests.post(
            f"{api_url}/api/v1/stream/upstreams/{name}/servers",
            json={"weight": 1},
        )
        assert r.status_code == 400
