package branchdam

import (
	"errors"
	"os"
	"path/filepath"
	"testing"
)

// TestBindingRerootStagedPaths pins the argument order of the binding and its
// DB_ERROR mapping.
func TestBindingRerootStagedPaths(t *testing.T) {
	dir := t.TempDir()
	if err := BindingOpen(filepath.Join(dir, "engine.db"), "http://localhost", "", "test", "test", "localhost"); err != nil {
		t.Fatalf("BindingOpen: %v", err)
	}
	defer BindingClose()

	oldRoot, newRoot := filepath.Join(dir, "old"), filepath.Join(dir, "new")
	// Each staging directory holds its own file name, so swapped roots find nothing.
	for _, f := range []struct{ staging, name string }{
		{"staged_media", "a.jpg"},
		{"otg_staging", "b.jpg"},
	} {
		oldPath := filepath.Join(oldRoot, f.staging, f.name)
		newPath := filepath.Join(newRoot, f.staging, f.name)
		for _, p := range []string{oldPath, newPath} {
			if err := os.MkdirAll(filepath.Dir(p), 0o700); err != nil {
				t.Fatalf("MkdirAll: %v", err)
			}
		}
		if err := os.WriteFile(oldPath, []byte(f.name), 0o600); err != nil {
			t.Fatalf("WriteFile: %v", err)
		}
		if _, err := BindingEnqueueMedia(oldPath, f.name, f.name, "", 0, int64(len(f.name))); err != nil {
			t.Fatalf("BindingEnqueueMedia: %v", err)
		}
		if err := os.Rename(oldPath, newPath); err != nil {
			t.Fatalf("Rename: %v", err)
		}
	}

	n, err := BindingRerootStagedPaths(filepath.Join(newRoot, "staged_media"), filepath.Join(newRoot, "otg_staging"))
	if err != nil || n != 2 {
		t.Fatalf("BindingRerootStagedPaths = %d, %v; want 2, nil", n, err)
	}

	// Close the queue underneath the engine to force a DB error.
	if err := bindingEngine.queue.Close(); err != nil {
		t.Fatalf("close queue: %v", err)
	}
	_, err = BindingRerootStagedPaths(newRoot, newRoot)
	var be *Error
	if !errors.As(err, &be) || be.Code != CodeDBError {
		t.Fatalf("BindingRerootStagedPaths on a closed queue = %v, want %s", err, CodeDBError)
	}
}
