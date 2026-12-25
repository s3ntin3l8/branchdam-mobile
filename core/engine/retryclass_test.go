package engine

import (
	"context"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"

	"github.com/s3ntin3l8/branchdam-mobile/core/client"
	"github.com/s3ntin3l8/branchdam-mobile/core/queue"
)

// A permanent server code fails the upload row on its first attempt; a
// transient one leaves it PENDING for a retry. Single-request and tus.
func TestSyncUploads_ServerCodeRetryClass(t *testing.T) {
	tests := []struct {
		name string
		tus  bool
		body string
		want queue.UploadStatus
	}{
		{"single permanent", false, `{"code":"VALIDATION_FAILED"}`, queue.UploadFailed},
		{"single transient", false, `{"code":"CHECKSUM_MISMATCH"}`, queue.UploadPending},
		{"tus permanent", true, "ERR_INVALID_FILENAME: invalid filename", queue.UploadFailed},
		{"tus transient", true, "ERR_CHECKSUM_MISMATCH: checksum mismatch", queue.UploadPending},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			q, err := queue.Open(filepath.Join(dir, "queue.db"))
			if err != nil {
				t.Fatal(err)
			}
			defer q.Close()
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.Method != http.MethodPost || (r.URL.Path != "/api/v1/agent/upload" && r.URL.Path != "/api/v1/agent/uploads/tus") {
					w.WriteHeader(http.StatusNotFound)
					return
				}
				w.WriteHeader(http.StatusBadRequest)
				_, _ = w.Write([]byte(tc.body))
			}))
			defer server.Close()
			eng := New(q, client.New(client.Config{BaseURL: server.URL, APIKey: "k", AgentID: "a"}))
			if tc.tus {
				eng.tusThreshold = 1
			}

			path := filepath.Join(dir, "a.jpg")
			if err := os.WriteFile(path, []byte("payload"), 0o644); err != nil {
				t.Fatal(err)
			}
			item, err := eng.EnqueueLocalCapture(path, "a.jpg", 1724000000, "local_a", "", "")
			if err != nil {
				t.Fatal(err)
			}
			if _, err := eng.SyncUploads(context.Background(), 10); err != nil {
				t.Logf("SyncUploads: %v", err)
			}
			got, err := q.GetUploadItem(item.ID)
			if err != nil || got == nil {
				t.Fatalf("read row: %v", err)
			}
			if got.Status != tc.want || got.RetryCount != 1 {
				t.Errorf("status = %s retries = %d, want %s after 1", got.Status, got.RetryCount, tc.want)
			}
		})
	}
}

// A permanent server code ends an event even on a status that would
// otherwise be retried.
func TestSyncEvents_PermanentServerCodeOnRetryableStatus(t *testing.T) {
	q, err := queue.Open(filepath.Join(t.TempDir(), "queue.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer q.Close()
	var calls int
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		calls++
		w.WriteHeader(http.StatusInternalServerError)
		_, _ = w.Write([]byte(`{"code":"EVENT_UUID_CONFLICT"}`))
	}))
	defer server.Close()
	eng := New(q, client.New(client.Config{BaseURL: server.URL, APIKey: "k", AgentID: "a"}))

	eventUUID, err := q.EnqueueEvent("EVENT_NODE_MODIFIED", `{}`)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := eng.SyncEvents(context.Background(), 10); err != nil {
		t.Fatal(err)
	}
	// The row is what tells a terminal failure from a retry: a PENDING
	// event inside its backoff would not be sent again either.
	got, err := q.GetEvent(1) // the only row in a fresh queue
	if err != nil || got.EventUUID != eventUUID {
		t.Fatalf("read row: %+v, %v", got, err)
	}
	if calls != 1 || got.Status != queue.EventFailed || got.RetryCount != 0 {
		t.Errorf("calls = %d status = %s retries = %d, want 1 %s 0", calls, got.Status, got.RetryCount, queue.EventFailed)
	}
}
