package engine

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"math"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/s3ntin3l8/branchdam-mobile/core/client"
	"github.com/s3ntin3l8/branchdam-mobile/core/queue"
)

// Event types the engine translates at dispatch time. They are queued in a
// device-local form keyed by local media IDs (LineageIntent, DeleteIntent,
// RestoreIntent) because the server node UUIDs are usually not known yet when
// the shell enqueues them; SyncEvents resolves the local IDs to node UUIDs
// through local_media_state and sends the server's own payload schema
// (EdgeAttachedPayload / NodeDeletedPayload / NodeRestoredPayload in
// branchDAM's internal/agent/types.go). Any other event type is sent verbatim.
const (
	EventEdgeAttached = "EVENT_EDGE_ATTACHED"
	EventNodeDeleted  = "EVENT_NODE_DELETED"
	EventNodeRestored = "EVENT_NODE_RESTORED"
)

// LineageIntent is the queued, device-local form of an EVENT_EDGE_ATTACHED.
// The JSON keys are the queue's storage format; rows written by earlier
// releases use the same keys and stay dispatchable.
type LineageIntent struct {
	ParentLocalID string  `json:"parentLocalId"`
	ChildLocalID  string  `json:"childLocalId"`
	Relationship  string  `json:"relationship"`
	Confidence    float64 `json:"confidence"`
	Resolver      string  `json:"resolver"`
	// Reviewed is true when a person confirmed the pair on the device.
	// An edge below AutoEdgeConfidence is only ever sent when it is set;
	// rows written before it existed read as false.
	Reviewed bool `json:"reviewed,omitempty"`
}

// DeleteIntent is the queued, device-local form of an EVENT_NODE_DELETED.
type DeleteIntent struct {
	LocalID string `json:"localId"`
	// Scope is DeleteScopeHere, DeleteScopeEverywhere, DeleteScopeReview or
	// empty (the server then applies the pairing's setting).
	Scope string `json:"scope,omitempty"`
}

// The scopes of a delete event (branchDAM#1260): "here" keeps the node on
// the server, "everywhere" trashes it even when another device uploaded it,
// "review" keeps the file, hides it from Immich and lists it for review.
const (
	DeleteScopeHere       = "here"
	DeleteScopeEverywhere = "everywhere"
	DeleteScopeReview     = "review"
)

// ValidDeleteScope reports whether s is a scope the server accepts, or empty.
func ValidDeleteScope(s string) bool {
	switch s {
	case "", DeleteScopeHere, DeleteScopeEverywhere, DeleteScopeReview:
		return true
	}
	return false
}

// EncodeLineageIntent serialises a LineageIntent for the event queue.
func EncodeLineageIntent(in LineageIntent) (string, error) {
	b, err := json.Marshal(in)
	if err != nil {
		return "", err
	}
	return string(b), nil
}

// EncodeDeleteIntent serialises a DeleteIntent for the event queue.
func EncodeDeleteIntent(in DeleteIntent) (string, error) {
	b, err := json.Marshal(in)
	if err != nil {
		return "", err
	}
	return string(b), nil
}

// edgeAttachedPayload is the server's EdgeAttachedPayload as this client
// sends it: endpoints by UUID only (never the server-internal node IDs) and
// never a reviewState, which only a human reviewer may set.
type edgeAttachedPayload struct {
	SourceNodeUUID   string          `json:"sourceNodeUuid"`
	TargetNodeUUID   string          `json:"targetNodeUuid"`
	RelationshipType string          `json:"relationshipType"`
	Confidence       float64         `json:"confidence"`
	Tier             int64           `json:"tier"`
	Resolver         string          `json:"resolver,omitempty"`
	EvidenceJSON     json.RawMessage `json:"evidenceJson,omitempty"`
}

// nodeDeletedPayload is the server's NodeDeletedPayload.
type nodeDeletedPayload struct {
	NodeUUID string `json:"nodeUuid"`
	Scope    string `json:"scope,omitempty"`
}

