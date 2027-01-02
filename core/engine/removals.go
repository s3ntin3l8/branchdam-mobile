package engine

import (
	"context"
	"errors"
	"fmt"
	"log/slog"

	"github.com/s3ntin3l8/branchdam-mobile/core/client"
	"github.com/s3ntin3l8/branchdam-mobile/core/queue"
)

// ErrInvalidRemovalResult is returned by RecordRemovalResults when a result
// value is not one of the four allowed outcomes.
var ErrInvalidRemovalResult = errors.New("invalid removal result")

// PendingRemoval is a removal waiting for the user: the server trashed the
// item "everywhere" and asks this phone to remove its copy. A removal whose
// node several phone items share has one PendingRemoval for each, with its own
// ID.
type PendingRemoval struct {
	ID            int64  `json:"id"`
	LocalID       string `json:"localId"`
	FileName      string `json:"fileName"`
	TrashedAtUnix int64  `json:"trashedAtUnix"`
}

// SyncRemovals brings the stored removals in line with the server and tells
// the server about answers it has not got yet.
//
// The list is fetched (all pages) when the latest handshake reported
// pendingRemovalsCount > 0, or when removals are stored that nobody decided
// on yet (so one the server cancelled after a restore is dropped). With the
// count unknown (an older server) or 0 and nothing stored, no request is
// made. A failed fetch leaves the stored removals as they are. Acks are
// sent either way.
//
// The returned error is the first failure; the later step still runs.
func (e *Engine) SyncRemovals(ctx context.Context) error {
	if e.c == nil {
		return nil
	}
	var firstErr error
	if err := e.fetchRemovals(ctx); err != nil {
		firstErr = err
	}
	if err := e.AckRemovals(ctx); err != nil && firstErr == nil {
		firstErr = err
	}
	return firstErr
}

func (e *Engine) fetchRemovals(ctx context.Context) error {
	count, known := e.c.PendingRemovals()
	if !known {
		return nil
	}
	undecided, err := e.q.HasUndecidedRemovals()
	if err != nil {
		return fmt.Errorf("check stored removals failed: %w", err)
	}
	if count <= 0 && !undecided {
		return nil
	}
	listed, err := e.c.ListRemovals(ctx)
	if err != nil {
		return err
	}
	in := make([]queue.RemovalIn, 0, len(listed))
	for _, r := range listed {
		in = append(in, queue.RemovalIn{ID: r.ID, NodeUUID: r.NodeUUID, FileName: r.FileName, TrashedAtUnix: r.TrashedAt})
	}
	if _, err := e.q.SyncServerRemovals(in); err != nil {
		return fmt.Errorf("store removals failed: %w", err)
	}
	return nil
}

// AckRemovals sends the server every stored answer it does not have (a
// removal with no local item goes out as not_found). A removal with several
// items goes out once all of them are answered. The server ignores an
// id that is no longer pending, so an answer sent twice is harmless; rows
// are marked sent only after the request succeeded.
func (e *Engine) AckRemovals(ctx context.Context) error {
	if e.c == nil {
		return nil
	}
	for {
		rows, err := e.q.ListUnackedRemovals(client.MaxRemovalPageSize)
		if err != nil {
			return fmt.Errorf("list unacked removals failed: %w", err)
		}
		if len(rows) == 0 {
			return nil
		}
		results := make([]client.RemovalResult, 0, len(rows))
		ids := make([]int64, 0, len(rows))
		for _, r := range rows {
			results = append(results, client.RemovalResult{ID: r.RemovalID, Result: r.Result})
			ids = append(ids, r.RemovalID)
		}
		if err := e.c.AckRemovals(ctx, results); err != nil {
			return err
		}
		if err := e.q.MarkRemovalsAcked(ids); err != nil {
			return fmt.Errorf("mark removals acked failed: %w", err)
		}
		if len(rows) < client.MaxRemovalPageSize {
			return nil
		}
	}
}

// GetPendingRemovals returns the removals the user has not decided on.
func (e *Engine) GetPendingRemovals() ([]PendingRemoval, error) {
	rows, err := e.q.ListPendingRemovals()
	if err != nil {
		return nil, err
	}
	out := make([]PendingRemoval, 0, len(rows))
	for _, r := range rows {
		out = append(out, PendingRemoval{ID: r.ID, LocalID: r.LocalID, FileName: r.FileName, TrashedAtUnix: r.TrashedAtUnix})
	}
	return out, nil
}

// RecordRemovalResults stores the user's answers (PendingRemoval.ID -> removed,
// declined, not_found or kept_modified) and then tries to send them. Call
// it only after the delete consent has been answered: nothing is recorded
// for a cancelled dialog, so the removal stays pending. A result that is
// not one of the four, or an id that is not pending, is an error / ignored
// before anything is stored. A failed send is logged, not returned: the
// answers are stored and go out with the next sync.
func (e *Engine) RecordRemovalResults(ctx context.Context, results map[int64]string) error {
	for id, r := range results {
		switch r {
		case client.RemovalRemoved, client.RemovalDeclined, client.RemovalNotFound, client.RemovalKeptModified:
		default:
			return fmt.Errorf("%w: removal %d: unknown result %q", ErrInvalidRemovalResult, id, r)
		}
	}
	if _, err := e.q.RecordRemovalResults(results); err != nil {
		return err
	}
	if err := e.AckRemovals(ctx); err != nil {
		slog.Warn("engine: acking removals failed, retried on the next sync", "err", err)
	}
	return nil
}
