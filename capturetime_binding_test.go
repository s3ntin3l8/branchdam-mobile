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
	for _, z := range []struct {
		tz  string
		off int
	}{{"GMT+02:00", 2 * 3600}, {"UTC+0530", 5*3600 + 1800}, {"GMT-8", -8 * 3600}} {
		want := time.Date(2026, 8, 17, 15, 30, 45, 0, time.FixedZone("x", z.off)).Unix()
		if got := BindingCaptureTimeFromFilename("Screenshot_20260817-153045.png", z.tz); got != want {
			t.Errorf("%s: got %d, want %d", z.tz, got, want)
		}
	}
	for _, c := range []struct{ name, tz string }{
		{"IMG-20260817-WA0002.jpg", "GMT+25:00"},
		{"IMG-20260817-WA0002.jpg", "GMT+ab"},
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
