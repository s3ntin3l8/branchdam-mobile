package engine

import (
	"context"
	"errors"
	"log/slog"
	"time"

	"github.com/s3ntin3l8/branchdam-mobile/core/client"
	"github.com/s3ntin3l8/branchdam-mobile/core/queue"
)

// ErrServerUnreachable is wrapped by the NETWORK_ERROR a sync returns when
// the server gave no HTTP response at all. The claimed rows are back in the
// queue with no retry used.
var ErrServerUnreachable = errors.New("server unreachable")

// reachabilityProbeTimeout bounds the handshake that tells an unreachable
// server from a request that fails on its own.
const reachabilityProbeTimeout = 10 * time.Second

// checkReachable looks at why a request failed. A request with no HTTP
// response (dial, DNS, TLS, reset, timeout) is followed by a handshake, and
// only a handshake that also gets no response means the server is
// unreachable: a single file that always breaks the connection, or runs past
// its own budget, still counts as a failed attempt and stays bounded.
//
// It returns nil when the failure is to be handled as the request's own, a
// NETWORK_ERROR wrapping ErrServerUnreachable, or the handshake's AUTH_FAILED
// (a server may refuse the key and hang up before reading a body, which the
// sender only sees as a broken connection).
func (e *Engine) checkReachable(ctx context.Context, err error) error {
	if e.c == nil || !client.IsNoResponseError(err) {
		return nil
	}
	// uploadContext, so that a batch deadline already past (an upload
	// outlives it) does not fail the probe, while SetCancelFlag still does.
	probeCtx, done := e.uploadContext(ctx, reachabilityProbeTimeout)
	defer done()
	_, probeErr := e.c.Handshake(probeCtx, "")
	switch {
	case client.IsAuthError(probeErr):
		return probeErr
	case client.IsNoResponseError(probeErr):
		slog.Warn("engine: server unreachable; leaving the queue untouched", "err", errors.Unwrap(probeErr))
		// The transport error is not wrapped: a dial timeout matches
		// context.DeadlineExceeded, which would read as a cancelled batch.
		return &client.ClientError{
			Code:    client.CodeNetworkError,
			Message: "server unreachable",
			Cause:   ErrServerUnreachable,
		}
	}
	return nil
}

// stopUnreachable hands item back without using a retry when err turns out to
// mean the server cannot be reached (or refuses the key); stop is false when
// err is the item's own failure.
func (e *Engine) stopUnreachable(ctx context.Context, item *queue.UploadItem, err error) (uploadOutcome, error, bool) {
	reachErr := e.checkReachable(ctx, err)
	outcome := uploadUnreachable
	switch {
	case e.interrupted(ctx):
		// Cancelled during the probe.
		outcome, reachErr = uploadReleased, err
	case reachErr == nil:
		return uploadFailed, nil, false
	case client.IsAuthError(reachErr):
		outcome = uploadAuthFailed
	}
	e.releaseUploads([]*queue.UploadItem{item})
	return outcome, reachErr, true
}

// CountFailedUploads returns how many upload rows are FAILED.
func (e *Engine) CountFailedUploads() (int64, error) {
	return e.q.CountFailedUploads()
}

// CountFailedEvents returns how many events are FAILED.
func (e *Engine) CountFailedEvents() (int64, error) {
	return e.q.CountFailedEvents()
}
