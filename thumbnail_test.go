package branchdam

import (
	"bytes"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"github.com/s3ntin3l8/branchdam-mobile/core/client"
)

const thumbNodeUUID = "0b6f6c9e-1f0a-4c1e-8a57-3f1d2b9c7a10"

func noPart(t *testing.T, dest string) {
	t.Helper()
	if _, err := os.Stat(dest + ".part"); !os.IsNotExist(err) {
		t.Errorf("part file left behind: %v", err)
	}
	matches, err := filepath.Glob(dest + ".*.part")
	if err != nil {
		t.Fatalf("glob part files: %v", err)
	}
	if len(matches) > 0 {
		t.Errorf("temp part files left behind: %v", matches)
	}
}

func TestFetchServerThumbnail(t *testing.T) {
	jpeg := []byte("\xff\xd8\xff\xe0thumb")
	mode := "ok"
	e := newListAssetsEngine(t, func(w http.ResponseWriter, r *http.Request) {
		switch mode {
		case "ok":
			w.Header().Set("Content-Type", "image/jpeg")
			_, _ = w.Write(jpeg)
		case "missing":
			http.NotFound(w, r)
		case "html":
			w.Header().Set("Content-Type", "text/html")
			_, _ = w.Write([]byte("<html></html>"))
		case "big":
			w.Header().Set("Content-Type", "image/jpeg")
			_, _ = w.Write(bytes.Repeat([]byte{1}, client.MaxThumbnailBytes+10))
		}
	})
	dest := filepath.Join(t.TempDir(), "t.jpg")

	for _, m := range []string{"missing", "html", "big"} {
		mode = m
		found, err := e.FetchServerThumbnail(thumbNodeUUID, dest)
		if found {
			t.Errorf("%s: found", m)
		}
		if (m == "missing") != (err == nil) {
			t.Errorf("%s: err = %v", m, err)
		}
		if _, statErr := os.Stat(dest); !os.IsNotExist(statErr) {
			t.Errorf("%s: dest exists", m)
		}
		noPart(t, dest)
	}

	mode = "ok"
	found, err := e.FetchServerThumbnail(thumbNodeUUID, dest)
	if err != nil || !found {
		t.Fatalf("found=%v err=%v", found, err)
	}
	got, _ := os.ReadFile(dest)
	if !bytes.Equal(got, jpeg) {
		t.Errorf("dest = %q", got)
	}
	noPart(t, dest)

	// A later failure leaves the earlier complete file untouched.
	mode = "big"
	if _, err := e.FetchServerThumbnail(thumbNodeUUID, dest); err == nil {
		t.Error("oversize: want error")
	}
	if got, _ := os.ReadFile(dest); !bytes.Equal(got, jpeg) {
		t.Error("failed fetch clobbered the existing file")
	}
	noPart(t, dest)

	if _, err := e.FetchServerThumbnail("nope", dest); err == nil {
		t.Error("bad uuid: want error")
	}
	noPart(t, dest)
}

func TestBindingFetchServerThumbnail_NotOpen(t *testing.T) {
	if _, err := BindingFetchServerThumbnail(thumbNodeUUID, filepath.Join(t.TempDir(), "x.jpg")); err == nil {
		t.Error("want error with no engine open")
	}
}

func TestBindingFetchServerThumbnail_Atomic(t *testing.T) {
	jpeg := []byte("\xff\xd8\xff\xe0thumb")
	big := false
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "image/jpeg")
		if big {
			_, _ = w.Write(bytes.Repeat([]byte{1}, client.MaxThumbnailBytes+10))
			return
		}
		_, _ = w.Write(jpeg)
	}))
	defer srv.Close()
	dir := t.TempDir()
	if err := BindingOpen(filepath.Join(dir, "engine.db"), srv.URL, "test", "test-agent", "test-1.0", "127.0.0.1"); err != nil {
		t.Fatalf("BindingOpen: %v", err)
	}
	defer func() { _ = BindingClose() }()
	dest := filepath.Join(dir, "t.jpg")

	found, err := BindingFetchServerThumbnail(thumbNodeUUID, dest)
	if err != nil || !found {
		t.Fatalf("found=%v err=%v", found, err)
	}
	if got, _ := os.ReadFile(dest); !bytes.Equal(got, jpeg) {
		t.Errorf("dest = %q", got)
	}
	noPart(t, dest)

	big = true
	if _, err := BindingFetchServerThumbnail(thumbNodeUUID, dest); err == nil {
		t.Error("oversize: want error")
	}
	if got, _ := os.ReadFile(dest); !bytes.Equal(got, jpeg) {
		t.Error("failed fetch clobbered the existing file")
	}
	noPart(t, dest)
}

