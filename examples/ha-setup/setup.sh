#!/usr/bin/env bash
# NPO High-Availability Setup Example
# Demonstrates upstream registration, zone sync, and failover.
#
# Prerequisites:
#   docker compose -f docker/docker-compose.ha.yml up --build -d
#
# This script assumes the HA stack is already running.

set -euo pipefail

PRIMARY="http://10.0.0.11:8080"
SECONDARY="http://10.0.0.12:8080"
VIP="http://10.0.0.100"

CYAN='\033[0;36m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

info()  { echo -e "${CYAN}[INFO]${NC}  $*"; }
ok()    { echo -e "${GREEN}[OK]${NC}    $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
fail()  { echo -e "${RED}[FAIL]${NC}  $*"; }

wait_for_healthy() {
    local url="$1"
    local label="$2"
    local retries=30
    info "Waiting for ${label} to become healthy..."
    for i in $(seq 1 "$retries"); do
        if curl -sf "${url}/ha/health" > /dev/null 2>&1; then
            ok "${label} is healthy"
            return 0
        fi
        sleep 1
    done
    fail "${label} did not become healthy after ${retries}s"
    return 1
}

# ---------------------------------------------------------------
echo ""
echo "============================================"
echo "  NPO High-Availability Demo"
echo "============================================"
echo ""

# Step 1: Wait for both nodes
wait_for_healthy "$PRIMARY" "npo-primary"
wait_for_healthy "$SECONDARY" "npo-secondary"

# ---------------------------------------------------------------
# Step 2: Register upstreams on the primary node
echo ""
info "Registering upstream 'web' with 3 backends on PRIMARY..."

for i in 1 2 3; do
    addr="10.0.0.2${i}:80"
    response=$(curl -sf -X POST "${PRIMARY}/api/v1/upstreams" \
        -H "Content-Type: application/json" \
        -d "{\"upstream\": \"web\", \"server\": {\"addr\": \"${addr}\", \"weight\": 1}}" 2>&1) || true
    echo "  backend${i} (${addr}): ${response}"
done
ok "Upstream 'web' registered on primary"

# ---------------------------------------------------------------
# Step 3: Wait for sync and verify on secondary
echo ""
info "Waiting for zone sync (3 seconds)..."
sleep 3

info "Checking upstream 'web' on SECONDARY..."
secondary_upstreams=$(curl -sf "${SECONDARY}/api/v1/upstreams?upstream=web" 2>&1) || true
echo "  Secondary response: ${secondary_upstreams}"

if echo "$secondary_upstreams" | grep -q "10.0.0.21"; then
    ok "Zone sync confirmed -- secondary has the upstream data"
else
    warn "Upstream data not yet visible on secondary (sync may need more time)"
fi

# ---------------------------------------------------------------
# Step 4: Store a KV pair and verify sync
echo ""
info "Storing KV pair on PRIMARY: test_key=hello_ha"
curl -sf -X POST "${PRIMARY}/api/v1/kv" \
    -H "Content-Type: application/json" \
    -d '{"key": "test_key", "value": "hello_ha"}' || true

sleep 3

info "Reading KV pair from SECONDARY..."
kv_response=$(curl -sf "${SECONDARY}/api/v1/kv?key=test_key" 2>&1) || true
echo "  Secondary KV response: ${kv_response}"

if echo "$kv_response" | grep -q "hello_ha"; then
    ok "KV sync confirmed"
else
    warn "KV not yet synced (may need more time)"
fi

# ---------------------------------------------------------------
# Step 5: Demonstrate failover
echo ""
echo "--------------------------------------------"
info "Failover demonstration"
echo "--------------------------------------------"
echo ""
info "Current HA health on primary:"
curl -sf "${PRIMARY}/ha/health" | python3 -m json.tool 2>/dev/null || \
    curl -sf "${PRIMARY}/ha/health" || echo "(unavailable)"
echo ""

info "To simulate failover, stop the primary node:"
echo ""
echo "  docker compose -f docker/docker-compose.ha.yml stop npo-primary"
echo ""
info "Then verify the VIP has moved to the secondary:"
echo ""
echo "  curl http://10.0.0.100:8080/ha/health"
echo ""
info "The secondary should respond as healthy and continue serving traffic."
info "Upstream and KV state are preserved via Redis zone sync."

echo ""
echo "============================================"
echo "  Demo complete"
echo "============================================"