// MinEdgeConfidence is the server's needsReviewFloor: an edge below it is
// refused (fatally, after the event was accepted), so it is never sent.
const MinEdgeConfidence = 0.50

// AutoEdgeConfidence is the confidence at which the device may send a
// lineage edge on its own: deterministic capture-time pairs (DNG RAW +
// Ultra HDR JPEG sharing a stem, Motion Photos, Live Photos) are exact.
// Anything weaker (a timestamp-proximity pair, an in-phone edit matched by
// filename) is a guess that waits for a person to confirm it on the device.
const AutoEdgeConfidence = 1.0

// mobileEdgeTier is the resolver tier mobile lineage edges are reported as:
// they come from direct capture-time evidence (sensor pairs, embedded
// motion-photo video, Live Photo resources, editor exports).
const mobileEdgeTier = 1

// EventDeferralMaxAge bounds how long an event may wait for its media to
// reach the server. A lineage edge whose endpoints still have no node UUID
// after this long (never uploaded, or the upload failed for good) is marked
// FAILED instead of being re-evaluated forever.
const EventDeferralMaxAge = 30 * 24 * time.Hour

// serverRelationshipTypes are the values of the server's
// media_edges.relationship_type CHECK constraint.
var serverRelationshipTypes = map[string]bool{
	"DERIVED_FROM":    true,
	"FINAL_EXPORT":    true,
	"PROXY_OF":        true,
	"PROJECT_SIDECAR": true,
	"DUPLICATE_OF":    true,
}

// mobileRelationshipAliases maps relationship names the mobile shells use
// that the server does not know onto the server's enum. A Motion Photo's
// extracted micro-video is derived from the still that contains it.
var mobileRelationshipAliases = map[string]string{
	"MOTION_PHOTO_CONTAINS": "DERIVED_FROM",
}

// ErrUnknownRelationship is returned by ServerRelationshipType for a
// relationship the server cannot store.
var ErrUnknownRelationship = errors.New("unknown relationship type")

// ServerRelationshipType maps a mobile relationship name to the server's
// relationship_type enum. Server values pass through unchanged; known
// mobile aliases are translated; anything else is an error, because the
// server would reject it with a fatal CHECK-constraint failure after
// accepting the event.
func ServerRelationshipType(mobile string) (string, error) {
	if serverRelationshipTypes[mobile] {
		return mobile, nil
	}
	if mapped, ok := mobileRelationshipAliases[mobile]; ok {
		return mapped, nil
	}
	return "", fmt.Errorf("%w: %q", ErrUnknownRelationship, mobile)
}

// dispatchAction is what SyncEvents does with one claimed event.
type dispatchAction int

const (
	// actionSend submits payload to the server.
	actionSend dispatchAction = iota
	// actionDefer leaves the event PENDING without using a retry.
	actionDefer
	// actionSkip ends the event as SKIPPED: nothing to do on the server.
	actionSkip
	// actionFail ends the event as FAILED: it can never be sent.
	actionFail
	// actionRetry counts a failed attempt (transient local error).
	actionRetry
)

type dispatchPlan struct {
	action  dispatchAction
	payload string
	reason  string
	// deleteLocalID and hidScope are set on an actionSend delete event so
	// SyncEventsWithPolicy stamps local_media_state only after SubmitEvent
	// succeeds.
	deleteLocalID string
	hidScope      string
}

func sendPlan(payload string) dispatchPlan { return dispatchPlan{action: actionSend, payload: payload} }

func planf(a dispatchAction, format string, args ...any) dispatchPlan {
	return dispatchPlan{action: a, reason: fmt.Sprintf(format, args...)}
}

// SyncEvents dispatches pending events with the default SyncPolicy. See
// SyncEventsWithPolicy.
func (e *Engine) SyncEvents(ctx context.Context, batchSize int) (int, error) {
	return e.SyncEventsWithPolicy(ctx, batchSize, SyncPolicy{})
}

