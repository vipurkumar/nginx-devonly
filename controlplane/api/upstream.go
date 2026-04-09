package api

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
)

type UpstreamHandler struct {
	bridge *Bridge
}

func NewUpstreamHandler(bridge *Bridge) *UpstreamHandler {
	return &UpstreamHandler{bridge: bridge}
}

// GET /api/v1/upstreams - List all upstream groups
func (h *UpstreamHandler) HandleList(w http.ResponseWriter, r *http.Request) {
	if r.Method != "GET" {
		respondError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}

	data, status, err := h.bridge.Get("/internal/upstreams")
	if err != nil {
		respondError(w, http.StatusBadGateway, "failed to reach openresty: "+err.Error())
		return
	}

	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	w.Write(data)
}

// GET /api/v1/upstreams/{name}
func (h *UpstreamHandler) HandleGet(w http.ResponseWriter, r *http.Request, name string) {
	if r.Method != "GET" {
		respondError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}

	data, status, err := h.bridge.Get(fmt.Sprintf("/internal/upstreams?upstream=%s", name))
	if err != nil {
		respondError(w, http.StatusBadGateway, "failed to reach openresty: "+err.Error())
		return
	}

	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	w.Write(data)
}

// Handle /api/v1/upstreams/{name}/servers[/{id}]
func (h *UpstreamHandler) HandleServers(w http.ResponseWriter, r *http.Request, upstreamName, serverID string) {
	switch r.Method {
	case "GET":
		data, status, err := h.bridge.Get(fmt.Sprintf("/internal/upstreams?upstream=%s", upstreamName))
		if err != nil {
			respondError(w, http.StatusBadGateway, err.Error())
			return
		}
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(status)
		w.Write(data)

	case "POST":
		// Add a server
		body, _ := io.ReadAll(r.Body)
		defer r.Body.Close()

		// Wrap with upstream name
		var serverData map[string]interface{}
		if err := json.Unmarshal(body, &serverData); err != nil {
			respondError(w, http.StatusBadRequest, "invalid JSON")
			return
		}

		payload := map[string]interface{}{
			"upstream": upstreamName,
			"server":   serverData,
		}
		payloadBytes, _ := json.Marshal(payload)

		data, status, err := h.bridge.Post("/internal/upstreams", strings.NewReader(string(payloadBytes)))
		if err != nil {
			respondError(w, http.StatusBadGateway, err.Error())
			return
		}
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(status)
		w.Write(data)

	case "DELETE":
		if serverID == "" {
			respondError(w, http.StatusBadRequest, "server ID required")
			return
		}
		path := fmt.Sprintf("/internal/upstreams?upstream=%s&server_id=%s", upstreamName, serverID)
		data, status, err := h.bridge.Delete(path)
		if err != nil {
			respondError(w, http.StatusBadGateway, err.Error())
			return
		}
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(status)
		w.Write(data)

	case "PATCH":
		if serverID == "" {
			respondError(w, http.StatusBadRequest, "server ID required")
			return
		}
		body, _ := io.ReadAll(r.Body)
		defer r.Body.Close()

		path := fmt.Sprintf("/internal/upstreams?upstream=%s&server_id=%s", upstreamName, serverID)
		data, status, err := h.bridge.Patch(path, strings.NewReader(string(body)))
		if err != nil {
			respondError(w, http.StatusBadGateway, err.Error())
			return
		}
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(status)
		w.Write(data)

	default:
		respondError(w, http.StatusMethodNotAllowed, "method not allowed")
	}
}
