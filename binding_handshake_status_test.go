package branchdam

import (
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
)

// The Android shell reads the HTTP status of a failed handshake from the end
// of this message (coreHttpStatus), so its shape is part of the binding.
func TestHandshakeErrorMessageEndsWithTheHTTPStatus(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusNotFound)
	}))
	defer srv.Close()

	if err := BindingOpen(filepath.Join(t.TempDir(), "engine.db"), srv.URL, "key", "test", "0.1.0", "127.0.0.1,localhost"); err != nil {
		t.Fatalf("BindingOpen: %v", err)
	}
	defer BindingClose()

	_, err := BindingFetchNamingTemplate()
	if err == nil || !strings.HasSuffix(err.Error(), "http error 404") {
		t.Fatalf("error = %v, want it to end with \"http error 404\"", err)
	}
}
