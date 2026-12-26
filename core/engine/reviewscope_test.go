package engine

import (
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"testing"

	"github.com/s3ntin3l8/branchdam-mobile/core/client"
	"github.com/s3ntin3l8/branchdam-mobile/core/queue"
)

// TestSyncEvents_ReviewScope: "review" is sent only to a server whose
// handshake carries deleteAction. An older one gets "here", and while the
// handshake fails the event waits.
func TestSyncEvents_ReviewScope(t *testing.T) {
	const localID = "content://media/external/images/media/61"
	for name, tc := range map[string]struct {
		handshake string // "" fails the handshake
		want      string // "" sends nothing
	}{
		"new server":       {`{"ok":true,"deleteDefault":"ask","deleteAction":"hide_and_review"}`, "review"},
		"setting changed":  {`{"ok":true,"deleteDefault":"trash","deleteAction":"trash"}`, "review"},
		"older server":     {`{"ok":true,"deleteDefault":"trash"}`, "here"},
		"handshake failed": {"", ""},
	} {
		t.Run(name, func(t *testing.T) {
			q, err := queue.Open(filepath.Join(t.TempDir(), "events.db"))
			if err != nil {
				t.Fatalf("queue.Open: %v", err)
			}
			t.Cleanup(func() { _ = q.Close() })
			events := &eventServer{}
			ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.URL.Path != "/api/v1/agent/handshake" {
					events.handler(w, r)
					return
				}
				if tc.handshake == "" {
					w.WriteHeader(http.StatusInternalServerError)
					return
				}
				_, _ = w.Write([]byte(tc.handshake))
			}))
			t.Cleanup(ts.Close)
			eng := New(q, client.New(client.Config{BaseURL: ts.URL, APIKey: "test-key", AgentID: "pixel-test"}))
			recordMedia(t, q, localID, parentNodeUUID)
			payload, err := EncodeDeleteIntent(DeleteIntent{LocalID: localID, Scope: DeleteScopeReview})
			if err != nil {
				t.Fatal(err)
			}
			id := enqueueRaw(t, q, EventNodeDeleted, payload)

			// A failed handshake may surface as an error from the batch;
			// what matters is what reached the server.
			_, _ = eng.SyncEvents(t.Context(), 10)

			reqs := events.sent()
			if tc.want == "" {
				if len(reqs) != 0 {
					t.Fatalf("requests = %+v, want none", reqs)
				}
				if got := eventRow(t, q, id).Status; got != queue.EventPending {
					t.Errorf("status = %s, want PENDING", got)
				}
				return
			}
			want := `{"nodeUuid":"` + parentNodeUUID + `","scope":"` + tc.want + `"}`
			if len(reqs) != 1 || reqs[0].Payload != want {
				t.Errorf("requests = %+v, want payload %s", reqs, want)
			}
		})
	}
}
