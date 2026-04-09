package api

import (
	"net/http"
)

type LimitsHandler struct {
	bridge *Bridge
}

func NewLimitsHandler(bridge *Bridge) *LimitsHandler {
	return &LimitsHandler{bridge: bridge}
}

// GET /api/v1/http/limit_reqs - Rate limit request zone statistics
func (h *LimitsHandler) HandleLimitReqs(w http.ResponseWriter, r *http.Request) {
	if r.Method != "GET" {
		respondError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}

	data, status, err := h.bridge.Get("/internal/limits?type=req")
	if err != nil {
		respondError(w, http.StatusBadGateway, err.Error())
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	w.Write(data)
}

// GET /api/v1/http/limit_conns - Connection limit zone statistics
func (h *LimitsHandler) HandleLimitConns(w http.ResponseWriter, r *http.Request) {
	if r.Method != "GET" {
		respondError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}

	data, status, err := h.bridge.Get("/internal/limits?type=conn")
	if err != nil {
		respondError(w, http.StatusBadGateway, err.Error())
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	w.Write(data)
}
