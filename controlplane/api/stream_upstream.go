package api

import (
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"strings"
	"sync"
)

const streamStateFile = "/var/lib/npo/stream_upstreams.json"

// StreamUpstreamHandler manages stream (TCP/UDP) upstreams via direct file I/O.
// Unlike HTTP upstreams (which use the OpenResty internal API), stream upstreams
// are managed via a JSON file because OpenResty's stream context doesn't support
// content_by_lua API handlers.
type StreamUpstreamHandler struct {
	mu sync.RWMutex
}

func NewStreamUpstreamHandler(_ *Bridge) *StreamUpstreamHandler {
	return &StreamUpstreamHandler{}
}

type streamServer struct {
	Addr     string `json:"addr"`
	Host     string `json:"host,omitempty"`
	Port     int    `json:"port,omitempty"`
	Weight   int    `json:"weight"`
	Down     bool   `json:"down"`
	Backup   bool   `json:"backup"`
	MaxConns int    `json:"max_conns"`
	ID       string `json:"id"`
}

func (h *StreamUpstreamHandler) loadState() (map[string][]streamServer, error) {
	h.mu.RLock()
	defer h.mu.RUnlock()

	data, err := os.ReadFile(streamStateFile)
	if err != nil {
		if os.IsNotExist(err) {
			return make(map[string][]streamServer), nil
		}
		return nil, err
	}

	var state map[string][]streamServer
	if err := json.Unmarshal(data, &state); err != nil {
		return make(map[string][]streamServer), nil
	}
	return state, nil
}

func (h *StreamUpstreamHandler) saveState(state map[string][]streamServer) error {
	h.mu.Lock()
	defer h.mu.Unlock()

	data, err := json.MarshalIndent(state, "", "  ")
	if err != nil {
		return err
	}
	return os.WriteFile(streamStateFile, data, 0644)
}

func (h *StreamUpstreamHandler) HandleList(w http.ResponseWriter, r *http.Request) {
	if r.Method != "GET" {
		respondError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	state, err := h.loadState()
	if err != nil {
		respondError(w, http.StatusInternalServerError, err.Error())
		return
	}
	respondJSON(w, http.StatusOK, state)
}

func (h *StreamUpstreamHandler) HandleGet(w http.ResponseWriter, r *http.Request, name string) {
	if r.Method != "GET" {
		respondError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	state, err := h.loadState()
	if err != nil {
		respondError(w, http.StatusInternalServerError, err.Error())
		return
	}
	servers, ok := state[name]
	if !ok {
		servers = []streamServer{}
	}
	respondJSON(w, http.StatusOK, map[string]interface{}{
		"upstream": name,
		"servers":  servers,
	})
}

func (h *StreamUpstreamHandler) HandleServers(w http.ResponseWriter, r *http.Request, upstreamName, serverID string) {
	switch r.Method {
	case "GET":
		h.HandleGet(w, r, upstreamName)

	case "POST":
		var serverData streamServer
		if err := json.NewDecoder(r.Body).Decode(&serverData); err != nil {
			respondError(w, http.StatusBadRequest, "invalid JSON")
			return
		}
		defer r.Body.Close()

		if serverData.Addr == "" && (serverData.Host == "" || serverData.Port == 0) {
			respondError(w, http.StatusBadRequest, "addr or host+port required")
			return
		}
		if serverData.Addr == "" {
			serverData.Addr = fmt.Sprintf("%s:%d", serverData.Host, serverData.Port)
		}
		if serverData.Weight == 0 {
			serverData.Weight = 1
		}
		if serverData.ID == "" {
			serverData.ID = serverData.Addr
		}

		state, err := h.loadState()
		if err != nil {
			respondError(w, http.StatusInternalServerError, err.Error())
			return
		}
		for _, s := range state[upstreamName] {
			if s.Addr == serverData.Addr {
				respondError(w, http.StatusConflict, "server already exists: "+serverData.Addr)
				return
			}
		}
		state[upstreamName] = append(state[upstreamName], serverData)
		if err := h.saveState(state); err != nil {
			respondError(w, http.StatusInternalServerError, err.Error())
			return
		}
		respondJSON(w, http.StatusCreated, map[string]interface{}{
			"status": "added",
			"server": serverData,
			"note":   "stream proxy requires nginx reload to pick up changes",
		})

	case "DELETE":
		if serverID == "" {
			respondError(w, http.StatusBadRequest, "server ID required")
			return
		}
		state, err := h.loadState()
		if err != nil {
			respondError(w, http.StatusInternalServerError, err.Error())
			return
		}
		servers := state[upstreamName]
		var newServers []streamServer
		found := false
		for _, s := range servers {
			if s.ID == serverID || s.Addr == serverID {
				found = true
			} else {
				newServers = append(newServers, s)
			}
		}
		if !found {
			respondError(w, http.StatusNotFound, "server not found: "+serverID)
			return
		}
		state[upstreamName] = newServers
		if err := h.saveState(state); err != nil {
			respondError(w, http.StatusInternalServerError, err.Error())
			return
		}
		respondJSON(w, http.StatusOK, map[string]string{"status": "removed"})

	default:
		respondError(w, http.StatusMethodNotAllowed, "method not allowed")
	}
}

// Route handles /api/v1/stream/upstreams/ paths
func (h *StreamUpstreamHandler) Route(w http.ResponseWriter, r *http.Request) {
	parts := strings.Split(strings.TrimPrefix(r.URL.Path, "/api/v1/stream/upstreams/"), "/")
	if len(parts) == 0 || parts[0] == "" {
		h.HandleList(w, r)
		return
	}
	upstreamName := parts[0]
	if len(parts) >= 2 && parts[1] == "servers" {
		serverID := ""
		if len(parts) >= 3 {
			serverID = parts[2]
		}
		h.HandleServers(w, r, upstreamName, serverID)
		return
	}
	h.HandleGet(w, r, upstreamName)
}
