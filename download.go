package branchdam

import (
	"context"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"os"
	"regexp"
	"strings"
	"sync"
	"sync/atomic"

	"github.com/s3ntin3l8/branchdam-mobile/core/client"
	"github.com/s3ntin3l8/branchdam-mobile/core/hasher"
	"github.com/s3ntin3l8/branchdam-mobile/core/queue"
)

// CodeNotFound: the server has no such asset (a 404 with its JSON error
// envelope on the content route).
const CodeNotFound = client.CodeNotFound

var blake3HexPattern = regexp.MustCompile(`^[0-9a-fA-F]{64}$`)

// nodeUUIDPattern mirrors the client's check so bad input is rejected before
// the download slot is claimed or any file is touched.
var nodeUUIDPattern = regexp.MustCompile(`^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$`)

// serverDownload is the one in-flight download. It is process-wide, not
// per-engine, so BindingCancelServerDownload and
// BindingGetServerDownloadProgress never take the binding lock: a
// BindingClose waiting for the write lock would otherwise block them behind
// the very download they are meant to stop.
var serverDownload struct {
	mu       sync.Mutex
	running  bool
	nodeUUID string
	cancel   context.CancelFunc
	bytes    atomic.Int64
	total    atomic.Int64
}

// beginServerDownload claims the single download slot.
func beginServerDownload(nodeUUID string) (context.Context, func(), *Error) {
	serverDownload.mu.Lock()
	defer serverDownload.mu.Unlock()
	if serverDownload.running {
		return nil, nil, newError(CodeInvalidInput, "download already running")
	}
	ctx, cancel := context.WithCancel(context.Background())
	serverDownload.running = true
	serverDownload.nodeUUID = nodeUUID
	serverDownload.cancel = cancel
	serverDownload.bytes.Store(0)
	serverDownload.total.Store(0)
	return ctx, func() {
		serverDownload.mu.Lock()
		serverDownload.running = false
		serverDownload.nodeUUID = ""
		serverDownload.cancel = nil
		serverDownload.mu.Unlock()
		cancel()
	}, nil
}

// CancelServerDownload aborts the download in flight, if any: that call
// returns CONTEXT_CANCELED and keeps its ".part" file for a later resume.
func CancelServerDownload() {
	serverDownload.mu.Lock()
	cancel := serverDownload.cancel
	serverDownload.mu.Unlock()
	if cancel != nil {
		cancel()
	}
}

// ServerDownloadProgress is the JSON {"nodeUuid":"…","bytes":n,"total":m} of
// the download in flight, or {} when none runs. bytes counts the resumed part
// too; total is 0 until the response headers arrive.
func ServerDownloadProgress() string {
	serverDownload.mu.Lock()
	running, node := serverDownload.running, serverDownload.nodeUUID
	serverDownload.mu.Unlock()
	if !running {
		return "{}"
	}
	b, err := json.Marshal(struct {
		NodeUUID string `json:"nodeUuid"`
		Bytes    int64  `json:"bytes"`
		Total    int64  `json:"total"`
	}{node, serverDownload.bytes.Load(), serverDownload.total.Load()})
	if err != nil {
		return "{}"
	}
	return string(b)
}

// downloadSink is the writer DownloadContent fills: it hashes and writes each
// byte, counts progress and remembers a write failure so it reads as
// IO_ERROR rather than a network problem.
type downloadSink struct {
	f        *os.File
	h        io.Writer
	writeErr error
}

func (s *downloadSink) Write(p []byte) (int, error) {
	n, err := s.f.Write(p)
	if n > 0 {
		_, _ = s.h.Write(p[:n])
		serverDownload.bytes.Add(int64(n))
	}
	if err != nil {
		s.writeErr = err
	}
	return n, err
}

func (s *downloadSink) SetTotal(total int64) { serverDownload.total.Store(total) }