// SyncEventsWithPolicy dispatches pending lifecycle events to the central
// branchDAM server and returns how many were accepted. Lineage and delete
// events are translated from their queued local-ID form into the server's
// schema first (see planEvent): an event whose media has not reached the
// server yet is deferred without using a retry, one with nothing to act on
// is SKIPPED, and one the server could never accept is FAILED without
// being sent. A 4xx answer other than 401/403/408/429 is terminal for that
// event (FAILED with the status and response body), so one bad payload
// cannot jam the queue; transport errors, 5xx, 408 and 429 are retried.
// A 401/403 stops the batch and is returned as a client.ClientError with
// CodeAuthFailed or CodeAccountDisabled; a server that cannot be reached at all stops it with a
// NETWORK_ERROR wrapping ErrServerUnreachable (see checkReachable); and
// cancellation or the batch deadline stops it too: in
// those cases the event in flight and every event not yet reached go back
// to PENDING without using a retry.
func (e *Engine) SyncEventsWithPolicy(ctx context.Context, batchSize int, policy SyncPolicy) (int, error) {
	if batchSize <= 0 {
		batchSize = 10
	}
	p := policy.normalized()

	e.syncMu.Lock()
	defer e.syncMu.Unlock()

	// B.2.2: see SyncUploads.
	cancelled := e.cancelRequested.Swap(false)

	if cancelled {
		slog.Info("engine: event sync cancelled before claim")
		return 0, ctx.Err()
	}

	e.reclaimStaleClaims()

	if ok, err := e.confirmPairing(ctx); !ok {
		return 0, err
	}

	events, err := e.q.ClaimPendingEvents(batchSize, p.RetryBackoffSecs, p.MaxRetries)
	if err != nil {
		return 0, fmt.Errorf("claim events failed: %w", err)
	}

	e.learnReviewScope(ctx, events)

	sentCount := 0
	for i, evt := range events {
		if e.cancelRequested.Load() || ctx.Err() != nil {
			e.releaseEvents(events[i:])
			return sentCount, ctx.Err()
		}

		plan := e.planEvent(evt)
		switch plan.action {
		case actionDefer:
			_ = e.q.MarkEventDeferred(evt.ID, plan.reason)
			continue
		case actionSkip:
			slog.Info("engine: event not sent", "eventUUID", evt.EventUUID, "eventType", evt.EventType, "reason", plan.reason)
			_ = e.q.MarkEventTerminal(evt.ID, queue.EventSkipped, plan.reason)
			continue
		case actionFail:
			slog.Warn("engine: event dropped", "eventUUID", evt.EventUUID, "eventType", evt.EventType, "reason", plan.reason)
			_ = e.q.MarkEventTerminal(evt.ID, queue.EventFailed, plan.reason)
			continue
		case actionRetry:
			_ = e.q.MarkEventFailed(evt.ID, plan.reason, p.MaxRetries)
			continue
		}

		_, err := e.c.SubmitEvent(ctx, evt.EventUUID, evt.EventType, plan.payload)
		if err != nil {
			// Cancelled, or out of batch time, mid-request: not the
			// event's fault, and nothing to probe for.
			if e.cancelRequested.Load() || ctx.Err() != nil {
				e.releaseEvents(events[i:])
				return sentCount, ctx.Err()
			}
			reachErr := e.checkReachable(ctx, err)
			// Cancelled during the probe.
			if e.cancelRequested.Load() || ctx.Err() != nil {
				e.releaseEvents(events[i:])
				return sentCount, ctx.Err()
			}
			if client.IsAuthError(err) {
				slog.Warn("engine: server rejected device credentials; stopping event batch", "eventUUID", evt.EventUUID)
				e.releaseEvents(events[i:])
				return sentCount, err
			}
			if reachErr != nil {
				e.releaseEvents(events[i:])
				return sentCount, reachErr
			}
			var ce *client.ClientError
			if errors.As(err, &ce) && ce.StatusCode != 0 &&
				(client.IsPermanentError(err) || !client.IsRetryableStatus(ce.StatusCode)) {
				reason := fmt.Sprintf("server rejected event: http %d", ce.StatusCode)
				if ce.Body != "" {
					reason += ": " + ce.Body
				}
				slog.Warn("engine: event rejected by server", "eventUUID", evt.EventUUID, "eventType", evt.EventType, "status", ce.StatusCode)
				_ = e.q.MarkEventTerminal(evt.ID, queue.EventFailed, reason)
				continue
			}
			_ = e.q.MarkEventFailed(evt.ID, err.Error(), p.MaxRetries)
			continue
		}

		if plan.deleteLocalID != "" {
			if _, err := e.q.SetMediaLocalDeleted(plan.deleteLocalID, evt.ID, plan.hidScope); err != nil {
				slog.Warn("engine: record local delete after send failed", "eventUUID", evt.EventUUID, "localID", plan.deleteLocalID, "err", err)
				e.releaseEvents([]*queue.EventItem{evt})
				continue
			}
		}

		if err := e.q.MarkEventSent(evt.ID); err != nil {
			// Still IN_PROGRESS; hand it back. Re-sending reuses the
			// event UUID, which the server treats as idempotent.
			e.releaseEvents([]*queue.EventItem{evt})
			continue
		}

		sentCount++
	}

	return sentCount, nil
}

