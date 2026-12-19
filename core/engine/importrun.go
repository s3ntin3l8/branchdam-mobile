package engine

import (
	"context"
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
	// importReportTimeout bounds one report request, so a dead server can
	// delay neither the upload (reports are sent in the background) nor the
	// end of the batch by more than this.
	importReportTimeout = 3 * time.Second
)

// importRun reports one SyncUploads batch to the server as an import run
// (PUT /api/v1/agent/imports/{runId}). Reporting is best effort: a failed
// report is logged and dropped, and never fails or waits on an upload. At
// most one request is in flight; a running report that would overlap it is
// skipped, since the next one carries the full state anyway.
type importRun struct {
	c        *client.Client
	runID    string
	interval time.Duration
	started  time.Time

	mu       sync.Mutex
	rep      client.ImportRunReport
	lastSent time.Time
	inflight bool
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
	r := &importRun{
		c:        e.c,
		runID:    uuid.NewString(),
		interval: interval,
		started:  now,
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
	r.sendLocked(now)
	r.mu.Unlock()
	return r
}

// sendLocked starts a background request with a snapshot of the report.
// The caller holds r.mu.
func (r *importRun) sendLocked(now time.Time) {
	if r.inflight {
		return
	}
	r.inflight = true
	r.lastSent = now
	snap := r.rep
	r.wg.Add(1)
	go func() {
		defer r.wg.Done()
		r.put(snap)
		r.mu.Lock()
		r.inflight = false
		r.mu.Unlock()
	}()
}

func (r *importRun) put(rep client.ImportRunReport) {
	ctx, cancel := context.WithTimeout(context.Background(), importReportTimeout)
	defer cancel()
	if err := r.c.PutImportRun(ctx, r.runID, rep); err != nil {
		slog.Warn("engine: reporting import run failed", "runId", r.runID, "state", rep.State, "err", err)
	}
}

// maybeSendLocked sends a running report if the interval has passed.
func (r *importRun) maybeSendLocked() {
	if now := time.Now(); now.Sub(r.lastSent) >= r.interval {
		r.sendLocked(now)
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
	r.rep.CurrentFile = ""
	r.rep.CurrentPhase = ""
	r.rep.CurrentBytesDone = 0
	r.rep.CurrentBytesTotal = 0
	r.maybeSendLocked()
}

// finish sends the final report, after any request still in flight, so the
// server never sees "running" after "finished". failed marks the run as
// failed; otherwise it is finished (per-file failures are in filesFailed).
func (r *importRun) finish(failed bool) {
	if r == nil {
		return
	}
	r.wg.Wait()
	r.mu.Lock()
	r.rep.State = client.ImportRunFinished
	if failed {
		r.rep.State = client.ImportRunFailed
	}
	r.rep.CurrentFile = ""
	r.rep.CurrentPhase = ""
	r.rep.CurrentBytesDone = 0
	r.rep.CurrentBytesTotal = 0
	r.rep.FilesQueued = r.rep.FilesTotal - r.rep.FilesDone - r.rep.FilesFailed
	snap := r.rep
	r.mu.Unlock()
	r.put(snap)
}

// allFailed reports whether files were attempted and none got through.
func (r *importRun) allFailed() bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.rep.FilesFailed > 0 && r.rep.FilesDone == 0
}
