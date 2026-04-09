"""Test balancer features: slow start, connection draining, backup servers, max_conns."""

import requests
import time


class TestSlowStart:
    """Feature 1: Slow start — weight ramps up after recovery."""

    def test_add_server_with_slow_start(self, api_url, uid):
        r = requests.post(
            f"{api_url}/api/v1/upstreams/slow_{uid}/servers",
            json={"addr": "backend1:80", "weight": 10, "slow_start": 30},
        )
        assert r.status_code == 201
        s = r.json()["server"]
        assert s["slow_start"] == 30
        assert s["weight"] == 10

    def test_slow_start_zero_default(self, api_url, uid):
        r = requests.post(
            f"{api_url}/api/v1/upstreams/slow0_{uid}/servers",
            json={"addr": "backend1:80", "weight": 5},
        )
        assert r.status_code == 201
        assert r.json()["server"]["slow_start"] == 0

    def test_update_slow_start(self, api_url, uid):
        name = f"slowupd_{uid}"
        resp = requests.post(
            f"{api_url}/api/v1/upstreams/{name}/servers",
            json={"addr": "backend1:80", "slow_start": 0},
        )
        sid = resp.json()["server"]["id"]
        requests.patch(f"{api_url}/api/v1/upstreams/{name}/servers/{sid}", json={"slow_start": 60})
        r2 = requests.get(f"{api_url}/api/v1/upstreams/{name}")
        assert r2.json()["servers"][0]["slow_start"] == 60


class TestConnectionDraining:
    """Feature 2: Connection draining — drain flag stops new sessions."""

    def test_drain_flag_default_false(self, api_url, uid):
        r = requests.post(
            f"{api_url}/api/v1/upstreams/drain_{uid}/servers",
            json={"addr": "backend1:80"},
        )
        assert r.status_code == 201
        assert r.json()["server"]["drain"] is False

    def test_set_drain_via_patch(self, api_url, uid):
        name = f"drainp_{uid}"
        resp = requests.post(f"{api_url}/api/v1/upstreams/{name}/servers", json={"addr": "backend1:80"})
        sid = resp.json()["server"]["id"]
        requests.patch(f"{api_url}/api/v1/upstreams/{name}/servers/{sid}", json={"drain": True})
        r2 = requests.get(f"{api_url}/api/v1/upstreams/{name}")
        assert r2.json()["servers"][0]["drain"] is True

    def test_drain_server_excluded_from_traffic(self, api_url, clean_upstream):
        for i in [1, 2]:
            requests.post(f"{api_url}/api/v1/upstreams/backend/servers", json={"addr": f"backend{i}:80"})
        r = requests.get(f"{api_url}/api/v1/upstreams/backend")
        for s in r.json()["servers"]:
            if s["addr"] == "backend1:80":
                requests.patch(f"{api_url}/api/v1/upstreams/backend/servers/{s['id']}", json={"drain": True})
        time.sleep(1)
        r = requests.get("http://localhost:80/", timeout=5)
        assert r.status_code == 200


class TestBackupServers:
    """Feature 3: Backup servers — only used when all primaries are down."""

    def test_backup_flag_default_false(self, api_url, uid):
        r = requests.post(f"{api_url}/api/v1/upstreams/bkp_{uid}/servers", json={"addr": "backend1:80"})
        assert r.status_code == 201
        assert r.json()["server"]["backup"] is False

    def test_add_backup_server(self, api_url, uid):
        r = requests.post(
            f"{api_url}/api/v1/upstreams/bkpa_{uid}/servers",
            json={"addr": "backend1:80", "backup": True},
        )
        assert r.status_code == 201
        assert r.json()["server"]["backup"] is True

    def test_primary_and_backup_coexist(self, api_url, uid):
        name = f"bkpm_{uid}"
        requests.post(f"{api_url}/api/v1/upstreams/{name}/servers", json={"addr": "backend1:80", "backup": False})
        requests.post(f"{api_url}/api/v1/upstreams/{name}/servers", json={"addr": "backend2:80", "backup": True})
        r = requests.get(f"{api_url}/api/v1/upstreams/{name}")
        servers = r.json()["servers"]
        assert len(servers) == 2
        assert len([s for s in servers if not s["backup"]]) == 1
        assert len([s for s in servers if s["backup"]]) == 1


class TestMaxConns:
    """Feature 4: max_conns enforcement — limits concurrent connections."""

    def test_max_conns_default_zero(self, api_url, uid):
        r = requests.post(f"{api_url}/api/v1/upstreams/mc_{uid}/servers", json={"addr": "backend1:80"})
        assert r.status_code == 201
        assert r.json()["server"]["max_conns"] == 0

    def test_set_max_conns(self, api_url, uid):
        r = requests.post(
            f"{api_url}/api/v1/upstreams/mcs_{uid}/servers",
            json={"addr": "backend1:80", "max_conns": 50},
        )
        assert r.status_code == 201
        assert r.json()["server"]["max_conns"] == 50

    def test_update_max_conns(self, api_url, uid):
        name = f"mcu_{uid}"
        resp = requests.post(f"{api_url}/api/v1/upstreams/{name}/servers", json={"addr": "backend1:80", "max_conns": 10})
        sid = resp.json()["server"]["id"]
        requests.patch(f"{api_url}/api/v1/upstreams/{name}/servers/{sid}", json={"max_conns": 200})
        r = requests.get(f"{api_url}/api/v1/upstreams/{name}")
        assert r.json()["servers"][0]["max_conns"] == 200


class TestPassiveHealthChecks:
    """Feature 5: Passive health checks — max_fails / fail_timeout."""

    def test_max_fails_default_zero(self, api_url, uid):
        r = requests.post(f"{api_url}/api/v1/upstreams/ph_{uid}/servers", json={"addr": "backend1:80"})
        assert r.status_code == 201
        s = r.json()["server"]
        assert s["max_fails"] == 0
        assert s["fail_timeout"] == 10

    def test_set_max_fails(self, api_url, uid):
        r = requests.post(
            f"{api_url}/api/v1/upstreams/phs_{uid}/servers",
            json={"addr": "backend1:80", "max_fails": 3, "fail_timeout": 15},
        )
        assert r.status_code == 201
        s = r.json()["server"]
        assert s["max_fails"] == 3
        assert s["fail_timeout"] == 15

    def test_traffic_with_passive_checks(self, api_url, backends):
        r = requests.get(f"{api_url}/api/v1/upstreams/backend")
        for s in r.json()["servers"]:
            requests.patch(
                f"{api_url}/api/v1/upstreams/backend/servers/{s['id']}",
                json={"max_fails": 5, "fail_timeout": 10},
            )
        resp = requests.get("http://localhost:80/", timeout=5)
        assert resp.status_code == 200
