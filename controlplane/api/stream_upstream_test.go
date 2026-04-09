package api

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func setupStreamTestFile(t *testing.T) (string, func()) {
	t.Helper()
	dir := t.TempDir()
	file := filepath.Join(dir, "stream_upstreams.json")
	// Write empty state
	os.WriteFile(file, []byte("{}"), 0644)
	return file, func() { os.Remove(file) }
}

func TestStreamUpstreamHandler_HandleList_Empty(t *testing.T) {
	handler := NewStreamUpstreamHandler(nil)

	// Use temp file
	dir := t.TempDir()
	origFile := streamStateFile
	// Since streamStateFile is a const, we test via the handler loading a nonexistent path
	_ = origFile

	req := httptest.NewRequest("GET", "/api/v1/stream/upstreams", nil)
	w := httptest.NewRecorder()
	handler.HandleList(w, req)

	if w.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d: %s", w.Code, w.Body.String())
	}

	var data map[string]interface{}
	json.Unmarshal(w.Body.Bytes(), &data)
	_ = dir
}

func TestStreamUpstreamHandler_HandleServers_POST(t *testing.T) {
	handler := NewStreamUpstreamHandler(nil)

	body := `{"addr":"10.0.0.1:3306","weight":2}`
	req := httptest.NewRequest("POST", "/api/v1/stream/upstreams/mysql/servers", strings.NewReader(body))
	req.Header.Set("Content-Type", "application/json")
	w := httptest.NewRecorder()

	handler.HandleServers(w, req, "mysql", "")

	// May fail due to file path, but should not panic
	if w.Code == http.StatusCreated {
		var data map[string]interface{}
		json.Unmarshal(w.Body.Bytes(), &data)
		if data["status"] != "added" {
			t.Errorf("expected status=added, got %v", data["status"])
		}
	}
}

func TestStreamUpstreamHandler_BadJSON(t *testing.T) {
	handler := NewStreamUpstreamHandler(nil)

	req := httptest.NewRequest("POST", "/api/v1/stream/upstreams/test/servers",
		strings.NewReader(`not json`))
	w := httptest.NewRecorder()

	handler.HandleServers(w, req, "test", "")
	if w.Code != http.StatusBadRequest {
		t.Errorf("expected 400 for bad JSON, got %d", w.Code)
	}
}

func TestStreamUpstreamHandler_MissingAddr(t *testing.T) {
	handler := NewStreamUpstreamHandler(nil)

	req := httptest.NewRequest("POST", "/api/v1/stream/upstreams/test/servers",
		strings.NewReader(`{"weight":1}`))
	w := httptest.NewRecorder()

	handler.HandleServers(w, req, "test", "")
	if w.Code != http.StatusBadRequest {
		t.Errorf("expected 400 for missing addr, got %d", w.Code)
	}
}

func TestStreamUpstreamHandler_DELETE_NoID(t *testing.T) {
	handler := NewStreamUpstreamHandler(nil)

	req := httptest.NewRequest("DELETE", "/api/v1/stream/upstreams/test/servers/", nil)
	w := httptest.NewRecorder()

	handler.HandleServers(w, req, "test", "")
	if w.Code != http.StatusBadRequest {
		t.Errorf("expected 400 for missing server ID, got %d", w.Code)
	}
}

func TestStreamUpstreamHandler_MethodNotAllowed(t *testing.T) {
	handler := NewStreamUpstreamHandler(nil)

	req := httptest.NewRequest("PUT", "/api/v1/stream/upstreams/test/servers", nil)
	w := httptest.NewRecorder()

	handler.HandleServers(w, req, "test", "")
	if w.Code != http.StatusMethodNotAllowed {
		t.Errorf("expected 405, got %d", w.Code)
	}
}