// planEvent decides how to dispatch one queued event, translating the
// device-local lineage and delete forms into the server's schema.
func (e *Engine) planEvent(evt *queue.EventItem) dispatchPlan {
	switch evt.EventType {
	case EventEdgeAttached:
		return e.planEdgeAttached(evt)
	case EventNodeDeleted:
		return e.planNodeDeleted(evt)
	case EventNodeRestored:
		return e.planNodeRestored(evt)
	default:
		return sendPlan(evt.PayloadJSON)
	}
}

func (e *Engine) planEdgeAttached(evt *queue.EventItem) dispatchPlan {
	var in LineageIntent
	if err := json.Unmarshal([]byte(evt.PayloadJSON), &in); err != nil {
		return planf(actionFail, "malformed queued lineage event: %v", err)
	}
	if in.ParentLocalID == "" || in.ChildLocalID == "" {
		return planf(actionFail, "malformed queued lineage event: parentLocalId and childLocalId are required")
	}
	rel, err := ServerRelationshipType(in.Relationship)
	if err != nil {
		return planf(actionFail, "lineage event not sent: %v", err)
	}
	conf := in.Confidence
	if math.IsNaN(conf) || conf < MinEdgeConfidence {
		return planf(actionFail, "lineage event not sent: confidence %v is below the server's minimum %.2f", conf, MinEdgeConfidence)
	}
	if conf < AutoEdgeConfidence && !in.Reviewed {
		// Queued by an earlier release that sent its guesses on its own.
		// Dropping it is safe: no decision was recorded, so the shell
		// offers the pair for review again.
		return planf(actionSkip, "lineage event not sent: confidence %v is below %.2f and nobody confirmed the pair on the device", conf, AutoEdgeConfidence)
	}
	conf = math.Min(conf, 1.0)

	parent, err := e.resolveLocalMedia(in.ParentLocalID)
	if err != nil {
		return planf(actionRetry, "resolve parent %q: %v", in.ParentLocalID, err)
	}
	child, err := e.resolveLocalMedia(in.ChildLocalID)
	if err != nil {
		return planf(actionRetry, "resolve child %q: %v", in.ChildLocalID, err)
	}

	var waiting []string
	if parent.nodeUUID == "" {
		waiting = append(waiting, "parent")
	}
	if child.nodeUUID == "" {
		waiting = append(waiting, "child")
	}
	if len(waiting) > 0 {
		what := strings.Join(waiting, " and ")
		if e.deferralExpired(evt) {
			return planf(actionFail, "lineage event not sent: %s media never reached the server within %s", what, EventDeferralMaxAge)
		}
		return planf(actionDefer, "waiting for %s media to be uploaded", what)
	}
	if parent.nodeUUID == child.nodeUUID {
		return planf(actionFail, "lineage event not sent: parent and child resolve to the same node %s", parent.nodeUUID)
	}

	out := edgeAttachedPayload{
		// The server reads source as the parent (origin) and target as
		// the child (derivative): applyEdgeAttached's cycle check passes
		// ParentNodeID: sourceID, ChildNodeID: targetID.
		SourceNodeUUID:   parent.nodeUUID,
		TargetNodeUUID:   child.nodeUUID,
		RelationshipType: rel,
		Confidence:       conf,
		Tier:             mobileEdgeTier,
		Resolver:         in.Resolver,
	}
	evidence := map[string]any{}
	if rel != in.Relationship {
		// Keep the mobile-side name the alias was mapped from, for the
		// human reviewing the edge.
		evidence["mobileRelationship"] = in.Relationship
	}
	if in.Reviewed {
		// Tell the server's reviewer a person already looked at the
		// pair on the phone. The confidence stays the resolver's own:
		// a confirmation is not new evidence about the files.
		evidence["reviewedOnDevice"] = true
	}
	if len(evidence) > 0 {
		ev, err := json.Marshal(evidence)
		if err == nil {
			out.EvidenceJSON = ev
		}
	}
	b, err := json.Marshal(out)
	if err != nil {
		return planf(actionFail, "encode lineage event: %v", err)
	}
	return sendPlan(string(b))
}

