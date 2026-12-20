package engine

import (
	"context"
	"encoding/json"
	"log/slog"
	"sync"
	"time"

	"github.com/google/uuid"

	"github.com/s3ntin3l8/branchdam-mobile/core/client"
	"github.com/s3ntin3l8/branchdam-mobile/core/queue"
)

const (
	// importSourceLabel is the source shown on branchDAM's Ingest jobs page.
	importSourceLabel = "Phone gallery"
	// importReportInterval is the least time between two running reports.
	importReportInterval = 3 * time.Second
	// importReportTimeout bounds one report request. Running reports are sent
	// in the background. The batch waits for terminal reports at finish.
	importReportTimeout = 3 * time.Second
)

// importRun reports one SyncUploads batch to the server as an import run
// (PUT /api/v1/agent/imports/{runId}). Reporting is best effort and never
// fails an upload. At most one request is in flight; a running report that
// would overlap it is skipped, since the next one carries the full state.
type importRun struct {
	c        *client.Client
	q        *queue.Queue
	runID    string
	interval time.Duration
	// ctx covers the running reports; finish cancels it so a hung one cannot
	// hold up the final report.
	ctx    context.Context
	cancel context.CancelFunc

	mu       sync.Mutex
	rep      client.ImportRunReport
	lastSent time.Time
	inflight bool
	blocked  bool // the previous run still needs to be closed
	wg       sync.WaitGroup
}

// startImportRun begins a run for items and sends its first report. It
// returns nil when there is nothing to report.
func (e *Engine) startImportRun(items []*queue.UploadItem) *importRun {
	if e.c == nil || len(items) == 0 {
		return nil
	}
	interval := importReportInterval
	if e.importReportInterval != 0 {
		interval = e.importReportInterval
	}
	var bytes int64
	for _, it := range items {
		bytes += it.SizeBytes
	}
	now := time.Now()
	ctx, cancel := context.WithCancel(context.Background())
	r := &importRun{
		ctx:      ctx,
		cancel:   cancel,
		c:        e.c,
		q:        e.q,
		runID:    uuid.NewString(),
		interval: interval,
		rep: client.ImportRunReport{
			Source:       importSourceLabel,
			State:        client.ImportRunRunning,
			StartedAt:    now.UTC().Format(time.RFC3339),
			FilesTotal:   int64(len(items)),
			FilesQueued:  int64(len(items)),
			BytesTotal:   bytes,
			CurrentPhase: "queued",
		},
	}
	r.mu.Lock()
	r.sendLocked(now, true)
	r.mu.Unlock()
	return r
}

// recoverImportRun closes the saved run before the batch starts reporting
// a new one. If closure fails, the saved run takes precedence while the
// new batch's uploads proceed.
func (r *importRun) recoverImportRun() bool {
	runID, data, err := r.q.PendingImportRun(r.c.BaseURL(), r.c.AgentID())
	if err != nil {
		slog.Warn("engine: reading pending import run failed", "err", err)
		return false
	}
	if runID == "" {
		return true
	}
	var rep client.ImportRunReport
	if err := json.Unmarshal(data, &rep); err != nil {
		slog.Warn("engine: decoding pending import report failed", "runId", runID, "err", err)
		return false
	}
	rep.State = client.ImportRunFailed
	clearImportProgress(&rep)
	previous := &importRun{c: r.c, q: r.q, runID: runID}
	return previous.putFinal(rep)
}

// sendLocked starts a background request with a snapshot of the report.
// The caller holds r.mu.
func (r *importRun) sendLocked(now time.Time, recoverPrevious bool) {
	if r.inflight || r.blocked {
		return
	}
	r.inflight = true
	r.lastSent = now
	snap := r.rep
	r.wg.Add(1)
	go func() {
		defer r.wg.Done()
		canReport := !recoverPrevious || r.recoverImportRun()
		if canReport && r.ctx.Err() == nil && r.save(snap) {
			r.put(r.ctx, snap)
		}
		r.mu.Lock()
		r.blocked = !canReport
		r.inflight = false
		r.mu.Unlock()
	}()
}

