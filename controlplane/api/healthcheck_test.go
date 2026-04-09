package api

import (
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestHealthCheckHandler_PerUpstream(t *testing.T) {
	bridge, mux, cleanup := mockBridge()
	defer cleanup()
	mux.HandleFunc("/internal/healthcheck", func(w http.ResponseWriter, r *http.Request) {
		upstream := r.URL.Query().Get("upstream")
		if upstream == "backend" {
			fmt.Fprint(w, `{"upstream":"backend","status":"healthy","servers":{}}`)
		} else {
			fmt.Fprint(w, `{}`)
		}
	})
	handler := NewHealthCheckHandler(bridge)

	req := httptest.NewRequest("GET", "/api/v1/healthchecks/backend", nil)
	w := httptest.NewRecorder()
	handler.Handle(w, req)
	if w.Code != 200 {
		t.Fatalf("expected 200, got %d", w.Code)
	}
	var data map[string]interface{}
	json.Unmarshal(w.Body.Bytes(), &data)
	if data["upstream"] != "backend" {
		t.Errorf("expected upstream=backend, got %v", data["upstream"])
	}
}

func TestHealthCheckHandler_ListFallback(t *testing.T) {
	bridge, mux, cleanup := mockBridge()
	defer cleanup()
	mux.HandleFunc("/internal/healthcheck", func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprint(w, `{}`)
	})
	handler := NewHealthCheckHandler(bridge)
	req := httptest.NewRequest("GET", "/api/v1/healthchecks/", nil)
	w := httptest.NewRecorder()
	handler.Handle(w, req)
	if w.Code != 200 {
		t.Errorf("expected 200, got %d", w.Code)
	}
}
