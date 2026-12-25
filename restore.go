package branchdam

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
