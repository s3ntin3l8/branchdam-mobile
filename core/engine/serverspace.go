package engine

import (
	"context"
	"fmt"
	"log/slog"
	"math"
	"sync"
	"time"

	"github.com/s3ntin3l8/branchdam-mobile/core/queue"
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
// because it is full (or too full for some of the queued files).
type ServerStorage struct {
	// Known is false until a handshake answers with an ingestTarget (an
	// older server never does). Unknown is not full.
	Known      bool  `json:"known"`
	FreeBytes  int64 `json:"freeBytes"`
	TotalBytes int64 `json:"totalBytes"`
	LowSpace   bool  `json:"lowSpace"`
	// Paused: uploads are held back because the server's disk is full:
	// all of them, or only the files that do not fit its free space. They
	// stay queued and no retry is used.
	Paused bool `json:"paused"`
}

// serverSpaceState is the pause: in memory only, so a restarted app learns
// it again from the next 507 (which costs no retry) or the pre-batch check.
type serverSpaceState struct {
	mu sync.Mutex
	// paused stops every upload: the server answered 507.
	paused bool
	// heldBack: the last claim left files waiting for lack of space; the
	// files that fit still go out.
	heldBack bool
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
	st.Paused = e.space.paused || e.space.heldBack
	e.space.mu.Unlock()
	return st
}

// ResumeUploads lifts the pause for a manual retry; the next sync handshakes
// first to plan against fresh figures. If the server is still
// full, the next upload is answered 507 and pauses again at no cost.
func (e *Engine) ResumeUploads() {
	e.space.mu.Lock()
	if e.space.paused || e.space.heldBack {
		e.space.forceRefresh = true
	}
	e.space.paused = false
	e.space.heldBack = false
	e.space.mu.Unlock()
}

func (e *Engine) pauseForServerSpace(reason string) {
	e.space.mu.Lock()
	was := e.space.paused
	e.space.paused = true
	e.space.mu.Unlock()
	if !was {
		slog.Warn("engine: pausing uploads, the server's storage is full", "reason", reason)
	}
}

func (e *Engine) setHeldBackForSpace(held bool, available int64) {
	e.space.mu.Lock()
	was := e.space.heldBack
	e.space.heldBack = held
	e.space.mu.Unlock()
	if held && !was {
		slog.Warn("engine: holding back uploads that do not fit the server's free space", "availableBytes", available)
	}
}

// refreshServerSpace handshakes to learn the server's current free space,
// when uploads are held back (to see whether they can resume) or the last
// figures are older than serverSpaceRefreshInterval. Best effort.
func (e *Engine) refreshServerSpace(ctx context.Context, held bool) {
	if e.c == nil {
		return
	}
	e.space.mu.Lock()
	force := e.space.forceRefresh
	e.space.forceRefresh = false
	e.space.mu.Unlock()
	if !held && !force && !e.c.HandshakeDue(serverSpaceRefreshInterval) {
		return
	}
	hctx, cancel := context.WithTimeout(ctx, serverSpaceHandshakeTimeout)
	defer cancel()
	if _, err := e.c.Handshake(hctx, ""); err != nil {
		slog.Debug("engine: handshake for the server's free space failed", "err", err)
	}
}

// uploadsPausedForSpace reports whether all uploads stay paused after a
// look at the server's free space. The pause lifts when the server no longer
// reports lowSpace, or shows free space beyond the margin. A server that
// reports no ingestTarget (unknown, not full) lifts it too; if it is full
// after all, the next upload is answered 507. While only some files are held
// back it just refreshes the figures.
func (e *Engine) uploadsPausedForSpace(ctx context.Context) bool {
	e.space.mu.Lock()
	paused, held := e.space.paused, e.space.heldBack
	e.space.mu.Unlock()
	e.refreshServerSpace(ctx, paused || held)
	if !paused {
		return false
	}
	if e.c != nil {
		if t, ok := e.c.IngestTarget(); ok && t.LowSpace && t.FreeBytes <= ServerSpaceMargin {
			return true
		}
	}
	// Figures were just fetched above, so no forced refresh on the next sync
	// (unlike the manual ResumeUploads path).
	e.space.mu.Lock()
	e.space.paused = false
	e.space.mu.Unlock()
	slog.Info("engine: resuming uploads, the server reports enough free space")
	return false
}

// availableServerBytes is the server's advertised free space less
// ServerSpaceMargin. An unknown figure has no limit.
func (e *Engine) availableServerBytes() int64 {
	if e.c == nil {
		return math.MaxInt64
	}
	t, ok := e.c.IngestTarget()
	if !ok {
		return math.MaxInt64
	}
	return t.FreeBytes - ServerSpaceMargin
}

// claimUploadsThatFit claims up to batchSize pending uploads that together
// fit the server's free space. Files that do not fit stay PENDING with no
// retry used and are reported through ServerStorage().Paused.
func (e *Engine) claimUploadsThatFit(batchSize int, p SyncPolicy) ([]*queue.UploadItem, error) {
	available := e.availableServerBytes()
	// Each claimed row fits on its own, so oversized rows at the head of
	// the queue cannot fill the claim.
	items, err := e.q.ClaimPendingUploadsUpTo(batchSize, p.RetryBackoffSecs, p.MaxRetries, available)
	if err != nil {
		return nil, fmt.Errorf("claim uploads failed: %w", err)
	}
	var fit, over []*queue.UploadItem
	remaining := available
	for _, it := range items {
		if it.SizeBytes > remaining {
			over = append(over, it)
			continue
		}
		remaining -= it.SizeBytes
		fit = append(fit, it)
	}
	e.releaseUploads(over)

	held := len(over) > 0
	if !held {
		if held, err = e.q.HasPendingUploadLargerThan(available, p.MaxRetries); err != nil {
			// Only the paused notice depends on it.
			slog.Warn("engine: checking for held back uploads failed", "err", err)
		}
	}
	e.setHeldBackForSpace(held, available)
	return fit, nil
}
