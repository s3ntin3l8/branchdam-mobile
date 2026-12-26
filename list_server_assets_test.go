package branchdam

import (
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/s3ntin3l8/branchdam-mobile/core/client"
)

const (
	hashOnDevice  = "aa11aa11aa11aa11aa11aa11aa11aa11aa11aa11aa11aa11aa11aa11aa11aa11" // pragma: allowlist secret
	hashOffloaded = "bb22bb22bb22bb22bb22bb22bb22bb22bb22bb22bb22bb22bb22bb22bb22bb22" // pragma: allowlist secret
	hashServerOnl = "cc33cc33cc33cc33cc33cc33cc33cc33cc33cc33cc33cc33cc33cc33cc33cc33" // pragma: allowlist secret
)

func newListAssetsEngine(t *testing.T, assets http.HandlerFunc) *Engine {
	t.Helper()
	srv := httptest.NewServer(assets)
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
	return e
}

func TestListServerAssets_MergesLocalStateByHash(t *testing.T) {
	e := newListAssetsEngine(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/agent/assets" {
			http.NotFound(w, r)
			return
		}
		_, _ = w.Write([]byte(`{"items":[
			{"nodeUuid":"n-device","fullHash":"` + hashOnDevice + `","fileName":"a.jpg","sizeBytes":10,"capturedAtUnix":100,"indexedAtUnix":200,"lifecycleState":"ACTIVE"},
			{"nodeUuid":"n-off","fullHash":"` + hashOffloaded + `","fileName":"b.jpg","sizeBytes":20,"capturedAtUnix":0,"indexedAtUnix":300,"lifecycleState":"ACTIVE"},
			{"nodeUuid":"n-srv","fullHash":"` + hashServerOnl + `","fileName":"c.jpg","sizeBytes":30,"capturedAtUnix":400,"indexedAtUnix":500,"lifecycleState":"HIDDEN"},
			{"nodeUuid":"n-nohash","fullHash":"","fileName":"d.jpg","sizeBytes":40,"indexedAtUnix":600,"lifecycleState":"ACTIVE"}
		],"nextCursor":""}`))
	})
	must := func(err error) {
		t.Helper()
		if err != nil {
			t.Fatal(err)
		}
	}
	must(e.queue.RecordLocalMedia("content://media/1", "n-device", hashOnDevice, "ACTIVE"))
	must(e.queue.RecordLocalMedia("content://media/2", "n-off", hashOffloaded, "ACTIVE"))
	must(e.queue.SetMediaOffloaded("content://media/2", true))
	// A local row with no hash must never pair with a server item that has none.
	must(e.queue.RecordLocalMedia("content://media/3", "", "", "ACTIVE"))
	// A local row the server does not list is not returned.
	must(e.queue.RecordLocalMedia("content://media/4", "n-gone", "dd44dd44dd44dd44dd44dd44dd44dd44dd44dd44dd44dd44dd44dd44dd44dd44", "ACTIVE")) // pragma: allowlist secret

	items, truncated, err := e.ListServerAssets()
	if err != nil {
		t.Fatal(err)
	}
	if truncated {
		t.Error("truncated = true for a list that ended on its own")
	}
	if len(items) != 4 {
		t.Fatalf("got %d items, want the server's 4: %+v", len(items), items)
	}
	byNode := map[string]ServerAssetItem{}
	for _, it := range items {
		byNode[it.NodeUUID] = it
	}
	if d := byNode["n-device"]; d.LocalID != "content://media/1" || d.IsOffloaded || d.ServerOnly || d.Filename != "a.jpg" || d.CapturedAtUnix != 100 {
		t.Errorf("on-device item = %+v", d)
	}
	if o := byNode["n-off"]; o.LocalID != "content://media/2" || !o.IsOffloaded || o.ServerOnly || o.CapturedAtUnix != 300 {
		t.Errorf("offloaded item = %+v (unknown capture time falls back to indexedAt)", o)
	}
	if s := byNode["n-srv"]; s.LocalID != "" || !s.IsOffloaded || !s.ServerOnly || s.LifecycleState != "HIDDEN" {
		t.Errorf("server-only item = %+v", s)
	}
	if n := byNode["n-nohash"]; n.LocalID != "" || !n.IsOffloaded || !n.ServerOnly {
		t.Errorf("hashless item must not match a hashless local row: %+v", n)
	}
}

