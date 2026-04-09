"""Test observability features: status zones, SSL, resolver, cache, slab, worker stats."""
import requests
import time


class TestSlabStats:
    def test_get_slab_stats(self, api_url):
        r = requests.get(f"{api_url}/api/v1/slabs")
        assert r.status_code == 200
        data = r.json()
        slabs = data.get("slabs", data)  # may be wrapped or flat
        assert "npo_upstream_state" in slabs
        assert "npo_metrics" in slabs
        for name, stats in slabs.items():
            assert "capacity" in stats
            assert "free_space" in stats

    def test_slab_usage_percentage(self, api_url):
        r = requests.get(f"{api_url}/api/v1/slabs")
        data = r.json()
        slabs = data.get("slabs", data)
        for name, stats in slabs.items():
            assert stats["free_space"] <= stats["capacity"]


class TestWorkerStats:
    def test_worker_stats_endpoint(self, api_url):
        r = requests.get(f"{api_url}/api/v1/workers")
        assert r.status_code == 200
        data = r.json()
        assert "worker_count" in data
        assert "workers" in data

    def test_worker_requests_after_traffic(self, api_url, backends):
        for _ in range(5):
            requests.get("http://localhost:80/", timeout=5)
        time.sleep(1)
        r = requests.get(f"{api_url}/api/v1/workers")
        data = r.json()
        assert data["total_requests"] > 0


class TestResolverStats:
    def test_resolver_endpoint(self, api_url):
        r = requests.get(f"{api_url}/api/v1/resolvers")
        assert r.status_code == 200
        data = r.json()
        assert "queries" in data


class TestCacheStats:
    def test_cache_endpoint(self, api_url):
        r = requests.get(f"{api_url}/api/v1/caches")
        assert r.status_code == 200


class TestSSLStats:
    def test_ssl_endpoint(self, api_url):
        r = requests.get(f"{api_url}/api/v1/ssl")
        assert r.status_code == 200
        data = r.json()
        assert "handshakes" in data


class TestStatusZones:
    def test_server_zones_endpoint(self, api_url):
        r = requests.get(f"{api_url}/api/v1/stats/server_zones")
        assert r.status_code == 200

    def test_location_zones_endpoint(self, api_url):
        r = requests.get(f"{api_url}/api/v1/stats/location_zones")
        assert r.status_code == 200


class TestRateLimitZoneStats:
    def test_limit_reqs_endpoint(self, api_url):
        r = requests.get(f"{api_url}/api/v1/http/limit_reqs")
        assert r.status_code == 200

    def test_limit_conns_endpoint(self, api_url):
        r = requests.get(f"{api_url}/api/v1/http/limit_conns")
        assert r.status_code == 200


class TestPrometheusNewMetrics:
    def test_prometheus_has_slab_metrics(self, api_url, backends):
        for _ in range(3):
            requests.get("http://localhost:80/", timeout=5)
        time.sleep(1)
        r = requests.get(f"{api_url}/api/v1/metrics/prometheus")
        text = r.text
        assert "npo_shared_dict_capacity_bytes" in text
        assert "npo_shared_dict_free_bytes" in text
        assert "npo_worker_requests_total" in text
        assert "npo_resolver_queries_total" in text
        assert "npo_ssl_handshakes_total" in text
