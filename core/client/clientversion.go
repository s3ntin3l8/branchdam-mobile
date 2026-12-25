package client

import (
	"strings"

	"golang.org/x/mod/semver"
)

// recordMinClientVersion keeps the latest handshake's minClientVersion; ""
// (unset, or an older server) clears it.
func (c *Client) recordMinClientVersion(v string) {
	c.minClientVersion.Store(strings.TrimSpace(v))
}

// RequiredClientVersion returns the server's minClientVersion, without a
// leading "v", when the latest handshake's minimum is above this client's
// version: an update is required. It is "" otherwise, including before any
// handshake, when the server sets no minimum, and when either version is
// not a semver. The server still serves an older client, so nothing is
// refused locally either.
func (c *Client) RequiredClientVersion() string {
	minimum, _ := c.minClientVersion.Load().(string)
	minimum = strings.TrimPrefix(minimum, "v")
	have := "v" + strings.TrimPrefix(c.clientVersion, "v")
	want := "v" + minimum
	if !semver.IsValid(have) || !semver.IsValid(want) || semver.Compare(have, want) >= 0 {
		return ""
	}
	return minimum
}
