package client

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"testing"
)

const dlNode = "0b6f6c9e-1f0a-4c1e-8a57-3f1d2b9c7a10"

// rangeServer serves content with Range support and the X-Blake3-Hash header.
func rangeServer(t *testing.T, content []byte, hash string) *Client {
	t.Helper()
	return thumbClient(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/agent/assets/"+dlNode+"/content" {
			t.Errorf("unexpected path %s", r.URL.Path)
		}
		want := signRequest("secret-key", r.Method, r.URL.RequestURI(), r.Header.Get("X-Nonce"), r.Header.Get("X-Timestamp"), nil)
		if r.Header.Get("X-API-Key") != "secret-key" || r.Header.Get("X-Signature") != want {
			t.Errorf("request not signed like other agent GETs")
		}
		w.Header().Set("Content-Type", "application/octet-stream")
		w.Header().Set("X-Blake3-Hash", hash)
		if rg := r.Header.Get("Range"); rg != "" {
			var off int
			if _, err := fmt.Sscanf(rg, "bytes=%d-", &off); err != nil {
				t.Errorf("bad Range %q", rg)
			}
			if off >= len(content) {
				w.Header().Set("Content-Range", fmt.Sprintf("bytes */%d", len(content)))
				w.WriteHeader(http.StatusRequestedRangeNotSatisfiable)
				return
			}
			w.Header().Set("Content-Range", fmt.Sprintf("bytes %d-%d/%d", off, len(content)-1, len(content)))
			w.Header().Set("Content-Length", strconv.Itoa(len(content)-off))
			w.WriteHeader(http.StatusPartialContent)
			_, _ = w.Write(content[off:])
			return
		}
		w.Header().Set("Content-Length", strconv.Itoa(len(content)))
		_, _ = w.Write(content)
	})
}

type totalWriter struct {
	bytes.Buffer
	total int64
}

func (w *totalWriter) SetTotal(n int64) { w.total = n }

func TestDownloadContent_FullAndResume(t *testing.T) {
	content := bytes.Repeat([]byte("0123456789"), 100)
	c := rangeServer(t, content, "abc")

	var w totalWriter
	total, hash, err := c.DownloadContent(context.Background(), dlNode, 0, &w)
	if err != nil || total != 1000 || hash != "abc" || !bytes.Equal(w.Bytes(), content) || w.total != 1000 {
		t.Fatalf("full: total=%d hash=%q err=%v len=%d settotal=%d", total, hash, err, w.Len(), w.total)
	}

	var rest totalWriter
	total, hash, err = c.DownloadContent(context.Background(), dlNode, 400, &rest)
	if err != nil || total != 1000 || hash != "abc" || !bytes.Equal(rest.Bytes(), content[400:]) || rest.total != 1000 {
		t.Fatalf("resume: total=%d hash=%q err=%v len=%d", total, hash, err, rest.Len())
	}

	// Offset == total: 416 "bytes */N" means the caller already has it all.
	var none bytes.Buffer
	total, _, err = c.DownloadContent(context.Background(), dlNode, 1000, &none)
	if err != nil || total != 1000 || none.Len() != 0 {
		t.Fatalf("complete part: total=%d err=%v len=%d", total, err, none.Len())
	}
	// Offset past the end: restart.
	_, _, err = c.DownloadContent(context.Background(), dlNode, 2000, &none)
	if !errors.Is(err, ErrRestartDownload) || none.Len() != 0 {
		t.Fatalf("past end: err=%v len=%d", err, none.Len())
	}
}

func TestDownloadContent_RangeIgnoredRestarts(t *testing.T) {
	c := thumbClient(t, func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte("whole body"))
	})
	var buf bytes.Buffer
	_, _, err := c.DownloadContent(context.Background(), dlNode, 3, &buf)
	if !errors.Is(err, ErrRestartDownload) || buf.Len() != 0 {
		t.Fatalf("err=%v written=%d", err, buf.Len())
	}
}

func TestDownloadContent_StatusMapping(t *testing.T) {
	cases := []struct {
		name   string
		status int
		ctype  string
		body   string
		want   string
	}{
		{"404 envelope is not found", 404, "application/json", `{"error":"not found"}`, CodeNotFound},
		{"404 problem+json envelope is not found", 404, "application/problem+json", `{"status":404,"title":"Not Found","detail":"asset not found","code":"NOT_FOUND"}`, CodeNotFound},
		{"404 text is unsupported", 404, "text/plain; charset=utf-8", "404 page not found\n", CodeServerUnsupported},
		{"404 empty is unsupported", 404, "", "", CodeServerUnsupported},
		{"401", 401, "application/json", `{"error":"x"}`, CodeAuthFailed},
		{"403", 403, "application/json", `{"error":"x"}`, CodeAuthFailed},
		{"500", 500, "application/json", `{"error":"x"}`, CodeNetworkError},
		{"html 200", 200, "text/html; charset=utf-8", "<!doctype html><html></html>", CodeServerUnsupported},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			c := thumbClient(t, func(w http.ResponseWriter, r *http.Request) {
				if tc.ctype != "" {
					w.Header().Set("Content-Type", tc.ctype)
				}
				w.WriteHeader(tc.status)
				_, _ = w.Write([]byte(tc.body))
			})
			var buf bytes.Buffer
			_, _, err := c.DownloadContent(context.Background(), dlNode, 0, &buf)
			if codeOf(err) != tc.want {
				t.Fatalf("code = %q (%v), want %q", codeOf(err), err, tc.want)
			}
			if buf.Len() != 0 {
				t.Errorf("wrote %d bytes on an error", buf.Len())
			}
		})
	}
}

func TestDownloadContent_RejectsBadUUID(t *testing.T) {
	c := New(Config{BaseURL: "http://127.0.0.1:1", APIKey: "k", AgentID: "a"})
	for _, id := range []string{"", "../x", "abc", dlNode + "/../x"} {
		if _, _, err := c.DownloadContent(context.Background(), id, 0, &bytes.Buffer{}); codeOf(err) != CodeInvalidInput {
			t.Errorf("%q: err = %v", id, err)
		}
	}
}

func TestDownloadContent_RefusesRedirect(t *testing.T) {
	other := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		t.Errorf("redirect target reached with key %q", r.Header.Get("X-API-Key"))
	}))
	defer other.Close()
	c := thumbClient(t, func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, strings.Replace(other.URL, "127.0.0.1", "localhost", 1)+"/x", http.StatusFound)
	})
	var buf bytes.Buffer
	_, _, err := c.DownloadContent(context.Background(), dlNode, 0, &buf)
	if codeOf(err) != CodeNetworkError || buf.Len() != 0 {
		t.Fatalf("err=%v written=%d", err, buf.Len())
	}
}

func TestDownloadContent_Cancel(t *testing.T) {
	started := make(chan struct{})
	c := thumbClient(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Length", "1000000")
		_, _ = w.Write([]byte("partial"))
		w.(http.Flusher).Flush()
		close(started)
		<-r.Context().Done()
	})
	ctx, cancel := context.WithCancel(context.Background())
	go func() { <-started; cancel() }()
	var buf bytes.Buffer
	_, _, err := c.DownloadContent(ctx, dlNode, 0, &buf)
	if err == nil || ctx.Err() == nil {
		t.Fatalf("err = %v", err)
	}
}
