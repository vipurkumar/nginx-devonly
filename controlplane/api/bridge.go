package api

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"
)

// Bridge communicates with OpenResty's internal API
type Bridge struct {
	baseURL    string
	httpClient *http.Client
}

func NewBridge(baseURL string) *Bridge {
	return &Bridge{
		baseURL: strings.TrimRight(baseURL, "/"),
		httpClient: &http.Client{
			Timeout: 5 * time.Second,
		},
	}
}

// Generic request to OpenResty internal API
func (b *Bridge) request(method, path string, body io.Reader) ([]byte, int, error) {
	url := b.baseURL + path

	req, err := http.NewRequest(method, url, body)
	if err != nil {
		return nil, 0, fmt.Errorf("create request: %w", err)
	}

	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}

	resp, err := b.httpClient.Do(req)
	if err != nil {
		return nil, 0, fmt.Errorf("request to openresty: %w", err)
	}
	defer resp.Body.Close()

	data, err := io.ReadAll(resp.Body)
	if err != nil {
		return nil, resp.StatusCode, fmt.Errorf("read response: %w", err)
	}

	return data, resp.StatusCode, nil
}

func (b *Bridge) Get(path string) (json.RawMessage, int, error) {
	data, status, err := b.request("GET", path, nil)
	if err != nil {
		return nil, status, err
	}
	return json.RawMessage(data), status, nil
}

func (b *Bridge) Post(path string, body io.Reader) (json.RawMessage, int, error) {
	data, status, err := b.request("POST", path, body)
	if err != nil {
		return nil, status, err
	}
	return json.RawMessage(data), status, nil
}

func (b *Bridge) Delete(path string) (json.RawMessage, int, error) {
	data, status, err := b.request("DELETE", path, nil)
	if err != nil {
		return nil, status, err
	}
	return json.RawMessage(data), status, nil
}

func (b *Bridge) Patch(path string, body io.Reader) (json.RawMessage, int, error) {
	data, status, err := b.request("PATCH", path, body)
	if err != nil {
		return nil, status, err
	}
	return json.RawMessage(data), status, nil
}