func TestBindingListServerAssetsPage_CarriesTypeVerificationTierAndServerOnly(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte(`{"items":[
			{"nodeUuid":"n-off","fullHash":"` + hashOffloaded + `","fileName":"b.jpg","mimeType":"image/jpeg","verified":true,"tier":"TIER3_MASTER_ARCHIVE","lifecycleState":"ACTIVE"},
			{"nodeUuid":"n-srv","fullHash":"` + hashServerOnl + `","fileName":"c.mp4","mimeType":"video/mp4","verified":false,"tier":"TIER1_HOT","lifecycleState":"ACTIVE"}
		],"nextCursor":""}`))
	}))
	defer srv.Close()
	if err := BindingOpen(filepath.Join(t.TempDir(), "engine.db"), srv.URL, "key", "test", "0.1.0", "127.0.0.1,localhost"); err != nil {
		t.Fatalf("BindingOpen: %v", err)
	}
	defer BindingClose()
	// A reclaimed local original: matched, offloaded, not server-only.
	if err := bindingEngine.queue.RecordLocalMedia("content://media/9", "n-off", hashOffloaded, "ACTIVE"); err != nil {
		t.Fatal(err)
	}
	if err := bindingEngine.queue.SetMediaOffloaded("content://media/9", true); err != nil {
		t.Fatal(err)
	}

	out, err := BindingListServerAssetsPage()
	if err != nil {
		t.Fatal(err)
	}
	var got struct {
		Assets []ServerAssetItem `json:"assets"`
	}
	if err := json.Unmarshal([]byte(out), &got); err != nil {
		t.Fatal(err)
	}
	by := map[string]ServerAssetItem{}
	for _, a := range got.Assets {
		by[a.NodeUUID] = a
	}
	if m := by["n-off"]; m.MimeType != "image/jpeg" || !m.Verified || m.Tier != "TIER3_MASTER_ARCHIVE" || m.ServerOnly || !m.IsOffloaded {
		t.Errorf("matched offloaded item = %+v", m)
	}
	if u := by["n-srv"]; u.MimeType != "video/mp4" || u.Verified || u.Tier != "TIER1_HOT" || !u.ServerOnly {
		t.Errorf("unmatched item = %+v", u)
	}
	for _, key := range []string{`"mimeType":"image/jpeg"`, `"verified":true`, `"serverOnly":true`, `"serverOnly":false`} {
		if !strings.Contains(out, key) {
			t.Errorf("json %s lacks %s", out, key)
		}
	}
}

func TestListServerAssets_AuthRejectionIsAnErrorNotAnEmptyList(t *testing.T) {
	e := newListAssetsEngine(t, func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusUnauthorized)
		_, _ = w.Write([]byte(`{"error":"rejected"}`))
	})
	items, _, err := e.ListServerAssets()
	if items != nil {
		t.Fatalf("items = %+v, want nil on error", items)
	}
	be, ok := err.(*Error)
	if !ok || be.Code != CodeAuthFailed {
		t.Fatalf("err = %v, want an *Error with code %s", err, CodeAuthFailed)
	}
}

func TestBindingListServerAssets_OldServerIsServerUnsupported(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusNotFound)
	}))
	defer srv.Close()
	if err := BindingOpen(filepath.Join(t.TempDir(), "engine.db"), srv.URL, "key", "test", "0.1.0", "127.0.0.1,localhost"); err != nil {
		t.Fatalf("BindingOpen: %v", err)
	}
	defer BindingClose()

	_, err := BindingListServerAssets()
	if err == nil || !strings.HasPrefix(err.Error(), "branchdam: SERVER_UNSUPPORTED:") {
		t.Fatalf("err = %v, want text starting branchdam: SERVER_UNSUPPORTED:", err)
	}
}

