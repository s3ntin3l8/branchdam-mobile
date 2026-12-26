package branchdam

import (
	"net/http"
	"net/http/httptest"
	"testing"
)

// TestBindingFailedEventsCount: the binding getter the shells' Settings
// screens read carries the handshake's failedEventsCount.
func TestBindingFailedEventsCount(t *testing.T) {
	if _, err := BindingFailedEventsCount(); err == nil {
		t.Fatal("BindingFailedEventsCount without an open engine should fail")
	}

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"ok":true,"serverVersion":"test","namingTemplate":"{original_name}","failedEventsCount":4}`))
	}))
	t.Cleanup(srv.Close)
	openRotationEngine(t, srv.URL, &fakeShellStore{})

	if got, err := BindingFailedEventsCount(); err != nil || got != 0 {
		t.Fatalf("before any handshake = (%d, %v), want (0, nil)", got, err)
	}
	if _, err := BindingFetchNamingTemplate(); err != nil {
		t.Fatalf("BindingFetchNamingTemplate: %v", err)
	}
	if got, err := BindingFailedEventsCount(); err != nil || got != 4 {
		t.Fatalf("after the handshake = (%d, %v), want (4, nil)", got, err)
	}
}
