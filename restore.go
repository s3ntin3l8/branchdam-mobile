package branchdam

import (
	"errors"

	"github.com/s3ntin3l8/branchdam-mobile/core/queue"
)

// MarkMediaRestored tells the engine that a deleted item is back on the phone
// (restored from the Android system bin or iOS "Recently Deleted"), under the
// local ID it was enqueued for upload under. Its delete event is dropped if
// still unsent, and the item counts as using its server copy again. Nothing
// is sent to the server; an unknown local ID is a no-op.
func (e *Engine) MarkMediaRestored(localID string) error {
	if err := e.requireOpen(); err != nil {
		return err
	}
	if localID == "" {
		return newError(CodeInvalidInput, "LocalID is required")
	}
	if err := e.engine.MarkMediaRestored(localID); err != nil {
		return newError(CodeDBError, "mark restored: %v", err)
	}
	return nil
}

// EnqueueRestoreEvent is MarkMediaRestored for a shell that also reports the
// restore: when a delete this device sent with scope "everywhere" or
// "review" hid the item on the server, it queues an EVENT_NODE_RESTORED and
// returns its UUID. It returns "" when there is nothing to send, including
// when the delete was still unsent and is dropped instead.
func (e *Engine) EnqueueRestoreEvent(localID string) (string, error) {
	if err := e.requireOpen(); err != nil {
		return "", err
	}
	if localID == "" {
		return "", newError(CodeInvalidInput, "LocalID is required")
	}
	eventUUID, err := e.engine.EnqueueRestore(localID)
	if err != nil {
		if errors.Is(err, queue.ErrPayloadTooLarge) {
			return "", newError(CodeInvalidInput, "enqueue restore event: %v", err)
		}
		return "", newError(CodeDBError, "enqueue restore event: %v", err)
	}
	return eventUUID, nil
}
