package engine

import (
	"context"
	"fmt"

	"github.com/s3ntin3l8/branchdam-mobile/core/queue"
)

// requeueIfNeeded puts existing, the row the dedup gate found, back to
// PENDING when its completion does not count: the user confirmed uploading
// content the server trashed (forced), or it completed on another server than
// the current one. It returns the row as it is now, or nil when it was left
// alone. A row being sent right now is never touched.
func (e *Engine) requeueIfNeeded(existing *queue.UploadItem, forced bool, localPath, sourcePathHash string, sizeBytes, mtimeUnixNano int64) (*queue.UploadItem, error) {
	otherServer, err := e.q.IsUploadOnOtherServer(existing.ID)
	if err != nil {
		return nil, err
	}
	if !(forced || otherServer) || existing.Status == queue.UploadInProgress {
		return nil, nil
	}
	// The local row already says COMPLETED, so without this the gate would
	// return it and nothing would be sent.
	staleTusURL := existing.TusUploadURL
	requeue := e.q.RequeueUpload
	if forced {
		requeue = e.q.ForceRequeueUpload
	}
	if err := requeue(existing.ID, localPath, sourcePathHash, sizeBytes, mtimeUnixNano); err != nil {
		return nil, fmt.Errorf("requeue upload: %w", err)
	}
	// The requeue forgot the saved URL; drop the partial upload on the
	// server so it does not hold one of the device's slots.
	e.deleteTusUpload(context.Background(), staleTusURL)
	if refreshed, err := e.q.GetUploadItem(existing.ID); err == nil && refreshed != nil {
		return refreshed, nil
	}
	return existing, nil
}
