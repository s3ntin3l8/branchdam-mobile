package client

import (
	"context"
	"errors"
	"fmt"
	"io"
	"mime"
	"net/http"
	"net/url"
	"strconv"
	"strings"
)

// ErrRestartDownload is the cause of a DownloadContent failure that a retry
// from offset 0 fixes: the server ignored the Range header (200 instead of
// 206), or the offset lies past the end of the content (416). Nothing was
// written to the writer. Match it with errors.Is.
var ErrRestartDownload = errors.New("download must restart from offset 0")

// TotalSetter is optionally implemented by the writer passed to
// DownloadContent. SetTotal is called once the response headers arrive, with
// the full content size in bytes (0 when the server did not say), so the
// caller can show progress before the body ends.
type TotalSetter interface {
	SetTotal(total int64)
}

// DownloadContent calls GET /api/v1/agent/assets/{nodeUUID}/content and
// streams the master to w; the body is never buffered. A positive offset
// asks for the rest with "Range: bytes=<offset>-" and expects a 206 whose
// Content-Range starts at offset. total is the full content size (offset
// included) and serverHash the response's X-Blake3-Hash ("" when absent); the
// caller verifies the bytes against it, this call does not.
//
// Errors: a 404 with the agent JSON error envelope is NOT_FOUND (the server
// has no such asset); a 404 or 2xx that is not JSON / is HTML (an old
// server's SPA catch-all, a proxy page) is SERVER_UNSUPPORTED; 401 and 403
// are AUTH_FAILED; a 200 for a ranged request, or a 416, is
// ErrRestartDownload (inside a NETWORK_ERROR); anything else is
// NETWORK_ERROR. Nothing is written to w unless the response is a good 200
// or 206, but a body that fails midway leaves a partial write, which is why a
// caller resumes from what it kept. The transfer has no client timeout: end
// it through ctx. Redirects follow refuseUnsafeRedirect.
func (c *Client) DownloadContent(ctx context.Context, nodeUUID string, offset int64, w io.Writer) (total int64, serverHash string, err error) {
	if !uuidPattern.MatchString(nodeUUID) {
		return 0, "", &ClientError{Code: CodeInvalidInput, Message: "node uuid is not a UUID"}
	}
	if offset < 0 {
		return 0, "", &ClientError{Code: CodeInvalidInput, Message: "download offset is negative"}
	}
	path := "/api/v1/agent/assets/" + url.PathEscape(nodeUUID) + "/content"
	key := c.currentKey()
	for attempt := 0; ; attempt++ {
		status, total, hash, err := c.downloadOnce(ctx, path, key, offset, w)
		if status != 0 {
			if retry := c.observeAuth(ctx, key, status); retry != "" && retry != key && attempt == 0 {
				key = retry
				continue
			}
		}
		return total, hash, err
	}
}

