package client

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestServerCodeRetryClass(t *testing.T) {
	tests := []struct {
		code   string
		status int
		want   RetryClass
	}{
		{"ERR_TUS_UNAVAILABLE", 503, RetryTransient},
		{"ERR_UNAUTHORIZED", 401, RetryTransient},
		{"ERR_FORBIDDEN", 403, RetryPermanent},
		{"ERR_INVALID_METADATA", 400, RetryPermanent},
		{"ERR_INVALID_FILENAME", 400, RetryPermanent},
		{"ERR_INVALID_CAMERA_MODEL", 400, RetryPermanent},
		{"ERR_INVALID_PATH", 400, RetryPermanent},
		{"ERR_INVALID_STORAGE_LOCATION", 400, RetryPermanent},
		{"ERR_CHECKSUM_MISMATCH", 400, RetryTransient},
		{"ERR_READ_ONLY_TARGET", 403, RetryPermanent},
		{"ERR_STORAGE_NOT_CONFIGURED", 503, RetryTransient},
		{"ERR_UPLOAD_SIZE_EXCEEDED", 413, RetryPermanent},
		{"ERR_INTERNAL_SERVER_ERROR", 500, RetryTransient},
		{"ERR_UPLOAD_COMPLETE", 409, RetryTransient},
		{"ERR_TOO_MANY_UPLOADS", 429, RetryTransient},
		{"ERR_SKIPPED_FILE", 422, RetryPermanent},
		{"ERR_MAX_SIZE_EXCEEDED", 413, RetryPermanent},
		{"EVENT_UUID_CONFLICT", 409, RetryPermanent},
		{"ERR_FROM_THE_FUTURE", 400, RetryUnknown},
	}
	for _, tc := range tests {
		t.Run(tc.code, func(t *testing.T) {
			err := tusStatusError(http.MethodPatch, tc.status, []byte(tc.code+": some detail"))
			var ce *ClientError
			if !errors.As(err, &ce) || ce.ServerCode != tc.code {
				t.Fatalf("ServerCode = %v, want %s", err, tc.code)
			}
			if got := ClassifyServerCode(ce.ServerCode); got != tc.want {
				t.Errorf("class = %d, want %d", got, tc.want)
			}
			if got := IsPermanentError(err); got != (tc.want == RetryPermanent) {
				t.Errorf("IsPermanentError = %v", got)
			}
		})
	}
}

func TestParseServerCode(t *testing.T) {
	long := `{"detail":"` + strings.Repeat("x", 2*MaxErrorBodyBytes) + `","code":"VALIDATION_FAILED"}`
	for body, want := range map[string]string{
		`{"code":"EVENT_UUID_CONFLICT","status":409}`: "EVENT_UUID_CONFLICT",
		"ERR_INVALID_PATH: invalid path\n":            "ERR_INVALID_PATH",
		long:                                          "VALIDATION_FAILED",
		"<html>error: bad gateway":                    "",
		"upload rejected: no code here":               "",
		"":                                            "",
	} {
		if got := parseServerCode([]byte(body)); got != want {
			t.Errorf("parseServerCode(%.60q) = %q, want %q", body, got, want)
		}
	}
}

// A 403 READ_ONLY_TARGET on /upload is about the target, not the key.
func TestUploadReadOnlyTargetIsNotAnAuthFailure(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusForbidden)
		_, _ = w.Write([]byte(`{"code":"READ_ONLY_TARGET"}`))
	}))
	defer srv.Close()

	c := New(Config{BaseURL: srv.URL, APIKey: "k", AgentID: "pixel"})
	_, err := c.UploadStream(context.Background(), strings.NewReader("x"), 1, "a.jpg", UploadOptions{})
	if IsAuthError(err) || !IsPermanentError(err) {
		t.Fatalf("err = %v: want a permanent, non-auth error", err)
	}
}