// DownloadServerAsset downloads the master of nodeUUID to destPath. The bytes
// go to destPath+".part"; an existing part file is resumed, after its bytes
// are hashed again (never trusted). The BLAKE3-256 of the whole file must
// equal expectedBlake3 and the server's X-Blake3-Hash header, compared
// case-insensitively; on a mismatch the part file is deleted and the error is
// HASH_MISMATCH. On success the part is renamed to destPath. There is no
// timeout; CancelServerDownload ends it with CONTEXT_CANCELED and keeps the
// part. Only one download runs at a time (INVALID_INPUT otherwise). Errors:
// AUTH_FAILED, NOT_FOUND (the part is removed), SERVER_UNSUPPORTED,
// INVALID_INPUT, IO_ERROR, NETWORK_ERROR (the part is kept).
func (e *Engine) DownloadServerAsset(nodeUUID, expectedBlake3, destPath string) error {
	if err := e.requireOpen(); err != nil {
		return err
	}
	if destPath == "" {
		return newError(CodeInvalidInput, "download server asset: empty destination path")
	}
	if !blake3HexPattern.MatchString(expectedBlake3) {
		return newError(CodeInvalidInput, "download server asset: expected hash is not 64 hex characters")
	}
	if !nodeUUIDPattern.MatchString(nodeUUID) {
		return newError(CodeInvalidInput, "download server asset: node uuid is not a UUID")
	}
	ctx, done, berr := beginServerDownload(nodeUUID)
	if berr != nil {
		return berr
	}
	defer done()

	part := destPath + ".part"
	if fi, err := os.Lstat(part); err == nil && !fi.Mode().IsRegular() {
		return newError(CodeInvalidInput, "download server asset: part path is not a regular file")
	}
	f, err := os.OpenFile(part, os.O_RDWR|os.O_CREATE, 0o600)
	if err != nil {
		return newError(CodeIOError, "download server asset: open part file: %v", err)
	}
	closed := false
	defer func() {
		if !closed {
			_ = f.Close()
		}
	}()
	if fi, err := f.Stat(); err != nil || !fi.Mode().IsRegular() {
		return newError(CodeInvalidInput, "download server asset: part path is not a regular file")
	}

	h := hasher.NewFullHasher()
	// Re-hash what is on disk: the resumed bytes count toward the check.
	offset, err := io.Copy(h, f)
	if err != nil {
		return newError(CodeIOError, "download server asset: read part file: %v", err)
	}
	serverDownload.bytes.Store(offset)

	sink := &downloadSink{f: f, h: h}
	var serverHash string
	for restarted := false; ; {
		_, serverHash, err = e.client.DownloadContent(ctx, nodeUUID, offset, sink)
		if err == nil {
			break
		}
		if errors.Is(err, client.ErrRestartDownload) && !restarted {
			// The part cannot be continued (range ignored, or longer than
			// the content): start again from zero.
			restarted = true
			if _, terr := f.Seek(0, io.SeekStart); terr != nil {
				return newError(CodeIOError, "download server asset: reset part file: %v", terr)
			}
			if terr := f.Truncate(0); terr != nil {
				return newError(CodeIOError, "download server asset: reset part file: %v", terr)
			}
			h.Reset()
			offset = 0
			serverDownload.bytes.Store(0)
			continue
		}
		switch {
		case ctx.Err() != nil:
			return newError(CodeContextCanceled, "server download cancelled")
		case sink.writeErr != nil:
			return newError(CodeIOError, "download server asset: write part file: %v", sink.writeErr)
		}
		var ce *client.ClientError
		if errors.As(err, &ce) && ce.Code == client.CodeNotFound {
			_ = f.Close()
			closed = true
			_ = os.Remove(part)
		}
		return errToError(err)
	}
	if ctx.Err() != nil {
		return newError(CodeContextCanceled, "server download cancelled")
	}

	got := hex.EncodeToString(h.Sum(nil))
	if !strings.EqualFold(got, expectedBlake3) || (serverHash != "" && !strings.EqualFold(serverHash, expectedBlake3)) {
		_ = f.Close()
		closed = true
		_ = os.Remove(part)
		return newError(CodeHashMismatch, "download server asset: content does not match the expected BLAKE3")
	}
	if err := f.Sync(); err != nil {
		return newError(CodeIOError, "download server asset: sync: %v", err)
	}
	closed = true
	if err := f.Close(); err != nil {
		return newError(CodeIOError, "download server asset: close: %v", err)
	}
	if err := os.Rename(part, destPath); err != nil {
		return newError(CodeIOError, "download server asset: rename: %v", err)
	}
	return nil
}

// RecordDownloadedMedia records a copy saved from the server as backed up:
// see queue.RecordDownloadedMedia. blake3Hash must be 64 hex characters (it is
// stored lowercase), localID and nodeUUID non-empty, the baseline not negative.
// It queues no upload and no event, and never marks the item offloaded.
func (e *Engine) RecordDownloadedMedia(localID, nodeUUID, blake3Hash string, sizeBytes, modifiedUnix int64) error {
	if err := e.requireOpen(); err != nil {
		return err
	}
	switch {
	case localID == "":
		return newError(CodeInvalidInput, "LocalID is required")
	case nodeUUID == "":
		return newError(CodeInvalidInput, "NodeUUID is required")
	case !blake3HexPattern.MatchString(blake3Hash):
		return newError(CodeInvalidInput, "Blake3Hash must be 64 hex characters")
	case sizeBytes < 0 || modifiedUnix < 0:
		return newError(CodeInvalidInput, "baseline must not be negative")
	}
	err := e.queue.RecordDownloadedMedia(localID, nodeUUID, strings.ToLower(blake3Hash), sizeBytes, modifiedUnix)
	if errors.Is(err, queue.ErrDownloadedRecordConflict) {
		return newError(CodeInvalidInput, "record downloaded media: %v", err)
	}
	if err != nil {
		return newError(CodeDBError, "record downloaded media: %v", err)
	}
	return nil
}

// IsDownloadedCopy reports whether localID was recorded by
// RecordDownloadedMedia (a copy saved from the server, not uploaded from the
// phone). Deleting such a copy must not trash the server master.
func (e *Engine) IsDownloadedCopy(localID string) (bool, error) {
	if err := e.requireOpen(); err != nil {
		return false, err
	}
	if localID == "" {
		return false, newError(CodeInvalidInput, "LocalID is required")
	}
	ok, err := e.queue.IsDownloadedCopy(localID)
	if err != nil {
		return false, newError(CodeDBError, "is downloaded copy: %v", err)
	}
	return ok, nil
}

// ForgetDownloadedMedia drops the record of a downloaded copy whose save
// failed after RecordDownloadedMedia. It is a no-op for any row that is not a
// downloaded copy, so an uploaded item's state is never removed.
func (e *Engine) ForgetDownloadedMedia(localID string) error {
	if err := e.requireOpen(); err != nil {
		return err
	}
	if localID == "" {
		return newError(CodeInvalidInput, "LocalID is required")
	}
	if err := e.queue.ForgetDownloadedMedia(localID); err != nil {
		return newError(CodeDBError, "forget downloaded media: %v", err)
	}
	return nil
}
