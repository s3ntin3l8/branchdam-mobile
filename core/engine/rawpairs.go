package engine

import (
	"path"
	"regexp"
	"strings"
)

// PairItem is one photo on the phone, as the shells list it: an opaque ID
// (the local ID), the folder it lives in, and its file name.
type PairItem struct {
	ID     string `json:"id"`
	Folder string `json:"folder"`
	Name   string `json:"name"`
}

// pixelRawMarker matches the ".RAW-01" part of a Pixel RAW+JPEG pair's names
// (PXL_x.RAW-01.MP.COVER.jpg with PXL_x.RAW-02.ORIGINAL.dng).
var pixelRawMarker = regexp.MustCompile(`(?i)\.RAW-\d+(\.|$)`)

// pairKey is the base name two files of one RAW+JPEG pair share: the file
// name without its extension and, for the Pixel pattern, without everything
// from ".RAW-NN" on. Case is ignored.
func pairKey(name string) string {
	stem := strings.TrimSuffix(name, path.Ext(name))
	if loc := pixelRawMarker.FindStringIndex(stem + "."); loc != nil {
		stem = stem[:loc[0]]
	}
	return strings.ToLower(stem)
}

func isRawName(name string) bool { return strings.EqualFold(path.Ext(name), ".dng") }

func isJPEGName(name string) bool {
	ext := strings.ToLower(path.Ext(name))
	return ext == ".jpg" || ext == ".jpeg"
}

// RawsWithJPEG returns the IDs of the RAW (.dng) items that have a JPEG with
// the same base name in the same folder, in input order. Pairs are matched
// only within one folder, and a RAW without such a JPEG is never returned.
func RawsWithJPEG(items []PairItem) []string {
	type slot struct{ folder, key string }
	jpegs := make(map[slot]bool)
	for _, it := range items {
		if isJPEGName(it.Name) {
			if key := pairKey(it.Name); key != "" {
				jpegs[slot{it.Folder, key}] = true
			}
		}
	}
	out := []string{}
	for _, it := range items {
		if !isRawName(it.Name) {
			continue
		}
		if key := pairKey(it.Name); key != "" && jpegs[slot{it.Folder, key}] {
			out = append(out, it.ID)
		}
	}
	return out
}
