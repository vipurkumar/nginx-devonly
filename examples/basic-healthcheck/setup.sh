#!/bin/bash
# Example: Register upstream servers and configure health checks
# Run this after `docker compose up` to configure the system

API_URL="${NPO_API_URL:-http://localhost:8080}"

echo "=== NPO Basic Health Check Example ==="
echo "API: $API_URL"
echo ""

# Check API is ready
echo "1. Checking API status..."
curl -s "$API_URL/api/v1/status" | jq .
echo ""

# Register backend servers
echo "2. Adding upstream servers..."
for i in 1 2 3; do
    echo "   Adding backend${i}:80..."
    curl -s -X POST "$API_URL/api/v1/upstreams/backend/servers" \
        -H "Content-Type: application/json" \
        -d "{\"addr\": \"backend${i}:80\", \"weight\": 1}" | jq .
done
echo ""

# Configure health check
echo "3. Configuring active health check..."
curl -s -X POST "$API_URL/api/v1/healthchecks" \
    -H "Content-Type: application/json" \
    -d '{
        "upstream": "backend",
        "type": "http",
        "http": {
            "path": "/health",
            "expected_statuses": [200]
        },
        "interval": 5,
        "unhealthy_interval": 2,
        "timeout": 3,
        "fall": 3,
        "rise": 2
    }' | jq .
echo ""

# Wait for health checks to run
echo "4. Waiting for health checks (10s)..."
sleep 10

# Check health status
echo "5. Health check status:"
curl -s "$API_URL/api/v1/healthchecks" | jq .
echo ""

# Send some test traffic
echo "6. Sending test traffic..."
for i in $(seq 1 10); do
    curl -s -o /dev/null -w "Request $i: HTTP %{http_code} from %{remote_ip}\n" http://localhost/
done
echo ""

# Check metrics
echo "7. Metrics:"
curl -s "$API_URL/api/v1/metrics" | jq .

echo ""
echo "=== Setup Complete ==="
echo "Dashboard: $API_URL/api/v1/status"
echo "Health:    $API_URL/api/v1/healthchecks"
echo "Metrics:   $API_URL/api/v1/metrics"
echo "Upstreams: $API_URL/api/v1/upstreams"
