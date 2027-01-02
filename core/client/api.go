package client

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"mime"
	"net/http"
	"net/url"
	"regexp"
	"runtime"
	"strconv"
	"strings"
	"time"

	"github.com/google/uuid"
)

// Handshake performs agent handshake against POST /api/v1/agent/handshake.
func (c *Client) Handshake(ctx context.Context, lastProcessedEventUUID string) (*HandshakeResponse, error) {
	reqBody := HandshakeRequest{
		AgentID:                c.agentID,
		ClientVersion:          c.Version(),
		LastProcessedEventUUID: lastProcessedEventUUID,
	}

	var resp HandshakeResponse
	usedKey, err := c.postJSONWithKey(ctx, handshakePath, reqBody, &resp)
	if err != nil {
		return nil, wrapCallError("handshake failed", err)
	}
	c.markHandshake()
	// Before any key rotation below. A request signed with a key that has
	// since been replaced says nothing about the pairing.
	if c.serverObserver != nil && usedKey == c.CurrentKey() {
		c.serverObserver(resp.ServerID, usedKey)
	}
	c.recordMinClientVersion(resp.MinClientVersion)
	c.recordDeleteAction(resp.DeleteAction, resp.DeleteDefault)
	c.recordPendingRemovals(resp.PendingRemovalsCount)
	c.recordFailedEvents(resp.FailedEventsCount)
	c.recordIngestTarget(resp.IngestTarget)
	// A rotated key (branchDAM S13) is stored through the KeyStore,
	// switched to and adopted right here; the confirming handshake's
	// response replaces this one. See keyrotation.go.
	if resp.PendingRotation == nil {
		// No rotation pending: nothing left to re-pair for.
		c.setRepairDeadline(0)
	} else if confirmed := c.adoptRotation(ctx, reqBody, usedKey, resp.PendingRotation); confirmed != nil {
		return confirmed, nil
	}
	return &resp, nil
}

// SubmitEvent dispatches an agent lifecycle or lineage event to POST /api/v1/agent/events.
// If eventUUID is provided, it is reused for transport-level idempotency on retries;
// otherwise a fresh UUIDv7 is minted.
func (c *Client) SubmitEvent(ctx context.Context, eventUUID, eventType, payloadJSON string) (*AgentEventResponse, error) {
	if eventUUID == "" {
		u, err := uuid.NewV7()
		if err != nil {
			u = uuid.New()
		}
		eventUUID = u.String()
	}

	reqBody := AgentEventRequest{
		EventUUID: eventUUID,
		AgentID:   c.agentID,
		EventType: eventType,
		Payload:   payloadJSON,
	}

	var resp AgentEventResponse
	if err := c.postJSON(ctx, "/api/v1/agent/events", reqBody, &resp); err != nil {
		return nil, wrapCallError("submit event failed", err)
	}
	return &resp, nil
}

// MaxNodeStatusBatch is the largest number of node UUIDs the server accepts
// in one POST /api/v1/agent/node-status request (branchDAM's
// agentNodeStatusMaxUUIDs). A larger request is rejected outright with a
// 400, so GetNodeStatuses splits its input into chunks of at most this size.
const MaxNodeStatusBatch = 400

// GetNodeStatuses queries verification state, tier and lifecycle state for
// nodes via POST /api/v1/agent/node-status. The input is sent in chunks of at
// most MaxNodeStatusBatch UUIDs and the per-chunk results are concatenated in
// request order. An empty input returns an empty result without a request
// (the server rejects an empty nodeUuids list). Any chunk failing fails the
// whole call: a partial answer must never be mistaken for a complete one.
func (c *Client) GetNodeStatuses(ctx context.Context, nodeUUIDs []string) ([]NodeStatusItem, error) {
	if len(nodeUUIDs) == 0 {
		return []NodeStatusItem{}, nil
	}

	out := make([]NodeStatusItem, 0, len(nodeUUIDs))
	for start := 0; start < len(nodeUUIDs); start += MaxNodeStatusBatch {
		end := min(start+MaxNodeStatusBatch, len(nodeUUIDs))
		reqBody := NodeStatusRequest{
			NodeUUIDs: nodeUUIDs[start:end],
		}

		var resp NodeStatusResponse
		if err := c.postJSON(ctx, "/api/v1/agent/node-status", reqBody, &resp); err != nil {
			return nil, wrapCallError("get node status failed", err)
		}
		out = append(out, resp.Statuses...)
	}
	return out, nil
}