func TestBindingListServerAssets_ReturnsJSONAndErrors(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte(`{"items":[{"nodeUuid":"n1","fullHash":"` + hashServerOnl + `","fileName":"c.jpg"}],"nextCursor":""}`))
	}))
	defer srv.Close()
	if err := BindingOpen(filepath.Join(t.TempDir(), "engine.db"), srv.URL, "key", "test", "0.1.0", "127.0.0.1,localhost"); err != nil {
		t.Fatalf("BindingOpen: %v", err)
	}
	defer BindingClose()

	out, err := BindingListServerAssets()
	if err != nil {
		t.Fatal(err)
	}
	if want := `"nodeUuid":"n1"`; !strings.Contains(out, want) {
		t.Fatalf("json %s lacks %s", out, want)
	}

	srv.Close()
	if out, err := BindingListServerAssets(); err == nil || out != "[]" {
		t.Fatalf("unreachable server: out=%q err=%v, want \"[]\" and an error", out, err)
	}
}

func TestBindingListServerAssetsPage_CarriesTruncation(t *testing.T) {
	var calls int
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls++
		var b strings.Builder
		b.WriteString(`{"items":[`)
		for i := 0; i < client.MaxAssetPageSize; i++ {
			if i > 0 {
				b.WriteByte(',')
			}
			fmt.Fprintf(&b, `{"nodeUuid":"n%d-%d"}`, calls, i)
		}
		fmt.Fprintf(&b, `],"nextCursor":"c%d"}`, calls)
		_, _ = w.Write([]byte(b.String()))
	}))
	defer srv.Close()
	if err := BindingOpen(filepath.Join(t.TempDir(), "engine.db"), srv.URL, "key", "test", "0.1.0", "127.0.0.1,localhost"); err != nil {
		t.Fatalf("BindingOpen: %v", err)
	}
	defer BindingClose()

	out, err := BindingListServerAssetsPage()
	if err != nil {
		t.Fatal(err)
	}
	var got struct {
		Truncated bool              `json:"truncated"`
		Assets    []ServerAssetItem `json:"assets"`
	}
	if err := json.Unmarshal([]byte(out), &got); err != nil {
		t.Fatal(err)
	}
	if !got.Truncated || len(got.Assets) != 40*client.MaxAssetPageSize {
		t.Fatalf("truncated=%v assets=%d, want true and %d", got.Truncated, len(got.Assets), 40*client.MaxAssetPageSize)
	}

	srv.Close()
	if out, err := BindingListServerAssetsPage(); err == nil || out != "{}" {
		t.Fatalf("unreachable server: out=%q err=%v, want \"{}\" and an error", out, err)
	}
}

// hangingAssetsEngine serves /assets by blocking until the request ends, and
// node-status normally, so a listing hangs like a black-holed server.
func hangingAssetsEngine(t *testing.T, hang *atomic.Bool, entered chan struct{}) *Engine {
	t.Helper()
	return newListAssetsEngine(t, func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/api/v1/agent/assets":
			if hang.Load() {
				select {
				case entered <- struct{}{}:
				default:
				}
				<-r.Context().Done()
				return
			}
			_, _ = w.Write([]byte(`{"items":[],"nextCursor":""}`))
		case "/api/v1/agent/node-status":
			_, _ = w.Write([]byte(`{"statuses":[]}`))
		default:
			http.NotFound(w, r)
		}
	})
}