// learnReviewScope handshakes, before a batch holding a "review" delete is
// planned, when this process has not yet heard whether the server accepts
// that scope. A failure leaves such events deferred for a later batch.
func (e *Engine) learnReviewScope(ctx context.Context, events []*queue.EventItem) {
	if e.c == nil {
		return
	}
	if _, known := e.c.ReviewScopeSupport(); known {
		return
	}
	for _, evt := range events {
		var in DeleteIntent
		if evt.EventType != EventNodeDeleted || json.Unmarshal([]byte(evt.PayloadJSON), &in) != nil || in.Scope != DeleteScopeReview {
			continue
		}
		hctx, done := e.uploadContext(ctx, reachabilityProbeTimeout)
		defer done()
		if _, err := e.c.Handshake(hctx, ""); err != nil {
			slog.Debug("engine: handshake before a review delete failed", "err", err)
		}
		return
	}
}

// planNodeDeleted plans a delete event. Skipped deletes record local_deleted
// immediately (with empty deleted_scope) so later copies on the same node see
// this one is gone; sends defer the stamp until SubmitEvent succeeds so a
// failed send never leaves deleted_scope set for EnqueueRestore.
func (e *Engine) planNodeDeleted(evt *queue.EventItem) dispatchPlan {
	plan, localID := e.decideNodeDeleted(evt)
	if localID == "" {
		return plan
	}
	switch plan.action {
	case actionSkip:
		queued, err := e.q.SetMediaLocalDeleted(localID, evt.ID, "")
		if err != nil {
			return planf(actionRetry, "record delete of %q: %v", localID, err)
		}
		if !queued {
			return planf(actionSkip, "delete not sent: %q was restored", localID)
		}
	case actionSend:
		if _, err := e.q.GetEvent(evt.ID); err != nil {
			if isNotFoundErr(err) {
				return planf(actionSkip, "delete not sent: %q was restored", localID)
			}
			return planf(actionRetry, "check delete of %q: %v", localID, err)
		}
		plan.deleteLocalID = localID
	}
	return plan
}

