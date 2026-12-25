package client

import (
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

// The server's permanent path rejections keep their own code on both the
// JSON and the upload routes, and are not retryable.
func TestPathCodesPassThrough(t *testing.T) {
	for code, status := range map[string]int{CodePathReserved: http.StatusBadRequest, CodePathConflict: http.StatusConflict} {
		t.Run(code, func(t *testing.T) {
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				_, _ = io.Copy(io.Discard, r.Body)
				w.Header().Set("Content-Type", "application/problem+json")
				w.WriteHeader(status)
				// A long detail: the code must be read from the whole body.
				_, _ = io.WriteString(w, `{"detail":"`+strings.Repeat("x", 2*MaxErrorBodyBytes)+`","code":"`+code+`"}`)
			}))
			defer srv.Close()
			c := New(Config{BaseURL: srv.URL, APIKey: "k", AgentID: "pixel"})

			_, jsonErr := c.CheckContent(context.Background(), "", "h")
			_, uploadErr := c.UploadStream(context.Background(), strings.NewReader("data"), 4, "a.jpg", UploadOptions{})
			for route, err := range map[string]error{"json": jsonErr, "upload": uploadErr} {
				if err == nil || !strings.HasPrefix(err.Error(), "branchdam client: "+code+": ") {
					t.Errorf("%s error = %v, want code %s", route, err, code)
				}
				if !IsPermanentError(err) {
					t.Errorf("%s error %v is not permanent", route, err)
				}
			}
			if IsRetryableStatus(status) {
				t.Errorf("status %d is retryable", status)
			}
		})
	}
}
