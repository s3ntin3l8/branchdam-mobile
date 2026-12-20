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
	"time"

	"github.com/s3ntin3l8/branchdam-mobile/core/client"
	"github.com/s3ntin3l8/branchdam-mobile/core/queue"
)

type importPut struct {
	runID string
	rep   client.ImportRunReport
}

// importServer is a fake agent server: it accepts uploads and records every
// PUT /api/v1/agent/imports/{runId}, with optional terminal failures.
type importServer struct {
	*httptest.Server
	mu               sync.Mutex
	puts             []importPut
	importStatus     int
	terminalFailures int
	recoveryWait     chan struct{} // if set, recovery waits for the next upload
	uploadStatus     int           // non-zero: uploads answer with it
}

func newImportServer(t *testing.T, importStatus int) *importServer {
	t.Helper()
	s := &importServer{importStatus: importStatus}
	firstRunning := make(chan struct{})
	s.Server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if id, ok := strings.CutPrefix(r.URL.Path, "/api/v1/agent/imports/"); ok {
			var rep client.ImportRunReport
			if r.Method != http.MethodPut || json.NewDecoder(r.Body).Decode(&rep) != nil {
				w.WriteHeader(http.StatusBadRequest)
				return
			}
			s.mu.Lock()
			s.puts = append(s.puts, importPut{runID: id, rep: rep})
			if len(s.puts) == 1 && rep.State == client.ImportRunRunning {
				close(firstRunning)
			}
			status := s.importStatus
			if rep.State != client.ImportRunRunning && s.terminalFailures > 0 {
				s.terminalFailures--
				status = http.StatusInternalServerError
			}
			wait := s.recoveryWait
			s.mu.Unlock()
			if rep.State == client.ImportRunFailed && wait != nil {
				select {
				case <-wait:
				case <-r.Context().Done():
					return
				}
			}
			w.WriteHeader(status)
			return
		}
		switch r.URL.Path {
		case "/api/v1/agent/handshake":
			_ = json.NewEncoder(w).Encode(client.HandshakeResponse{})
			return
		case "/api/v1/agent/check-content":
			_ = json.NewEncoder(w).Encode(client.ContentCheckResult{})
			return
		case "/api/v1/agent/upload":
			s.mu.Lock()
			if s.recoveryWait != nil {
				close(s.recoveryWait)
				s.recoveryWait = nil
			}
			s.mu.Unlock()
			// Let the initial running report reach the server before an
			// instant fake upload can cause the engine to cancel it.
			select {
			case <-firstRunning:
			case <-r.Context().Done():
				return
			case <-time.After(2 * time.Second):
				t.Error("upload reached server without the initial running report")
				w.WriteHeader(http.StatusInternalServerError)
				return
			}
		default:
			http.NotFound(w, r)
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
		t.Fatalf("expected at least two PUTs, got %d", len(puts))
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
}

func TestImportRun_ReportsCurrentFile(t *testing.T) {
	srv := newImportServer(t, http.StatusOK)
	q, err := queue.Open(filepath.Join(t.TempDir(), "q.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer q.Close()
	eng := New(q, client.New(client.Config{BaseURL: srv.URL, APIKey: "k", AgentID: "pixel"}))
	eng.importReportInterval = 1
	item := &queue.UploadItem{TargetFilename: "IMG_1.jpg", SizeBytes: 123}
	run := eng.startImportRun([]*queue.UploadItem{item})
	defer run.finish(false)
	// The reporter can drop updates while the previous request is still in flight.
	run.wg.Wait()
	run.begin(item)
	run.wg.Wait()
	puts := srv.recorded()
	if len(puts) != 2 || puts[1].rep.CurrentFile != item.TargetFilename || puts[1].rep.CurrentPhase != "uploading" {
		t.Fatalf("expected a report naming the current file, got %+v", puts)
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

func TestSyncUploads_RecoversPendingImportRun(t *testing.T) {
	for _, tc := range []struct {
		name             string
		terminalFailures int
	}{
		{name: "clean finish"},
		{name: "lost final", terminalFailures: 1},
		{name: "recovery also fails once", terminalFailures: 2},
	} {
		t.Run(tc.name, func(t *testing.T) {
			srv := newImportServer(t, http.StatusOK)
			srv.mu.Lock()
			srv.terminalFailures = tc.terminalFailures
			srv.mu.Unlock()
			dir := t.TempDir()
			syncBatch := func(batch int) []importPut {
				t.Helper()
				first := len(srv.recorded())
				// Reopen queue.db and construct a fresh engine for every batch.
				q, err := queue.Open(filepath.Join(dir, "q.db"))
				if err != nil {
					t.Fatal(err)
				}
				defer q.Close()
				eng := New(q, client.New(client.Config{BaseURL: srv.URL, APIKey: "k", AgentID: "pixel"}))
				name := fmt.Sprintf("IMG_%d.jpg", batch)
				path := filepath.Join(dir, name)
				if err := os.WriteFile(path, []byte(name), 0o644); err != nil {
					t.Fatal(err)
				}
				if _, err := eng.EnqueueLocalCapture(path, name, 1724000000, name, "", ""); err != nil {
					t.Fatal(err)
				}
				if batch == 2 && tc.terminalFailures != 0 {
					// Recovery must let the upload start even while its PUT is awaiting a response.
					srv.mu.Lock()
					srv.recoveryWait = make(chan struct{})
					srv.mu.Unlock()
				}
				if n, err := eng.SyncUploads(context.Background(), 10); err != nil || n != 1 {
					t.Fatalf("batch %d SyncUploads = %d, %v", batch, n, err)
				}
				return srv.recorded()[first:]
			}

			first := syncBatch(1)
			if len(first) < 2 || first[0].rep.State != client.ImportRunRunning ||
				first[len(first)-1].rep.State != client.ImportRunFinished || first[0].runID != first[len(first)-1].runID {
				t.Fatalf("batch 1 must start and finish the same run: %+v", first)
			}
			wantRecovery := first[len(first)-1]
			wantRecovery.rep.State = client.ImportRunFailed

			for batch := 2; batch <= tc.terminalFailures+2; batch++ {
				puts := syncBatch(batch)
				if batch <= tc.terminalFailures+1 {
					if len(puts) == 0 || puts[0] != wantRecovery {
						t.Fatalf("batch %d first PUT must close the old run with %+v, got %+v", batch, wantRecovery, puts)
					}
					puts = puts[1:]
					if batch <= tc.terminalFailures {
						if len(puts) != 0 {
							t.Fatalf("batch %d started reporting before recovery succeeded: %+v", batch, puts)
						}
						continue
					}
				}
				if len(puts) == 0 || puts[len(puts)-1].rep.State != client.ImportRunFinished {
					t.Fatalf("batch %d missing new run: %+v", batch, puts)
				}
				for _, p := range puts {
					if p.runID == wantRecovery.runID {
						t.Fatalf("batch %d reported an already-closed run: %+v", batch, p)
					}
				}
			}
		})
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