func (r *importRun) save(rep client.ImportRunReport) bool {
	data, err := json.Marshal(rep)
	if err == nil {
		err = r.q.SaveImportRun(r.c.BaseURL(), r.c.AgentID(), r.runID, data)
	}
	if err != nil {
		slog.Warn("engine: saving import report failed", "runId", r.runID, "err", err)
	}
	return err == nil
}

func (r *importRun) put(parent context.Context, rep client.ImportRunReport) bool {
	ctx, cancel := context.WithTimeout(parent, importReportTimeout)
	defer cancel()
	err := r.c.PutImportRun(ctx, r.runID, rep)
	if err != nil {
		if parent.Err() == nil {
			slog.Warn("engine: reporting import run failed", "runId", r.runID, "state", rep.State, "err", err)
		}
	}
	return err == nil
}

func (r *importRun) putFinal(rep client.ImportRunReport) bool {
	// Try the terminal PUT even if saving the latest snapshot fails. Any
	// earlier snapshot stays available for recovery until acknowledgement.
	r.save(rep)
	if !r.put(context.Background(), rep) {
		return false
	}
	if err := r.q.ClearImportRun(r.runID); err != nil {
		slog.Warn("engine: clearing acknowledged import report failed", "runId", r.runID, "err", err)
		return false
	}
	return true
}

// maybeSendLocked sends a running report if the interval has passed.
func (r *importRun) maybeSendLocked() {
	if now := time.Now(); now.Sub(r.lastSent) >= r.interval {
		r.sendLocked(now, false)
	}
}

// begin notes that item's upload is starting.
func (r *importRun) begin(item *queue.UploadItem) {
	if r == nil {
		return
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	r.rep.CurrentFile = item.TargetFilename
	r.rep.CurrentPhase = "uploading"
	r.rep.CurrentBytesDone = 0
	r.rep.CurrentBytesTotal = item.SizeBytes
	r.maybeSendLocked()
}

// progress notes bytes sent of the current file.
func (r *importRun) progress(sent, total int64) {
	if r == nil {
		return
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	r.rep.CurrentBytesDone = sent
	if total > 0 {
		r.rep.CurrentBytesTotal = total
	}
	r.maybeSendLocked()
}

// end notes the outcome of the current file.
func (r *importRun) end(item *queue.UploadItem, outcome uploadOutcome) {
	if r == nil {
		return
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	switch outcome {
	case uploadCompleted:
		r.rep.FilesDone++
		r.rep.BytesDone += item.SizeBytes
	case uploadFailed:
		r.rep.FilesFailed++
	default:
		// Released or stopped by auth: the file goes back to the queue.
		return
	}
	r.rep.FilesQueued = r.rep.FilesTotal - r.rep.FilesDone - r.rep.FilesFailed
	clearImportProgress(&r.rep)
	r.maybeSendLocked()
}

func clearImportProgress(rep *client.ImportRunReport) {
	rep.CurrentFile = ""
	rep.CurrentPhase = ""
	rep.CurrentBytesDone = 0
	rep.CurrentBytesTotal = 0
}

// finish cancels any in-flight running report and waits for recovery before
// sending the final report. Per-file failures are recorded in filesFailed.
func (r *importRun) finish(failed bool) {
	if r == nil {
		return
	}
	r.cancel()
	r.wg.Wait()
	r.mu.Lock()
	if r.blocked {
		r.mu.Unlock()
		return
	}
	r.rep.State = client.ImportRunFinished
	if failed {
		r.rep.State = client.ImportRunFailed
	}
	clearImportProgress(&r.rep)
	r.rep.FilesQueued = r.rep.FilesTotal - r.rep.FilesDone - r.rep.FilesFailed
	snap := r.rep
	r.mu.Unlock()
	r.putFinal(snap)
}

// allFailed reports whether files were attempted and none got through.
func (r *importRun) allFailed() bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.rep.FilesFailed > 0 && r.rep.FilesDone == 0
}
