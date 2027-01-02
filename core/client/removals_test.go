package client

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
)

func TestListRemovals_AbortsOnCyclingCursor(t *testing.T) {
	t.Run("immediate repeat", func(t *testing.T) {
		var calls atomic.Int32
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			calls.Add(1)
			_ = json.NewEncoder(w).Encode(RemovalList{
				Items:      []Removal{{ID: 1, NodeUUID: "n1"}},
				NextCursor: "same-cursor",
			})
		}))
		defer srv.Close()

		c := New(Config{BaseURL: srv.URL, APIKey: "k", AgentID: "pixel"})
		if _, err := c.ListRemovals(context.Background()); err == nil {
			t.Fatal("ListRemovals succeeded on a cycling cursor, want error")
		}
		if got := calls.Load(); got != 2 {
			t.Errorf("ListRemovals made %d requests, want 2 (abort immediately on repeat)", got)
		}
	})

	t.Run("two-page cycle", func(t *testing.T) {
		var calls atomic.Int32
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			calls.Add(1)
			next := "c1"
			if r.URL.Query().Get("cursor") == "c1" {
				next = "c2"
			}
			_ = json.NewEncoder(w).Encode(RemovalList{
				Items:      []Removal{{ID: 1, NodeUUID: "n1"}},
				NextCursor: next,
			})
		}))
		defer srv.Close()

		c := New(Config{BaseURL: srv.URL, APIKey: "k", AgentID: "pixel"})
		if _, err := c.ListRemovals(context.Background()); err == nil {
			t.Fatal("ListRemovals succeeded on a 2-page cursor cycle, want error")
		}
		if got := calls.Load(); got != 3 {
			t.Errorf("ListRemovals made %d requests, want 3", got)
		}
	})
}
