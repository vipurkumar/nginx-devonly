"""Test metrics and Prometheus export."""

import requests
import time


class TestMetricsAPI:
    def test_get_all_metrics(self, api_url, backends):
        # Generate some traffic
        for _ in range(5):
            requests.get("http://localhost:80/", timeout=5)
        time.sleep(1)

        r = requests.get(f"{api_url}/api/v1/metrics")
        assert r.status_code == 200
        data = r.json()
        assert isinstance(data, dict)

    def test_get_upstream_metrics(self, api_url, backends):
        r = requests.get(f"{api_url}/api/v1/metrics/backend")
        assert r.status_code == 200

    def test_prometheus_endpoint(self, api_url, backends):
        r = requests.get(f"{api_url}/api/v1/metrics/prometheus")
        assert r.status_code == 200
        text = r.text

        # Check for standard metric names
        assert "npo_upstream_requests_total" in text
        assert "npo_upstream_health" in text

    def test_prometheus_has_3xx_metric(self, api_url, backends):
        """Verify 3xx status is exported (was previously missing)."""
        r = requests.get(f"{api_url}/api/v1/metrics/prometheus")
        assert "npo_upstream_status_3xx_total" in r.text

    def test_prometheus_has_backup_metric(self, api_url):
        """Feature 3: Prometheus exports backup gauge."""
        # Add a backup server
        requests.post(
            f"{api_url}/api/v1/upstreams/prom_backup/servers",
            json={"addr": "backend1:80", "backup": True},
        )

        r = requests.get(f"{api_url}/api/v1/metrics/prometheus")
        assert "npo_upstream_backup" in r.text

    def test_prometheus_has_active_connections(self, api_url, backends):
        """Prometheus exports active connection gauge."""
        r = requests.get(f"{api_url}/api/v1/metrics/prometheus")
        assert "npo_upstream_active_connections" in r.text


class TestTrafficFlow:
    """End-to-end traffic tests with multiple backends."""

    def test_basic_proxy_returns_200(self, api_url, backends):
        r = requests.get("http://localhost:80/", timeout=5)
        assert r.status_code == 200

    def test_multiple_requests_succeed(self, api_url, backends):
        results = []
        for _ in range(20):
            r = requests.get("http://localhost:80/", timeout=5)
            results.append(r.status_code)
        assert all(code == 200 for code in results)

    def test_health_endpoint(self, api_url, backends):
        r = requests.get("http://localhost:80/health", timeout=5)
        assert r.status_code == 200
        data = r.json()
        assert data["status"] == "ok"
