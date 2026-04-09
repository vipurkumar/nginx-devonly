package api

import (
	"fmt"
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestLimitsHandler_LimitReqs(t *testing.T) {
	bridge, mux, cleanup := mockBridge()
	defer cleanup()
	mux.HandleFunc("/internal/limits", func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprint(w, `{}`)
	})
	handler := NewLimitsHandler(bridge)
	req := httptest.NewRequest("GET", "/api/v1/http/limit_reqs", nil)
	w := httptest.NewRecorder()
	handler.HandleLimitReqs(w, req)
	if w.Code != 200 {
		t.Errorf("expected 200, got %d", w.Code)
	}
}

func TestLimitsHandler_LimitConns(t *testing.T) {
	bridge, mux, cleanup := mockBridge()
	defer cleanup()
	mux.HandleFunc("/internal/limits", func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprint(w, `{}`)
	})
	handler := NewLimitsHandler(bridge)
	req := httptest.NewRequest("GET", "/api/v1/http/limit_conns", nil)
	w := httptest.NewRecorder()
	handler.HandleLimitConns(w, req)
	if w.Code != 200 {
		t.Errorf("expected 200, got %d", w.Code)
	}
}
