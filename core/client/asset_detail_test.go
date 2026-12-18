package client

import (
	"context"
	"errors"
	"net/http"
	"slices"
	"testing"

	"github.com/s3ntin3l8/branchdam-mobile/core/contracttest"
)

const detailNode = "11111111-1111-4111-8111-111111111111"

func TestGetAssetDetail_DecodesFixture(t *testing.T) {
	c := thumbClient(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet || r.URL.Path != "/api/v1/agent/assets/"+detailNode {
			t.Errorf("unexpected request %s %s", r.Method, r.URL.Path)
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write(contracttest.Read(t, "asset_detail_response"))
	})
	d, err := c.GetAssetDetail(context.Background(), detailNode)
	if err != nil {
		t.Fatal(err)
	}
	if d.NodeUUID != detailNode || d.CameraMake != "Canon" || d.CameraModel != "EOS R5" ||
		d.LensModel != "RF24-70mm F2.8 L IS USM" || d.Width != 1920 || d.Height != 1080 ||
		d.DurationMs != 12500 || d.ThumbState != "READY" ||
		d.CapturedAt != "2025-10-09T08:06:40+02:00" || d.CaptureTimeSource != "exif_local" ||
		!slices.Equal(d.Tags, []string{"holiday", "sunset"}) || d.Tier != "TIER3_MASTER_ARCHIVE" {
		t.Errorf("decoded = %+v", d)
	}
}

func TestGetAssetDetail_ErrorMapping(t *testing.T) {
	cases := []struct {
		name     string
		status   int
		ctype    string
		body     string
		notFound bool
		code     string
	}{
		{"json 404 is not found", 404, "application/problem+json", `{"status":404,"code":"NODE_NOT_FOUND"}`, true, ""},
		{"text 404 is unsupported", 404, "text/plain", "404 page not found\n", false, CodeServerUnsupported},
		{"html 404 is unsupported", 404, "text/html", "<html></html>", false, CodeServerUnsupported},
		{"html 200 is unsupported", 200, "text/html", "<!doctype html><html></html>", false, CodeServerUnsupported},
		{"401 is auth", 401, "application/json", `{"code":"UNAUTHORIZED"}`, false, CodeAuthFailed},
		{"500 is network", 500, "text/plain", "boom", false, CodeNetworkError},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			c := thumbClient(t, func(w http.ResponseWriter, r *http.Request) {
				w.Header().Set("Content-Type", tc.ctype)
				w.WriteHeader(tc.status)
				_, _ = w.Write([]byte(tc.body))
			})
			d, err := c.GetAssetDetail(context.Background(), detailNode)
			if d != nil {
				t.Errorf("detail = %+v, want nil", d)
			}
			if got := errors.Is(err, ErrAssetNotFound); got != tc.notFound {
				t.Errorf("not found = %v, err = %v", got, err)
			}
			if codeOf(err) != tc.code {
				t.Errorf("code = %q, want %q (err %v)", codeOf(err), tc.code, err)
			}
		})
	}
}

func TestGetAssetDetail_RejectsBadUUID(t *testing.T) {
	c := thumbClient(t, func(http.ResponseWriter, *http.Request) { t.Error("request sent for a bad UUID") })
	_, err := c.GetAssetDetail(context.Background(), "../etc")
	if codeOf(err) != CodeInvalidInput {
		t.Errorf("err = %v", err)
	}
}