// SendTelemetry dispatches mobile storage telemetry via POST /api/v1/agent/telemetry.
func (c *Client) SendTelemetry(ctx context.Context, telemetry MobileTelemetry) error {
	agentID := c.agentID
	if agentID == "" {
		agentID = telemetry.DeviceID
	}
	clientVersion := c.clientVersion
	if clientVersion == "" {
		clientVersion = telemetry.ClientVersion
	}
	if clientVersion == "" {
		clientVersion = "0.1.0"
	}
	ts := telemetry.TimestampUnix
	if ts <= 0 {
		ts = time.Now().Unix()
	}

	mountPath := telemetry.MountPath
	if mountPath == "" {
		if strings.EqualFold(telemetry.Platform, "android") {
			mountPath = DefaultAndroidMountPath
		} else if strings.EqualFold(telemetry.Platform, "ios") || runtime.GOOS == "darwin" || runtime.GOOS == "ios" {
			mountPath = DefaultIOSMountPath
		} else {
			mountPath = DefaultAndroidMountPath
		}
	}

	payload := TelemetryInput{
		AgentID:       agentID,
		ClientVersion: clientVersion,
		TimestampUnix: ts,
		ScratchStorage: ScratchStorageDTO{
			MountPath:     mountPath,
			TotalBytes:    telemetry.TotalBytes,
			FreeBytes:     telemetry.FreeBytes,
			UsedBytes:     telemetry.UsedBytes,
			PrunableBytes: telemetry.SafeToFreeBytes,
		},
		Mobile: &MobileBlockDTO{
			PendingQueueCount: telemetry.PendingQueueCount,
			FailedQueueCount:  telemetry.FailedQueueCount,
			BackedUpBytes:     telemetry.BackedUpBytes,
			BackedUpCount:     telemetry.BackedUpCount,
			SafeToFreeBytes:   telemetry.SafeToFreeBytes,
			SafeToFreeCount:   telemetry.SafeToFreeCount,
			BatteryLevel:      min(max(telemetry.BatteryLevel, 0), 100),
			IsCharging:        telemetry.IsCharging,
			NetworkType:       NormalizeNetworkType(telemetry.NetworkType),
		},
	}

	var resp map[string]any
	if err := c.postJSON(ctx, "/api/v1/agent/telemetry", payload, &resp); err != nil {
		return wrapCallError("send telemetry failed", err)
	}
	return nil
}

// wrapCallError wraps a low-level error with a call-site prefix while
// preserving a *ClientError inner type so callers can errors.As to it.
// Returns the prefix-wrapped *ClientError directly when the inner error
// is already a *ClientError.
func wrapCallError(prefix string, err error) error {
	var ce *ClientError
	if errors.As(err, &ce) {
		// Replace the message with the prefix context but keep the
		// structured Code so the branchdam FFI can still match on it.
		return &ClientError{
			Code:       ce.Code,
			Message:    prefix + ": " + ce.Message,
			Cause:      ce.Cause,
			StatusCode: ce.StatusCode,
			Body:       ce.Body,
			ServerCode: ce.ServerCode,
		}
	}
	return fmt.Errorf("%s: %w", prefix, err)
}

// readResponseBody reads at most MaxResponseBodyBytes+1 bytes from r so
// the caller can detect an oversized response. Returns
// CodeResponseTooLarge if the body exceeds the limit.
func readResponseBody(r io.Reader) ([]byte, error) {
	limited := io.LimitReader(r, MaxResponseBodyBytes+1)
	body, err := io.ReadAll(limited)
	if err != nil {
		return nil, err
	}
	if int64(len(body)) > MaxResponseBodyBytes {
		return nil, &ClientError{
			Code:    CodeResponseTooLarge,
			Message: fmt.Sprintf("response body exceeds %d bytes", MaxResponseBodyBytes),
		}
	}
	return body, nil
}

// doRequest is the shared HTTP lifecycle for postJSON and get. It builds
// the request, attaches signing headers, executes, reads the response,
// and unmarshals into out. bodyReader is nil for GET requests.
func (c *Client) doRequest(ctx context.Context, method, path string, bodyReader io.Reader, bodyBytes []byte, out any) error {
	_, err := c.doRequestWithKey(ctx, method, path, bodyReader != nil, bodyBytes, out)
	return err
}

