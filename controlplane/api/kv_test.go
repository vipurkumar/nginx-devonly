package api

import (
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestKVHandler_Get(t *testing.T) {
	bridge, mux, cleanup := mockBridge()
	defer cleanup()

	mux.HandleFunc("/internal/kv", func(w http.ResponseWriter, r *http.Request) {
		key := r.URL.Query().Get("key")
		if key == "test_key" {
			fmt.Fprint(w, `{"key":"test_key","value":"hello"}`)
		} else {
			w.WriteHeader(404)
			fmt.Fprint(w, `{"error":"key not found"}`)
		}
	})

	handler := NewKVHandler(bridge)

	// Test key found
	req := httptest.NewRequest("GET", "/api/v1/kv/test_key", nil)
	w := httptest.NewRecorder()
	handler.Handle(w, req)

	if w.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d: %s", w.Code, w.Body.String())
	}

	var data map[string]string
	json.Unmarshal(w.Body.Bytes(), &data)
	if data["value"] != "hello" {
		t.Errorf("expected value=hello, got %v", data["value"])
	}
}

func TestKVHandler_GetWithType(t *testing.T) {
	bridge, mux, cleanup := mockBridge()
	defer cleanup()

	mux.HandleFunc("/internal/kv", func(w http.ResponseWriter, r *http.Request) {
		kvType := r.URL.Query().Get("type")
		key := r.URL.Query().Get("key")
		if kvType == "ip" && key == "" {
			fmt.Fprint(w, `{"type":"ip","entries":{"10.0.0.0/8":"blocked"}}`)
		} else if kvType == "ip" && key == "10.1.2.3" {
			fmt.Fprint(w, `{"ip":"10.1.2.3","matched":"10.0.0.0/8","value":"blocked"}`)
		} else {
			w.WriteHeader(404)
			fmt.Fprint(w, `{"error":"not found"}`)
		}
	})

	handler := NewKVHandler(bridge)

	// Test type=ip list
	req := httptest.NewRequest("GET", "/api/v1/kv?type=ip", nil)
	w := httptest.NewRecorder()
	handler.Handle(w, req)

	if w.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d: %s", w.Code, w.Body.String())
	}

	var data map[string]interface{}
	json.Unmarshal(w.Body.Bytes(), &data)
	if data["type"] != "ip" {
		t.Errorf("expected type=ip, got %v", data["type"])
	}

	// Test type=ip lookup
	req2 := httptest.NewRequest("GET", "/api/v1/kv?type=ip&key=10.1.2.3", nil)
	w2 := httptest.NewRecorder()
	handler.Handle(w2, req2)

	if w2.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d: %s", w2.Code, w2.Body.String())
	}
}

func TestKVHandler_Post(t *testing.T) {
	bridge, mux, cleanup := mockBridge()
	defer cleanup()

	mux.HandleFunc("/internal/kv", func(w http.ResponseWriter, r *http.Request) {
		if r.Method == "POST" {
			w.WriteHeader(201)
			fmt.Fprint(w, `{"status":"ok","key":"mykey"}`)
		}
	})

	handler := NewKVHandler(bridge)
	body := `{"key":"mykey","value":"myval"}`
	req := httptest.NewRequest("POST", "/api/v1/kv", strings.NewReader(body))
	w := httptest.NewRecorder()
	handler.Handle(w, req)

	if w.Code != http.StatusCreated {
		t.Fatalf("expected 201, got %d: %s", w.Code, w.Body.String())
	}
}

func TestKVHandler_PostWithTypeIP(t *testing.T) {
	bridge, mux, cleanup := mockBridge()
	defer cleanup()

	mux.HandleFunc("/internal/kv", func(w http.ResponseWriter, r *http.Request) {
		if r.Method == "POST" {
			kvType := r.URL.Query().Get("type")
			if kvType != "ip" {
				t.Errorf("expected type=ip query param, got %q", kvType)
			}
			w.WriteHeader(201)
			fmt.Fprint(w, `{"status":"ok","type":"ip","cidr":"10.0.0.0/8"}`)
		}
	})

	handler := NewKVHandler(bridge)
	body := `{"cidr":"10.0.0.0/8","value":"blocked"}`
	req := httptest.NewRequest("POST", "/api/v1/kv?type=ip", strings.NewReader(body))
	w := httptest.NewRecorder()
	handler.Handle(w, req)

	if w.Code != http.StatusCreated {
		t.Fatalf("expected 201, got %d: %s", w.Code, w.Body.String())
	}
}

func TestKVHandler_Delete(t *testing.T) {
	bridge, mux, cleanup := mockBridge()
	defer cleanup()

	mux.HandleFunc("/internal/kv", func(w http.ResponseWriter, r *http.Request) {
		if r.Method == "DELETE" {
			fmt.Fprint(w, `{"status":"deleted"}`)
		}
	})

	handler := NewKVHandler(bridge)
	req := httptest.NewRequest("DELETE", "/api/v1/kv/mykey", nil)
	w := httptest.NewRecorder()
	handler.Handle(w, req)

	if w.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d: %s", w.Code, w.Body.String())
	}
}

func TestKVHandler_DeleteNoKey(t *testing.T) {
	bridge, _, cleanup := mockBridge()
	defer cleanup()

	handler := NewKVHandler(bridge)
	req := httptest.NewRequest("DELETE", "/api/v1/kv", nil)
	w := httptest.NewRecorder()
	handler.Handle(w, req)

	if w.Code != http.StatusBadRequest {
		t.Errorf("expected 400, got %d", w.Code)
	}
}
