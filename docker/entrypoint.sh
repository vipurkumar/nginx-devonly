#!/bin/sh
set -e

echo "Starting NPO (Nginx Plus OSS)..."

# Start the Go control plane in the background
echo "Starting control plane on :8080..."
/usr/local/bin/npo-controlplane &

# Start OpenResty in the foreground
echo "Starting OpenResty..."
exec /usr/local/openresty/bin/openresty -g "daemon off;"
