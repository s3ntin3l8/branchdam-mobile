package client

import (
	"bytes"
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

const thumbNode = "0b6f6c9e-1f0a-4c1e-8a57-3f1d2b9c7a10"

func thumbClient(t *testing.T, h http.HandlerFunc) *Client {
	t.Helper()
	srv := httptest.NewServer(h)
	t.Cleanup(srv.Close)
	return New(Config{BaseURL: srv.URL, APIKey: "secret-key", AgentID: "agent"})
}

func codeOf(err error) string {
	var ce *ClientError
	if errors.As(err, &ce) {
		return ce.Code
	}
	return ""
}

func TestFetchThumbnail_WritesBytesSigned(t *testing.T) {
	jpeg := []byte("\xff\xd8\xff\xe0jpegbytes")
	c := thumbClient(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet || r.URL.Path != "/api/v1/agent/assets/"+thumbNode+"/thumbnail" {
			t.Errorf("unexpected request %s %s", r.Method, r.URL.Path)
		}
		want := signRequest("secret-key", r.Method, r.URL.RequestURI(), r.Header.Get("X-Nonce"), r.Header.Get("X-Timestamp"), nil)
		if r.Header.Get("X-API-Key") != "secret-key" || r.Header.Get("X-Signature") != want {
			t.Errorf("request not signed like other agent GETs")
		}
		w.Header().Set("Content-Type", "image/jpeg")
		_, _ = w.Write(jpeg)
	})
	var buf bytes.Buffer
	found, err := c.FetchThumbnail(context.Background(), thumbNode, &buf)
	if err != nil || !found {
		t.Fatalf("found=%v err=%v", found, err)
	}
	if !bytes.Equal(buf.Bytes(), jpeg) {
		t.Errorf("body = %q", buf.Bytes())
	}
}

func TestFetchThumbnail_Statuses(t *testing.T) {
	cases := []struct {
		name      string
		status    int
		ctype     string
		wantFound bool
		wantCode  string
	}{
		{"404", 404, "text/plain", false, ""},
		{"401", 401, "text/plain", false, CodeAuthFailed},
		{"403", 403, "text/plain", false, CodeAuthFailed},
		{"500", 500, "text/plain", false, CodeNetworkError},
		{"html 200", 200, "text/html; charset=utf-8", false, CodeServerUnsupported},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			c := thumbClient(t, func(w http.ResponseWriter, r *http.Request) {
				w.Header().Set("Content-Type", tc.ctype)
				w.WriteHeader(tc.status)
				_, _ = w.Write([]byte("<html>spa</html>"))
			})
			var buf bytes.Buffer
			found, err := c.FetchThumbnail(context.Background(), thumbNode, &buf)
			if found != tc.wantFound || codeOf(err) != tc.wantCode {
				t.Errorf("found=%v code=%q err=%v", found, codeOf(err), err)
			}
			if buf.Len() != 0 {
				t.Errorf("wrote %d bytes for a non-image answer", buf.Len())
			}
		})
	}
}

func TestFetchThumbnail_OverCap(t *testing.T) {
	c := thumbClient(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "image/jpeg")
		_, _ = w.Write(bytes.Repeat([]byte{1}, MaxThumbnailBytes+10))
	})
	var buf bytes.Buffer
	found, err := c.FetchThumbnail(context.Background(), thumbNode, &buf)
	if found || codeOf(err) != CodeResponseTooLarge {
		t.Fatalf("found=%v err=%v", found, err)
	}
	if buf.Len() > MaxThumbnailBytes+1 {
		t.Errorf("wrote %d bytes, beyond the cap", buf.Len())
	}
}

func TestFetchThumbnail_InvalidUUID(t *testing.T) {
	c := thumbClient(t, func(w http.ResponseWriter, r *http.Request) {
		t.Error("request must not be sent")
	})
	for _, id := range []string{"", "n-1", "../x", thumbNode + "/..", strings.ToUpper(thumbNode) + "?a=b"} {
		_, err := c.FetchThumbnail(context.Background(), id, &bytes.Buffer{})
		if codeOf(err) != CodeInvalidInput {
			t.Errorf("%q: err=%v", id, err)
		}
	}
}
