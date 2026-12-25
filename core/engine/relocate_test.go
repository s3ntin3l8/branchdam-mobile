package engine

import (
	"context"
	"os"
	"path/filepath"
	"testing"

	"github.com/s3ntin3l8/branchdam-mobile/core/queue"
)

// A pending row whose staged copy is gone takes the newly staged copy of the
// same bytes, and uploads.
func TestEnqueueRepointsPendingUploadWhoseFileIsGone(t *testing.T) {
	eng, q, dir := newUploadTestEngine(t, &uploadServer{})
	first := enqueueFile(t, eng, dir, "old.jpg", []byte("same bytes"))
	if err := q.MarkUploadFailed(first.ID, queue.MissingFileErrorPrefix+"gone", DefaultMaxRetries); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(first.LocalPath); err != nil {
		t.Fatal(err)
	}

	again := enqueueFile(t, eng, dir, "new.jpg", []byte("same bytes"))
	newPath := filepath.Join(dir, "new.jpg")
	if again.ID != first.ID || again.LocalPath != newPath || again.RetryCount != 0 {
		t.Fatalf("got id %d path %q retries %d, want id %d path %q retries 0",
			again.ID, again.LocalPath, again.RetryCount, first.ID, newPath)
	}
	n, err := eng.SyncUploads(context.Background(), 10)
	if err != nil || n != 1 {
		t.Fatalf("sync: n=%d err=%v", n, err)
	}
	if row := uploadRow(t, q, first.ID); row.Status != queue.UploadCompleted {
		t.Fatalf("status %s, error %q", row.Status, row.ErrorMsg)
	}
}

func TestEnqueueKeepsPendingUploadPath(t *testing.T) {
	eng, q, dir := newUploadTestEngine(t, &uploadServer{})

	// The older copy still works: it is not swapped out.
	kept := enqueueFile(t, eng, dir, "kept.jpg", []byte("kept bytes"))
	if again := enqueueFile(t, eng, dir, "kept2.jpg", []byte("kept bytes")); again.LocalPath != kept.LocalPath {
		t.Errorf("working copy replaced: %q", again.LocalPath)
	}

	// A row being sent is never repointed, even when its file is gone.
	busy := enqueueFile(t, eng, dir, "busy.jpg", []byte("busy bytes"))
	if err := q.MarkUploadInProgress(busy.ID); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(busy.LocalPath); err != nil {
		t.Fatal(err)
	}
	if again := enqueueFile(t, eng, dir, "busy2.jpg", []byte("busy bytes")); again.LocalPath != busy.LocalPath {
		t.Errorf("in-progress row repointed: %q", again.LocalPath)
	}
}
