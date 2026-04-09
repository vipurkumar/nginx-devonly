package api

import (
	"io"
	"net/http"
	"strings"
)

type HealthCheckHandler struct {
	bridge *Bridge
}

func NewHealthCheckHandler(bridge *Bridge) *HealthCheckHandler {
	return &HealthCheckHandler{bridge: bridge}
}

// GET /api/v1/healthchecks - List all health check states
func (h *HealthCheckHandler) HandleList(w http.ResponseWriter, r *http.Request) {
	if r.Method == "GET" {
		data, status, err := h.bridge.Get("/internal/healthcheck")
		if err != nil {
			respondError(w, http.StatusBadGateway, err.Error())
			return
		}
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(status)
		w.Write(data)
		return
	}

	if r.Method == "POST" {
		// Configure a new health check
		body, _ := io.ReadAll(r.Body)
		defer r.Body.Close()

		data, status, err := h.bridge.Post("/internal/healthcheck", strings.NewReader(string(body)))
		if err != nil {
			respondError(w, http.StatusBadGateway, err.Error())
			return
		}
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(status)
		w.Write(data)
		return
	}

	respondError(w, http.StatusMethodNotAllowed, "method not allowed")
}

// Handle /api/v1/healthchecks/{upstream}
func (h *HealthCheckHandler) Handle(w http.ResponseWriter, r *http.Request) {
	upstreamName := strings.TrimPrefix(r.URL.Path, "/api/v1/healthchecks/")
	if upstreamName == "" || upstreamName == r.URL.Path {
		h.HandleList(w, r)
		return
	}
	if r.Method != "GET" {
		respondError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	data, status, err := h.bridge.Get("/internal/healthcheck?upstream=" + upstreamName)
	if err != nil {
		respondError(w, http.StatusBadGateway, err.Error())
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	w.Write(data)
}
