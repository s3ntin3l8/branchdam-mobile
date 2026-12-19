package engine

import (
	"context"
	"log/slog"
	"sync"
	"time"
)

// ServerSpaceMargin is how much of the server's free space a batch must
// leave untouched: the server refuses a tus create that does not fit with a
// 1 GiB margin (branchDAM#1243), so the app plans with the same one.
const ServerSpaceMargin int64 = 1 << 30

// serverSpaceRefreshInterval is how long the figures of the last handshake
// are trusted before a sync handshakes again to plan a batch against them.
const serverSpaceRefreshInterval = 5 * time.Minute

// serverSpaceHandshakeTimeout bounds the handshake a sync makes to learn the
// server's free space; a failure is ignored (the figures stay as they were).
const serverSpaceHandshakeTimeout = 10 * time.Second

// ServerStorage is what the shells show about the server's disk: the
// ingest target of the latest handshake and whether uploads are paused
// because it is full (or too full for the next batch).
type ServerStorage struct {
	// Known is false until a handshake answers with an ingestTarget (an
	// older server never does). Unknown is not full.
	Known      bool  `json:"known"`
	FreeBytes  int64 `json:"freeBytes"`
	TotalBytes int64 `json:"totalBytes"`
	LowSpace   bool  `json:"lowSpace"`
	// Paused: uploads are held back because the server's disk is full.
	// The queue is untouched and no retry is used.
	Paused bool `json:"paused"`
}

// serverSpaceState is the pause: in memory only, so a restarted app learns
// it again from the next 507 (which costs no retry) or the pre-batch check.
type serverSpaceState struct {
	mu     sync.Mutex
	paused bool
	// needBytes is the batch size that did not fit (0 after a 507 answer).
	needBytes int64
	// forceRefresh makes the next sync handshake whatever the age of the
	// last figures: set by a manual retry, which must not plan against the
	// numbers that caused the pause.
	forceRefresh bool
}

// ServerStorage returns the server's free space from the latest handshake
// and whether uploads are paused for lack of it.
func (e *Engine) ServerStorage() ServerStorage {
	var st ServerStorage
	if e.c != nil {
		if t, ok := e.c.IngestTarget(); ok {
			st = ServerStorage{Known: true, FreeBytes: t.FreeBytes, TotalBytes: t.TotalBytes, LowSpace: t.LowSpace}
		}
	}
	e.space.mu.Lock()
	st.Paused = e.space.paused
	e.space.mu.Unlock()
	return st
}

// ResumeUploads lifts the pause for a manual retry; the next sync handshakes
// first to plan against fresh figures. If the server is still
// full, the next upload is answered 507 and pauses again at no cost.
func (e *Engine) ResumeUploads() {
	e.space.mu.Lock()
	if e.space.paused {
		e.space.forceRefresh = true
	}
	e.space.paused = false
	e.space.needBytes = 0
	e.space.mu.Unlock()
}

func (e *Engine) pauseForServerSpace(needBytes int64, reason string) {
	e.space.mu.Lock()
	was := e.space.paused
	e.space.paused = true
	e.space.needBytes = needBytes
	e.space.mu.Unlock()
	if !was {
		slog.Warn("engine: pausing uploads, the server's storage is full", "reason", reason, "needBytes", needBytes)
	}
}

// refreshServerSpace handshakes to learn the server's current free space,
// when uploads are paused (to see whether they can resume) or the last
// figures are older than serverSpaceRefreshInterval. Best effort.
func (e *Engine) refreshServerSpace(ctx context.Context, paused bool) {
	if e.c == nil {
		return
	}
	e.space.mu.Lock()
	force := e.space.forceRefresh
	e.space.forceRefresh = false
	e.space.mu.Unlock()
	if !paused && !force && !e.c.HandshakeDue(serverSpaceRefreshInterval) {
		return
	}
	hctx, cancel := context.WithTimeout(ctx, serverSpaceHandshakeTimeout)
	defer cancel()
	if _, err := e.c.Handshake(hctx, ""); err != nil {
		slog.Debug("engine: handshake for the server's free space failed", "err", err)
	}
}

// uploadsPausedForSpace reports whether uploads stay paused after a look at
// the server's free space. A pause lifts when the server no longer reports
// lowSpace, or shows more free space than the margin plus the batch that
// did not fit. A server that reports no ingestTarget (unknown, not full)
// lifts it too; if it is full after all, the next upload is answered 507.
func (e *Engine) uploadsPausedForSpace(ctx context.Context) bool {
	e.space.mu.Lock()
	paused, need := e.space.paused, e.space.needBytes
	e.space.mu.Unlock()
	if !paused {
		e.refreshServerSpace(ctx, false)
		return false
	}
	e.refreshServerSpace(ctx, true)
	if e.c != nil {
		if t, ok := e.c.IngestTarget(); ok {
			fits := t.FreeBytes-ServerSpaceMargin >= max(need, 1)
			if !fits && !(need == 0 && !t.LowSpace) {
				return true
			}
		}
	}
	// Figures were just fetched above, so no forced refresh on the next sync
	// (unlike the manual ResumeUploads path).
	e.space.mu.Lock()
	e.space.paused = false
	e.space.needBytes = 0
	e.space.mu.Unlock()
	slog.Info("engine: resuming uploads, the server reports enough free space")
	return false
}

// batchFitsServer reports whether totalBytes fit the server's advertised
// free space less ServerSpaceMargin. An unknown figure always fits.
func (e *Engine) batchFitsServer(totalBytes int64) bool {
	if e.c == nil {
		return true
	}
	t, ok := e.c.IngestTarget()
	if !ok {
		return true
	}
	return totalBytes <= t.FreeBytes-ServerSpaceMargin
}
