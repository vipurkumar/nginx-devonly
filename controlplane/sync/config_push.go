package sync

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"strings"
	"time"
)

type PeerStatus struct {
	Address   string `json:"address"`
	Reachable bool   `json:"reachable"`
	LastSync  string `json:"last_sync,omitempty"`
}

type PushResult struct {
	Peer    string `json:"peer"`
	Success bool   `json:"success"`
	Error   string `json:"error,omitempty"`
}

type ConfigPusher struct {
	Peers  []string
	client *http.Client
}

func NewConfigPusher() *ConfigPusher {
	peers := os.Getenv("NPO_SYNC_PEERS")
	var peerList []string
	if peers != "" {
		for _, p := range strings.Split(peers, ",") {
			p = strings.TrimSpace(p)
			if p != "" {
				peerList = append(peerList, p)
			}
		}
	}
	return &ConfigPusher{
		Peers:  peerList,
		client: &http.Client{Timeout: 10 * time.Second},
	}
}

func (cp *ConfigPusher) GetPeers() []PeerStatus {
	var result []PeerStatus
	for _, peer := range cp.Peers {
		status := PeerStatus{Address: peer}
		resp, err := cp.client.Get(fmt.Sprintf("http://%s/api/v1/status", peer))
		if err == nil && resp.StatusCode == 200 {
			status.Reachable = true
			resp.Body.Close()
		}
		result = append(result, status)
	}
	return result
}

func (cp *ConfigPusher) Push(configData []byte) []PushResult {
	var results []PushResult
	for _, peer := range cp.Peers {
		result := PushResult{Peer: peer}
		url := fmt.Sprintf("http://%s/api/v1/config/apply", peer)
		resp, err := cp.client.Post(url, "application/json", strings.NewReader(string(configData)))
		if err != nil {
			result.Error = err.Error()
		} else {
			defer resp.Body.Close()
			if resp.StatusCode == 200 {
				result.Success = true
			} else {
				body, _ := io.ReadAll(resp.Body)
				result.Error = fmt.Sprintf("status %d: %s", resp.StatusCode, string(body))
			}
		}
		results = append(results, result)
	}
	return results
}

func (cp *ConfigPusher) HandlePeers(w http.ResponseWriter, r *http.Request) {
	if r.Method != "GET" {
		w.WriteHeader(http.StatusMethodNotAllowed)
		return
	}
	peers := cp.GetPeers()
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]interface{}{"peers": peers})
}

func (cp *ConfigPusher) HandlePush(w http.ResponseWriter, r *http.Request) {
	if r.Method != "POST" {
		w.WriteHeader(http.StatusMethodNotAllowed)
		return
	}
	body, err := io.ReadAll(r.Body)
	if err != nil {
		w.WriteHeader(http.StatusBadRequest)
		json.NewEncoder(w).Encode(map[string]string{"error": "failed to read body"})
		return
	}
	defer r.Body.Close()
	results := cp.Push(body)
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]interface{}{"results": results})
}