// doRequestWithKey runs doRequest's lifecycle and returns the API key the
// final attempt used. After each response observeAuth may ask for one
// retry with a different key: when a freshly rotated key is refused, or
// when the key changed while the request was in flight. The body is
// rebuilt from bodyBytes for the retry.
func (c *Client) doRequestWithKey(ctx context.Context, method, path string, hasBody bool, bodyBytes []byte, out any) (string, error) {
	key := c.currentKey()
	for attempt := 0; ; attempt++ {
		var bodyReader io.Reader
		if hasBody {
			bodyReader = bytes.NewReader(bodyBytes)
		}
		status, err := c.sendOnce(ctx, method, path, key, bodyReader, bodyBytes, out)
		if status != 0 {
			if retry := c.observeAuth(ctx, key, status); retry != "" && retry != key && attempt == 0 {
				key = retry
				continue
			}
		}
		return key, err
	}
}

// newSignedRequest builds a request for path with apiKey's headers and the
// replay-protection signature. Every agent request, JSON or streamed, goes
// through it so they all sign the same way with the one key the caller read.
func (c *Client) newSignedRequest(ctx context.Context, method, path, apiKey string, bodyReader io.Reader, bodyBytes []byte) (*http.Request, error) {
	req, err := http.NewRequestWithContext(ctx, method, c.baseURL+path, bodyReader)
	if err != nil {
		return nil, fmt.Errorf("create request failed: %w", err)
	}
	c.setHeaders(req, apiKey)
	if method == http.MethodGet {
		req.Header.Del("Content-Type")
	}

	timestamp, nonce, rerr := newReplayProtectionFields()
	if rerr != nil {
		return nil, fmt.Errorf("build replay protection fields: %w", rerr)
	}
	req.Header.Set("X-Timestamp", timestamp)
	req.Header.Set("X-Nonce", nonce)
	req.Header.Set("X-Signature", signRequest(apiKey, req.Method, path, nonce, timestamp, bodyBytes))
	return req, nil
}

// sendOnce performs one round trip with apiKey. It returns the HTTP status
// (0 when no response arrived) and the same errors doRequest documents.
func (c *Client) sendOnce(ctx context.Context, method, path, apiKey string, bodyReader io.Reader, bodyBytes []byte, out any) (int, error) {
	req, err := c.newSignedRequest(ctx, method, path, apiKey, bodyReader, bodyBytes)
	if err != nil {
		return 0, err
	}

	resp, err := c.httpClient.Do(req)
	if err != nil {
		return 0, &ClientError{
			Code:    CodeNetworkError,
			Message: "http execute failed",
			Cause:   err,
		}
	}
	defer resp.Body.Close()

	respBody, err := readResponseBody(resp.Body)
	if err != nil {
		// Surface ClientError directly (preserves the Code) rather than
		// wrapping it; the branchdam FFI layer maps Code to its own.
		if ce, ok := err.(*ClientError); ok {
			return resp.StatusCode, ce
		}
		return resp.StatusCode, fmt.Errorf("read response failed: %w", err)
	}

	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		body := respBody
		if len(body) > MaxErrorBodyBytes {
			body = body[:MaxErrorBodyBytes]
		}
		return resp.StatusCode, &ClientError{
			Code:       codeForResponse(resp.StatusCode, respBody),
			Message:    fmt.Sprintf("http error %d", resp.StatusCode),
			StatusCode: resp.StatusCode,
			Body:       strings.TrimSpace(strings.ToValidUTF8(string(body), "")),
			ServerCode: parseServerCode(respBody),
		}
	}

	if out != nil && len(respBody) > 0 {
		if err := json.Unmarshal(respBody, out); err != nil {
			uerr := &unmarshalError{err: err}
			if !looksLikeJSON(resp.Header.Get("Content-Type"), respBody) {
				uerr.nonJSON = true
				uerr.status = resp.StatusCode
				body := respBody
				if len(body) > MaxErrorBodyBytes {
					body = body[:MaxErrorBodyBytes]
				}
				uerr.body = strings.TrimSpace(strings.ToValidUTF8(string(body), ""))
			}
			return resp.StatusCode, uerr
		}
	}

	return resp.StatusCode, nil
}

