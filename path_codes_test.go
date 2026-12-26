package branchdam

import (
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/s3ntin3l8/branchdam-mobile/core/client"
)

// The shells parse "branchdam: <CODE>: <message>": the server's permanent
// path rejections must arrive there under their own codes.
func TestPathCodesReachTheFFIFormat(t *testing.T) {
	for code, status := range map[string]int{CodePathReserved: http.StatusBadRequest, CodePathConflict: http.StatusConflict} {
		t.Run(code, func(t *testing.T) {
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				_, _ = io.Copy(io.Discard, r.Body)
				w.Header().Set("Content-Type", "application/problem+json")
				w.WriteHeader(status)
				_, _ = io.WriteString(w, `{"status":0,"code":"`+code+`"}`)
			}))
			defer srv.Close()

			c := client.New(client.Config{BaseURL: srv.URL, APIKey: "k", AgentID: "pixel"})
			_, err := c.UploadStream(context.Background(), strings.NewReader("data"), 4, "a.jpg", client.UploadOptions{})
			got := errToError(err)
			if got == nil || !strings.HasPrefix(got.Error(), "branchdam: "+code+": ") {
				t.Fatalf("error = %v, want branchdam: %s: ...", got, code)
			}
		})
	}
}
