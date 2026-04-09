package api

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

// mockBridge creates a test HTTP server that mimics the OpenResty internal API
func mockBridge() (*Bridge, *http.ServeMux, func()) {
	mux := http.NewServeMux()
	server := httptest.NewServer(mux)
	bridge := NewBridge(server.URL)
	return bridge, mux, server.Close
}

func TestStatusEndpoint(t *testing.T) {
	bridge, _, cleanup := mockBridge()
	defer cleanup()

	router := NewRouter(bridge)
	req := httptest.NewRequest("GET", "/api/v1/status", nil)
	w := httptest.NewRecorder()

	router.ServeHTTP(w, req)

	if w.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d", w.Code)
	}

	var data map[string]interface{}
	json.Unmarshal(w.Body.Bytes(), &data)

	if data["status"] != "ok" {
		t.Errorf("expected status=ok, got %v", data["status"])
	}
	if data["version"] != "0.1.0" {
		t.Errorf("expected version=0.1.0, got %v", data["version"])
	}
}

func TestCORSHeaders(t *testing.T) {
	bridge, _, cleanup := mockBridge()
	defer cleanup()

	router := NewRouter(bridge)

	// Test OPTIONS preflight
	req := httptest.NewRequest("OPTIONS", "/api/v1/status", nil)
	w := httptest.NewRecorder()
	router.ServeHTTP(w, req)

	if w.Code != http.StatusNoContent {
		t.Fatalf("OPTIONS expected 204, got %d", w.Code)
	}
	if w.Header().Get("Access-Control-Allow-Origin") != "*" {
		t.Error("missing CORS Allow-Origin header")
	}
	if !strings.Contains(w.Header().Get("Access-Control-Allow-Methods"), "PATCH") {
		t.Error("CORS methods should include PATCH")
	}
}

func TestRootRedirect(t *testing.T) {
	bridge, _, cleanup := mockBridge()
	defer cleanup()

	router := NewRouter(bridge)
	req := httptest.NewRequest("GET", "/", nil)
	w := httptest.NewRecorder()
	router.ServeHTTP(w, req)

	if w.Code != http.StatusFound {
		t.Fatalf("expected 302, got %d", w.Code)
	}
	if !strings.Contains(w.Header().Get("Location"), "/dashboard/") {
		t.Error("should redirect to /dashboard/")
	}
}

func TestRespondJSON(t *testing.T) {
	w := httptest.NewRecorder()
	respondJSON(w, http.StatusOK, map[string]string{"key": "value"})

	if w.Header().Get("Content-Type") != "application/json" {
		t.Error("Content-Type should be application/json")
	}
	if w.Code != 200 {
		t.Errorf("expected 200, got %d", w.Code)
	}

	var data map[string]string
	json.Unmarshal(w.Body.Bytes(), &data)
	if data["key"] != "value" {
		t.Errorf("expected key=value, got %v", data["key"])
	}
}

func TestRespondError(t *testing.T) {
	w := httptest.NewRecorder()
	respondError(w, http.StatusBadRequest, "bad input")

	if w.Code != 400 {
		t.Errorf("expected 400, got %d", w.Code)
	}

	var data map[string]string
	json.Unmarshal(w.Body.Bytes(), &data)
	if data["error"] != "bad input" {
		t.Errorf("expected error=bad input, got %v", data["error"])
	}
}

func TestStreamUpstreamRoutes(t *testing.T) {
	bridge, _, cleanup := mockBridge()
	defer cleanup()

	router := NewRouter(bridge)

	// GET /api/v1/stream/upstreams should return 200
	req := httptest.NewRequest("GET", "/api/v1/stream/upstreams", nil)
	w := httptest.NewRecorder()
	router.ServeHTTP(w, req)

	if w.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d", w.Code)
	}
}
