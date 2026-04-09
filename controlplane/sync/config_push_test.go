package sync

import (
	"os"
	"testing"
)

func TestNewConfigPusher_NoPeers(t *testing.T) {
	os.Setenv("NPO_SYNC_PEERS", "")
	defer os.Unsetenv("NPO_SYNC_PEERS")
	cp := NewConfigPusher()
	if len(cp.Peers) != 0 {
		t.Errorf("expected 0 peers, got %d", len(cp.Peers))
	}
}

func TestNewConfigPusher_WithPeers(t *testing.T) {
	os.Setenv("NPO_SYNC_PEERS", "10.0.0.1:8080, 10.0.0.2:8080")
	defer os.Unsetenv("NPO_SYNC_PEERS")
	cp := NewConfigPusher()
	if len(cp.Peers) != 2 {
		t.Errorf("expected 2 peers, got %d", len(cp.Peers))
	}
}

func TestGetPeers_Unreachable(t *testing.T) {
	os.Setenv("NPO_SYNC_PEERS", "127.0.0.1:1")
	defer os.Unsetenv("NPO_SYNC_PEERS")
	cp := NewConfigPusher()
	peers := cp.GetPeers()
	if len(peers) != 1 {
		t.Fatalf("expected 1 peer")
	}
	if peers[0].Reachable {
		t.Error("unreachable peer should not be reachable")
	}
}
