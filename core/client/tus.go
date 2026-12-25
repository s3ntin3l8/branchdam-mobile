package client

import (
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"slices"
	"strconv"
	"strings"
)

// tus 1.0.0 resumable uploads against branchDAM's agent mount
// (docs/agent-api.md §4.1). Hand-written rather than a library so every
// request goes through this package's per-request key handling
// (currentKey / setHeaders / observeAuth). Like /api/v1/agent/upload, the
// mount is authenticated by X-API-Key alone: requests are not signed.

// tusPath is the agent tus mount, relative to the base URL.
const tusPath = "/api/v1/agent/uploads/tus"

const tusVersion = "1.0.0"

// Sentinels for tus failures. Each is the Cause of a *ClientError that also
// carries the HTTP status and the start of the response body, so both
// errors.Is (on the sentinel) and errors.As (on *ClientError) work.
var (
	// ErrTusUploadGone: the server does not know the upload (404/410):
	// unknown, another device's, or expired after 24 h idle. Start over
	// with TusCreate.
	ErrTusUploadGone = errors.New("tus upload no longer exists")
	// ErrTusOffsetMismatch: the PATCH offset is not the server's (409), or
	// the upload is already complete. Ask TusOffset again.
	ErrTusOffsetMismatch = errors.New("tus upload offset mismatch")
	// ErrTusUploadRejected: invalid metadata, filename, path or hash (400),
	// a read-only target (403), or an upload over the size limit (413).
	// Terminal for this upload: every retry fails the same way.
	ErrTusUploadRejected = errors.New("tus upload rejected")
	// ErrTusResultUnknown: the final PATCH succeeded, so the server has
	// committed the bytes, but it sent no result headers (a recovered
	// upload). Look the node up by hash.
	ErrTusResultUnknown = errors.New("tus upload complete but the server sent no result")
)

// TusCreate creates a tus upload of sizeBytes bytes and returns its URL,
// resolved against the client's base URL.
func (c *Client) TusCreate(ctx context.Context, sizeBytes int64, filename string, opts UploadOptions) (string, error) {
	if sizeBytes < 0 {
		return "", &ClientError{Code: CodeInvalidInput, Message: "tus create: negative size"}
	}
	if filename == "" {
		return "", &ClientError{Code: CodeInvalidInput, Message: "tus create: filename is required"}
	}
	meta := []string{tusMetaPair("filename", filename)}
	if opts.CameraModel != "" {
		meta = append(meta, tusMetaPair("cameraModel", opts.CameraModel))
	}
	if opts.CapturedAtUnix > 0 {
		meta = append(meta, tusMetaPair("capturedAt", strconv.FormatInt(opts.CapturedAtUnix, 10)))
	}
	if opts.Blake3Hash != "" {
		meta = append(meta, tusMetaPair("blake3", opts.Blake3Hash))
	}
	if opts.SourcePathHash != "" {
		h := strings.ToLower(strings.TrimSpace(opts.SourcePathHash))
		if len(h) != 64 || !IsLowerHex(h) {
			return "", fmt.Errorf("invalid SourcePathHash: must be 64 lowercase hex characters")
		}
		meta = append(meta, tusMetaPair("sourcePathHash", h))
	}

	resp, err := c.tusSend(ctx, c.httpClient, http.MethodPost, c.baseURL+tusPath, nil, true, func(req *http.Request) {
		req.Header.Set("Upload-Length", strconv.FormatInt(sizeBytes, 10))
		req.Header.Set("Upload-Metadata", strings.Join(meta, ","))
	})
	if err != nil {
		return "", err
	}
	loc := resp.Header.Get("Location")
	if resp.StatusCode != http.StatusCreated || loc == "" {
		return "", &ClientError{
			Code:       CodeNetworkError,
			Message:    fmt.Sprintf("tus create answered %d without an upload location", resp.StatusCode),
			StatusCode: resp.StatusCode,
		}
	}
	uploadURL, err := c.tusURL(loc)
	if err != nil {
		return "", err
	}
	return uploadURL, nil
}

// TusOffset asks the server how many bytes of the upload it holds.
func (c *Client) TusOffset(ctx context.Context, uploadURL string) (int64, error) {
	target, err := c.tusURL(uploadURL)
	if err != nil {
		return 0, err
	}
	resp, err := c.tusSend(ctx, c.uploadClient, http.MethodHead, target, nil, true, nil)
	if err != nil {
		// A HEAD answer has no body to tell a disabled account from a
		// rejected upload, so ask the handshake.
		var ce *ClientError
		if errors.As(err, &ce) && ce.StatusCode == http.StatusForbidden {
			if _, herr := c.Handshake(ctx, ""); IsAccountDisabledError(herr) {
				return 0, herr
			}
		}
		return 0, err
	}
	raw := resp.Header.Get("Upload-Offset")
	offset, perr := strconv.ParseInt(raw, 10, 64)
	if perr != nil || offset < 0 {
		return 0, &ClientError{
			Code:       CodeNetworkError,
			Message:    fmt.Sprintf("tus HEAD answered an invalid Upload-Offset %q", raw),
			StatusCode: resp.StatusCode,
		}
	}
	return offset, nil
}

