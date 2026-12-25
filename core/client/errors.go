package client

import (
	"encoding/json"
	"errors"
	"net/http"
	"net/url"
)

// ClientError is a structured error type for the core client. The Code
// field is the source of truth for programmatic handling; the branchdam
// FFI surface maps these to branchdam.Error codes.
type ClientError struct {
	Code    string
	Message string
	Cause   error
	// StatusCode is the HTTP status of a non-2xx response; 0 when the
	// request never produced a response (transport failure) or the
	// error is not HTTP-related. The one exception is SERVER_UNSUPPORTED
	// from the asset list and the content download, which may carry 200 (a
	// non-JSON or HTML 2xx answer).
	StatusCode int
	// Body is the start of a non-2xx response body, or of the non-JSON
	// 2xx body behind SERVER_UNSUPPORTED from the asset list (at most
	// MaxErrorBodyBytes), kept so callers can record why the server
	// rejected a request. Like Cause, it is not part of Error().
	Body string
}

// Error implements the error interface. The body/cause is intentionally
// omitted from the message to prevent API key re-leakage via logs (S-7).
// The Cause is still accessible via Unwrap for errors.Is/errors.As.
func (e *ClientError) Error() string {
	if e == nil {
		return ""
	}
	return "branchdam client: " + e.Code + ": " + e.Message
}

// Unwrap exposes the underlying cause for errors.Is / errors.As.
func (e *ClientError) Unwrap() error {
	return e.Cause
}

// Client error codes. The branchdam FFI surface maps these to
// branchdam.Error codes with the same string value.
const (
	CodeResponseTooLarge = "RESPONSE_TOO_LARGE"
	CodeDedupNoNodeUUID  = "DEDUP_NO_NODE_UUID"
	CodeHashMismatch     = "HASH_MISMATCH"
	CodeNetworkError     = "NETWORK_ERROR"
	CodeIOError          = "IO_ERROR"
	CodeInvalidInput     = "INVALID_INPUT"
	// CodeAuthFailed: the server answered 401 or 403. The device's
	// credentials were rejected (key revoked or rotated, pairing removed,
	// agent ID mismatch); retrying will not help until it is re-paired.
	CodeAuthFailed = "AUTH_FAILED"
	// CodeServerUnsupported: the server answered 404, or a non-JSON 2xx
	// (its web app's HTML, a proxy page), on the asset list or detail route, i.e. it
	// predates GET /api/v1/agent/assets. Retrying will not help until the
	// server is updated. ListAssetsPage reports it, and FetchThumbnail does
	// for a non-image 2xx (a 404 there means "no thumbnail", not unsupported).
	// GetAssetDetail reports it on the same terms, except that a 404 carrying
	// the agent JSON error envelope there means "no such asset"
	// (ErrAssetNotFound). A 404 on any other endpoint keeps the CodeForStatus
	// mapping.
	CodeServerUnsupported = "SERVER_UNSUPPORTED"
	// CodeNotFound: the server answered 404 with its JSON error envelope, so
	// it knows the route and has no such (listable) asset. A 404 that is not
	// JSON means a server without the route: CodeServerUnsupported.
	CodeNotFound = "NOT_FOUND"
	// CodeStorageFull: the server answered 507 STORAGE_FULL, its disk or
	// quota is full (branchDAM#1243). Retrying fails the same way until
	// space is freed, so the engine pauses uploads without using a retry.
	CodeStorageFull = "STORAGE_FULL"
	// CodePathReserved: the server answered 400 PATH_RESERVED, the path
	// names a file it keeps for itself (.trash/, *.part). Permanent.
	CodePathReserved = "PATH_RESERVED"
	// CodePathConflict: the server answered 409 PATH_CONFLICT, another
	// live node already holds the path. Permanent.
	CodePathConflict = "PATH_CONFLICT"
	// CodeAccountDisabled: the server answered 403 ACCOUNT_DISABLED, the
	// user who paired this device is disabled. Nothing is revoked: the
	// device waits for an admin to re-enable the account; re-pairing does
	// not help.
	CodeAccountDisabled = "ACCOUNT_DISABLED"
)