func (c *Client) downloadOnce(ctx context.Context, path, apiKey string, offset int64, w io.Writer) (int, int64, string, error) {
	req, err := c.newSignedRequest(ctx, http.MethodGet, path, apiKey, nil, nil)
	if err != nil {
		return 0, 0, "", err
	}
	if offset > 0 {
		req.Header.Set("Range", "bytes="+strconv.FormatInt(offset, 10)+"-")
	}
	// A transfer must not be re-encoded in flight: the bytes are hashed.
	req.Header.Set("Accept-Encoding", "identity")
	resp, err := c.uploadClient.Do(req)
	if err != nil {
		return 0, 0, "", &ClientError{Code: CodeNetworkError, Message: "http execute failed", Cause: err}
	}
	defer resp.Body.Close()
	status := resp.StatusCode
	hash := strings.TrimSpace(resp.Header.Get("X-Blake3-Hash"))

	if status < 200 || status >= 300 {
		body, _ := io.ReadAll(io.LimitReader(resp.Body, MaxErrorBodyBytes))
		ce := &ClientError{
			Code:       codeForResponse(status, body),
			Message:    fmt.Sprintf("http error %d", status),
			StatusCode: status,
			Body:       strings.TrimSpace(strings.ToValidUTF8(string(body), "")),
		}
		switch {
		case status == http.StatusNotFound:
			if looksLikeJSON(resp.Header.Get("Content-Type"), body) {
				ce.Code = CodeNotFound
				ce.Message = "server has no such asset (http error 404)"
			} else {
				ce.Code = CodeServerUnsupported
				ce.Message = "server does not support the asset content endpoint (http error 404)"
			}
		case status == http.StatusRequestedRangeNotSatisfiable && offset > 0:
			// "bytes */N" with N == offset: the caller already holds it all.
			if n, ok := parseContentRangeTotal(resp.Header.Get("Content-Range")); ok && n == offset {
				if tw, ok := w.(TotalSetter); ok {
					tw.SetTotal(n)
				}
				return status, n, hash, nil
			}
			ce.Message = "offset is past the end of the content (http error 416)"
			ce.Cause = ErrRestartDownload
		}
		return status, 0, "", ce
	}

	if mt, _, _ := mime.ParseMediaType(resp.Header.Get("Content-Type")); mt == "text/html" || mt == "application/xhtml+xml" {
		body, _ := io.ReadAll(io.LimitReader(resp.Body, MaxErrorBodyBytes))
		return status, 0, "", &ClientError{
			Code:       CodeServerUnsupported,
			Message:    "server does not support the asset content endpoint (HTML response)",
			StatusCode: status,
			Body:       strings.TrimSpace(strings.ToValidUTF8(string(body), "")),
		}
	}

	var total int64
	switch {
	case offset > 0 && status == http.StatusOK:
		return status, 0, "", &ClientError{
			Code:       CodeNetworkError,
			Message:    "server ignored the Range request",
			StatusCode: status,
			Cause:      ErrRestartDownload,
		}
	case status == http.StatusPartialContent:
		start, n, ok := parseContentRange(resp.Header.Get("Content-Range"))
		if !ok || offset == 0 || start != offset {
			return status, 0, "", &ClientError{
				Code:       CodeNetworkError,
				Message:    "server answered 206 with an unexpected Content-Range",
				StatusCode: status,
			}
		}
		total = n
	case status == http.StatusOK:
		if resp.ContentLength > 0 {
			total = resp.ContentLength
		}
	default:
		return status, 0, "", &ClientError{
			Code:       CodeNetworkError,
			Message:    fmt.Sprintf("unexpected http status %d", status),
			StatusCode: status,
		}
	}
	if tw, ok := w.(TotalSetter); ok {
		tw.SetTotal(total)
	}
	if _, err := io.Copy(w, resp.Body); err != nil {
		return status, 0, "", &ClientError{Code: CodeNetworkError, Message: "read content failed", Cause: err}
	}
	return status, total, hash, nil
}

// parseContentRange parses "bytes <start>-<end>/<total>"; total is 0 when the
// server sent "*".
func parseContentRange(h string) (start, total int64, ok bool) {
	rest, found := strings.CutPrefix(strings.TrimSpace(h), "bytes ")
	if !found {
		return 0, 0, false
	}
	span, size, found := strings.Cut(rest, "/")
	if !found {
		return 0, 0, false
	}
	from, _, found := strings.Cut(span, "-")
	if !found {
		return 0, 0, false
	}
	start, err := strconv.ParseInt(strings.TrimSpace(from), 10, 64)
	if err != nil || start < 0 {
		return 0, 0, false
	}
	if size = strings.TrimSpace(size); size != "*" {
		if total, err = strconv.ParseInt(size, 10, 64); err != nil || total < 0 {
			return 0, 0, false
		}
	}
	return start, total, true
}

// parseContentRangeTotal parses the unsatisfied form "bytes */<total>".
func parseContentRangeTotal(h string) (int64, bool) {
	rest, found := strings.CutPrefix(strings.TrimSpace(h), "bytes */")
	if !found {
		return 0, false
	}
	n, err := strconv.ParseInt(strings.TrimSpace(rest), 10, 64)
	return n, err == nil && n >= 0
}
