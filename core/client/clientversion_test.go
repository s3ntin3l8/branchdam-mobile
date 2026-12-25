package client

import (
	"context"
	"fmt"
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestHandshakeReportsUpdateRequired(t *testing.T) {
	tests := []struct {
		name, version, minimum, want string
	}{
		{"below the minimum", "0.7.25", "0.9.0", "0.9.0"},
		{"leading v", "0.7.25", "v1.0.0", "1.0.0"},
		{"pre-release of the minimum", "2.0.0-rc.1", "2.0.0", "2.0.0"},
		{"equal", "0.9.0", "0.9.0", ""},
		{"above, compared numerically", "0.10.0", "0.9.0", ""},
		{"empty minimum", "0.7.25", "", ""},
		{"unparseable minimum", "0.7.25", "latest", ""},
		{"unknown app version", "unknown", "9.0.0", ""},
		{"no app version", "", "9.0.0", ""},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			minimum := tc.minimum
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				w.Header().Set("Content-Type", "application/json")
				_, _ = fmt.Fprintf(w, `{"ok":true,"minClientVersion":%q}`, minimum)
			}))
			defer srv.Close()
			c := New(Config{BaseURL: srv.URL, APIKey: "k", AgentID: "pixel", ClientVersion: tc.version})

			if got := c.RequiredClientVersion(); got != "" {
				t.Fatalf("before a handshake: %q", got)
			}
			if _, err := c.Handshake(context.Background(), ""); err != nil {
				t.Fatal(err)
			}
			if got := c.RequiredClientVersion(); got != tc.want {
				t.Fatalf("RequiredClientVersion = %q, want %q", got, tc.want)
			}

			// A later handshake without a minimum clears it.
			minimum = ""
			if _, err := c.Handshake(context.Background(), ""); err != nil {
				t.Fatal(err)
			}
			if got := c.RequiredClientVersion(); got != "" {
				t.Fatalf("after the minimum was cleared: %q", got)
			}
		})
	}
}
