package engine

import (
	"context"
	"io"
	"net/http"
	"testing"

	"github.com/s3ntin3l8/branchdam-mobile/core/client"
)

// TestSyncUploads_AccountDisabledStopsBatch: a 403 ACCOUNT_DISABLED ends the
// batch after one request with every row PENDING and no retry used, so the
// uploads wait for the account to be re-enabled.
func TestSyncUploads_AccountDisabledStopsBatch(t *testing.T) {
	srv := &uploadServer{onUpload: func(w http.ResponseWriter, r *http.Request) bool {
		_, _ = io.Copy(io.Discard, r.Body)
		w.Header().Set("Content-Type", "application/problem+json")
		w.WriteHeader(http.StatusForbidden)
		_, _ = io.WriteString(w, `{"status":403,"code":"ACCOUNT_DISABLED"}`)
		return true
	}}
	eng, q, dir := newUploadTestEngine(t, srv)
	a := enqueueFile(t, eng, dir, "a.dng", []byte("a"))
	b := enqueueFile(t, eng, dir, "b.dng", []byte("b"))

	for sync := 1; sync <= 3; sync++ {
		n, err := eng.SyncUploads(context.Background(), 10)
		if n != 0 || !client.IsAccountDisabledError(err) {
			t.Fatalf("SyncUploads = %d, %v; want 0 and ACCOUNT_DISABLED", n, err)
		}
		if got := srv.uploads.Load(); got != int64(sync) {
			t.Fatalf("server saw %d uploads after %d syncs, want one each", got, sync)
		}
	}
	assertNoInProgress(t, q)
	assertUploadsPendingUntouched(t, q, a, b)
}
