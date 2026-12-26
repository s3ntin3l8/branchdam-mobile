package engine

import (
	"encoding/json"

	"github.com/s3ntin3l8/branchdam-mobile/core/queue"
)

// RestoreIntent is the queued, device-local form of an EVENT_NODE_RESTORED.
type RestoreIntent struct {
	LocalID string `json:"localId"`
}

// nodeRestoredPayload is the server's NodeRestoredPayload.
type nodeRestoredPayload struct {
	NodeUUID string `json:"nodeUuid"`
}

// EnqueueRestore records that a deleted item is back on the phone, as
// MarkMediaRestored does, and queues an EVENT_NODE_RESTORED when a delete
// this device sent with scope "everywhere" or "review" hid its server node.
// It returns the event's UUID, or "" when there is nothing to tell the
// server: the delete was still unsent (now dropped), kept the node, or never
// happened.
func (e *Engine) EnqueueRestore(localID string) (string, error) {
	return e.q.EnqueueRestore(EventNodeDeleted, EventNodeRestored, localIDCandidates(localID),
		func(id string) (string, error) {
			b, err := json.Marshal(RestoreIntent{LocalID: id})
			return string(b), err
		})
}

func (e *Engine) planNodeRestored(evt *queue.EventItem) dispatchPlan {
	var in RestoreIntent
	if err := json.Unmarshal([]byte(evt.PayloadJSON), &in); err != nil {
		return planf(actionFail, "malformed queued restore event: %v", err)
	}
	if in.LocalID == "" {
		return planf(actionFail, "malformed queued restore event: localId is required")
	}
	m, err := e.resolveLocalMedia(in.LocalID)
	if err != nil {
		return planf(actionRetry, "resolve %q: %v", in.LocalID, err)
	}
	if m.nodeUUID == "" {
		return planf(actionSkip, "restore not sent: %q has no server copy", in.LocalID)
	}
	b, err := json.Marshal(nodeRestoredPayload{NodeUUID: m.nodeUUID})
	if err != nil {
		return planf(actionFail, "encode restore event: %v", err)
	}
	return sendPlan(string(b))
}
