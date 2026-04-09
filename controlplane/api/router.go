package api

import (
	"encoding/json"
	"net/http"
	"strings"

	"github.com/nginx-plus-oss/npo/controlplane/dashboard"
	"github.com/nginx-plus-oss/npo/controlplane/sync"
)

// Router sets up all API routes
func NewRouter(bridge *Bridge) http.Handler {
	mux := http.NewServeMux()

	// Status endpoint
	mux.HandleFunc("/api/v1/status", func(w http.ResponseWriter, r *http.Request) {
		respondJSON(w, http.StatusOK, map[string]interface{}{
			"status":  "ok",
			"version": "0.1.0",
		})
	})

	// Upstream management
	upstreamHandler := NewUpstreamHandler(bridge)
	mux.HandleFunc("/api/v1/upstreams", upstreamHandler.HandleList)
	mux.HandleFunc("/api/v1/upstreams/", func(w http.ResponseWriter, r *http.Request) {
		// Route /api/v1/upstreams/{name}/servers[/{id}]
		parts := strings.Split(strings.TrimPrefix(r.URL.Path, "/api/v1/upstreams/"), "/")
		if len(parts) == 0 || parts[0] == "" {
			upstreamHandler.HandleList(w, r)
			return
		}

		upstreamName := parts[0]
		if len(parts) >= 2 && parts[1] == "servers" {
			serverID := ""
			if len(parts) >= 3 {
				serverID = parts[2]
			}
			upstreamHandler.HandleServers(w, r, upstreamName, serverID)
			return
		}

		// Single upstream info
		upstreamHandler.HandleGet(w, r, upstreamName)
	})

	// Health check endpoints
	hcHandler := NewHealthCheckHandler(bridge)
	mux.HandleFunc("/api/v1/healthchecks", hcHandler.HandleList)
	mux.HandleFunc("/api/v1/healthchecks/", hcHandler.Handle)

	// Metrics endpoints
	metricsHandler := NewMetricsHandler(bridge)
	mux.HandleFunc("/api/v1/metrics", metricsHandler.HandleAll)
	mux.HandleFunc("/api/v1/metrics/", metricsHandler.Handle)
	mux.HandleFunc("/api/v1/metrics/prometheus", metricsHandler.HandlePrometheus)

	// KV store endpoints
	kvHandler := NewKVHandler(bridge)
	mux.HandleFunc("/api/v1/kv", kvHandler.Handle)
	mux.HandleFunc("/api/v1/kv/", kvHandler.Handle)

	// Stream upstream management
	streamHandler := NewStreamUpstreamHandler(bridge)
	mux.HandleFunc("/api/v1/stream/upstreams", streamHandler.HandleList)
	mux.HandleFunc("/api/v1/stream/upstreams/", func(w http.ResponseWriter, r *http.Request) {
		parts := strings.Split(strings.TrimPrefix(r.URL.Path, "/api/v1/stream/upstreams/"), "/")
		if len(parts) == 0 || parts[0] == "" {
			streamHandler.HandleList(w, r)
			return
		}
		upstreamName := parts[0]
		if len(parts) >= 2 && parts[1] == "servers" {
			serverID := ""
			if len(parts) >= 3 {
				serverID = parts[2]
			}
			streamHandler.HandleServers(w, r, upstreamName, serverID)
			return
		}
		streamHandler.HandleGet(w, r, upstreamName)
	})

	// Status zones
	zonesHandler := NewZonesHandler(bridge)
	mux.HandleFunc("/api/v1/stats/server_zones", zonesHandler.HandleServerZones)
	mux.HandleFunc("/api/v1/stats/location_zones", zonesHandler.HandleLocationZones)

	// Limit stats
	limitsHandler := NewLimitsHandler(bridge)
	mux.HandleFunc("/api/v1/http/limit_reqs", limitsHandler.HandleLimitReqs)
	mux.HandleFunc("/api/v1/http/limit_conns", limitsHandler.HandleLimitConns)

	// Observability endpoints (bridge to internal API)
	mux.HandleFunc("/api/v1/ssl", func(w http.ResponseWriter, r *http.Request) {
		data, status, err := bridge.Get("/internal/ssl")
		if err != nil {
			respondError(w, http.StatusBadGateway, err.Error())
			return
		}
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(status)
		w.Write(data)
	})
	mux.HandleFunc("/api/v1/resolvers", func(w http.ResponseWriter, r *http.Request) {
		data, status, err := bridge.Get("/internal/resolvers")
		if err != nil {
			respondError(w, http.StatusBadGateway, err.Error())
			return
		}
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(status)
		w.Write(data)
	})
	mux.HandleFunc("/api/v1/caches", func(w http.ResponseWriter, r *http.Request) {
		data, status, err := bridge.Get("/internal/caches")
		if err != nil {
			respondError(w, http.StatusBadGateway, err.Error())
			return
		}
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(status)
		w.Write(data)
	})
	mux.HandleFunc("/api/v1/slabs", func(w http.ResponseWriter, r *http.Request) {
		data, status, err := bridge.Get("/internal/slabs")
		if err != nil {
			respondError(w, http.StatusBadGateway, err.Error())
			return
		}
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(status)
		w.Write(data)
	})
	mux.HandleFunc("/api/v1/workers", func(w http.ResponseWriter, r *http.Request) {
		data, status, err := bridge.Get("/internal/workers")
		if err != nil {
			respondError(w, http.StatusBadGateway, err.Error())
			return
		}
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(status)
		w.Write(data)
	})

	// Config push/sync
	configPusher := sync.NewConfigPusher()
	mux.HandleFunc("/api/v1/config/peers", configPusher.HandlePeers)
	mux.HandleFunc("/api/v1/config/push", configPusher.HandlePush)

	// API versioning
	mux.HandleFunc("/api/", func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/api/" || r.URL.Path == "/api" {
			respondJSON(w, http.StatusOK, map[string]interface{}{"versions": []string{"v1", "v2"}})
			return
		}
		http.NotFound(w, r)
	})
	mux.HandleFunc("/api/v2/status", func(w http.ResponseWriter, r *http.Request) {
		respondJSON(w, http.StatusOK, map[string]interface{}{"status": "ok", "version": "0.2.0", "api_version": "v2"})
	})

	// Dashboard SPA
	mux.Handle("/dashboard/", http.StripPrefix("/dashboard", dashboard.Handler()))
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/" {
			http.Redirect(w, r, "/dashboard/", http.StatusFound)
			return
		}
		http.NotFound(w, r)
	})

	// CORS middleware
	return corsMiddleware(mux)
}

func corsMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Access-Control-Allow-Origin", "*")
		w.Header().Set("Access-Control-Allow-Methods", "GET, POST, PUT, PATCH, DELETE, OPTIONS")
		w.Header().Set("Access-Control-Allow-Headers", "Content-Type, Authorization")

		if r.Method == "OPTIONS" {
			w.WriteHeader(http.StatusNoContent)
			return
		}

		next.ServeHTTP(w, r)
	})
}

func respondJSON(w http.ResponseWriter, status int, data interface{}) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	json.NewEncoder(w).Encode(data)
}

func respondError(w http.ResponseWriter, status int, message string) {
	respondJSON(w, status, map[string]string{"error": message})
}
