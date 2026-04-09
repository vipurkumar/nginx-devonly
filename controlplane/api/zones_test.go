package api

import (
	"fmt"
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestZonesHandler_ServerZones(t *testing.T) {
	bridge, mux, cleanup := mockBridge()
	defer cleanup()
	mux.HandleFunc("/internal/zones", func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprint(w, `{"default":{"requests":100}}`)
	})
	handler := NewZonesHandler(bridge)
	req := httptest.NewRequest("GET", "/api/v1/stats/server_zones", nil)
	w := httptest.NewRecorder()
	handler.HandleServerZones(w, req)
	if w.Code != 200 {
		t.Errorf("expected 200, got %d", w.Code)
	}
}

func TestZonesHandler_LocationZones(t *testing.T) {
	bridge, mux, cleanup := mockBridge()
	defer cleanup()
	mux.HandleFunc("/internal/zones", func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprint(w, `{}`)
	})
	handler := NewZonesHandler(bridge)
	req := httptest.NewRequest("GET", "/api/v1/stats/location_zones", nil)
	w := httptest.NewRecorder()
	handler.HandleLocationZones(w, req)
	if w.Code != 200 {
		t.Errorf("expected 200, got %d", w.Code)
	}
}