// decideNodeDeleted returns the plan for a delete event and the
// local_media_state row it is about ("" when there is none).
func (e *Engine) decideNodeDeleted(evt *queue.EventItem) (dispatchPlan, string) {
	var in DeleteIntent
	if err := json.Unmarshal([]byte(evt.PayloadJSON), &in); err != nil {
		return planf(actionFail, "malformed queued delete event: %v", err), ""
	}
	if in.LocalID == "" {
		return planf(actionFail, "malformed queued delete event: localId is required"), ""
	}
	if !ValidDeleteScope(in.Scope) {
		return planf(actionFail, "malformed queued delete event: unknown scope %q", in.Scope), ""
	}
	m, err := e.resolveLocalMedia(in.LocalID)
	if err != nil {
		return planf(actionRetry, "resolve %q: %v", in.LocalID, err), ""
	}
	if !m.known {
		return planf(actionSkip, "delete not sent: %q was never enqueued for upload", in.LocalID), ""
	}
	if m.offloaded {
		// Reclaim deletes only the phone copy; the server master is now
		// the only copy and must never be trashed by this device.
		return planf(actionSkip, "delete not sent: %q was reclaimed (offloaded), the server master is kept", in.LocalID), m.localID
	}
	if m.downloaded {
		// A copy saved from the server is not the master: deleting it
		// removes the local file only.
		return planf(actionSkip, "delete not sent: %q is a copy saved from the server, the server master is kept", in.LocalID), m.localID
	}
	removed, err := e.q.IsRemovedByServer(m.localID)
	if err != nil {
		return planf(actionRetry, "resolve %q: %v", in.LocalID, err), m.localID
	}
	if removed {
		// The user removed it because the server trashed it everywhere:
		// reporting the delete back would echo the server's own trash.
		return planf(actionSkip, "delete not sent: %q was removed because the server asked", in.LocalID), m.localID
	}
	if m.nodeUUID == "" {
		if m.uploadPending {
			if !e.deferralExpired(evt) {
				return planf(actionDefer, "waiting for the upload of %q to finish", in.LocalID), m.localID
			}
			return planf(actionSkip, "delete not sent: the upload of %q did not complete within %s", in.LocalID, EventDeferralMaxAge), m.localID
		}
		return planf(actionSkip, "delete not sent: %q was never uploaded", in.LocalID), m.localID
	}
	shared, err := e.q.HasOtherLiveMediaOnNode(m.localID, m.nodeUUID)
	if err != nil {
		return planf(actionRetry, "resolve %q: %v", in.LocalID, err), m.localID
	}
	if shared {
		return planf(actionSkip, "delete not sent: another item on this phone still uses the server copy of %q", in.LocalID), m.localID
	}
	held, err := e.q.HasUnsentRestoreBefore(EventNodeRestored, evt.ID, m.nodeUUID)
	if err != nil {
		return planf(actionRetry, "resolve %q: %v", in.LocalID, err), m.localID
	}
	if held {
		return planf(actionDefer, "waiting for the earlier restore of %q to be sent", in.LocalID), m.localID
	}
	scope := in.Scope
	if scope == DeleteScopeReview && e.c != nil {
		// The shell may be following a setting it remembered from another
		// or a newer server. One without the scope would reject the event,
		// and no scope could trash the file there, so it is kept.
		supported, known := e.c.ReviewScopeSupport()
		if !known {
			return planf(actionDefer, "waiting for a handshake to send the delete of %q for review", in.LocalID), m.localID
		}
		if !supported {
			scope = DeleteScopeHere
		}
	}
	b, err := json.Marshal(nodeDeletedPayload{NodeUUID: m.nodeUUID, Scope: scope})
	if err != nil {
		return planf(actionFail, "encode delete event: %v", err), m.localID
	}
	plan := sendPlan(string(b))
	if scope == DeleteScopeEverywhere || scope == DeleteScopeReview {
		plan.hidScope = scope
	}
	return plan, m.localID
}

// MarkMediaRestored records that a deleted item is back on the phone and
// drops its unsent delete events.
func (e *Engine) MarkMediaRestored(localID string) error {
	return e.q.MarkMediaRestored(EventNodeDeleted, localIDCandidates(localID))
}

