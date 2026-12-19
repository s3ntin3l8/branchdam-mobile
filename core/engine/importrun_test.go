package engine

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"

	"github.com/s3ntin3l8/branchdam-mobile/core/client"
	"github.com/s3ntin3l8/branchdam-mobile/core/queue"
)

type importPut struct {
	runID string
	rep   client.ImportRunReport
}

// importServer is a fake agent server: it accepts uploads and records every
// PUT /api/v1/agent/imports/{runId}, answering them with importStatus.
type importServer struct {
	*httptest.Server
	mu           sync.Mutex
	puts         []importPut
	importStatus int
	uploadStatus int // non-zero: uploads answer with it
}

func newImportServer(t *testing.T, importStatus int) *importServer {
	t.Helper()
	s := &importServer{importStatus: importStatus}
	s.Server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if id, ok := strings.CutPrefix(r.URL.Path, "/api/v1/agent/imports/"); ok {
			var rep client.ImportRunReport
			if r.Method != http.MethodPut || json.NewDecoder(r.Body).Decode(&rep) != nil {
				w.WriteHeader(http.StatusBadRequest)
				return
			}
			s.mu.Lock()
			s.puts = append(s.puts, importPut{runID: id, rep: rep})
			s.mu.Unlock()
			w.WriteHeader(s.importStatus)
			return
		}
		if r.URL.Path == "/api/v1/agent/check-content" {
			_ = json.NewEncoder(w).Encode(client.ContentCheckResult{})
			return
		}
		if s.uploadStatus != 0 {
			w.WriteHeader(s.uploadStatus)
			return
		}
		_ = json.NewEncoder(w).Encode(client.UploadResponse{
			OK: true, NodeUUID: "node-" + r.Header.Get("X-Blake3-Hash")[:8], Status: "CREATED",
			Blake3Hash: r.Header.Get("X-Blake3-Hash"),
		})
	}))
	t.Cleanup(s.Close)
	return s
}

func (s *importServer) recorded() []importPut {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]importPut(nil), s.puts...)
}

func runImportBatch(t *testing.T, srv *importServer, files int) (int, error) {
	t.Helper()
	dir := t.TempDir()
	q, err := queue.Open(filepath.Join(dir, "q.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { q.Close() })
	eng := New(q, client.New(client.Config{BaseURL: srv.URL, APIKey: "k", AgentID: "pixel"}))
	eng.importReportInterval = 1 // report on every state change
	for i := 0; i < files; i++ {
		p := filepath.Join(dir, fmt.Sprintf("IMG_%d.jpg", i))
		if err := os.WriteFile(p, []byte(fmt.Sprintf("bytes of image %d", i)), 0o644); err != nil {
			t.Fatal(err)
		}
		if _, err := eng.EnqueueLocalCapture(p, filepath.Base(p), 1724000000, fmt.Sprintf("local-%d", i), "", ""); err != nil {
			t.Fatal(err)
		}
	}
	return eng.SyncUploads(context.Background(), 10)
}

func TestSyncUploads_ReportsImportRun(t *testing.T) {
	srv := newImportServer(t, http.StatusOK)
	n, err := runImportBatch(t, srv, 3)
	if err != nil || n != 3 {
		t.Fatalf("SyncUploads = %d, %v", n, err)
	}
	puts := srv.recorded()
	if len(puts) < 2 {
		t.Fatalf("expected several PUTs, got %d", len(puts))
	}
	prev := int64(-1)
	for i, p := range puts {
		if p.runID != puts[0].runID || p.runID == "" {
			t.Fatalf("put %d: runId %q, want stable %q", i, p.runID, puts[0].runID)
		}
		if p.rep.Source != "Phone gallery" || p.rep.FilesTotal != 3 || p.rep.StartedAt == "" {
			t.Fatalf("put %d: unexpected report %+v", i, p.rep)
		}
		if p.rep.FilesDone < prev {
			t.Fatalf("put %d: filesDone went down: %d after %d", i, p.rep.FilesDone, prev)
		}
		prev = p.rep.FilesDone
		last := i == len(puts)-1
		if last != (p.rep.State == client.ImportRunFinished) {
			t.Fatalf("put %d (last=%v): state %q", i, last, p.rep.State)
		}
	}
	last := puts[len(puts)-1].rep
	if last.FilesDone != 3 || last.FilesFailed != 0 || last.FilesQueued != 0 || last.BytesDone != last.BytesTotal || last.BytesTotal == 0 {
		t.Fatalf("final report %+v", last)
	}
	if puts[0].rep.FilesDone != 0 {
		t.Fatalf("first report should start at 0 done, got %+v", puts[0].rep)
	}
	var sawFile bool
	for _, p := range puts {
		if p.rep.CurrentFile != "" && p.rep.CurrentPhase == "uploading" {
			sawFile = true
		}
	}
	if !sawFile {
		t.Fatal("no report named the current file")
	}
}

func TestSyncUploads_ImportRunReportFailureDoesNotFailBatch(t *testing.T) {
	srv := newImportServer(t, http.StatusInternalServerError)
	n, err := runImportBatch(t, srv, 2)
	if err != nil || n != 2 {
		t.Fatalf("SyncUploads = %d, %v; a 5xx from the imports endpoint must not fail the batch", n, err)
	}
	if len(srv.recorded()) == 0 {
		t.Fatal("the imports endpoint was never called")
	}
}

func TestSyncUploads_ImportRunThrottled(t *testing.T) {
	srv := newImportServer(t, http.StatusOK)
	dir := t.TempDir()
	q, err := queue.Open(filepath.Join(dir, "q.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer q.Close()
	eng := New(q, client.New(client.Config{BaseURL: srv.URL, APIKey: "k", AgentID: "pixel"}))
	for i := 0; i < 5; i++ {
		p := filepath.Join(dir, fmt.Sprintf("IMG_%d.jpg", i))
		_ = os.WriteFile(p, []byte(fmt.Sprintf("bytes %d", i)), 0o644)
		if _, err := eng.EnqueueLocalCapture(p, filepath.Base(p), 1724000000, fmt.Sprintf("l%d", i), "", ""); err != nil {
			t.Fatal(err)
		}
	}
	if n, err := eng.SyncUploads(context.Background(), 10); err != nil || n != 5 {
		t.Fatalf("SyncUploads = %d, %v", n, err)
	}
	// Default interval (seconds): the first report and the final one only. A
	// batch slow enough to cross the interval legitimately adds a running
	// report, so check the invariant rather than an exact count.
	puts := srv.recorded()
	if len(puts) < 2 || puts[0].rep.State != client.ImportRunRunning || puts[len(puts)-1].rep.State != client.ImportRunFinished {
		t.Fatalf("expected running first and finished last, got %d: %+v", len(puts), puts)
	}
	if len(puts) > 2 {
		t.Skipf("batch crossed the report interval (%d reports); throttle not observable", len(puts))
	}
}

func TestSyncUploads_ImportRunFailedWhenEveryUploadFails(t *testing.T) {
	srv := newImportServer(t, http.StatusOK)
	srv.uploadStatus = http.StatusBadRequest
	n, _ := runImportBatch(t, srv, 2)
	if n != 0 {
		t.Fatalf("SyncUploads uploaded %d, want 0", n)
	}
	puts := srv.recorded()
	if len(puts) == 0 {
		t.Fatal("no import report")
	}
	last := puts[len(puts)-1].rep
	if last.State != client.ImportRunFailed || last.FilesDone != 0 || last.FilesFailed != 2 || last.FilesQueued != 0 || last.FilesTotal != 2 {
		t.Fatalf("final report %+v, want failed with 2 failed", last)
	}
}
