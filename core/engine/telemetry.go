package engine

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"sync"
	"time"

	"github.com/s3ntin3l8/branchdam-mobile/core/client"
)

const (
	// telemetryInterval is the least time between two telemetry reports
	// that are not tied to the end of a sync cycle.
	telemetryInterval = 15 * time.Minute
	// telemetryTimeout bounds one report, so it adds at most this much to
	// the end of a sync cycle.
	telemetryTimeout = 2 * time.Second
)

// DeviceState is what only the shell can read: the phone's storage,
// battery and connection. The core adds the queue figures itself.
type DeviceState struct {
	Platform string
	// DeviceName is local-only: branchDAM keys a phone by its pairing label,
	// so SendTelemetry does not put it on the wire.
	DeviceName   string
	TotalBytes   int64
	FreeBytes    int64
	BatteryLevel int
	IsCharging   bool
	NetworkType  string
}

// telemetryState is the last DeviceState. When a report was last tried is
// in queue.db, so the 15-minute window spans process restarts.
type telemetryState struct {
	mu     sync.Mutex
	device *DeviceState
}

// SetDeviceState stores the shell's latest device figures for the next
// telemetry report.
func (e *Engine) SetDeviceState(s DeviceState) {
	e.telemetry.mu.Lock()
	defer e.telemetry.mu.Unlock()
	e.telemetry.device = &s
}

// ReportTelemetry sends the phone's telemetry (POST /api/v1/agent/telemetry)
// with the queue figures from queue.db and the last SetDeviceState. With
// force false it does nothing when a report was tried less than 15 minutes
// ago; the end of a sync cycle forces it. It does nothing until the shell
// has called SetDeviceState. Callers treat an error as non-fatal.
func (e *Engine) ReportTelemetry(ctx context.Context, force bool) error {
	if e.c == nil {
		return errors.New("telemetry: no client")
	}
	now := time.Now()
	e.telemetry.mu.Lock()
	dev := e.telemetry.device
	interval := telemetryInterval
	if e.telemetryInterval != 0 {
		interval = e.telemetryInterval
	}
	if dev == nil {
		e.telemetry.mu.Unlock()
		return nil
	}
	if !force {
		last, err := e.q.LastTelemetryAttempt()
		if err != nil {
			slog.Warn("engine: read last telemetry attempt", "err", err)
		} else if !last.IsZero() && now.Sub(last) < interval {
			e.telemetry.mu.Unlock()
			return nil
		}
	}
	if err := e.q.SetLastTelemetryAttempt(now); err != nil {
		slog.Warn("engine: record telemetry attempt", "err", err)
	}
	e.telemetry.mu.Unlock()

	ctx, cancel := context.WithTimeout(ctx, telemetryTimeout)
	defer cancel()
	stats, err := e.q.TelemetryStats(ctx)
	if err != nil {
		return fmt.Errorf("telemetry: read queue stats: %w", err)
	}
	used := dev.TotalBytes - dev.FreeBytes
	if used < 0 {
		used = 0
	}
	return e.c.SendTelemetry(ctx, client.MobileTelemetry{
		DeviceName:        dev.DeviceName,
		Platform:          dev.Platform,
		TotalBytes:        dev.TotalBytes,
		FreeBytes:         dev.FreeBytes,
		UsedBytes:         used,
		SafeToFreeBytes:   stats.SafeToFreeBytes,
		SafeToFreeCount:   stats.SafeToFreeCount,
		PendingQueueCount: stats.PendingCount,
		FailedQueueCount:  stats.FailedCount,
		BackedUpBytes:     stats.BackedUpBytes,
		BackedUpCount:     stats.BackedUpCount,
		BatteryLevel:      dev.BatteryLevel,
		IsCharging:        dev.IsCharging,
		NetworkType:       dev.NetworkType,
		TimestampUnix:     now.Unix(),
	})
}

// ReportTelemetryBestEffort is ReportTelemetry that logs instead of failing.
func (e *Engine) ReportTelemetryBestEffort(force bool) {
	// A fresh context: the sync's own may already be cancelled or expired.
	if err := e.ReportTelemetry(context.Background(), force); err != nil {
		slog.Warn("engine: telemetry report failed", "err", err)
	}
}
