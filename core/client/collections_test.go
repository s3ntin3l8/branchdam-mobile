package client

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/s3ntin3l8/branchdam-mobile/core/contracttest"
)

func collectionsClient(t *testing.T, h http.HandlerFunc) *Client {
	t.Helper()
	srv := httptest.NewServer(h)
	t.Cleanup(srv.Close)
	return New(Config{BaseURL: srv.URL, APIKey: "k", AgentID: "pixel"})
}

func TestListCollectionsDecodesFixture(t *testing.T) {
	fixture := contracttest.Read(t, "collections_response")
	var path string
	c := collectionsClient(t, func(w http.ResponseWriter, r *http.Request) {
		path = r.URL.Path
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write(fixture)
	})
	got, err := c.ListCollections(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if path != "/api/v1/agent/collections" {
		t.Errorf("path = %q", path)
	}
	if len(got) != 2 {
		t.Fatalf("got %d collections, want 2", len(got))
	}
	l := got[1]
	if l.ID != 7 || l.Name != "Lisbon trip" || !l.Shared || !l.HasOtherFilters || !l.QueryValid ||
		l.CapturedFrom != "2026-08-10T00:00:00+02:00" || l.CapturedTo != "2026-08-25T00:00:00+02:00" {
		t.Errorf("collection = %+v", l)
	}
}

func TestListCollectionsEmptyIsNonNil(t *testing.T) {
	c := collectionsClient(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"items":null}`))
	})
	got, err := c.ListCollections(context.Background())
	if err != nil || got == nil || len(got) != 0 {
		t.Fatalf("got %v, %v; want empty non-nil slice", got, err)
	}
}

func TestListCollectionsErrorMapping(t *testing.T) {
	html := "<!doctype html><html><body>app</body></html>"
	cases := map[string]struct {
		handler http.HandlerFunc
		code    string
	}{
		"404": {func(w http.ResponseWriter, r *http.Request) { http.NotFound(w, r) }, CodeServerUnsupported},
		"html 200": {func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "text/html; charset=utf-8")
			_, _ = w.Write([]byte(html))
		}, CodeServerUnsupported},
		"json type, html body": {func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(html))
		}, CodeServerUnsupported},
		"401": {func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(http.StatusUnauthorized) }, CodeAuthFailed},
		"403": {func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(http.StatusForbidden) }, CodeAuthFailed},
	}
	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			c := collectionsClient(t, tc.handler)
			_, err := c.ListCollections(context.Background())
			var ce *ClientError
			if !errors.As(err, &ce) || ce.Code != tc.code {
				t.Fatalf("err = %v, want code %s", err, tc.code)
			}
			if strings.Contains(err.Error(), "unmarshal response failed") {
				t.Errorf("error text %q leaks the unmarshal failure", err.Error())
			}
		})
	}
}