// unmarshalError is sendOnce's failure to decode a 2xx body. Its text is the
// historical "unmarshal response failed: ..." so every caller keeps today's
// error; only ListAssetsPage and ListCollections inspect nonJSON to report SERVER_UNSUPPORTED.
type unmarshalError struct {
	err     error
	nonJSON bool // Content-Type is not JSON, or the body starts with '<'
	status  int
	body    string
}

func (e *unmarshalError) Error() string { return "unmarshal response failed: " + e.err.Error() }
func (e *unmarshalError) Unwrap() error { return e.err }

// looksLikeJSON reports false for a response that is evidently not JSON: a
// Content-Type other than application/json or a +json type such as the
// server's application/problem+json envelope (parameters ignored), or a body
// whose first non-space byte is '<' (an HTML page).
func looksLikeJSON(contentType string, body []byte) bool {
	mt, _, err := mime.ParseMediaType(contentType)
	if err != nil || (mt != "application/json" && !strings.HasSuffix(mt, "+json")) {
		return false
	}
	trimmed := bytes.TrimLeft(body, " \t\r\n")
	return len(trimmed) == 0 || trimmed[0] != '<'
}

func (c *Client) postJSON(ctx context.Context, path string, reqData any, respData any) error {
	_, err := c.postJSONWithKey(ctx, path, reqData, respData)
	return err
}

// postJSONWithKey is postJSON that also returns the API key the request
// was finally sent with (Handshake opens a sealed rotated key with it).
func (c *Client) postJSONWithKey(ctx context.Context, path string, reqData any, respData any) (string, error) {
	jsonData, err := json.Marshal(reqData)
	if err != nil {
		return "", fmt.Errorf("marshal request failed: %w", err)
	}
	return c.doRequestWithKey(ctx, http.MethodPost, path, true, jsonData, respData)
}

// PutImportRun reports (or updates) one import run through
// PUT /api/v1/agent/imports/{runId}.
func (c *Client) PutImportRun(ctx context.Context, runID string, report ImportRunReport) error {
	body, err := json.Marshal(report)
	if err != nil {
		return fmt.Errorf("marshal request failed: %w", err)
	}
	path := "/api/v1/agent/imports/" + url.PathEscape(runID)
	_, err = c.doRequestWithKey(ctx, http.MethodPut, path, true, body, nil)
	return err
}

// CheckContent calls GET /api/v1/agent/check-content.
// fastHash is optional (empty string = skip fast pre-screen).
// Returns (result, nil) on success; (zero, err) on network failure.
// Callers treat any network error as "not found" (fail-open) so ingest
// proceeds rather than blocking on server unavailability.
func (c *Client) CheckContent(ctx context.Context, fastHash, fullHash string) (ContentCheckResult, error) {
	params := url.Values{}
	if fastHash != "" {
		params.Set("fastHash", fastHash)
	}
	if fullHash != "" {
		params.Set("fullHash", fullHash)
	}
	path := "/api/v1/agent/check-content"
	if q := params.Encode(); q != "" {
		path += "?" + q
	}
	var out ContentCheckResult
	if err := c.doRequest(ctx, http.MethodGet, path, nil, nil, &out); err != nil {
		return ContentCheckResult{}, err
	}
	return out, nil
}

// MaxAssetPageSize is the largest page the server's asset list accepts.
const MaxAssetPageSize = 500

// maxAssetPages bounds ListAssets: 40 pages of MaxAssetPageSize is 20,000
// assets, far past what the gallery shows, so a server that keeps handing
// out cursors cannot hold the call open without end.
const maxAssetPages = 40

