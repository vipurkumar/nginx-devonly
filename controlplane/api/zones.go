package api

import (
	"net/http"
)

type ZonesHandler struct {
	bridge *Bridge
}

func NewZonesHandler(bridge *Bridge) *ZonesHandler {
	return &ZonesHandler{bridge: bridge}
}

// GET /api/v1/stats/server_zones - Server zone statistics
func (h *ZonesHandler) HandleServerZones(w http.ResponseWriter, r *http.Request) {
	if r.Method != "GET" {
		respondError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}

	data, status, err := h.bridge.Get("/internal/zones?type=server")
	if err != nil {
		respondError(w, http.StatusBadGateway, err.Error())
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	w.Write(data)
}

// GET /api/v1/stats/location_zones - Location zone statistics
func (h *ZonesHandler) HandleLocationZones(w http.ResponseWriter, r *http.Request) {
	if r.Method != "GET" {
		respondError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}

	data, status, err := h.bridge.Get("/internal/zones?type=location")
	if err != nil {
		respondError(w, http.StatusBadGateway, err.Error())
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	w.Write(data)
}
