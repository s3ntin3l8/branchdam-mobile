package client

import (
	"context"
	"net/http"
	"net/http/httptest"
	"testing"
)

// TestHandshakeRecordsFailedEventsCount: the count follows the latest
// handshake and reads as 0 while unknown (before one, or without the field).
func TestHandshakeRecordsFailedEventsCount(t *testing.T) {
	body := ""
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(body))
	}))
	t.Cleanup(srv.Close)
	c := New(Config{BaseURL: srv.URL, APIKey: "k", AgentID: "a"}) // pragma: allowlist secret

	if got := c.FailedEvents(); got != 0 {
		t.Fatalf("before any handshake = %d, want 0", got)
	}
	for _, tc := range []struct {
		body string
		want int64
	}{
		{`{"ok":true,"failedEventsCount":3}`, 3},
		{`{"ok":true}`, 0},
		{`{"ok":true,"failedEventsCount":2}`, 2},
		{`{"ok":true,"failedEventsCount":0}`, 0},
	} {
		body = tc.body
		if _, err := c.Handshake(context.Background(), ""); err != nil {
			t.Fatalf("handshake %s: %v", tc.body, err)
		}
		if got := c.FailedEvents(); got != tc.want {
			t.Fatalf("after %s = %d, want %d", tc.body, got, tc.want)
		}
	}
}
