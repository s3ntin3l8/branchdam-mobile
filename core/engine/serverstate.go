package engine

import (
	"context"
	"fmt"
	"log/slog"
	"strings"

	"github.com/s3ntin3l8/branchdam-mobile/core/queue"
)

// DefaultServerRefreshLimit is how many nodes one sync cycle asks the server
// about. The least recently checked nodes go first, so a library larger than
// the limit is covered over several cycles.
const DefaultServerRefreshLimit = 400

// serverRefreshBatch is how many nodes one node-status request asks about
// during a refresh (the client splits anything above its own server cap).
const serverRefreshBatch = 100

// serverStateFor maps a node-status entry to the state stored locally.
func serverStateFor(found bool, lifecycle string) string {
	switch {
	case !found:
		return queue.ServerStateMissing
	case strings.EqualFold(lifecycle, "TRASHED"):
		return queue.ServerStateTrashed
	case strings.EqualFold(lifecycle, "MISSING"), strings.EqualFold(lifecycle, "ARCHIVED"):
		// The node row exists but the server no longer serves the file
		// (a scan saw it vanish) or has superseded it.
		return queue.ServerStateMissing
	default:
		return queue.ServerStateLive
	}
}

// RefreshServerStates asks the server, through node-status, about up to
// limit uploaded nodes (the stalest first, in batches of serverRefreshBatch)
// and stores each answer on the local rows: live, trashed or missing. A node
// the server does not answer for keeps its stored state. A batch that fails
// stops the refresh with the error; batches already stored stay. limit <= 0
// takes DefaultServerRefreshLimit. Returns how many nodes were updated.
func (e *Engine) RefreshServerStates(ctx context.Context, limit int) (int, error) {
	if e.c == nil {
		return 0, nil
	}
	if limit <= 0 {
		limit = DefaultServerRefreshLimit
	}
	nodes, err := e.q.ListNodesForServerRefresh(limit)
	if err != nil {
		return 0, fmt.Errorf("list nodes for server refresh failed: %w", err)
	}
	updated := 0
	for start := 0; start < len(nodes); start += serverRefreshBatch {
		if ctx.Err() != nil {
			return updated, ctx.Err()
		}
		end := min(start+serverRefreshBatch, len(nodes))
		statuses, err := e.c.GetNodeStatuses(ctx, nodes[start:end])
		if err != nil {
			return updated, fmt.Errorf("refresh server states failed: %w", err)
		}
		for _, st := range statuses {
			if err := e.q.SetServerStateByNode(st.NodeUUID, serverStateFor(st.Found, st.LifecycleState)); err != nil {
				slog.Warn("engine: storing server state failed", "node", st.NodeUUID, "err", err)
				continue
			}
			updated++
		}
	}
	return updated, nil
}

// GetServerStates returns localID -> "live" | "trashed" | "missing" for every
// item the server has been asked about.
func (e *Engine) GetServerStates() (map[string]string, error) {
	return e.q.GetServerStates()
}

// RequestReupload records that the user confirmed uploading localID again
// although the server trashed it. The next enqueue of localID re-queues the
// upload and sends the bytes instead of completing it from the server's
// trash, and the stored server state is cleared.
func (e *Engine) RequestReupload(localID string) error {
	return e.q.RequestReupload(localID)
}

// noteUploadLifecycle records that the server answered an upload of nodeUUID
// with lifecycleState TRASHED (the content is in the server's trash, so no
// live node was created). Other values leave the stored state to the refresh.
func (e *Engine) noteUploadLifecycle(nodeUUID, lifecycleState string) {
	if nodeUUID == "" || !strings.EqualFold(lifecycleState, "TRASHED") {
		return
	}
	if err := e.q.SetServerStateByNode(nodeUUID, queue.ServerStateTrashed); err != nil {
		slog.Warn("engine: storing trashed state failed", "node", nodeUUID, "err", err)
	}
}
