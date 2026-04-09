package api

import (
	"io"
	"net/http"
	"strings"
)

type KVHandler struct {
	bridge *Bridge
}

func NewKVHandler(bridge *Bridge) *KVHandler {
	return &KVHandler{bridge: bridge}
}

func (h *KVHandler) Handle(w http.ResponseWriter, r *http.Request) {
	key := strings.TrimPrefix(r.URL.Path, "/api/v1/kv/")
	if key == r.URL.Path || key == "" {
		// Path didn't have /api/v1/kv/ prefix, or key is empty
		key = r.URL.Query().Get("key")
	}

	kvType := r.URL.Query().Get("type")

	switch r.Method {
	case "GET":
		path := "/internal/kv"
		sep := "?"
		if key != "" {
			path += sep + "key=" + key
			sep = "&"
		}
		if kvType != "" {
			path += sep + "type=" + kvType
		}
		data, status, err := h.bridge.Get(path)
		if err != nil {
			respondError(w, http.StatusBadGateway, err.Error())
			return
		}
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(status)
		w.Write(data)

	case "POST", "PUT":
		body, _ := io.ReadAll(r.Body)
		defer r.Body.Close()
		path := "/internal/kv"
		if kvType != "" {
			path += "?type=" + kvType
		}
		data, status, err := h.bridge.Post(path, strings.NewReader(string(body)))
		if err != nil {
			respondError(w, http.StatusBadGateway, err.Error())
			return
		}
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(status)
		w.Write(data)

	case "DELETE":
		if key == "" {
			respondError(w, http.StatusBadRequest, "key required")
			return
		}
		delPath := "/internal/kv?key=" + key
		if kvType != "" {
			delPath += "&type=" + kvType
		}
		data, status, err := h.bridge.Delete(delPath)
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
