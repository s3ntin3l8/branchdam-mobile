package client

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"testing"
)

// ServerCode must survive the call-site re-wrap, or IsPermanentError never
// fires for the JSON endpoints.
func TestServerCodeSurvivesCallWrap(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusConflict)
		_, _ = w.Write([]byte(`{"code":"EVENT_UUID_CONFLICT"}`))
	}))
	defer server.Close()
	c := New(Config{BaseURL: server.URL, APIKey: "k", AgentID: "a"})

	calls := map[string]func() error{
		"SubmitEvent": func() error {
			_, err := c.SubmitEvent(context.Background(), "", "EVENT_EDGE_ATTACHED", "{}")
			return err
		},
		"Handshake": func() error {
			_, err := c.Handshake(context.Background(), "")
			return err
		},
	}
	for name, call := range calls {
		t.Run(name, func(t *testing.T) {
			err := call()
			var ce *ClientError
			if !errors.As(err, &ce) {
				t.Fatalf("error = %v, want a *ClientError", err)
			}
			if ce.ServerCode != ServerCodeEventUUIDConflict {
				t.Errorf("ServerCode = %q, want %q", ce.ServerCode, ServerCodeEventUUIDConflict)
			}
			if !IsPermanentError(err) {
				t.Error("IsPermanentError = false, want true")
			}
		})
	}
}