// ListAssetsPage calls GET /api/v1/agent/assets once. cursor is the previous
// page's NextCursor ("" for the first page), limit the page size (0 = the
// server's default) and query an optional file-name substring.
func (c *Client) ListAssetsPage(ctx context.Context, cursor string, limit int, query string) (AssetListPage, error) {
	params := url.Values{}
	if cursor != "" {
		params.Set("cursor", cursor)
	}
	if limit > 0 {
		params.Set("limit", strconv.Itoa(limit))
	}
	if query != "" {
		params.Set("q", query)
	}
	path := "/api/v1/agent/assets"
	if q := params.Encode(); q != "" {
		path += "?" + q
	}
	var out AssetListPage
	if err := c.doRequest(ctx, http.MethodGet, path, nil, nil, &out); err != nil {
		// A server that predates the list route answers 404. Only this
		// route reads it as "too old"; other endpoints keep CodeForStatus.
		var ce *ClientError
		if errors.As(err, &ce) && ce.StatusCode == http.StatusNotFound {
			return AssetListPage{}, &ClientError{
				Code:       CodeServerUnsupported,
				Message:    "server does not support the asset list endpoint (http error 404)",
				Cause:      ce.Cause,
				StatusCode: ce.StatusCode,
				Body:       ce.Body,
				ServerCode: ce.ServerCode,
			}
		}
		// A server without the route may answer 200 with its web app's
		// HTML (SPA catch-all), as may a proxy or captive portal. An
		// empty 200 body is not decoded at all (sendOnce skips it), so it
		// still reads as an empty page; that edge is deliberately left alone.
		var ue *unmarshalError
		if errors.As(err, &ue) && ue.nonJSON {
			return AssetListPage{}, &ClientError{
				Code:       CodeServerUnsupported,
				Message:    "server does not support the asset list endpoint (non-JSON response)",
				StatusCode: ue.status,
				Body:       ue.body,
			}
		}
		return AssetListPage{}, err
	}
	return out, nil
}

// ListCollections calls GET /api/v1/agent/collections: the saved searches the
// device's owner can see, with their capture-date bounds. A 401 or 403 is
// AUTH_FAILED. A server without the route (404, or an HTML 200 from its web
// app, a proxy or a captive portal) is SERVER_UNSUPPORTED. An empty list is
// returned as a non-nil empty slice.
func (c *Client) ListCollections(ctx context.Context) ([]Collection, error) {
	var out CollectionListResponse
	if err := c.doRequest(ctx, http.MethodGet, "/api/v1/agent/collections", nil, nil, &out); err != nil {
		var ce *ClientError
		if errors.As(err, &ce) && ce.StatusCode == http.StatusNotFound {
			return nil, &ClientError{
				Code:       CodeServerUnsupported,
				Message:    "server does not support the collections endpoint (http error 404)",
				Cause:      ce.Cause,
				StatusCode: ce.StatusCode,
				Body:       ce.Body,
				ServerCode: ce.ServerCode,
			}
		}
		var ue *unmarshalError
		if errors.As(err, &ue) && ue.nonJSON {
			return nil, &ClientError{
				Code:       CodeServerUnsupported,
				Message:    "server does not support the collections endpoint (non-JSON response)",
				StatusCode: ue.status,
				Body:       ue.body,
			}
		}
		return nil, err
	}
	if out.Items == nil {
		return []Collection{}, nil
	}
	return out.Items, nil
}

// ListAssets follows NextCursor from the first page until the server reports
// the last one, or until maxAssetPages pages have been read (the result is
// then truncated, newest first). truncated is true only when the page cap
// was reached while the server still offered a new cursor (a cursor cycle
// also ends the walk early but is not reported as truncated), so the caller can
// say the list is a lower bound. An error on any page fails the whole call:
// a partial list would read as "the server holds only these".
func (c *Client) ListAssets(ctx context.Context, query string) (items []AssetListItem, truncated bool, err error) {
	var all []AssetListItem
	cursor := ""
	seen := map[string]bool{}
	for page := 0; page < maxAssetPages; page++ {
		truncated = false
		res, err := c.ListAssetsPage(ctx, cursor, MaxAssetPageSize, query)
		if err != nil {
			return nil, false, err
		}
		all = append(all, res.Items...)
		// A cursor seen before means the server is cycling: stop, rather
		// than append the same pages until maxAssetPages.
		if res.NextCursor == "" || seen[res.NextCursor] {
			break
		}
		seen[res.NextCursor] = true
		cursor = res.NextCursor
		truncated = true
	}
	return all, truncated, nil
}

// ErrAssetNotFound is GetAssetDetail's answer when the server says no such
// live asset exists: a 404 whose body is the agent JSON error envelope.
var ErrAssetNotFound = errors.New("asset not found")

// isJSONObject reports whether body is a JSON object (the agent error
// envelope), as opposed to text/plain or an HTML page.
func isJSONObject(body string) bool {
	var m map[string]json.RawMessage
	return json.Unmarshal([]byte(body), &m) == nil && m != nil
}

