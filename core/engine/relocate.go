package engine

import "os"

// opensAsRegularFile reports whether path still names a regular file this
// process can open. The stat comes first so a FIFO is never opened blocking.
func opensAsRegularFile(path string) bool {
	info, err := os.Stat(path)
	if err != nil || !info.Mode().IsRegular() {
		return false
	}
	file, err := os.OpenFile(path, os.O_RDONLY|openFlagsNonblock, 0)
	if err != nil {
		return false
	}
	_ = file.Close()
	return true
}

// RerootStagedPaths points queued uploads at the current staging directories
// after they moved; see queue.RerootStagedUploads.
func (e *Engine) RerootStagedPaths(roots map[string]string) (int64, error) {
	return e.q.RerootStagedUploads(roots)
}
