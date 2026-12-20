package branchdam

import (
	"testing"
	"time"
)

func TestBindingCaptureTimeFromFilename(t *testing.T) {
	loc, err := time.LoadLocation("Europe/Berlin")
	if err != nil {
		t.Fatal(err)
	}
	want := time.Date(2026, 8, 17, 15, 30, 45, 0, loc).Unix()
	if got := BindingCaptureTimeFromFilename("Screenshot_20260817-153045.png", "Europe/Berlin"); got != want {
		t.Errorf("got %d, want %d", got, want)
	}
	for _, c := range []struct{ name, tz string }{
		{"photo.jpg", "Europe/Berlin"},
		{"IMG-20260230-WA0002.jpg", "Europe/Berlin"},
		{"IMG-20260817-WA0002.jpg", "Not/AZone"},
		{"IMG-20260817-WA0002.jpg", ""},
	} {
		if got := BindingCaptureTimeFromFilename(c.name, c.tz); got != 0 {
			t.Errorf("%q in %q = %d, want 0", c.name, c.tz, got)
		}
	}
}