// GetAssetDetail calls GET /api/v1/agent/assets/{nodeUUID}. A 404 whose body
// is the agent JSON error envelope returns ErrAssetNotFound; any other 404
// (text/plain) and a non-JSON 2xx (an old server's SPA HTML) are
// SERVER_UNSUPPORTED, because an older server answers both for a route it
// does not have. A 401 or 403 is AUTH_FAILED; a bad UUID is INVALID_INPUT.
func (c *Client) GetAssetDetail(ctx context.Context, nodeUUID string) (*AssetDetail, error) {
	if !uuidPattern.MatchString(nodeUUID) {
		return nil, &ClientError{Code: CodeInvalidInput, Message: "node uuid is not a UUID"}
	}
	path := "/api/v1/agent/assets/" + url.PathEscape(nodeUUID)
	var out AssetDetail
	if err := c.doRequest(ctx, http.MethodGet, path, nil, nil, &out); err != nil {
		var ce *ClientError
		if errors.As(err, &ce) && ce.StatusCode == http.StatusNotFound {
			if isJSONObject(ce.Body) {
				return nil, ErrAssetNotFound
			}
			return nil, &ClientError{
				Code:       CodeServerUnsupported,
				Message:    "server does not support the asset detail endpoint (http error 404)",
				Cause:      ce.Cause,
				StatusCode: ce.StatusCode,
				Body:       ce.Body,
				ServerCode: ce.ServerCode,
			}
		}
		var ue *unmarshalError
		if errors.As(err, &ue) && ue.nonJSON {
			return nil, &ClientError{
				Code:       CodeServerUnsupported,
				Message:    "server does not support the asset detail endpoint (non-JSON response)",
				StatusCode: ue.status,
				Body:       ue.body,
			}
		}
		return nil, err
	}
	// An empty 2xx body is not decoded (sendOnce skips it); it is no detail.
	if out.NodeUUID == "" {
		return nil, &ClientError{
			Code:    CodeServerUnsupported,
			Message: "server answered the asset detail endpoint without a node",
		}
	}
	return &out, nil
}

// MaxThumbnailBytes caps the thumbnail body FetchThumbnail writes. The
// server's thumbnails are small JPEGs; anything larger is refused rather than
// buffered or stored.
const MaxThumbnailBytes = 4 << 20 // 4 MiB

var uuidPattern = regexp.MustCompile(`^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$`)

// ValidNodeUUID reports whether s is a canonical node UUID. It is the one
// check the client's asset routes and the binding's download share.
func ValidNodeUUID(s string) bool { return uuidPattern.MatchString(s) }

// FetchThumbnail calls GET /api/v1/agent/assets/{nodeUUID}/thumbnail and
// streams the image to w (at most MaxThumbnailBytes; the body is never
// buffered or JSON-decoded). found is false with a nil error when the server
// answers 404 (no ready thumbnail, or the node is not listable). A 401 or 403
// is AUTH_FAILED; a 2xx that is not image/* (an old server's SPA HTML, a
// proxy page) is SERVER_UNSUPPORTED; a body over the cap is
// RESPONSE_TOO_LARGE; other failures are NETWORK_ERROR. Nothing is written to
// w unless the response is a 2xx image, but a body that then fails midway
// leaves a partial write: the caller must discard w's target on any error.
func (c *Client) FetchThumbnail(ctx context.Context, nodeUUID string, w io.Writer) (found bool, err error) {
	if !uuidPattern.MatchString(nodeUUID) {
		return false, &ClientError{Code: CodeInvalidInput, Message: "node uuid is not a UUID"}
	}
	path := "/api/v1/agent/assets/" + url.PathEscape(nodeUUID) + "/thumbnail"
	key := c.currentKey()
	for attempt := 0; ; attempt++ {
		status, found, err := c.fetchThumbnailOnce(ctx, path, key, w)
		if status != 0 {
			if retry := c.observeAuth(ctx, key, status); retry != "" && retry != key && attempt == 0 {
				key = retry
				continue
			}
		}
		return found, err
	}
}

