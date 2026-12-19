package branchdam

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"sync"
	"testing"

	"github.com/s3ntin3l8/branchdam-mobile/core/client"
)

// telemetryServer is a fake branchDAM that records telemetry bodies.
type telemetryServer struct {
	mu     sync.Mutex
	bodies []map[string]any
	status int // telemetry response status; 0 = 200
}

func (s *telemetryServer) handler(w http.ResponseWriter, r *http.Request) {
	switch r.URL.Path {
	case "/api/v1/agent/handshake":
		_ = json.NewEncoder(w).Encode(client.HandshakeResponse{OK: true, ServerVersion: "t"})
	case "/api/v1/agent/upload":
		_, _ = io.ReadAll(r.Body)
		w.WriteHeader(http.StatusCreated)
		_ = json.NewEncoder(w).Encode(client.UploadResponse{OK: true, NodeUUID: "n1", Blake3Hash: r.Header.Get("X-Blake3-Hash"), Status: "UPLOADED"})
	case "/api/v1/agent/telemetry":
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		s.mu.Lock()
		s.bodies = append(s.bodies, body)
		st := s.status
		s.mu.Unlock()
		if st != 0 {
			w.WriteHeader(st)
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
	default:
		http.NotFound(w, r)
	}
}

func (s *telemetryServer) count() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return len(s.bodies)
}

func newTelemetryEngine(t *testing.T) (*Engine, *telemetryServer) {
	t.Helper()
	ts := &telemetryServer{}
	srv := httptest.NewServer(http.HandlerFunc(ts.handler))
	t.Cleanup(srv.Close)
	e, err := NewEngine(EngineOptions{
		DBPath:            filepath.Join(t.TempDir(), "engine.db"),
		BaseURL:           srv.URL,
		APIKey:            "test",
		AgentID:           "test-agent",
		ClientVersion:     "test-1.0",
		DevCleartextHosts: []string{"127.0.0.1"},
	})
	if err != nil {
		t.Fatalf("NewEngine: %v", err)
	}
	t.Cleanup(func() { _ = e.Close() })
	return e, ts
}

// TestSyncBatch_SendsTelemetryWithAllMobileFields: one cycle that uploads a
// file sends exactly one telemetry request, with every mobile field filled.
func TestSyncBatch_SendsTelemetryWithAllMobileFields(t *testing.T) {
	e, ts := newTelemetryEngine(t)
	p := filepath.Join(t.TempDir(), "a.dng")
	if err := writeTestFile(p, "telemetry media"); err != nil {
		t.Fatal(err)
	}
	if _, err := e.EnqueueMedia(EnqueueMediaOptions{LocalPath: p, Filename: "a.dng", LocalID: "ph://t1", CapturedAtUnix: 1724000000, SizeBytes: int64(len("telemetry media")), ModifiedUnix: 1724000000}); err != nil {
		t.Fatalf("EnqueueMedia: %v", err)
	}
	// A second item stays pending behind a batch of one.
	p2 := filepath.Join(t.TempDir(), "b.dng")
	if err := writeTestFile(p2, "second media"); err != nil {
		t.Fatal(err)
	}
	if _, err := e.EnqueueMedia(EnqueueMediaOptions{LocalPath: p2, Filename: "b.dng", LocalID: "ph://t2", CapturedAtUnix: 1724000001}); err != nil {
		t.Fatalf("EnqueueMedia: %v", err)
	}
	if err := e.SetDeviceState("android", "Pixel", 256000, 100000, 42, true, "wifi"); err != nil {
		t.Fatalf("SetDeviceState: %v", err)
	}

	if _, err := e.SyncBatch(SyncOptions{TimeoutSecs: 10, BatchSize: 1, IncludeUploads: true, IncludeEvents: true}); err != nil {
		t.Fatalf("SyncBatch: %v", err)
	}
	if n := ts.count(); n != 1 {
		t.Fatalf("telemetry requests = %d, want 1", n)
	}
	body := ts.bodies[0]
	mobile, ok := body["mobile"].(map[string]any)
	if !ok {
		t.Fatalf("no mobile block in %v", body)
	}
	size := float64(len("telemetry media"))
	want := map[string]any{
		"pendingQueueCount": float64(1),
		"failedQueueCount":  float64(0),
		"backedUpBytes":     size,
		"backedUpCount":     float64(1),
		"safeToFreeBytes":   size,
		"safeToFreeCount":   float64(1),
		"batteryLevel":      float64(42),
		"isCharging":        true,
		"networkType":       "wifi",
	}
	if len(mobile) != len(want) {
		t.Errorf("mobile has %d fields, want %d: %v", len(mobile), len(want), mobile)
	}
	for k, v := range want {
		if mobile[k] != v {
			t.Errorf("mobile.%s = %v, want %v", k, mobile[k], v)
		}
	}
	scratch := body["scratchStorage"].(map[string]any)
	if scratch["totalBytes"] != float64(256000) || scratch["freeBytes"] != float64(100000) || scratch["usedBytes"] != float64(156000) {
		t.Errorf("scratchStorage = %v", scratch)
	}
}

