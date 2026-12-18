package branchdam

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"

	"github.com/s3ntin3l8/branchdam-mobile/core/contracttest"
)

const detailNodeUUID = "11111111-1111-4111-8111-111111111111"

func TestGetServerAssetDetail(t *testing.T) {
	mode := "ok"
	e := newListAssetsEngine(t, func(w http.ResponseWriter, r *http.Request) {
		switch mode {
		case "ok":
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write(contracttest.Read(t, "asset_detail_response"))
		case "missing":
			w.Header().Set("Content-Type", "application/problem+json")
			w.WriteHeader(http.StatusNotFound)
			_, _ = w.Write([]byte(`{"status":404,"code":"NODE_NOT_FOUND"}`))
		case "old":
			http.NotFound(w, r)
		case "html":
			w.Header().Set("Content-Type", "text/html")
			_, _ = w.Write([]byte("<html></html>"))
		}
	})
	d, err := e.GetServerAssetDetail(detailNodeUUID)
	if err != nil || d.CameraModel != "EOS R5" {
		t.Fatalf("detail = %+v, err = %v", d, err)
	}
	check := func(m, want string) {
		t.Helper()
		mode = m
		_, err := e.GetServerAssetDetail(detailNodeUUID)
		if err == nil || !strings.Contains(err.Error(), want) {
			t.Errorf("%s: err = %v, want %q", m, err, want)
		}
	}
	check("missing", "INVALID_INPUT: asset not found")
	check("old", "SERVER_UNSUPPORTED")
	check("html", "SERVER_UNSUPPORTED")
	if _, err := e.GetServerAssetDetail("nope"); err == nil || !strings.Contains(err.Error(), "INVALID_INPUT") {
		t.Errorf("bad uuid: err = %v", err)
	}
}

func TestBindingGetServerAssetDetail_NotOpen(t *testing.T) {
	if s, err := BindingGetServerAssetDetail(detailNodeUUID); err == nil || s != "{}" {
		t.Errorf("s = %q, err = %v", s, err)
	}
}

func TestBindingGetServerAssetDetail_JSON(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write(contracttest.Read(t, "asset_detail_response"))
	}))
	defer srv.Close()
	if err := BindingOpen(filepath.Join(t.TempDir(), "engine.db"), srv.URL, "key", "test", "0.1.0", "127.0.0.1,localhost"); err != nil {
		t.Fatalf("BindingOpen: %v", err)
	}
	defer BindingClose()
	s, err := BindingGetServerAssetDetail(detailNodeUUID)
	if err != nil {
		t.Fatal(err)
	}
	var m map[string]any
	if err := json.Unmarshal([]byte(s), &m); err != nil {
		t.Fatal(err)
	}
	tags, _ := m["tags"].([]any)
	if m["cameraModel"] != "EOS R5" || len(tags) != 2 || tags[0] != "holiday" {
		t.Errorf("json = %s", s)
	}
}