func (e *Engine) deferralExpired(evt *queue.EventItem) bool {
	return time.Since(time.Unix(evt.CreatedAtUnix, 0)) > EventDeferralMaxAge
}

// resolvedMedia is what this device knows about one local media item.
type resolvedMedia struct {
	// known is false when the device has no local_media_state for it.
	known bool
	// nodeUUID is the server node the item was uploaded as, or "".
	nodeUUID string
	// offloaded is true when the item, or another local item with the
	// same server node, was reclaimed.
	offloaded bool
	// downloaded is true when the item is a copy saved from the server.
	downloaded bool
	// localID is the local_media_state row the lookup resolved to.
	localID string
	// uploadPending is true while an upload of the item's content is
	// still queued or in flight.
	uploadPending bool
}

// legacyLocalIDPrefix is the "ph://" prefix older iOS builds put on PhotoKit
// local identifiers in lineage events (and on the Live Photo video's
// synthetic ID) while uploads were recorded under the bare identifier.
// Resolution tries both spellings so events queued by those builds still
// find their media.
const legacyLocalIDPrefix = "ph://"

func localIDCandidates(localID string) []string {
	if rest, ok := strings.CutPrefix(localID, legacyLocalIDPrefix); ok {
		return []string{localID, rest}
	}
	return []string{localID, legacyLocalIDPrefix + localID}
}

// resolveLocalMedia looks a queued local ID up in local_media_state. It
// also accepts a raw server node UUID in place of a local ID (older shells
// enqueued deletes that way) as long as this device recorded that node. A
// node UUID missing from local_media_state is recovered from the upload
// queue when the item's upload has completed.
func (e *Engine) resolveLocalMedia(localID string) (resolvedMedia, error) {
	var state *queue.LocalMediaState
	for _, id := range localIDCandidates(localID) {
		s, err := e.q.GetMediaByLocalID(id)
		if err == nil {
			state = s
			break
		}
		if !isNotFoundErr(err) {
			return resolvedMedia{}, err
		}
	}
	if state == nil {
		if _, perr := uuid.Parse(localID); perr == nil {
			s, err := e.q.GetMediaByNodeUUID(localID)
			if err != nil && !isNotFoundErr(err) {
				return resolvedMedia{}, err
			}
			state = s
		}
	}
	if state == nil {
		return resolvedMedia{}, nil
	}

	out := resolvedMedia{known: true, localID: state.LocalID, nodeUUID: state.NodeUUID, offloaded: state.IsOffloaded}
	// A node on another server says nothing to this one: the item reads as
	// not uploaded, so an event about it waits for, or skips like, an upload.
	other, err := e.q.IsMediaOnOtherServer(state.LocalID)
	if err != nil {
		return resolvedMedia{}, err
	}
	if other {
		out.nodeUUID = ""
	}
	dl, err := e.q.IsDownloadedCopy(state.LocalID)
	if err != nil {
		return resolvedMedia{}, err
	}
	out.downloaded = dl
	if out.nodeUUID == "" && state.Blake3Hash != "" {
		item, err := e.q.GetUploadItemByBlake3Hash(state.Blake3Hash)
		if err != nil {
			return resolvedMedia{}, err
		}
		if item != nil {
			switch item.Status {
			case queue.UploadCompleted:
				other, err := e.q.IsUploadOnOtherServer(item.ID)
				if err != nil {
					return resolvedMedia{}, err
				}
				if !other {
					out.nodeUUID = item.NodeUUID
				}
			case queue.UploadPending, queue.UploadInProgress:
				out.uploadPending = true
			}
		}
	}
	if out.nodeUUID != "" && !out.offloaded {
		off, err := e.q.IsNodeOffloaded(out.nodeUUID)
		if err != nil {
			return resolvedMedia{}, err
		}
		out.offloaded = off
	}
	return out, nil
}