// TusPatch streams r, which must already be positioned at offset, as one
// PATCH carrying the rest of the upload (sizeBytes - offset bytes, a fixed
// Content-Length). The body cannot be replayed, so a refused rotated key
// is not retried here; observeAuth still reverts the client's key for the
// next request. opts.ProgressFn sees absolute bytes (offset plus sent).
//
// On completion it returns the server's result. A completion without
// X-Node-Uuid returns ErrTusResultUnknown. When opts.Blake3Hash is set, a
// missing or different X-Blake3-Hash is a CodeHashMismatch error.
func (c *Client) TusPatch(ctx context.Context, uploadURL string, r io.Reader, offset, sizeBytes int64, opts UploadOptions) (*UploadResponse, error) {
	if offset < 0 || offset > sizeBytes {
		return nil, &ClientError{Code: CodeInvalidInput, Message: fmt.Sprintf("tus patch: offset %d outside 0..%d", offset, sizeBytes)}
	}
	target, err := c.tusURL(uploadURL)
	if err != nil {
		return nil, err
	}
	remaining := sizeBytes - offset

	var body io.Reader = http.NoBody
	if remaining > 0 {
		// Never read past the declared length; a short reader fails the
		// transfer instead of being chunked.
		body = io.LimitReader(r, remaining)
		if opts.ProgressFn != nil {
			body = &progressReader{reader: body, bytesSent: offset, totalBytes: sizeBytes, progressFn: opts.ProgressFn}
		}
	}

	resp, err := c.tusSend(ctx, c.uploadClient, http.MethodPatch, target, body, false, func(req *http.Request) {
		req.Header.Set("Content-Type", "application/offset+octet-stream")
		req.Header.Set("Upload-Offset", strconv.FormatInt(offset, 10))
		req.ContentLength = remaining
	})
	if err != nil {
		return nil, err
	}

	// tus allows a 204 that stored only part of the body; that is not a
	// completion, so the caller must ask TusOffset and resume.
	if raw := resp.Header.Get("Upload-Offset"); raw != "" {
		if got, perr := strconv.ParseInt(raw, 10, 64); perr == nil && got < sizeBytes {
			return nil, &ClientError{
				Code:       CodeNetworkError,
				Message:    fmt.Sprintf("tus PATCH stopped at offset %d of %d", got, sizeBytes),
				Cause:      ErrTusOffsetMismatch,
				StatusCode: resp.StatusCode,
			}
		}
	}

	nodeUUID := resp.Header.Get("X-Node-Uuid")
	if nodeUUID == "" {
		return nil, ErrTusResultUnknown
	}
	out := &UploadResponse{
		OK:           true,
		NodeUUID:     nodeUUID,
		Status:       resp.Header.Get("X-Upload-Status"),
		Blake3Hash:   resp.Header.Get("X-Blake3-Hash"),
		RelativePath: unescapeRelativePath(resp.Header.Get("X-Relative-Path")),
		SizeBytes:    sizeBytes,
	}
	out.LifecycleState = resp.Header.Get("X-Lifecycle-State")
	out.IsDedup = strings.EqualFold(out.Status, "DEDUPLICATED") || resp.Header.Get("X-Dedup") == "true" || resp.Header.Get("X-Dedup") == "1"

	// Same rule as UploadStream: an absent server hash confirms nothing on
	// UPLOADED completions. On a DEDUPLICATED answer, X-Blake3-Hash may carry
	// the node's current hash or be empty if rewritten in place (issue #401),
	// so hash verification is skipped for DEDUPLICATED responses.
	if opts.Blake3Hash != "" && !out.IsDedup {
		if out.Blake3Hash == "" {
			return nil, &ClientError{
				Code:    CodeHashMismatch,
				Message: "tus completion carried no blake3 hash: the upload was not verified",
			}
		}
		if !strings.EqualFold(out.Blake3Hash, opts.Blake3Hash) {
			return nil, &ClientError{
				Code:    CodeHashMismatch,
				Message: fmt.Sprintf("server returned blake3 %q, expected %q", out.Blake3Hash, opts.Blake3Hash),
			}
		}
	}
	return out, nil
}

// unescapeRelativePath decodes X-Relative-Path, whose /-separated segments
// the server url.PathEscapes one by one. The path is informational, so a
// segment that does not unescape yields "" rather than failing the upload.
func unescapeRelativePath(raw string) string {
	if raw == "" {
		return ""
	}
	segs := strings.Split(raw, "/")
	for i, seg := range segs {
		dec, err := url.PathUnescape(seg)
		if err != nil {
			return ""
		}
		segs[i] = dec
	}
	return strings.Join(segs, "/")
}

// TusDelete abandons the upload, freeing the server's partial data.
func (c *Client) TusDelete(ctx context.Context, uploadURL string) error {
	target, err := c.tusURL(uploadURL)
	if err != nil {
		return err
	}
	_, err = c.tusSend(ctx, c.httpClient, http.MethodDelete, target, nil, true, nil)
	return err
}

