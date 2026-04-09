.PHONY: build up down test logs setup clean

# Build the Docker image
build:
	docker compose -f docker/docker-compose.yml build

# Start all services
up:
	docker compose -f docker/docker-compose.yml up -d

# Stop all services
down:
	docker compose -f docker/docker-compose.yml down

# View logs
logs:
	docker compose -f docker/docker-compose.yml logs -f

# Run the example setup (register backends + configure health checks)
setup:
	bash examples/basic-healthcheck/setup.sh

# Check status
status:
	@echo "=== API Status ==="
	@curl -s http://localhost:8080/api/v1/status | jq .
	@echo ""
	@echo "=== Health Checks ==="
	@curl -s http://localhost:8080/api/v1/healthchecks | jq .
	@echo ""
	@echo "=== Upstreams ==="
	@curl -s http://localhost:8080/api/v1/upstreams | jq .

# Run integration tests
test:
	cd tests/integration && pytest -v

# Clean up
clean:
	docker compose -f docker/docker-compose.yml down -v
	rm -rf controlplane/npo-controlplane
