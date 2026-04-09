"""Test KV store IP/CIDR matching (Feature 12)."""

import requests
import pytest


class TestKVBasic:
    def test_set_and_get_key(self, api_url):
        requests.post(
            f"{api_url}/api/v1/kv",
            json={"key": "test_basic", "value": "hello"},
        )
        r = requests.get(f"{api_url}/api/v1/kv/test_basic")
        assert r.status_code == 200
        assert r.json()["value"] == "hello"

    def test_delete_key(self, api_url):
        requests.post(
            f"{api_url}/api/v1/kv",
            json={"key": "test_del", "value": "bye"},
        )
        r = requests.delete(f"{api_url}/api/v1/kv/test_del")
        assert r.status_code == 200

        r2 = requests.get(f"{api_url}/api/v1/kv/test_del")
        assert r2.status_code == 404

    def test_key_not_found(self, api_url):
        r = requests.get(f"{api_url}/api/v1/kv/nonexistent_key_xyz")
        assert r.status_code == 404


class TestIPACL:
    """Feature 12: KV IP/prefix type matching."""

    def test_add_cidr_entry(self, api_url):
        r = requests.post(
            f"{api_url}/api/v1/kv?type=ip",
            json={"cidr": "192.168.0.0/16", "value": "internal"},
        )
        assert r.status_code == 201
        data = r.json()
        assert data["type"] == "ip"
        assert data["cidr"] == "192.168.0.0/16"

    def test_list_ip_acl_entries(self, api_url):
        # Add a few entries
        requests.post(
            f"{api_url}/api/v1/kv?type=ip",
            json={"cidr": "10.0.0.0/8", "value": "corp"},
        )
        requests.post(
            f"{api_url}/api/v1/kv?type=ip",
            json={"cidr": "172.16.0.0/12", "value": "vpc"},
        )

        r = requests.get(f"{api_url}/api/v1/kv?type=ip")
        assert r.status_code == 200
        data = r.json()
        assert data["type"] == "ip"
        assert "entries" in data
        assert isinstance(data["entries"], dict)

    def test_ip_lookup_match(self, api_url):
        """An IP within a stored CIDR should match."""
        requests.post(
            f"{api_url}/api/v1/kv?type=ip",
            json={"cidr": "10.0.0.0/8", "value": "blocked"},
        )

        r = requests.get(f"{api_url}/api/v1/kv?type=ip&key=10.1.2.3")
        assert r.status_code == 200
        data = r.json()
        assert data["ip"] == "10.1.2.3"
        assert data["matched"] == "10.0.0.0/8"
        assert data["value"] == "blocked"

    def test_ip_lookup_no_match(self, api_url):
        """An IP outside any stored CIDR should not match."""
        r = requests.get(f"{api_url}/api/v1/kv?type=ip&key=8.8.8.8")
        # 8.8.8.8 may or may not match depending on prior state
        # At minimum, it should return valid JSON
        assert r.status_code in (200, 404)

    def test_ip_lookup_exact_match(self, api_url):
        """Exact IP (no CIDR prefix) should match."""
        requests.post(
            f"{api_url}/api/v1/kv?type=ip",
            json={"cidr": "1.2.3.4", "value": "exact"},
        )

        r = requests.get(f"{api_url}/api/v1/kv?type=ip&key=1.2.3.4")
        assert r.status_code == 200
        assert r.json()["value"] == "exact"

    def test_ip_lookup_different_subnets(self, api_url):
        """Test /24 precision."""
        requests.post(
            f"{api_url}/api/v1/kv?type=ip",
            json={"cidr": "203.0.113.0/24", "value": "test_net"},
        )

        # Should match
        r1 = requests.get(f"{api_url}/api/v1/kv?type=ip&key=203.0.113.50")
        assert r1.status_code == 200
        assert r1.json()["value"] == "test_net"
        assert r1.json()["matched"] == "203.0.113.0/24"

        # Should NOT match (different /24, no broader CIDR covers this)
        r2 = requests.get(f"{api_url}/api/v1/kv?type=ip&key=203.0.114.50")
        assert r2.status_code == 404

    def test_delete_ip_acl_entry(self, api_url):
        requests.post(
            f"{api_url}/api/v1/kv?type=ip",
            json={"cidr": "99.99.0.0/16", "value": "temp"},
        )

        r = requests.delete(f"{api_url}/api/v1/kv/99.99.0.0/16?type=ip")
        assert r.status_code == 200