// codeForResponse is CodeForStatus that first reads the "code" of the
// server's problem+json body, passing through the codes the client acts on.
// A body cut off mid-JSON reads as carrying no code, so callers pass the
// whole body, or at least MaxErrorBodyBytes of it for the short 403 envelope.
func codeForResponse(status int, body []byte) string {
	var problem struct {
		Code string `json:"code"`
	}
	if json.Unmarshal(body, &problem) == nil {
		switch {
		case status == http.StatusBadRequest && problem.Code == CodePathReserved,
			status == http.StatusConflict && problem.Code == CodePathConflict,
			status == http.StatusForbidden && problem.Code == CodeAccountDisabled:
			return problem.Code
		}
	}
	return CodeForStatus(status)
}

// IsPermanentError reports whether err is (or wraps) a ClientError the
// server documents as "do not retry": resending the request unchanged can
// never succeed.
func IsPermanentError(err error) bool {
	var ce *ClientError
	return errors.As(err, &ce) && (ce.Code == CodePathReserved || ce.Code == CodePathConflict)
}

// IsAccountDisabledError reports whether err is (or wraps) a ClientError for
// a disabled account.
func IsAccountDisabledError(err error) bool {
	var ce *ClientError
	return errors.As(err, &ce) && ce.Code == CodeAccountDisabled
}

// CodeForStatus returns the ClientError code for a non-2xx HTTP status:
// CodeAuthFailed for 401 and 403, CodeStorageFull for 507, CodeNetworkError
// for everything else.
func CodeForStatus(status int) string {
	switch {
	case IsAuthStatus(status):
		return CodeAuthFailed
	case status == http.StatusInsufficientStorage:
		return CodeStorageFull
	}
	return CodeNetworkError
}

// IsStorageFullError reports whether err is (or wraps) a ClientError for a
// full server disk (507 STORAGE_FULL).
func IsStorageFullError(err error) bool {
	var ce *ClientError
	return errors.As(err, &ce) && ce.Code == CodeStorageFull
}

// IsAuthStatus reports whether status means the server rejected the
// device's credentials (401 or 403).
func IsAuthStatus(status int) bool {
	return status == 401 || status == 403
}

// IsAuthError reports whether err is (or wraps) a ClientError saying the
// server refuses this device as a whole: rejected credentials or a disabled
// account. A sync stops on either without using a retry; only the former
// calls for re-pairing.
func IsAuthError(err error) bool {
	var ce *ClientError
	return errors.As(err, &ce) && (ce.Code == CodeAuthFailed || ce.Code == CodeAccountDisabled)
}

// IsNoResponseError reports whether err is (or wraps) a ClientError for a
// request the server never answered: dial, DNS, TLS, a dropped connection or
// a timeout.
func IsNoResponseError(err error) bool {
	var ce *ClientError
	if !errors.As(err, &ce) || ce.Code != CodeNetworkError || ce.StatusCode != 0 {
		return false
	}
	// http.Client.Do reports every transport failure as a *url.Error.
	var ue *url.Error
	return errors.As(ce.Cause, &ue)
}

// MaxErrorBodyBytes caps how much of a non-2xx response body is kept on
// ClientError.Body.
const MaxErrorBodyBytes = 512

// IsRetryableStatus reports whether a request that failed with HTTP status
// code should be retried as-is. 5xx, 401 (credentials may be rotated or
// re-paired), 403 (pairing may be restored), 408 and 429 are transient;
// every other 4xx means the request itself is unacceptable and resending it
// unchanged will fail the same way.
func IsRetryableStatus(code int) bool {
	switch {
	case code >= 500:
		return true
	case code == 401, code == 403, code == 408, code == 429:
		return true
	case code >= 400:
		return false
	}
	return true
}

// MaxResponseBodyBytes caps the size of any HTTP response body the
// client will buffer. Above this, the response is treated as
// RESPONSE_TOO_LARGE rather than OOM-ing the shell. 1 MiB is generous
// for the JSON / metadata responses the branchdam client handles; the
// upload path streams the request body (not the response).
const MaxResponseBodyBytes = 1 << 20 // 1 MiB
