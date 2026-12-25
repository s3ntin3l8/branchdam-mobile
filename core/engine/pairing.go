package engine

import (
	"context"
	"fmt"

	"github.com/s3ntin3l8/branchdam-mobile/core/client"
)

// confirmPairing handshakes before a sync that follows a re-pair. Until one
// succeeds, the recorded server id is the previous server's: uploads would be
// recorded under it, and events would name its nodes. The sync goes on only
// when it reports true; otherwise nothing is claimed, and err is nil for a
// cancelled sync.
func (e *Engine) confirmPairing(ctx context.Context) (bool, error) {
	if e.c == nil {
		return true, nil
	}
	changed, err := e.q.PairingChanged(e.c.CurrentKey())
	if err != nil || !changed {
		return err == nil, err
	}
	probeCtx, done := e.uploadContext(ctx, reachabilityProbeTimeout)
	defer done()
	_, err = e.c.Handshake(probeCtx, "")
	switch {
	case e.interrupted(ctx):
		return false, ctx.Err()
	case err == nil:
		return true, nil
	case client.IsAuthError(err):
		return false, err
	case client.IsNoResponseError(err):
		return false, &client.ClientError{
			Code:    client.CodeNetworkError,
			Message: "server unreachable",
			Cause:   ErrServerUnreachable,
		}
	}
	return false, fmt.Errorf("confirm pairing: %w", err)
}
