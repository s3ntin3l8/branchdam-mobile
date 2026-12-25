package queue

import (
	"os"
	"path/filepath"
	"testing"
)

func TestRerootStagedUploads(t *testing.T) {
	dir := t.TempDir()
	q, err := Open(filepath.Join(dir, "queue.db"))
	if err != nil {
		t.Fatalf("open queue: %v", err)
	}
	t.Cleanup(func() { _ = q.Close() })

	oldBase := filepath.Join(dir, "old-container")
	newBase := filepath.Join(dir, "new-container")
	write := func(path string) {
		t.Helper()
		if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte("bytes"), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	add := func(rel string, status UploadStatus, errMsg string) int64 {
		t.Helper()
		id, err := q.EnqueueUpload(&UploadItem{
			LocalPath: filepath.Join(oldBase, rel), TargetFilename: filepath.Base(rel), Blake3Hash: rel,
			SizeBytes: 5, ModTimeUnixNano: 42, Status: status, RetryCount: 5, LastAttemptUnix: 7, ErrorMsg: errMsg,
		})
		if err != nil {
			t.Fatal(err)
		}
		return id
	}

	missing := MissingFileErrorPrefix + "no such file or directory"
	cases := []struct {
		name       string
		rel        string
		status     UploadStatus
		errMsg     string
		newFile    bool
		oldFile    bool
		wantMoved  bool
		wantStatus UploadStatus
	}{
		{"pending camera roll", "staged_media/a/1.jpg", UploadPending, "", true, false, true, UploadPending},
		{"failed for a missing file", "otg_staging/s/DCIM/2.cr3", UploadFailed, missing, true, false, true, UploadPending},
		{"failed for another reason", "staged_media/3.jpg", UploadFailed, "server said no", true, false, true, UploadFailed},
		{"completed", "staged_media/4.jpg", UploadCompleted, "", true, false, true, UploadCompleted},
		{"in progress", "staged_media/5.jpg", UploadInProgress, "", true, false, false, UploadInProgress},
		{"no file under the current root", "staged_media/6.jpg", UploadFailed, missing, false, false, false, UploadFailed},
		{"old copy still works", "staged_media/7.jpg", UploadPending, "", true, true, false, UploadPending},
		{"not a staged copy", "elsewhere/8.jpg", UploadPending, "", true, false, false, UploadPending},
		{"card folder named like a staging dir", "otg_staging/s/staged_media/9.jpg", UploadPending, "", true, false, true, UploadPending},
	}
	ids := make([]int64, len(cases))
	for i, tc := range cases {
		ids[i] = add(tc.rel, tc.status, tc.errMsg)
		if tc.newFile {
			write(filepath.Join(newBase, tc.rel))
		}
		if tc.oldFile {
			write(filepath.Join(oldBase, tc.rel))
		}
	}

	moved, err := q.RerootStagedUploads(map[string]string{
		"staged_media": filepath.Join(newBase, "staged_media"),
		"otg_staging":  filepath.Join(newBase, "otg_staging"),
	})
	if err != nil {
		t.Fatalf("reroot: %v", err)
	}
	var wantCount int64
	for i, tc := range cases {
		got, err := q.GetUploadItem(ids[i])
		if err != nil {
			t.Fatal(err)
		}
		want := filepath.Join(oldBase, tc.rel)
		if tc.wantMoved {
			want = filepath.Join(newBase, tc.rel)
			wantCount++
		}
		if got.LocalPath != want {
			t.Errorf("%s: path %q, want %q", tc.name, got.LocalPath, want)
		}
		if got.Status != tc.wantStatus {
			t.Errorf("%s: status %s, want %s", tc.name, got.Status, tc.wantStatus)
		}
		if got.SizeBytes != 5 || got.ModTimeUnixNano != 42 {
			t.Errorf("%s: recorded size/mtime changed: %d/%d", tc.name, got.SizeBytes, got.ModTimeUnixNano)
		}
		if reset := tc.status == UploadFailed && tc.wantStatus == UploadPending; reset && (got.RetryCount != 0 || got.ErrorMsg != "") {
			t.Errorf("%s: retries %d, error %q, want cleared", tc.name, got.RetryCount, got.ErrorMsg)
		}
	}
	if moved != wantCount {
		t.Errorf("moved = %d, want %d", moved, wantCount)
	}
}

func TestRepointPendingUploadLeavesOtherStatesAlone(t *testing.T) {
	q, err := Open(filepath.Join(t.TempDir(), "queue.db"))
	if err != nil {
		t.Fatalf("open queue: %v", err)
	}
	t.Cleanup(func() { _ = q.Close() })

	for _, status := range []UploadStatus{UploadInProgress, UploadCompleted, UploadFailed} {
		id, err := q.EnqueueUpload(&UploadItem{LocalPath: "old", TargetFilename: "f", Blake3Hash: string(status), Status: status})
		if err != nil {
			t.Fatal(err)
		}
		if err := q.RepointPendingUpload(id, "new", "owner", 1, 2); err != nil {
			t.Fatal(err)
		}
		got, err := q.GetUploadItem(id)
		if err != nil {
			t.Fatal(err)
		}
		if got.LocalPath != "old" || got.Status != status {
			t.Errorf("%s row changed: path %q status %s", status, got.LocalPath, got.Status)
		}
	}
}
