"""Shared fixtures for NPO integration tests."""

import pytest
import requests
import time
import os

API_URL = "http://localhost:8180"
PROXY_URL = "http://localhost:80"

# Unique suffix per test session to avoid upstream name collisions
_SESSION_ID = str(int(time.time()))[-6:]


@pytest.fixture(scope="session")
def api_url():
    return API_URL


@pytest.fixture(scope="session")
def proxy_url():
    return PROXY_URL


@pytest.fixture(scope="session", autouse=True)
def wait_for_api():
    """Wait for the NPO control plane to be ready."""
    for _ in range(30):
        try:
            r = requests.get(f"{API_URL}/api/v1/status", timeout=2)
            if r.status_code == 200:
                return
        except requests.ConnectionError:
            pass
        time.sleep(1)
    pytest.skip("NPO API not available")


def register_backends(api, upstream="backend", count=3):
    """Register test backend servers."""
    servers = []
    for i in range(1, count + 1):
        r = requests.post(
            f"{api}/api/v1/upstreams/{upstream}/servers",
            json={"addr": f"backend{i}:80", "weight": 1},
        )
        if r.status_code == 201:
            servers.append(r.json().get("server", {}))
    return servers


def clear_upstream(api, upstream="backend"):
    """Remove all servers from an upstream."""
    r = requests.get(f"{api}/api/v1/upstreams/{upstream}")
    if r.status_code != 200:
        return
    data = r.json()
    servers = data.get("servers", [])
    for s in servers:
        requests.delete(
            f"{api}/api/v1/upstreams/{upstream}/servers/{s['id']}"
        )


@pytest.fixture()
def clean_upstream(api_url):
    """Provide a clean upstream for each test."""
    clear_upstream(api_url, "backend")
    yield
    clear_upstream(api_url, "backend")


@pytest.fixture()
def backends(api_url, clean_upstream):
    """Register 3 backends and return their server objects."""
    return register_backends(api_url)


@pytest.fixture()
def uid():
    """Unique ID suffix for upstream names to avoid test contamination."""
    return _SESSION_ID
