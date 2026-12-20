package engine

import (
	"reflect"
	"testing"
)

func TestRawsWithJPEG(t *testing.T) {
	items := []PairItem{
		{"a-jpg", "/DCIM/Camera", "PXL_20240101_120000123.RAW-01.MP.COVER.jpg"},
		{"a-raw", "/DCIM/Camera", "PXL_20240101_120000123.RAW-02.ORIGINAL.dng"},
		{"b-raw", "/DCIM/Camera", "IMG_1234.DNG"},
		{"b-jpg", "/DCIM/Camera", "img_1234.JPG"},
		{"c-raw", "/DCIM/Camera", "IMG_5000.dng"}, // unpaired
		{"d-raw", "/DCIM/Other", "IMG_1234.dng"},  // same name, other folder
		{"e-raw", "/DCIM/Camera", "IMG_7.dng"},
		{"e-png", "/DCIM/Camera", "IMG_7.png"}, // not a JPEG
		{"f-raw", "/DCIM/Camera", "PXL_20240101_999.RAW-02.ORIGINAL.dng"},
		{"f-jpg", "/DCIM/Camera", "PXL_20240101_999.jpeg"},
	}
	got := RawsWithJPEG(items)
	want := []string{"a-raw", "b-raw", "f-raw"}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("got %v, want %v", got, want)
	}
}

func TestRawsWithJPEGNeverPicksUnpairedOrNothing(t *testing.T) {
	if got := RawsWithJPEG(nil); len(got) != 0 {
		t.Fatalf("got %v", got)
	}
	got := RawsWithJPEG([]PairItem{{"r", "/f", "A.dng"}, {"j", "/f", "B.jpg"}, {"x", "/f", ""}})
	if len(got) != 0 {
		t.Fatalf("unpaired RAW picked: %v", got)
	}
}
