"""Test basic API functionality and upstream CRUD."""

import requests


class TestAPIStatus:
    def test_status_endpoint(self, api_url):
        r = requests.get(f"{api_url}/api/v1/status")
        assert r.status_code == 200
        data = r.json()
        assert data["status"] == "ok"
        assert "version" in data

    def test_dashboard_redirect(self, api_url):
        r = requests.get(f"{api_url}/", allow_redirects=False)
        assert r.status_code == 302
        assert "/dashboard/" in r.headers.get("Location", "")


class TestUpstreamCRUD:
    def test_list_upstreams(self, api_url):
        r = requests.get(f"{api_url}/api/v1/upstreams")
        assert r.status_code == 200

    def test_add_server(self, api_url, uid):
        r = requests.post(
            f"{api_url}/api/v1/upstreams/crud_add_{uid}/servers",
            json={"addr": "backend1:80", "weight": 2},
        )
        assert r.status_code == 201
        data = r.json()
        assert data["status"] == "added"
        assert data["server"]["addr"] == "backend1:80"
        assert data["server"]["weight"] == 2

    def test_add_duplicate_server(self, api_url, uid):
        name = f"crud_dup_{uid}"
        requests.post(f"{api_url}/api/v1/upstreams/{name}/servers", json={"addr": "backend1:80"})
        r = requests.post(f"{api_url}/api/v1/upstreams/{name}/servers", json={"addr": "backend1:80"})
        assert r.status_code == 409

    def test_get_upstream(self, api_url, uid):
        name = f"crud_get_{uid}"
        requests.post(f"{api_url}/api/v1/upstreams/{name}/servers", json={"addr": "backend1:80"})
        r = requests.get(f"{api_url}/api/v1/upstreams/{name}")
        assert r.status_code == 200
        data = r.json()
        assert data["upstream"] == name
        assert len(data["servers"]) == 1

    def test_update_server(self, api_url, uid):
        name = f"crud_upd_{uid}"
        resp = requests.post(f"{api_url}/api/v1/upstreams/{name}/servers", json={"addr": "backend1:80", "weight": 1})
        server_id = resp.json()["server"]["id"]
        r = requests.patch(f"{api_url}/api/v1/upstreams/{name}/servers/{server_id}", json={"weight": 5})
        assert r.status_code == 200
        r2 = requests.get(f"{api_url}/api/v1/upstreams/{name}")
        assert r2.json()["servers"][0]["weight"] == 5

    def test_delete_server(self, api_url, uid):
        name = f"crud_del_{uid}"
        resp = requests.post(f"{api_url}/api/v1/upstreams/{name}/servers", json={"addr": "backend1:80"})
        server_id = resp.json()["server"]["id"]
        r = requests.delete(f"{api_url}/api/v1/upstreams/{name}/servers/{server_id}")
        assert r.status_code == 200
        r2 = requests.get(f"{api_url}/api/v1/upstreams/{name}")
        assert len(r2.json()["servers"]) == 0


class TestServerFieldDefaults:
    """Verify all new server fields have proper defaults."""

    def test_new_fields_present(self, api_url, uid):
        r = requests.post(
            f"{api_url}/api/v1/upstreams/fields_{uid}/servers",
            json={"addr": "backend1:80"},
        )
        assert r.status_code == 201
        s = r.json()["server"]
        assert s["weight"] == 1
        assert s["down"] is False
        assert s["drain"] is False
        assert s["backup"] is False
        assert s["max_conns"] == 0
        assert s["max_fails"] == 0
        assert s["fail_timeout"] == 10
        assert s["slow_start"] == 0

    def test_custom_field_values(self, api_url, uid):
        r = requests.post(
            f"{api_url}/api/v1/upstreams/custom_{uid}/servers",
            json={
                "addr": "backend1:80",
                "weight": 3,
                "backup": True,
                "max_conns": 100,
                "max_fails": 5,
                "fail_timeout": 30,
                "slow_start": 60,
            },
        )
        assert r.status_code == 201
        s = r.json()["server"]
        assert s["weight"] == 3
        assert s["backup"] is True
        assert s["max_conns"] == 100
        assert s["max_fails"] == 5
        assert s["fail_timeout"] == 30
        assert s["slow_start"] == 60
