package client

import (
	"context"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

// A 507 from the single-request upload and from a tus create is
// STORAGE_FULL, not a generic NETWORK_ERROR.
func TestUploadAndTusCreate_507IsStorageFull(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusInsufficientStorage)
		_, _ = w.Write([]byte("STORAGE_FULL: no space left"))
	}))
	defer srv.Close()
	c := New(Config{BaseURL: srv.URL, APIKey: "k", AgentID: "pixel"})

	_, err := c.UploadStream(context.Background(), strings.NewReader("data"), 4, "a.jpg", UploadOptions{})
	if !IsStorageFullError(err) {
		t.Errorf("UploadStream error = %v, want STORAGE_FULL", err)
	}
	_, err = c.TusCreate(context.Background(), 1234, "a.dng", UploadOptions{Blake3Hash: tusTestHash})
	if !IsStorageFullError(err) {
		t.Errorf("TusCreate error = %v, want STORAGE_FULL", err)
	}
	if IsAuthError(err) {
		t.Error("STORAGE_FULL must not read as an auth error")
	}
}

// The handshake's ingestTarget is recorded, and a later handshake without
// one makes it unknown again (an older server, or an unreadable disk).
func TestHandshake_RecordsIngestTarget(t *testing.T) {
	body := `{"ok":true,"ingestTarget":{"storageLocationId":3,"freeBytes":412316860416,"totalBytes":1000204886016,"lowSpace":true}}`
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte(body))
	}))
	defer srv.Close()
	c := New(Config{BaseURL: srv.URL, APIKey: "k", AgentID: "pixel"})

	if _, ok := c.IngestTarget(); ok {
		t.Fatal("IngestTarget known before any handshake")
	}
	if _, err := c.Handshake(context.Background(), ""); err != nil {
		t.Fatal(err)
	}
	got, ok := c.IngestTarget()
	if !ok || got.FreeBytes != 412316860416 || got.TotalBytes != 1000204886016 || !got.LowSpace || got.StorageLocationID != 3 {
		t.Errorf("IngestTarget = %+v, %v", got, ok)
	}

	body = `{"ok":true}`
	if _, err := c.Handshake(context.Background(), ""); err != nil {
		t.Fatal(err)
	}
	if _, ok := c.IngestTarget(); ok {
		t.Error("IngestTarget still known after a handshake without one")
	}
}
