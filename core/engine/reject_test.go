package engine

import (
	"context"
	"io"
	"net/http"
	"testing"

	"github.com/s3ntin3l8/branchdam-mobile/core/client"
	"github.com/s3ntin3l8/branchdam-mobile/core/queue"
)

// A permanent path rejection fails the row on the first attempt, and the
// batch goes on to the next item.
func TestSyncUploads_PathRejectionIsNotRetried(t *testing.T) {
	for code, status := range map[string]int{client.CodePathReserved: http.StatusBadRequest, client.CodePathConflict: http.StatusConflict} {
		t.Run(code, func(t *testing.T) {
			srv := &uploadServer{onUpload: func(w http.ResponseWriter, r *http.Request) bool {
				w.Header().Set("Content-Type", "application/problem+json")
				w.WriteHeader(status)
				_, _ = io.WriteString(w, `{"code":"`+code+`"}`)
				return true
			}}
			eng, q, dir := newUploadTestEngine(t, srv)
			a := enqueueFile(t, eng, dir, "a.dng", []byte("a"))
			b := enqueueFile(t, eng, dir, "b.dng", []byte("b"))

			if n, err := eng.SyncUploads(context.Background(), 10); n != 0 || err != nil {
				t.Fatalf("SyncUploads = %d, %v; want 0, nil", n, err)
			}
			for _, id := range []int64{a.ID, b.ID} {
				item, err := q.GetUploadItem(id)
				if err != nil {
					t.Fatal(err)
				}
				if item.Status != queue.UploadFailed || item.RetryCount != 1 {
					t.Errorf("upload %d = %s/%d, want FAILED/1", id, item.Status, item.RetryCount)
				}
			}
		})
	}
}
