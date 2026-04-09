package api

import (
	"fmt"
	"net/http"
	"strings"
)

type MetricsHandler struct {
	bridge *Bridge
}

func NewMetricsHandler(bridge *Bridge) *MetricsHandler {
	return &MetricsHandler{bridge: bridge}
}

// GET /api/v1/metrics - All metrics
func (h *MetricsHandler) HandleAll(w http.ResponseWriter, r *http.Request) {
	if r.Method != "GET" {
		respondError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}

	data, status, err := h.bridge.Get("/internal/metrics")
	if err != nil {
		respondError(w, http.StatusBadGateway, err.Error())
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	w.Write(data)
}

// GET /api/v1/metrics/{upstream}
func (h *MetricsHandler) Handle(w http.ResponseWriter, r *http.Request) {
	if r.Method != "GET" {
		respondError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}

	upstream := strings.TrimPrefix(r.URL.Path, "/api/v1/metrics/")
	if upstream == "prometheus" {
		h.HandlePrometheus(w, r)
		return
	}

	data, status, err := h.bridge.Get(fmt.Sprintf("/internal/metrics?upstream=%s", upstream))
	if err != nil {
		respondError(w, http.StatusBadGateway, err.Error())
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	w.Write(data)
}

// GET /api/v1/metrics/prometheus - Prometheus format
func (h *MetricsHandler) HandlePrometheus(w http.ResponseWriter, r *http.Request) {
	// TODO: implement Prometheus export via internal API
	// For now, proxy to an internal endpoint that generates Prometheus text format
	data, _, err := h.bridge.Get("/internal/metrics?format=prometheus")
	if err != nil {
		respondError(w, http.StatusBadGateway, err.Error())
		return
	}
	w.Header().Set("Content-Type", "text/plain; version=0.0.4; charset=utf-8")
	w.Write(data)
}
