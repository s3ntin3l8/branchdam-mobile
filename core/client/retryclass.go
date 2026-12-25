package client

import (
	"encoding/json"
	"errors"
	"strings"
)

// RetryClass says whether resending the same request can succeed, going by
// the server's stable error code (branchDAM docs/agent-api.md, "Errors").
type RetryClass int

const (
	// RetryUnknown: no code, or one this client does not classify. The
	// caller falls back to the HTTP status.
	RetryUnknown RetryClass = iota
	// RetryTransient: a later attempt can succeed.
	RetryTransient
	// RetryPermanent: every attempt fails the same way.
	RetryPermanent
)

// ServerCodeEventUUIDConflict: the eventUuid is already used by another
// event type or another device (branchDAM#1490).
const ServerCodeEventUUIDConflict = "EVENT_UUID_CONFLICT"

// serverCodeReadOnlyTarget comes with a 403 on /upload that is not a
// rejected credential.
const serverCodeReadOnlyTarget = "READ_ONLY_TARGET"

// serverCodeClasses holds each tus ERR_* code next to the code the
// single-request routes use for the same condition.
var serverCodeClasses = map[string]RetryClass{
	"ERR_CHECKSUM_MISMATCH": RetryTransient,
	"CHECKSUM_MISMATCH":     RetryTransient,

	"ERR_INVALID_METADATA":         RetryPermanent,
	"ERR_INVALID_FILENAME":         RetryPermanent,
	"ERR_INVALID_CAMERA_MODEL":     RetryPermanent,
	"ERR_INVALID_PATH":             RetryPermanent,
	"ERR_INVALID_STORAGE_LOCATION": RetryPermanent,
	"VALIDATION_FAILED":            RetryPermanent,
	"PATH_OUTSIDE_STORAGE":         RetryPermanent,

	"ERR_READ_ONLY_TARGET":   RetryPermanent,
	serverCodeReadOnlyTarget: RetryPermanent,

	"ERR_UPLOAD_SIZE_EXCEEDED": RetryPermanent,
	// The tus library's own refusal of an oversized Upload-Length.
	"ERR_MAX_SIZE_EXCEEDED": RetryPermanent,
	"PAYLOAD_TOO_LARGE":     RetryPermanent,

	"ERR_SKIPPED_FILE": RetryPermanent,
	"ERR_FORBIDDEN":    RetryPermanent,

	// A 401: handled as AUTH_FAILED, which stops the batch without using
	// a retry.
	"ERR_UNAUTHORIZED": RetryTransient,

	"ERR_TUS_UNAVAILABLE":        RetryTransient,
	"ERR_STORAGE_NOT_CONFIGURED": RetryTransient,
	"STORAGE_NOT_CONFIGURED":     RetryTransient,
	"ERR_INTERNAL_SERVER_ERROR":  RetryTransient,
	"INTERNAL_ERROR":             RetryTransient,
	"ERR_TOO_MANY_UPLOADS":       RetryTransient,
	// The file is committed; a HEAD (then check-content) resolves it.
	"ERR_UPLOAD_COMPLETE": RetryTransient,

	ServerCodeEventUUIDConflict: RetryPermanent,
}

// ClassifyServerCode returns the retry class of a server error code.
func ClassifyServerCode(code string) RetryClass {
	return serverCodeClasses[code]
}

// IsPermanentError reports whether err is (or wraps) a ClientError the
// server documents as "do not retry": a path rejection, or a server code of
// class RetryPermanent. Resending the request unchanged can never succeed.
func IsPermanentError(err error) bool {
	var ce *ClientError
	if !errors.As(err, &ce) {
		return false
	}
	return ce.Code == CodePathReserved || ce.Code == CodePathConflict ||
		ClassifyServerCode(ce.ServerCode) == RetryPermanent
}

// parseServerCode reads the stable error code from a non-2xx body: the
// "code" member of the JSON error envelope, or the text before the first
// ":" of a plain-text tus body ("ERR_...: message"). "" when there is none.
func parseServerCode(body []byte) string {
	var envelope struct {
		Code string `json:"code"`
	}
	if json.Unmarshal(body, &envelope) == nil {
		return envelope.Code
	}
	code, _, found := strings.Cut(strings.TrimSpace(string(body)), ":")
	if !found || code == "" || strings.Trim(code, "ABCDEFGHIJKLMNOPQRSTUVWXYZ_") != "" { // pragma: allowlist secret
		return ""
	}
	return code
}