func (c *Client) fetchThumbnailOnce(ctx context.Context, path, apiKey string, w io.Writer) (int, bool, error) {
	req, err := c.newSignedRequest(ctx, http.MethodGet, path, apiKey, nil, nil)
	if err != nil {
		return 0, false, err
	}
	req.Header.Set("Accept", "image/*")
	resp, err := c.httpClient.Do(req)
	if err != nil {
		return 0, false, &ClientError{Code: CodeNetworkError, Message: "http execute failed", Cause: err}
	}
	defer resp.Body.Close()

	if resp.StatusCode == http.StatusNotFound {
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, MaxResponseBodyBytes))
		return resp.StatusCode, false, nil
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		body, _ := io.ReadAll(io.LimitReader(resp.Body, MaxErrorBodyBytes))
		return resp.StatusCode, false, &ClientError{
			Code:       codeForResponse(resp.StatusCode, body),
			Message:    fmt.Sprintf("http error %d", resp.StatusCode),
			StatusCode: resp.StatusCode,
			Body:       strings.TrimSpace(strings.ToValidUTF8(string(body), "")),
		}
	}
	mt, _, _ := mime.ParseMediaType(resp.Header.Get("Content-Type"))
	if !strings.HasPrefix(mt, "image/") {
		body, _ := io.ReadAll(io.LimitReader(resp.Body, MaxErrorBodyBytes))
		return resp.StatusCode, false, &ClientError{
			Code:       CodeServerUnsupported,
			Message:    "server does not support the thumbnail endpoint (non-image response)",
			StatusCode: resp.StatusCode,
			Body:       strings.TrimSpace(strings.ToValidUTF8(string(body), "")),
		}
	}
	if _, err := io.Copy(w, io.LimitReader(resp.Body, MaxThumbnailBytes)); err != nil {
		return resp.StatusCode, false, &ClientError{Code: CodeNetworkError, Message: "read thumbnail failed", Cause: err}
	}
	// One more byte means the body is over the cap; it is never written to w.
	var extra [1]byte
	if n, _ := resp.Body.Read(extra[:]); n > 0 {
		return resp.StatusCode, false, &ClientError{
			Code:    CodeResponseTooLarge,
			Message: fmt.Sprintf("thumbnail exceeds %d bytes", MaxThumbnailBytes),
		}
	}
	return resp.StatusCode, true, nil
}

// MaxRemovalPageSize is the largest page the server's removal list accepts,
// and the most results one ack takes.
const MaxRemovalPageSize = 500

// ListRemovalsPage calls GET /api/v1/agent/removals once: cursor is the
// previous page's NextCursor ("" for the first), limit the page size (0 = the
// server's default).
func (c *Client) ListRemovalsPage(ctx context.Context, cursor string, limit int) (RemovalList, error) {
	params := url.Values{}
	if cursor != "" {
		params.Set("cursor", cursor)
	}
	if limit > 0 {
		params.Set("limit", strconv.Itoa(limit))
	}
	path := "/api/v1/agent/removals"
	if q := params.Encode(); q != "" {
		path += "?" + q
	}
	var out RemovalList
	if err := c.doRequest(ctx, http.MethodGet, path, nil, nil, &out); err != nil {
		return RemovalList{}, wrapCallError("list removals failed", err)
	}
	return out, nil
}

// maxRemovalPages bounds ListRemovals: 40 pages of MaxRemovalPageSize, so a
// server that keeps handing out cursors cannot hold the call open.
const maxRemovalPages = 40

// ListRemovals returns every pending removal, following the cursor. A page
// that fails fails the call: a partial list must never be taken for the
// whole (the caller drops local rows the list no longer names).
func (c *Client) ListRemovals(ctx context.Context) ([]Removal, error) {
	var all []Removal
	cursor := ""
	seen := map[string]bool{}
	for range maxRemovalPages {
		page, err := c.ListRemovalsPage(ctx, cursor, MaxRemovalPageSize)
		if err != nil {
			return nil, err
		}
		all = append(all, page.Items...)
		if page.NextCursor == "" {
			return all, nil
		}
		if seen[page.NextCursor] {
			return nil, fmt.Errorf("list removals: server repeated cursor %q", page.NextCursor)
		}
		seen[page.NextCursor] = true
		cursor = page.NextCursor
	}
	return nil, fmt.Errorf("list removals: more than %d pages", maxRemovalPages)
}

// AckRemovals calls POST /api/v1/agent/removals/ack with one result per
// removal handled, in chunks of MaxRemovalPageSize. The server ignores ids
// that are not this device's pending rows, so a repeated ack is harmless.
func (c *Client) AckRemovals(ctx context.Context, results []RemovalResult) error {
	for start := 0; start < len(results); start += MaxRemovalPageSize {
		end := min(start+MaxRemovalPageSize, len(results))
		body := RemovalAck{Results: results[start:end]}
		if err := c.postJSON(ctx, "/api/v1/agent/removals/ack", body, nil); err != nil {
			return wrapCallError("ack removals failed", err)
		}
	}
	return nil
}
