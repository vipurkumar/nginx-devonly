package api

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestBridgeGet(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != "GET" {
			t.Errorf("expected GET, got %s", r.Method)
		}
		w.WriteHeader(200)
		fmt.Fprint(w, `{"status":"ok"}`)
	}))
	defer server.Close()

	bridge := NewBridge(server.URL)
	data, status, err := bridge.Get("/test")

	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if status != 200 {
		t.Errorf("expected 200, got %d", status)
	}

	var result map[string]string
	json.Unmarshal(data, &result)
	if result["status"] != "ok" {
		t.Errorf("expected status=ok, got %v", result["status"])
	}
}

func TestBridgePost(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != "POST" {
			t.Errorf("expected POST, got %s", r.Method)
		}
		body, _ := io.ReadAll(r.Body)
		if string(body) != `{"key":"val"}` {
			t.Errorf("unexpected body: %s", string(body))
		}
		w.WriteHeader(201)
		fmt.Fprint(w, `{"created":true}`)
	}))
	defer server.Close()

	bridge := NewBridge(server.URL)
	data, status, err := bridge.Post("/test", strings.NewReader(`{"key":"val"}`))

	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if status != 201 {
		t.Errorf("expected 201, got %d", status)
	}
	_ = data
}

func TestBridgeDelete(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != "DELETE" {
			t.Errorf("expected DELETE, got %s", r.Method)
		}
		w.WriteHeader(200)
		fmt.Fprint(w, `{"deleted":true}`)
	}))
	defer server.Close()

	bridge := NewBridge(server.URL)
	_, status, err := bridge.Delete("/test")
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if status != 200 {
		t.Errorf("expected 200, got %d", status)
	}
}

func TestBridgePatch(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != "PATCH" {
			t.Errorf("expected PATCH, got %s", r.Method)
		}
		w.WriteHeader(200)
		fmt.Fprint(w, `{"patched":true}`)
	}))
	defer server.Close()

	bridge := NewBridge(server.URL)
	_, status, err := bridge.Patch("/test", strings.NewReader(`{"x":1}`))
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if status != 200 {
		t.Errorf("expected 200, got %d", status)
	}
}

func TestBridgeTimeout(t *testing.T) {
	bridge := NewBridge("http://127.0.0.1:1")  // port 1 — will fail
	_, _, err := bridge.Get("/test")
	if err == nil {
		t.Error("expected connection error")
	}
}

func TestBridgeURLCleanup(t *testing.T) {
	// Bridge should strip trailing slash from baseURL
	bridge := NewBridge("http://localhost:9191/")
	if bridge.baseURL != "http://localhost:9191" {
		t.Errorf("expected trailing slash stripped, got %s", bridge.baseURL)
	}
}
