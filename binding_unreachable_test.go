package branchdam

import (
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
)

// TestBindingSyncBatch_UnreachableServer: the shell gets NETWORK_ERROR, not a
// successful empty batch, and nothing is counted as failed.
func TestBindingSyncBatch_UnreachableServer(t *testing.T) {
	ts := httptest.NewServer(http.NotFoundHandler())
	ts.Close()
	dir := t.TempDir()
	if err := BindingOpen(filepath.Join(dir, "q.db"), ts.URL, "k", "pixel", "1", "127.0.0.1"); err != nil {
		t.Fatalf("BindingOpen: %v", err)
	}
	t.Cleanup(func() { _ = BindingClose() })
	p := filepath.Join(dir, "a.dng")
	if err := os.WriteFile(p, []byte("aaaa"), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := BindingEnqueueMedia(p, "a.dng", "local:a", "", 1724000000, 4); err != nil {
		t.Fatalf("BindingEnqueueMedia: %v", err)
	}

	for i := 0; i < 5; i++ {
		_, err := BindingSyncBatch(30, 10)
		var be *Error
		if !errors.As(err, &be) || be.Code != CodeNetworkError {
			t.Fatalf("BindingSyncBatch error = %v, want NETWORK_ERROR", err)
		}
	}
	for name, tc := range map[string]struct {
		count func() (int64, error)
		want  int64
	}{
		"pending uploads": {BindingCountPendingUploads, 1},
		"failed uploads":  {BindingCountFailedUploads, 0},
		"failed events":   {BindingCountFailedEvents, 0},
	} {
		if n, err := tc.count(); err != nil || n != tc.want {
			t.Errorf("%s = %d, %v; want %d", name, n, err, tc.want)
		}
	}
}
