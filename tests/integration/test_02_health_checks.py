"""Test health check features: match blocks, gRPC dispatch, jitter, mandatory mode."""

import requests
import time
import pytest


class TestHealthCheckBasic:
    def test_configure_http_health_check(self, api_url, backends):
        r = requests.post(
            f"{api_url}/api/v1/healthchecks",
            json={
                "upstream": "backend",
                "type": "http",
                "http": {"path": "/health", "expected_statuses": [200]},
                "interval": 2,
                "fall": 2,
                "rise": 1,
            },
        )
        assert r.status_code == 201
        data = r.json()
        assert data["status"] == "configured"
        assert data["upstream"] == "backend"

    def test_health_status_after_checks(self, api_url, backends):
        requests.post(
            f"{api_url}/api/v1/healthchecks",
            json={
                "upstream": "backend",
                "type": "http",
                "http": {"path": "/health", "expected_statuses": [200]},
                "interval": 1,
                "fall": 2,
                "rise": 1,
            },
        )
        # Wait for at least one check cycle
        time.sleep(3)

        r = requests.get(f"{api_url}/api/v1/healthchecks")
        assert r.status_code == 200


class TestHealthCheckMatchBlocks:
    """Feature 6: Health check match blocks (header/body regex)."""

    def test_configure_with_header_match(self, api_url, backends):
        r = requests.post(
            f"{api_url}/api/v1/healthchecks",
            json={
                "upstream": "backend",
                "type": "http",
                "http": {
                    "path": "/",
                    "expected_statuses": [200],
                    "match": {
                        "headers": {"Content-Type": "text/html"},
                    },
                },
                "interval": 2,
                "fall": 3,
                "rise": 2,
            },
        )
        assert r.status_code == 201
        assert r.json()["status"] == "configured"

    def test_configure_with_body_match(self, api_url, backends):
        r = requests.post(
            f"{api_url}/api/v1/healthchecks",
            json={
                "upstream": "backend",
                "type": "http",
                "http": {
                    "path": "/",
                    "expected_statuses": [200],
                    "match": {
                        "body": "nginx",  # default nginx page contains "nginx"
                    },
                },
                "interval": 2,
                "fall": 3,
                "rise": 2,
            },
        )
        assert r.status_code == 201

    def test_configure_with_header_and_body_match(self, api_url, backends):
        r = requests.post(
            f"{api_url}/api/v1/healthchecks",
            json={
                "upstream": "backend",
                "type": "http",
                "http": {
                    "path": "/",
                    "expected_statuses": [200],
                    "match": {
                        "headers": {"Content-Type": "text/html"},
                        "body": "Welcome to nginx",
                    },
                },
                "interval": 2,
                "fall": 3,
                "rise": 2,
            },
        )
        assert r.status_code == 201


class TestHealthCheckJitter:
    """Feature 9: Health check jitter."""

    def test_configure_with_jitter(self, api_url, backends):
        r = requests.post(
            f"{api_url}/api/v1/healthchecks",
            json={
                "upstream": "backend",
                "type": "http",
                "http": {"path": "/health", "expected_statuses": [200]},
                "interval": 5,
                "jitter": 1000,  # 1000ms jitter
                "fall": 3,
                "rise": 2,
            },
        )
        assert r.status_code == 201


class TestHealthCheckMandatory:
    """Feature 9: Mandatory mode — servers start unhealthy until first check passes."""

    def test_configure_mandatory(self, api_url, backends):
        r = requests.post(
            f"{api_url}/api/v1/healthchecks",
            json={
                "upstream": "backend",
                "type": "http",
                "http": {"path": "/health", "expected_statuses": [200]},
                "interval": 1,
                "fall": 2,
                "rise": 1,
                "mandatory": True,
            },
        )
        assert r.status_code == 201


class TestHealthCheckTCP:
    def test_configure_tcp_health_check(self, api_url, backends):
        r = requests.post(
            f"{api_url}/api/v1/healthchecks",
            json={
                "upstream": "backend",
                "type": "tcp",
                "interval": 3,
                "fall": 3,
                "rise": 2,
            },
        )
        assert r.status_code == 201


class TestHealthCheckGRPC:
    """Feature 7: gRPC health check dispatch."""

    def test_configure_grpc_health_check(self, api_url, backends):
        """Verify gRPC health check type is accepted by the API."""
        r = requests.post(
            f"{api_url}/api/v1/healthchecks",
            json={
                "upstream": "backend",
                "type": "grpc",
                "grpc": {
                    "service": "",
                    "tls": False,
                    "strict": False,
                },
                "interval": 5,
                "fall": 3,
                "rise": 2,
            },
        )
        assert r.status_code == 201
        assert r.json()["status"] == "configured"
