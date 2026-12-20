package capturetime

import (
	"testing"
	"time"
)

func berlin(t *testing.T) *time.Location {
	t.Helper()
	loc, err := time.LoadLocation("Europe/Berlin")
	if err != nil {
		t.Fatal(err)
	}
	return loc
}

func TestFromFilenameParsesKnownNames(t *testing.T) {
	loc := berlin(t)
	at := func(y int, mo time.Month, d, h, mi, s int) int64 {
		return time.Date(y, mo, d, h, mi, s, 0, loc).Unix()
	}
	cases := map[string]int64{
		"IMG-20260817-WA0002.jpg":                                   at(2026, 8, 17, 12, 0, 0),
		"VID-20260817-WA0001.mp4":                                   at(2026, 8, 17, 12, 0, 0),
		"IMG-20260817-WA0002":                                       at(2026, 8, 17, 12, 0, 0),
		"Screenshot_20260817-153045.png":                            at(2026, 8, 17, 15, 30, 45),
		"Screenshot_20260817-153045_Chrome.png":                     at(2026, 8, 17, 15, 30, 45),
		"Screenshot_2026-08-17-15-30-45.png":                        at(2026, 8, 17, 15, 30, 45),
		"Screenshot_2026-08-17-15-30-45-123_com.android.chrome.jpg": at(2026, 8, 17, 15, 30, 45),
	}
	for name, want := range cases {
		got, ok := FromFilename(name, loc)
		if !ok || got != want {
			t.Errorf("%q = (%d, %v), want (%d, true)", name, got, ok, want)
		}
	}
}

func TestFromFilenameRejectsNamesWithoutUsableDate(t *testing.T) {
	loc := berlin(t)
	names := []string{
		"",
		"IMG_20260817_153045.jpg", // camera-style: not a supported shape
		"PXL_20260817_153045123.jpg",
		"IMG-20260817.jpg",        // no WA suffix
		"IMG-20260817-WA.jpg",     // no sequence number
		"IMG-20261317-WA0002.jpg", // month 13
		"IMG-20260230-WA0002.jpg", // Feb 30
		"VID-00000000-WA0001.mp4",
		"Screenshot_20260817-256099.png", // time out of range
		"Screenshot_2026-08-17.png",
		"xIMG-20260817-WA0002.jpg",
		"IMG-20260817-WA0002.jpg.bak.zip/evil",
		"photo.jpg",
	}
	for _, name := range names {
		if got, ok := FromFilename(name, loc); ok {
			t.Errorf("%q = (%d, true), want no date", name, got)
		}
	}
}

func TestFromFilenameUsesTheGivenZone(t *testing.T) {
	utc, _ := FromFilename("IMG-20260817-WA0002.jpg", time.UTC)
	ber, _ := FromFilename("IMG-20260817-WA0002.jpg", berlin(t))
	if utc-ber != 2*3600 { // Berlin is UTC+2 in August
		t.Errorf("zone offset = %d s, want 7200", utc-ber)
	}
}
