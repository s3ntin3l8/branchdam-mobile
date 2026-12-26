package engine

import (
	"context"
	"log/slog"

	"github.com/s3ntin3l8/branchdam-mobile/core/queue"
)

// rejectUpload fails item's row for good after a permanent server answer
// (client.IsPermanentError): no further attempt is made, so a saved tus
// upload is deleted first.
func (e *Engine) rejectUpload(ctx context.Context, item *queue.UploadItem, msg string) {
	if item.TusUploadURL != "" {
		e.abandonTusUpload(ctx, item)
	}
	if err := e.q.MarkUploadRejected(item.ID, msg); err != nil {
		slog.Warn("engine: failed to record rejected upload", "id", item.ID, "err", err)
	}
}
