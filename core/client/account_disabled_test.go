package client

import (
	"context"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

const accountDisabledBody = `{"title":"Forbidden","status":403,"detail":"the account that paired this device is disabled","code":"ACCOUNT_DISABLED"}`

// TestAccountDisabled_EveryRequestPath: a problem+json 403 ACCOUNT_DISABLED
// keeps its code on every way the client talks to the server; a 403 without
// it stays what it was.
func TestAccountDisabled_EveryRequestPath(t *testing.T) {
	disabled := true
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = io.Copy(io.Discard, r.Body)
		w.Header().Set("Content-Type", "application/problem+json")
		w.WriteHeader(http.StatusForbidden)
		body := `{"code":"AUTH_FORBIDDEN"}`
		if disabled {
			body = accountDisabledBody
		}
		if r.Method != http.MethodHead {
			_, _ = io.WriteString(w, body)
		}
	}))
	t.Cleanup(srv.Close)
	c := newTusClient(srv.URL)
	ctx := context.Background()
	uploadURL := srv.URL + tusPath + "/u1"

	calls := map[string]func() error{
		"handshake": func() error { _, err := c.Handshake(ctx, ""); return err },
		"upload": func() error {
			_, err := c.UploadStream(ctx, strings.NewReader("data"), 4, "a.jpg", UploadOptions{})
			return err
		},
		"download": func() error {
			_, _, err := c.DownloadContent(ctx, "00000000-0000-0000-0000-000000000001", 0, io.Discard)
			return err
		},
		"thumbnail": func() error {
			_, err := c.FetchThumbnail(ctx, "00000000-0000-0000-0000-000000000001", io.Discard)
			return err
		},
		"tus create": func() error { _, err := c.TusCreate(ctx, 4, "a.jpg", UploadOptions{}); return err },
		"tus head":   func() error { _, err := c.TusOffset(ctx, uploadURL); return err },
		"tus patch": func() error {
			_, err := c.TusPatch(ctx, uploadURL, strings.NewReader("data"), 0, 4, UploadOptions{})
			return err
		},
	}
	for name, call := range calls {
		disabled = true
		err := call()
		var ce *ClientError
		if !errors.As(err, &ce) || ce.Code != CodeAccountDisabled || !IsAuthError(err) {
			t.Errorf("%s: err = %v, want ACCOUNT_DISABLED", name, err)
		}
		if errors.Is(err, ErrTusUploadRejected) {
			t.Errorf("%s: a disabled account must not reject the upload", name)
		}
		disabled = false
		err = call()
		if strings.HasPrefix(name, "tus ") {
			if !errors.Is(err, ErrTusUploadRejected) || IsAccountDisabledError(err) {
				t.Errorf("%s: plain 403 = %v, want ErrTusUploadRejected", name, err)
			}
		} else if !errors.As(err, &ce) || ce.Code != CodeAuthFailed {
			t.Errorf("%s: plain 403 = %v, want AUTH_FAILED", name, err)
		}
	}
}