func TestCancelListServerAssets_AbortsHungListingAndNextWorks(t *testing.T) {
	var hang atomic.Bool
	hang.Store(true)
	entered := make(chan struct{}, 1)
	e := hangingAssetsEngine(t, &hang, entered)

	done := make(chan error, 1)
	go func() { _, _, err := e.ListServerAssets(); done <- err }()
	select {
	case <-entered:
	case <-time.After(5 * time.Second):
		t.Fatal("listing never reached the server")
	}
	e.CancelListServerAssets()
	select {
	case err := <-done:
		be, ok := err.(*Error)
		if !ok || be.Code != CodeContextCanceled {
			t.Fatalf("err = %v, want CONTEXT_CANCELED", err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("listing did not return after cancel")
	}

	hang.Store(false)
	if _, _, err := e.ListServerAssets(); err != nil {
		t.Fatalf("listing after a cancel: %v", err)
	}
}

func TestCancelListServerAssets_NoListingIsNoOpAndLeavesNoStaleCancel(t *testing.T) {
	var hang atomic.Bool
	e := hangingAssetsEngine(t, &hang, make(chan struct{}, 1))
	e.CancelListServerAssets() // nothing running
	// A completed listing must not leave its cancel func behind either.
	if _, _, err := e.ListServerAssets(); err != nil {
		t.Fatal(err)
	}
	e.CancelListServerAssets()
	if _, _, err := e.ListServerAssets(); err != nil {
		t.Fatalf("listing after no-op cancels: %v", err)
	}
	e.listMu.Lock()
	stale := e.listCancel != nil
	e.listMu.Unlock()
	if stale {
		t.Fatal("cancel func left published after the listing returned")
	}
}

func TestCancelListServerAssets_LeavesReclaimAndSyncAlone(t *testing.T) {
	var hang atomic.Bool
	hang.Store(true)
	entered := make(chan struct{}, 1)
	e := hangingAssetsEngine(t, &hang, entered)

	done := make(chan error, 1)
	go func() { _, _, err := e.ListServerAssets(); done <- err }()
	<-entered

	// Cancel the listing while other engine calls run: neither may report a
	// cancellation caused by it.
	e.CancelListServerAssets()
	if _, err := e.ReclaimSafeSpace("content://media/none", 1, 1); err != nil {
		if be, ok := err.(*Error); ok && be.Code == CodeContextCanceled {
			t.Fatalf("reclaim aborted by the listing cancel: %v", err)
		}
	}
	if _, err := e.SyncBatch(SyncOptions{}); err != nil {
		if be, ok := err.(*Error); ok && be.Code == CodeContextCanceled {
			t.Fatalf("sync aborted by the listing cancel: %v", err)
		}
	}
	<-done
}

func TestBindingCancelListServerAssets_NoEngineNoOpAndCancelsListing(t *testing.T) {
	BindingCancelListServerAssets() // no engine open: no-op, no panic

	var hang atomic.Bool
	hang.Store(true)
	entered := make(chan struct{}, 1)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if hang.Load() {
			select {
			case entered <- struct{}{}:
			default:
			}
			<-r.Context().Done()
			return
		}
	}))
	defer srv.Close()
	if err := BindingOpen(filepath.Join(t.TempDir(), "engine.db"), srv.URL, "key", "test", "0.1.0", "127.0.0.1,localhost"); err != nil {
		t.Fatal(err)
	}
	defer BindingClose()

	done := make(chan error, 1)
	go func() { _, err := BindingListServerAssetsPage(); done <- err }()
	<-entered
	BindingCancelListServerAssets()
	select {
	case err := <-done:
		if err == nil || !strings.Contains(err.Error(), CodeContextCanceled) {
			t.Fatalf("err = %v, want CONTEXT_CANCELED", err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("binding listing did not return after cancel")
	}
}

// A BindingClose waiting for the write lock blocks new readers, so a cancel
// that took the read lock would queue behind the call it is meant to end.
func TestBindingCancel_WorksWhileCloseIsWaiting(t *testing.T) {
	cases := []struct {
		name   string
		cancel func() error
	}{
		{"listing", func() error { BindingCancelListServerAssets(); return nil }},
		{"sync flag", BindingSetCancelFlag},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			entered := make(chan struct{}, 1)
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				select {
				case entered <- struct{}{}:
				default:
				}
				<-r.Context().Done()
			}))
			defer srv.Close()
			if err := BindingOpen(filepath.Join(t.TempDir(), "engine.db"), srv.URL, "key", "test", "0.1.0", "127.0.0.1,localhost"); err != nil {
				t.Fatal(err)
			}

			listed := make(chan error, 1)
			go func() { _, err := BindingListServerAssets(); listed <- err }()
			select {
			case <-entered:
			case <-time.After(5 * time.Second):
				t.Fatal("listing never reached the server")
			}

			closed := make(chan error, 1)
			go func() { closed <- BindingClose() }()
			// TryRLock fails once the close is waiting for the write lock.
			deadline := time.Now().Add(5 * time.Second)
			for bindingMu.TryRLock() {
				bindingMu.RUnlock()
				if time.Now().After(deadline) {
					t.Fatal("BindingClose never started waiting")
				}
				time.Sleep(time.Millisecond)
			}

			cancelled := make(chan error, 1)
			go func() { cancelled <- tc.cancel() }()
			select {
			case err := <-cancelled:
				if err != nil {
					t.Errorf("cancel: %v", err)
				}
			case <-time.After(3 * time.Second):
				t.Error("cancel blocked behind the waiting BindingClose")
			}
			// The sync flag does not end a listing, so end it here. The listing
			// case gets no second cancel: a no-op one has to fail the test.
			if tc.name == "sync flag" {
				BindingCancelListServerAssets()
			}

			select {
			case err := <-listed:
				if err == nil || !strings.Contains(err.Error(), CodeContextCanceled) {
					t.Errorf("listing err = %v, want CONTEXT_CANCELED", err)
				}
			case <-time.After(3 * time.Second):
				t.Fatal("listing did not return after cancel")
			}
			if err := <-closed; err != nil {
				t.Fatalf("BindingClose: %v", err)
			}
		})
	}
}