// tusSend runs one tus request: the key is read once per attempt, set with
// setHeaders and reported to observeAuth with the response status. When
// replayable (no body) and observeAuth asks for it, the request is retried
// once with the key it names. A non-2xx answer is a tusStatusError. The
// response body has been read (bounded) and closed; headers stay usable.
func (c *Client) tusSend(ctx context.Context, hc *http.Client, method, target string, body io.Reader, replayable bool, prepare func(*http.Request)) (*http.Response, error) {
	apiKey := c.currentKey()
	for attempt := 0; ; attempt++ {
		req, err := http.NewRequestWithContext(ctx, method, target, body)
		if err != nil {
			return nil, fmt.Errorf("failed to create tus %s request: %w", method, err)
		}
		c.setHeaders(req, apiKey)
		req.Header.Set("Tus-Resumable", tusVersion)
		if prepare != nil {
			prepare(req)
		}

		resp, err := hc.Do(req)
		if err != nil {
			return nil, &ClientError{
				Code:    CodeNetworkError,
				Message: "tus " + method + " transfer failed",
				Cause:   err,
			}
		}
		respBody, readErr := readResponseBody(resp.Body)
		_ = resp.Body.Close()
		retry := c.observeAuth(ctx, apiKey, resp.StatusCode)

		if replayable && retry != "" && attempt == 0 {
			apiKey = retry // pragma: allowlist secret
			continue
		}
		if resp.StatusCode < 200 || resp.StatusCode > 299 {
			return nil, tusStatusError(method, resp.StatusCode, respBody)
		}
		if readErr != nil {
			var ce *ClientError
			if errors.As(readErr, &ce) {
				return nil, ce
			}
			return nil, fmt.Errorf("failed to read tus %s response: %w", method, readErr)
		}
		return resp, nil
	}
}

// tusStatusError maps a non-2xx tus answer. Unlike CodeForStatus, a 403 is
// not AUTH_FAILED: on this mount rejected credentials are always 401, and
// 403 only means a read-only or non-Tier-3 target, or a disabled account
// (the ACCOUNT_DISABLED envelope, which leaves the upload intact).
func tusStatusError(method string, status int, body []byte) error {
	serverCode := parseServerCode(body)
	if len(body) > MaxErrorBodyBytes {
		body = body[:MaxErrorBodyBytes]
	}
	ce := &ClientError{
		Code:       CodeNetworkError,
		Message:    fmt.Sprintf("tus %s rejected with status %d", method, status),
		StatusCode: status,
		Body:       strings.TrimSpace(strings.ToValidUTF8(string(body), "")),
		ServerCode: serverCode,
	}
	switch status {
	case http.StatusUnauthorized:
		ce.Code = CodeForStatus(status)
	case http.StatusNotFound, http.StatusGone:
		ce.Cause = ErrTusUploadGone
	case http.StatusConflict:
		ce.Cause = ErrTusOffsetMismatch
	case http.StatusInsufficientStorage:
		// The plain-text body is "STORAGE_FULL: ...". The upload (if one
		// exists) is intact: it resumes once space is freed.
		ce.Code = CodeStorageFull
	case http.StatusForbidden:
		if codeForResponse(status, body) == CodeAccountDisabled {
			ce.Code = CodeAccountDisabled
		} else {
			ce.Cause = ErrTusUploadRejected
		}
	case http.StatusBadRequest, http.StatusRequestEntityTooLarge:
		ce.Cause = ErrTusUploadRejected
	}
	return ce
}

// tusURL resolves an upload URL (absolute, or relative as a Location may
// be) against the base URL, and refuses one on another host or scheme, or
// outside the tus mount: the request would carry X-API-Key there.
func (c *Client) tusURL(raw string) (string, error) {
	base, err := url.Parse(c.baseURL)
	if err != nil {
		return "", &ClientError{Code: CodeInvalidInput, Message: "invalid base URL", Cause: err}
	}
	ref, err := url.Parse(raw)
	if err != nil || raw == "" {
		return "", &ClientError{Code: CodeInvalidInput, Message: "invalid tus upload URL", Cause: err}
	}
	u := base.ResolveReference(ref)
	if !strings.EqualFold(u.Scheme, base.Scheme) || !strings.EqualFold(redirectHostKey(u), redirectHostKey(base)) {
		return "", &ClientError{
			Code:    CodeInvalidInput,
			Message: fmt.Sprintf("tus upload URL %s is not on %s: refusing to send the API key there", u.Redacted(), base.Redacted()),
		}
	}
	mount := strings.TrimRight(base.Path, "/") + tusPath
	if !strings.HasPrefix(u.Path, mount+"/") || slices.Contains(strings.Split(u.Path, "/"), "..") {
		return "", &ClientError{
			Code:    CodeInvalidInput,
			Message: fmt.Sprintf("tus upload URL %s is not under %s: refusing to send the API key there", u.Redacted(), mount),
		}
	}
	return u.String(), nil
}

func tusMetaPair(key, value string) string {
	return key + " " + base64.StdEncoding.EncodeToString([]byte(value))
}