// TestSyncBatch_TelemetryFailureNeverFailsSync: a server that rejects
// telemetry does not change the cycle's result.
func TestSyncBatch_TelemetryFailureNeverFailsSync(t *testing.T) {
	e, ts := newTelemetryEngine(t)
	ts.status = http.StatusInternalServerError
	_ = e.SetDeviceState("ios", "iPhone", 10, 5, 80, false, "cellular")
	if _, err := e.SyncBatch(SyncOptions{TimeoutSecs: 10, IncludeUploads: true, IncludeEvents: true}); err != nil {
		t.Fatalf("SyncBatch failed because telemetry failed: %v", err)
	}
	if n := ts.count(); n != 1 {
		t.Fatalf("telemetry attempts = %d, want 1", n)
	}
}

// TestSyncBatch_NoTelemetryBeforeDeviceState: nothing is sent until the
// shell has supplied the device figures.
func TestSyncBatch_NoTelemetryBeforeDeviceState(t *testing.T) {
	e, ts := newTelemetryEngine(t)
	if _, err := e.SyncBatch(SyncOptions{TimeoutSecs: 10, IncludeUploads: true, IncludeEvents: true}); err != nil {
		t.Fatalf("SyncBatch: %v", err)
	}
	if n := ts.count(); n != 0 {
		t.Fatalf("telemetry requests = %d, want 0", n)
	}
}

// TestReportTelemetry_AtMostOncePer15Minutes: outside a sync cycle a second
// report right after the first is skipped.
func TestReportTelemetry_AtMostOncePer15Minutes(t *testing.T) {
	e, ts := newTelemetryEngine(t)
	_ = e.SetDeviceState("android", "Pixel", 10, 5, 80, false, "none")
	for i := 0; i < 3; i++ {
		if err := e.ReportTelemetry(); err != nil {
			t.Fatalf("ReportTelemetry: %v", err)
		}
	}
	if n := ts.count(); n != 1 {
		t.Fatalf("telemetry requests = %d, want 1", n)
	}
	// A sync cycle still reports, throttle or not.
	if _, err := e.SyncBatch(SyncOptions{TimeoutSecs: 10, IncludeUploads: true, IncludeEvents: true}); err != nil {
		t.Fatalf("SyncBatch: %v", err)
	}
	if n := ts.count(); n != 2 {
		t.Fatalf("telemetry requests after sync = %d, want 2", n)
	}
}

// TestSyncBatch_TelemetrySafeToFreeIOSBaseline: iOS records no size, only an
// mtime, in the reclaim baseline; such an uploaded item is still safe to
// free, sized from its completed upload.
func TestSyncBatch_TelemetrySafeToFreeIOSBaseline(t *testing.T) {
	e, ts := newTelemetryEngine(t)
	p := filepath.Join(t.TempDir(), "a.heic")
	if err := writeTestFile(p, "ios media"); err != nil {
		t.Fatal(err)
	}
	if _, err := e.EnqueueMedia(EnqueueMediaOptions{LocalPath: p, Filename: "a.heic", LocalID: "ph://ios1", CapturedAtUnix: 1724000000, SizeBytes: 0, ModifiedUnix: 1724000000}); err != nil {
		t.Fatalf("EnqueueMedia: %v", err)
	}
	_ = e.SetDeviceState("ios", "iPhone", 10, 5, 50, false, "wifi")
	if _, err := e.SyncBatch(SyncOptions{TimeoutSecs: 10, IncludeUploads: true, IncludeEvents: true}); err != nil {
		t.Fatalf("SyncBatch: %v", err)
	}
	if n := ts.count(); n != 1 {
		t.Fatalf("telemetry requests = %d, want 1", n)
	}
	mobile := ts.bodies[0]["mobile"].(map[string]any)
	size := float64(len("ios media"))
	if mobile["safeToFreeBytes"] != size || mobile["safeToFreeCount"] != float64(1) {
		t.Errorf("safe to free = %v bytes / %v items, want %v / 1", mobile["safeToFreeBytes"], mobile["safeToFreeCount"], size)
	}
}

// TestReportTelemetry_ThrottleSurvivesRestart: the 15-minute window is kept
// in queue.db, so a reopened engine does not report again right away.
func TestReportTelemetry_ThrottleSurvivesRestart(t *testing.T) {
	ts := &telemetryServer{}
	srv := httptest.NewServer(http.HandlerFunc(ts.handler))
	t.Cleanup(srv.Close)
	dbPath := filepath.Join(t.TempDir(), "engine.db")
	open := func() *Engine {
		e, err := NewEngine(EngineOptions{DBPath: dbPath, BaseURL: srv.URL, APIKey: "test", AgentID: "a", ClientVersion: "t", DevCleartextHosts: []string{"127.0.0.1"}})
		if err != nil {
			t.Fatalf("NewEngine: %v", err)
		}
		_ = e.SetDeviceState("android", "Pixel", 10, 5, 80, false, "none")
		return e
	}
	e1 := open()
	if err := e1.ReportTelemetry(); err != nil {
		t.Fatal(err)
	}
	_ = e1.Close()
	e2 := open()
	defer func() { _ = e2.Close() }()
	if err := e2.ReportTelemetry(); err != nil {
		t.Fatal(err)
	}
	if n := ts.count(); n != 1 {
		t.Fatalf("telemetry requests across restart = %d, want 1", n)
	}
}