func TestBindingListServerAssets_HTML200IsServerUnsupported(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		_, _ = w.Write([]byte("<!doctype html><html><body>app</body></html>"))
	}))
	defer srv.Close()
	if err := BindingOpen(filepath.Join(t.TempDir(), "engine.db"), srv.URL, "key", "test", "0.1.0", "127.0.0.1,localhost"); err != nil {
		t.Fatalf("BindingOpen: %v", err)
	}
	defer BindingClose()

	_, err := BindingListServerAssets()
	if err == nil || !strings.HasPrefix(err.Error(), "branchdam: SERVER_UNSUPPORTED:") {
		t.Fatalf("err = %v, want text starting branchdam: SERVER_UNSUPPORTED:", err)
	}
}

func TestBindingListServerCollections_JSONRoundTrip(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/agent/collections" {
			http.NotFound(w, r)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"items":[
			{"id":7,"name":"Lisbon trip","shared":true,"capturedFrom":"2026-08-10T00:00:00+02:00","capturedTo":"2026-08-25T00:00:00+02:00","hasOtherFilters":true,"queryValid":true},
			{"id":8,"name":"Open","shared":false,"capturedFrom":"","capturedTo":"","hasOtherFilters":false,"queryValid":false}
		]}`))
	}))
	defer srv.Close()
	if err := BindingOpen(filepath.Join(t.TempDir(), "engine.db"), srv.URL, "key", "test", "0.1.0", "127.0.0.1,localhost"); err != nil {
		t.Fatalf("BindingOpen: %v", err)
	}
	defer BindingClose()

	out, err := BindingListServerCollections()
	if err != nil {
		t.Fatal(err)
	}
	var got []client.Collection
	if err := json.Unmarshal([]byte(out), &got); err != nil {
		t.Fatal(err)
	}
	want := []client.Collection{
		{ID: 7, Name: "Lisbon trip", Shared: true, CapturedFrom: "2026-08-10T00:00:00+02:00", CapturedTo: "2026-08-25T00:00:00+02:00", HasOtherFilters: true, QueryValid: true},
		{ID: 8, Name: "Open"},
	}
	if len(got) != 2 || got[0] != want[0] || got[1] != want[1] {
		t.Fatalf("got %+v, want %+v", got, want)
	}
	if !strings.Contains(out, `"capturedFrom":"2026-08-10T00:00:00+02:00"`) {
		t.Errorf("json %s lacks the verbatim capturedFrom key", out)
	}

	srv.Close()
	if out, err := BindingListServerCollections(); err == nil || out != "[]" {
		t.Fatalf("unreachable server: out=%q err=%v, want \"[]\" and an error", out, err)
	}
}

func TestBindingListServerCollections_OldServerIsServerUnsupported(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusNotFound)
	}))
	defer srv.Close()
	if err := BindingOpen(filepath.Join(t.TempDir(), "engine.db"), srv.URL, "key", "test", "0.1.0", "127.0.0.1,localhost"); err != nil {
		t.Fatalf("BindingOpen: %v", err)
	}
	defer BindingClose()
	_, err := BindingListServerCollections()
	if err == nil || !strings.HasPrefix(err.Error(), "branchdam: SERVER_UNSUPPORTED:") {
		t.Fatalf("err = %v, want text starting branchdam: SERVER_UNSUPPORTED:", err)
	}
}