func TestFetchServerThumbnail_ConcurrentSameDest(t *testing.T) {
	jpeg := append([]byte("\xff\xd8\xff\xe0"), bytes.Repeat([]byte("thumbdata"), 512)...)
	e := newListAssetsEngine(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "image/jpeg")
		half := len(jpeg) / 2
		_, _ = w.Write(jpeg[:half])
		if f, ok := w.(http.Flusher); ok {
			f.Flush()
		}
		time.Sleep(10 * time.Millisecond)
		_, _ = w.Write(jpeg[half:])
	})
	dest := filepath.Join(t.TempDir(), "shared.jpg")

	const workers = 16
	start := make(chan struct{})
	var wg sync.WaitGroup
	errs := make(chan error, workers)
	for range workers {
		wg.Add(1)
		go func() {
			defer wg.Done()
			<-start
			found, err := e.FetchServerThumbnail(thumbNodeUUID, dest)
			if err != nil {
				errs <- err
				return
			}
			if !found {
				errs <- errors.New("expected found=true")
			}
		}()
	}
	close(start)
	wg.Wait()
	close(errs)

	for err := range errs {
		t.Errorf("concurrent FetchServerThumbnail failed: %v", err)
	}
	got, err := os.ReadFile(dest)
	if err != nil {
		t.Fatalf("read dest: %v", err)
	}
	if !bytes.Equal(got, jpeg) {
		t.Errorf("dest bytes corrupted: len=%d, want %d", len(got), len(jpeg))
	}
	noPart(t, dest)
}

func TestFetchServerThumbnail_ValidatesUUIDBeforeTempFileAndIgnoresPartSymlink(t *testing.T) {
	jpeg := []byte("\xff\xd8\xff\xe0thumb")
	e := newListAssetsEngine(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "image/jpeg")
		_, _ = w.Write(jpeg)
	})

	// Invalid UUID must fail with INVALID_INPUT before attempting to create
	// a temp file in a nonexistent directory (which would be IO_ERROR).
	missingDirDest := filepath.Join(t.TempDir(), "no-such-dir", "t.jpg")
	_, err := e.FetchServerThumbnail("not-a-uuid", missingDirDest)
	var be *Error
	if !errors.As(err, &be) || be.Code != CodeInvalidInput {
		t.Fatalf("invalid UUID err = %v, want INVALID_INPUT", err)
	}

	// A pre-existing symlink at dest+".part" must not be followed or overwrite its target.
	dir := t.TempDir()
	sentinel := filepath.Join(dir, "sentinel.txt")
	if err := os.WriteFile(sentinel, []byte("untouched"), 0o600); err != nil {
		t.Fatal(err)
	}
	dest := filepath.Join(dir, "t.jpg")
	if err := os.Symlink(sentinel, dest+".part"); err != nil {
		t.Fatal(err)
	}

	found, err := e.FetchServerThumbnail(thumbNodeUUID, dest)
	if err != nil || !found {
		t.Fatalf("found=%v err=%v", found, err)
	}
	if got, _ := os.ReadFile(sentinel); string(got) != "untouched" {
		t.Errorf("pre-existing .part symlink target was modified: %q", got)
	}
	if got, _ := os.ReadFile(dest); !bytes.Equal(got, jpeg) {
		t.Errorf("dest = %q, want %q", got, jpeg)
	}
	matches, err := filepath.Glob(dest + ".*.part")
	if err != nil {
		t.Fatal(err)
	}
	if len(matches) > 0 {
		t.Errorf("temp part files left behind: %v", matches)
	}
}
