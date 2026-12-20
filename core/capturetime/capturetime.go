// Package capturetime parses a fallback capture time out of a media filename.
//
// It is pure (no I/O, no engine state) so the Android and iOS shells share one
// parser through the gomobile binding and agree on the same date.
package capturetime

import (
	"regexp"
	"strconv"
	"time"
	_ "time/tzdata" // zone lookup must not depend on the device's tz database
)

var (
	// IMG-20260817-WA0002.jpg, VID-20260817-WA0001.mp4 (date only -> 12:00 local).
	whatsapp = regexp.MustCompile(`^(?:IMG|VID)-(\d{4})(\d{2})(\d{2})-WA\d+(?:\.[A-Za-z0-9]+)?$`)

	// Screenshot_20260817-153045.png, Screenshot_20260817-153045_Chrome.png
	screenshotCompact = regexp.MustCompile(`^Screenshot_(\d{4})(\d{2})(\d{2})-(\d{2})(\d{2})(\d{2})(?:[_.].*)?$`)

	// Screenshot_2026-08-17-15-30-45.png, Screenshot_2026-08-17-15-30-45-123_com.app.png
	screenshotDashed = regexp.MustCompile(`^Screenshot_(\d{4})-(\d{2})-(\d{2})-(\d{2})-(\d{2})-(\d{2})(?:-\d+)?(?:[_.].*)?$`)
)

// FromFilename returns the unix seconds encoded in name, interpreted in loc,
// and whether the name carries a valid date. Impossible dates (month 13,
// Feb 30, hour 25) report false rather than rolling over.
func FromFilename(name string, loc *time.Location) (int64, bool) {
	if m := whatsapp.FindStringSubmatch(name); m != nil {
		return toUnix(loc, m[1], m[2], m[3], "12", "00", "00")
	}
	m := screenshotCompact.FindStringSubmatch(name)
	if m == nil {
		m = screenshotDashed.FindStringSubmatch(name)
	}
	if m == nil {
		return 0, false
	}
	return toUnix(loc, m[1], m[2], m[3], m[4], m[5], m[6])
}

func toUnix(loc *time.Location, y, mo, d, h, mi, s string) (int64, bool) {
	vals := [6]int{}
	for i, v := range []string{y, mo, d, h, mi, s} {
		n, err := strconv.Atoi(v)
		if err != nil {
			return 0, false
		}
		vals[i] = n
	}
	t := time.Date(vals[0], time.Month(vals[1]), vals[2], vals[3], vals[4], vals[5], 0, loc)
	// time.Date normalises overflow; reject anything that did not round-trip.
	if t.Year() != vals[0] || int(t.Month()) != vals[1] || t.Day() != vals[2] ||
		t.Hour() != vals[3] || t.Minute() != vals[4] || t.Second() != vals[5] {
		return 0, false
	}
	return t.Unix(), true
}
