package client

import (
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"crypto/tls"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"testing"

	"github.com/google/uuid"
)

func TestClientHandshake(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/agent/handshake" {
			http.NotFound(w, r)
			return
		}
		if r.Header.Get("X-API-Key") != "secret-key" {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}

		var req HandshakeRequest
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, "bad request", http.StatusBadRequest)
			return
		}

		if req.AgentID != "pixel-fold-01" {
			t.Errorf("unexpected agent ID: %s", req.AgentID)
		}

		resp := HandshakeResponse{
			OK:                 true,
			ServerVersion:      "0.1.0",
			ServerTimeUnix:     1724000000,
			PendingEventsCount: 0,
			NamingTemplate:     "{yyyy}/{yyyy}-{mm}-{dd}_{camera_model}/{original_name}",
		}
		_ = json.NewEncoder(w).Encode(resp)
	}))
	defer server.Close()

	c := New(Config{
		BaseURL:       server.URL,
		APIKey:        "secret-key",
		AgentID:       "pixel-fold-01",
		ClientVersion: "0.1.0",
	})

	res, err := c.Handshake(context.Background(), "")
	if err != nil {
		t.Fatalf("Handshake failed: %v", err)
	}
	if !res.OK || res.ServerVersion != "0.1.0" || res.NamingTemplate != "{yyyy}/{yyyy}-{mm}-{dd}_{camera_model}/{original_name}" {
		t.Fatalf("unexpected handshake response: %+v", res)
	}
}

func TestGetNodeStatuses(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/agent/node-status" {
			http.NotFound(w, r)
			return
		}
		resp := NodeStatusResponse{
			Statuses: []NodeStatusItem{
				{
					NodeUUID: "node-1",
					Found:    true,
					Tier:     "TIER3_MASTER_ARCHIVE",
					Verified: true,
				},
			},
		}
		_ = json.NewEncoder(w).Encode(resp)
	}))
	defer server.Close()

	c := New(Config{BaseURL: server.URL, APIKey: "key", AgentID: "agent-1"})
	statuses, err := c.GetNodeStatuses(context.Background(), []string{"node-1"})
	if err != nil {
		t.Fatalf("GetNodeStatuses failed: %v", err)
	}
	if len(statuses) != 1 || !statuses[0].Verified || statuses[0].Tier != "TIER3_MASTER_ARCHIVE" {
		t.Fatalf("unexpected statuses: %+v", statuses)
	}
}

// TestGetNodeStatuses_DecodesLifecycleState: the reclaim gate depends on
// lifecycleState, so the DTO must decode it from the server's response.
func TestGetNodeStatuses_DecodesLifecycleState(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = io.WriteString(w, `{"statuses":[{"nodeUuid":"n1","found":true,"lifecycleState":"TRASHED","tier":"TIER3_MASTER_ARCHIVE","verified":true}]}`)
	}))
	defer server.Close()

	c := New(Config{BaseURL: server.URL, APIKey: "key", AgentID: "agent-1"})
	statuses, err := c.GetNodeStatuses(context.Background(), []string{"n1"})
	if err != nil {
		t.Fatalf("GetNodeStatuses failed: %v", err)
	}
	if len(statuses) != 1 || statuses[0].LifecycleState != "TRASHED" {
		t.Fatalf("lifecycleState not decoded: %+v", statuses)
	}
}

// nodeStatusEchoServer answers node-status like branchDAM does (one entry
// per requested UUID, 400 for an empty or >400-UUID request) and records
// each request's size. failOnCall > 0 makes that call (1-based) return 500.
func nodeStatusEchoServer(t *testing.T, failOnCall int) (*httptest.Server, *[]int) {
	t.Helper()
	sizes := []int{}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var req NodeStatusRequest
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		sizes = append(sizes, len(req.NodeUUIDs))
		if failOnCall > 0 && len(sizes) == failOnCall {
			w.WriteHeader(http.StatusInternalServerError)
			return
		}
		if len(req.NodeUUIDs) == 0 || len(req.NodeUUIDs) > 400 {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		out := make([]NodeStatusItem, 0, len(req.NodeUUIDs))
		for _, id := range req.NodeUUIDs {
			out = append(out, NodeStatusItem{NodeUUID: id, Found: true})
		}
		_ = json.NewEncoder(w).Encode(NodeStatusResponse{Statuses: out})
	}))
	t.Cleanup(srv.Close)
	return srv, &sizes
}

func makeNodeUUIDs(n int) []string {
	ids := make([]string, n)
	for i := range ids {
		ids[i] = uuid.NewString()
	}
	return ids
}

// TestGetNodeStatuses_BatchesAt400: the server rejects more than 400 UUIDs
// per request, so 401 UUIDs must be split into two requests (400 + 1) and
// the results concatenated in input order.
func TestGetNodeStatuses_BatchesAt400(t *testing.T) {
	srv, sizes := nodeStatusEchoServer(t, 0)
	c := New(Config{BaseURL: srv.URL, APIKey: "key", AgentID: "agent-1"})

	ids := makeNodeUUIDs(MaxNodeStatusBatch + 1)
	statuses, err := c.GetNodeStatuses(context.Background(), ids)
	if err != nil {
		t.Fatalf("GetNodeStatuses failed: %v", err)
	}
	if got := *sizes; len(got) != 2 || got[0] != 400 || got[1] != 1 {
		t.Fatalf("request sizes = %v, want [400 1]", got)
	}
	if len(statuses) != len(ids) {
		t.Fatalf("got %d statuses, want %d", len(statuses), len(ids))
	}
	for i, st := range statuses {
		if st.NodeUUID != ids[i] {
			t.Fatalf("status %d NodeUUID = %q, want %q", i, st.NodeUUID, ids[i])
		}
	}
}

// TestGetNodeStatuses_ExactBatchIsOneRequest: exactly 400 UUIDs is one
// request, not two.
func TestGetNodeStatuses_ExactBatchIsOneRequest(t *testing.T) {
	srv, sizes := nodeStatusEchoServer(t, 0)
	c := New(Config{BaseURL: srv.URL, APIKey: "key", AgentID: "agent-1"})

	if _, err := c.GetNodeStatuses(context.Background(), makeNodeUUIDs(MaxNodeStatusBatch)); err != nil {
		t.Fatalf("GetNodeStatuses failed: %v", err)
	}
	if got := *sizes; len(got) != 1 || got[0] != 400 {
		t.Fatalf("request sizes = %v, want [400]", got)
	}
}

// TestGetNodeStatuses_EmptyInputSendsNoRequest: the server rejects an
// empty nodeUuids list, so an empty input must not hit the network.
func TestGetNodeStatuses_EmptyInputSendsNoRequest(t *testing.T) {
	srv, sizes := nodeStatusEchoServer(t, 0)
	c := New(Config{BaseURL: srv.URL, APIKey: "key", AgentID: "agent-1"})

	statuses, err := c.GetNodeStatuses(context.Background(), nil)
	if err != nil {
		t.Fatalf("GetNodeStatuses failed: %v", err)
	}
	if len(statuses) != 0 || len(*sizes) != 0 {
		t.Fatalf("statuses = %v, requests = %v; want none", statuses, *sizes)
	}
}

// TestGetNodeStatuses_FailedBatchFailsWholeCall: a partial answer must
// never be returned as if it were complete.
func TestGetNodeStatuses_FailedBatchFailsWholeCall(t *testing.T) {
	srv, _ := nodeStatusEchoServer(t, 2)
	c := New(Config{BaseURL: srv.URL, APIKey: "key", AgentID: "agent-1"})

	statuses, err := c.GetNodeStatuses(context.Background(), makeNodeUUIDs(MaxNodeStatusBatch+1))
	if err == nil {
		t.Fatalf("expected error when the second batch fails, got %d statuses", len(statuses))
	}
	if statuses != nil {
		t.Fatalf("expected nil statuses on error, got %d", len(statuses))
	}
}

func TestSendTelemetry(t *testing.T) {
	var received bool
	var receivedBody map[string]any
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/agent/telemetry" {
			http.NotFound(w, r)
			return
		}
		_ = json.NewDecoder(r.Body).Decode(&receivedBody)
		received = true
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "acknowledgedAtUnix": 1724000001})
	}))
	defer server.Close()

	c := New(Config{BaseURL: server.URL, APIKey: "key", AgentID: "agent-1", ClientVersion: "1.2.3"})
	err := c.SendTelemetry(context.Background(), MobileTelemetry{
		DeviceID:        "pixel-10-fold",
		Platform:        "android",
		TotalBytes:      256000000000,
		FreeBytes:       128000000000,
		UsedBytes:       128000000000,
		SafeToFreeBytes: 32000000000,
		BatteryLevel:    85,
		IsCharging:      true,
		TimestampUnix:   1724000000,
	})
	if err != nil {
		t.Fatalf("SendTelemetry failed: %v", err)
	}
	if !received {
		t.Fatal("expected telemetry to be received")
	}
	if receivedBody["agentId"] != "agent-1" {
		t.Errorf("agentId = %v, want agent-1", receivedBody["agentId"])
	}
	if receivedBody["clientVersion"] != "1.2.3" {
		t.Errorf("clientVersion = %v, want 1.2.3", receivedBody["clientVersion"])
	}
	scratch, ok := receivedBody["scratchStorage"].(map[string]any)
	if !ok || scratch["mountPath"] != DefaultMobileMountPath {
		t.Errorf("expected scratchStorage with mountPath '%s', got %v", DefaultMobileMountPath, receivedBody["scratchStorage"])
	}
	if scratch["totalBytes"] != float64(256000000000) {
		t.Errorf("totalBytes = %v, want 256000000000", scratch["totalBytes"])
	}
	if scratch["freeBytes"] != float64(128000000000) {
		t.Errorf("freeBytes = %v, want 128000000000", scratch["freeBytes"])
	}
	if scratch["usedBytes"] != float64(128000000000) {
		t.Errorf("usedBytes = %v, want 128000000000", scratch["usedBytes"])
	}
	if scratch["prunableBytes"] != float64(32000000000) {
		t.Errorf("prunableBytes = %v, want 32000000000", scratch["prunableBytes"])
	}
}

func TestSendTelemetry_DeviceIDAndVersionFallback(t *testing.T) {
	var receivedBody map[string]any
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/agent/telemetry" {
			http.NotFound(w, r)
			return
		}
		_ = json.NewDecoder(r.Body).Decode(&receivedBody)
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "acknowledgedAtUnix": 1724000001})
	}))
	defer server.Close()

	// When c.AgentID is empty, fall back to telemetry.DeviceID; when telemetry.ClientVersion is set, use it
	c := New(Config{BaseURL: server.URL, APIKey: "key"})
	err := c.SendTelemetry(context.Background(), MobileTelemetry{
		DeviceID:      "pixel-fallback",
		ClientVersion: "2.0.0-custom",
		TimestampUnix: 1724000000,
	})
	if err != nil {
		t.Fatalf("SendTelemetry failed: %v", err)
	}
	if receivedBody["agentId"] != "pixel-fallback" {
		t.Errorf("agentId = %v, want pixel-fallback", receivedBody["agentId"])
	}
	if receivedBody["clientVersion"] != "2.0.0-custom" {
		t.Errorf("clientVersion = %v, want 2.0.0-custom", receivedBody["clientVersion"])
	}
}

func TestSendTelemetry_PlatformMountPath(t *testing.T) {
	var receivedBody map[string]any
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewDecoder(r.Body).Decode(&receivedBody)
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "acknowledgedAtUnix": 1724000001})
	}))
	defer server.Close()

	c := New(Config{BaseURL: server.URL, APIKey: "key"})

	// 1. iOS platform reports DefaultIOSMountPath
	err := c.SendTelemetry(context.Background(), MobileTelemetry{
		DeviceID:      "iphone-16-pro",
		Platform:      "ios",
		TimestampUnix: 1724000000,
	})
	if err != nil {
		t.Fatalf("SendTelemetry: %v", err)
	}
	scratch := receivedBody["scratchStorage"].(map[string]any)
	if scratch["mountPath"] != DefaultIOSMountPath {
		t.Errorf("mountPath for iOS = %v, want %s", scratch["mountPath"], DefaultIOSMountPath)
	}

	// 2. Custom MountPath takes precedence
	err = c.SendTelemetry(context.Background(), MobileTelemetry{
		DeviceID:      "custom-device",
		MountPath:     "/custom/mount",
		TimestampUnix: 1724000000,
	})
	if err != nil {
		t.Fatalf("SendTelemetry: %v", err)
	}
	scratch = receivedBody["scratchStorage"].(map[string]any)
	if scratch["mountPath"] != "/custom/mount" {
		t.Errorf("mountPath = %v, want /custom/mount", scratch["mountPath"])
	}
}

// TestRequestHeaders_NoAuthorizationHeader: T2-6 — the API key is sent
// only in X-API-Key, never in Authorization: Bearer. Previously both
// were set, doubling the key's surface in any log line.
func TestRequestHeaders_NoAuthorizationHeader(t *testing.T) {
	var sawXAPIKey, sawAuth bool
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		sawXAPIKey = r.Header.Get("X-API-Key") == "secret-key"
		sawAuth = r.Header.Get("Authorization") != ""
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(HandshakeResponse{OK: true})
	}))
	defer server.Close()

	c := New(Config{BaseURL: server.URL, APIKey: "secret-key", AgentID: "agent"})
	if _, err := c.Handshake(context.Background(), ""); err != nil {
		t.Fatalf("Handshake: %v", err)
	}
	if !sawXAPIKey {
		t.Fatalf("X-API-Key header not set")
	}
	if sawAuth {
		t.Fatalf("Authorization header should not be set (T2-6)")
	}
}

// TestResponseBody_TooLarge: B.2.4 — server returns >1 MiB body; the
// client surfaces RESPONSE_TOO_LARGE rather than OOM-ing.
func TestResponseBody_TooLarge(t *testing.T) {
	// Build a server that returns a body larger than MaxResponseBodyBytes.
	big := bytes.Repeat([]byte("x"), MaxResponseBodyBytes+1024)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write(big)
	}))
	defer server.Close()

	c := New(Config{BaseURL: server.URL, APIKey: "key", AgentID: "agent"})
	_, err := c.Handshake(context.Background(), "")
	if err == nil {
		t.Fatal("expected error on oversized response, got nil")
	}
	ce, ok := err.(*ClientError)
	if !ok {
		t.Fatalf("error type = %T, want *ClientError", err)
	}
	if ce.Code != CodeResponseTooLarge {
		t.Fatalf("Code = %q, want %q", ce.Code, CodeResponseTooLarge)
	}
}

func TestRequestHeaders_SignaturePresent(t *testing.T) {
	var sawTimestamp, sawNonce, sawSignature bool
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		sawTimestamp = r.Header.Get("X-Timestamp") != ""
		sawNonce = r.Header.Get("X-Nonce") != ""
		sawSignature = r.Header.Get("X-Signature") != ""
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(HandshakeResponse{OK: true})
	}))
	defer server.Close()

	c := New(Config{BaseURL: server.URL, APIKey: "secret-key", AgentID: "agent"})
	if _, err := c.Handshake(context.Background(), ""); err != nil {
		t.Fatalf("Handshake: %v", err)
	}
	if !sawTimestamp {
		t.Fatal("X-Timestamp header not set")
	}
	if !sawNonce {
		t.Fatal("X-Nonce header not set")
	}
	if !sawSignature {
		t.Fatal("X-Signature header not set")
	}
}

func TestRequestHeaders_NoSignatureOnUpload(t *testing.T) {
	var sawSignature bool
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		sawSignature = r.Header.Get("X-Signature") != ""
		w.WriteHeader(http.StatusCreated)
		_ = json.NewEncoder(w).Encode(UploadResponse{OK: true, NodeUUID: "node-1"})
	}))
	defer server.Close()

	c := New(Config{BaseURL: server.URL, APIKey: "key", AgentID: "agent"})
	_, err := c.UploadStream(
		context.Background(),
		bytes.NewReader([]byte("payload")),
		7,
		"test.dng",
		UploadOptions{},
	)
	if err != nil {
		t.Fatalf("UploadStream: %v", err)
	}
	if sawSignature {
		t.Fatal("upload should not carry X-Signature (server exempts /upload)")
	}
}

func TestRequestHeaders_GETSignaturePresent(t *testing.T) {
	var sawTimestamp, sawNonce, sawSignature bool
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		sawTimestamp = r.Header.Get("X-Timestamp") != ""
		sawNonce = r.Header.Get("X-Nonce") != ""
		sawSignature = r.Header.Get("X-Signature") != ""
		_ = json.NewEncoder(w).Encode(ContentCheckResult{Found: false})
	}))
	defer server.Close()

	c := New(Config{BaseURL: server.URL, APIKey: "secret-key", AgentID: "agent"})
	_, err := c.CheckContent(context.Background(), "", "abc123")
	if err != nil {
		t.Fatalf("CheckContent: %v", err)
	}
	if !sawTimestamp {
		t.Fatal("X-Timestamp header not set on GET request")
	}
	if !sawNonce {
		t.Fatal("X-Nonce header not set on GET request")
	}
	if !sawSignature {
		t.Fatal("X-Signature header not set on GET request")
	}
}

func TestSignRequest_CanonicalString(t *testing.T) {
	apiKey := "test-api-key-1234567890123456" // pragma: allowlist secret
	method := "POST"
	path := "/api/v1/agent/handshake"
	nonce := "aabbccdd"
	timestamp := "1234567890"
	body := []byte(`{"agentId":"test"}`)

	c := New(Config{BaseURL: "http://localhost", APIKey: apiKey, AgentID: "agent"})
	sig := signRequest(c.currentKey(), method, path, nonce, timestamp, body)

	// Compute expected HMAC independently
	mac := hmac.New(sha256.New, []byte(apiKey))
	mac.Write([]byte(method + "\n" + path + "\n" + nonce + "\n" + timestamp + "\n"))
	mac.Write(body)
	expected := hex.EncodeToString(mac.Sum(nil))

	if sig != expected {
		t.Fatalf("signature mismatch:\n  got:  %s\n  want: %s", sig, expected)
	}
}

func TestReplayProtection_NonceUniqueness(t *testing.T) {
	_, nonce1, err := newReplayProtectionFields()
	if err != nil {
		t.Fatalf("first call: %v", err)
	}
	_, nonce2, err := newReplayProtectionFields()
	if err != nil {
		t.Fatalf("second call: %v", err)
	}
	if nonce1 == nonce2 {
		t.Fatal("two consecutive nonces should differ")
	}
}

func TestTLS12Minimum(t *testing.T) {
	c := New(Config{BaseURL: "https://example.com", APIKey: "key", AgentID: "agent"})

	transport, ok := c.httpClient.Transport.(*http.Transport)
	if !ok {
		t.Fatalf("httpClient.Transport is %T, want *http.Transport", c.httpClient.Transport)
	}
	if transport.TLSClientConfig == nil {
		t.Fatal("TLSClientConfig is nil")
	}
	if transport.TLSClientConfig.MinVersion != tls.VersionTLS12 {
		t.Fatalf("MinVersion = %v, want %v", transport.TLSClientConfig.MinVersion, tls.VersionTLS12)
	}

	uploadTransport, ok := c.uploadClient.Transport.(*http.Transport)
	if !ok {
		t.Fatalf("uploadClient.Transport is %T, want *http.Transport", c.uploadClient.Transport)
	}
	if uploadTransport.TLSClientConfig == nil {
		t.Fatal("upload TLSClientConfig is nil")
	}
	if uploadTransport.TLSClientConfig.MinVersion != tls.VersionTLS12 {
		t.Fatalf("upload MinVersion = %v, want %v", uploadTransport.TLSClientConfig.MinVersion, tls.VersionTLS12)
	}
}

func TestClientError_Sanitized(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Error(w, "invalid or missing X-API-Key", http.StatusUnauthorized)
	}))
	defer server.Close()

	c := New(Config{BaseURL: server.URL, APIKey: "wrong-key", AgentID: "agent"})
	_, err := c.Handshake(context.Background(), "")
	if err == nil {
		t.Fatal("expected error on 401, got nil")
	}

	errMsg := err.Error()
	if strings.Contains(errMsg, "invalid or missing X-API-Key") {
		t.Fatalf("error message must not echo response body (S-7): %s", errMsg)
	}
	if !strings.Contains(errMsg, "http error 401") {
		t.Fatalf("error message should contain status code: %s", errMsg)
	}
}

func TestCheckContent_Found(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/agent/check-content" {
			http.NotFound(w, r)
			return
		}
		if r.Method != http.MethodGet {
			t.Errorf("expected GET, got %s", r.Method)
		}
		fullHash := r.URL.Query().Get("fullHash")
		if fullHash == "" {
			t.Error("fullHash query param missing")
		}
		_ = json.NewEncoder(w).Encode(ContentCheckResult{
			Found:    true,
			NodeUUID: "node-uuid-1",
			FilePath: "/archive/photo.dng",
		})
	}))
	defer server.Close()

	c := New(Config{BaseURL: server.URL, APIKey: "key", AgentID: "agent"})
	result, err := c.CheckContent(context.Background(), "", "abc123")
	if err != nil {
		t.Fatalf("CheckContent: %v", err)
	}
	if !result.Found || result.NodeUUID != "node-uuid-1" {
		t.Fatalf("unexpected result: %+v", result)
	}
}

func TestCheckContent_NotFound(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode(ContentCheckResult{Found: false})
	}))
	defer server.Close()

	c := New(Config{BaseURL: server.URL, APIKey: "key", AgentID: "agent"})
	result, err := c.CheckContent(context.Background(), "", "abc123")
	if err != nil {
		t.Fatalf("CheckContent: %v", err)
	}
	if result.Found {
		t.Fatal("expected Found=false")
	}
}

func TestCheckContent_NetworkError(t *testing.T) {
	c := New(Config{BaseURL: "http://127.0.0.1:1", APIKey: "key", AgentID: "agent"})
	_, err := c.CheckContent(context.Background(), "", "abc123")
	if err == nil {
		t.Fatal("expected error on connection refused")
	}
}

func TestIsRetryableStatus(t *testing.T) {
	for code, want := range map[int]bool{
		400: false, 404: false, 409: false, 413: false, 422: false,
		401: true, 403: true, 408: true, 429: true,
		500: true, 502: true, 503: true,
	} {
		if got := IsRetryableStatus(code); got != want {
			t.Errorf("IsRetryableStatus(%d) = %v, want %v", code, got, want)
		}
	}
}

// TestErrorCodeKeepsAuthStatus: 401/403 surface as AUTH_FAILED (the shells
// show "re-pair") on both the JSON calls and the upload; other non-2xx
// answers and transport failures stay NETWORK_ERROR. The status survives
// on the error either way.
func TestErrorCodeKeepsAuthStatus(t *testing.T) {
	cases := []struct {
		status int
		code   string
	}{
		{http.StatusUnauthorized, CodeAuthFailed},
		{http.StatusForbidden, CodeAuthFailed},
		{http.StatusInternalServerError, CodeNetworkError},
		{http.StatusServiceUnavailable, CodeNetworkError},
		{http.StatusUnprocessableEntity, CodeNetworkError},
	}
	for _, c := range cases {
		t.Run(http.StatusText(c.status), func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				w.WriteHeader(c.status)
				_, _ = io.WriteString(w, `{"error":"nope"}`)
			}))
			defer server.Close()
			cl := New(Config{BaseURL: server.URL, APIKey: "key", AgentID: "agent-1"})

			_, hsErr := cl.Handshake(context.Background(), "")
			_, upErr := cl.UploadStream(context.Background(), bytes.NewReader([]byte("abcd")), 4, "a.jpg", UploadOptions{})
			for name, err := range map[string]error{"handshake": hsErr, "upload": upErr} {
				var ce *ClientError
				if !errors.As(err, &ce) {
					t.Fatalf("%s: err = %v, want *ClientError", name, err)
				}
				if ce.Code != c.code || ce.StatusCode != c.status {
					t.Errorf("%s: code=%s status=%d, want %s/%d", name, ce.Code, ce.StatusCode, c.code, c.status)
				}
				if got := IsAuthError(err); got != (c.code == CodeAuthFailed) {
					t.Errorf("%s: IsAuthError = %v", name, got)
				}
				// The shells still match the status number in the message.
				if !strings.Contains(err.Error(), strconv.Itoa(c.status)) {
					t.Errorf("%s: message %q lost the status", name, err.Error())
				}
				if ce.Body != `{"error":"nope"}` {
					t.Errorf("%s: Body = %q", name, ce.Body)
				}
			}
		})
	}

	// Transport failure: no response at all.
	server := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) {}))
	url := server.URL
	server.Close()
	cl := New(Config{BaseURL: url, APIKey: "key", AgentID: "agent-1"})
	_, err := cl.Handshake(context.Background(), "")
	var ce *ClientError
	if !errors.As(err, &ce) || ce.Code != CodeNetworkError || ce.StatusCode != 0 {
		t.Fatalf("transport failure = %v, want NETWORK_ERROR with no status", err)
	}
}

func TestListAssetsFollowsCursorAcrossPages(t *testing.T) {
	var cursors []string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/agent/assets" {
			http.NotFound(w, r)
			return
		}
		cur := r.URL.Query().Get("cursor")
		cursors = append(cursors, cur)
		if got := r.URL.Query().Get("limit"); got != "500" {
			t.Errorf("limit = %q, want 500", got)
		}
		switch cur {
		case "":
			_, _ = w.Write([]byte(`{"items":[{"nodeUuid":"n1","fullHash":"h1"},{"nodeUuid":"n2","fullHash":"h2"}],"nextCursor":"c2"}`))
		case "c2":
			_, _ = w.Write([]byte(`{"items":[{"nodeUuid":"n3","fullHash":"h3"}],"nextCursor":""}`))
		default:
			t.Errorf("unexpected cursor %q", cur)
		}
	}))
	defer srv.Close()

	c := New(Config{BaseURL: srv.URL, APIKey: "k", AgentID: "pixel"})
	items, truncated, err := c.ListAssets(context.Background(), "")
	if err != nil {
		t.Fatal(err)
	}
	if truncated {
		t.Fatal("truncated = true for a list that ended on its own")
	}
	if len(items) != 3 || items[0].NodeUUID != "n1" || items[2].NodeUUID != "n3" {
		t.Fatalf("items = %+v, want n1,n2,n3 once each", items)
	}
	if len(cursors) != 2 || cursors[0] != "" || cursors[1] != "c2" {
		t.Fatalf("cursors = %q, want [\"\" c2]", cursors)
	}
}

func TestListAssetsStopsOnRepeatedCursor(t *testing.T) {
	calls := 0
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls++
		_, _ = w.Write([]byte(`{"items":[{"nodeUuid":"n"}],"nextCursor":"same"}`))
	}))
	defer srv.Close()

	c := New(Config{BaseURL: srv.URL, APIKey: "k", AgentID: "pixel"})
	if _, _, err := c.ListAssets(context.Background(), ""); err != nil {
		t.Fatal(err)
	}
	if calls != 2 {
		t.Fatalf("calls = %d, want 2 (a cursor that does not advance ends the walk)", calls)
	}
}

func TestListAssetsMapsStatuses(t *testing.T) {
	for _, tc := range []struct {
		status int
		code   string
	}{
		{http.StatusNotFound, CodeServerUnsupported},
		{http.StatusInternalServerError, CodeNetworkError},
		{http.StatusUnauthorized, CodeAuthFailed},
	} {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.WriteHeader(tc.status)
		}))
		c := New(Config{BaseURL: srv.URL, APIKey: "k", AgentID: "pixel"})
		_, errPage := c.ListAssetsPage(context.Background(), "", 0, "")
		_, _, errAll := c.ListAssets(context.Background(), "")
		srv.Close()
		for name, err := range map[string]error{"ListAssetsPage": errPage, "ListAssets": errAll} {
			var ce *ClientError
			if !errors.As(err, &ce) || ce.Code != tc.code || ce.StatusCode != tc.status {
				t.Errorf("%s status %d: err = %v, want code %s with that status", name, tc.status, err, tc.code)
			}
		}
	}
}

func TestOtherEndpoints404KeepNetworkError(t *testing.T) {
	if got := CodeForStatus(http.StatusNotFound); got != CodeNetworkError {
		t.Fatalf("CodeForStatus(404) = %s, want %s", got, CodeNetworkError)
	}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusNotFound)
	}))
	defer srv.Close()
	c := New(Config{BaseURL: srv.URL, APIKey: "k", AgentID: "pixel"})
	ctx := context.Background()

	_, errStatus := c.GetNodeStatuses(ctx, []string{"node-1"})
	_, errUpload := c.UploadStream(ctx, strings.NewReader("data"), 4, "a.jpg", UploadOptions{})
	_, errTus := c.TusCreate(ctx, 4, "a.jpg", UploadOptions{})
	for name, err := range map[string]error{"GetNodeStatuses": errStatus, "UploadStream": errUpload, "TusCreate": errTus} {
		var ce *ClientError
		if !errors.As(err, &ce) {
			t.Errorf("%s: err = %v, want a ClientError", name, err)
			continue
		}
		if ce.Code != CodeNetworkError {
			t.Errorf("%s: code = %s, want %s on a 404", name, ce.Code, CodeNetworkError)
		}
	}
}

func TestListAssetsMapsAuthRejection(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusUnauthorized)
		_, _ = w.Write([]byte(`{"error":"rejected"}`))
	}))
	defer srv.Close()

	c := New(Config{BaseURL: srv.URL, APIKey: "k", AgentID: "pixel"})
	_, _, err := c.ListAssets(context.Background(), "")
	var ce *ClientError
	if !errors.As(err, &ce) || ce.Code != CodeAuthFailed {
		t.Fatalf("err = %v, want a ClientError with code %s", err, CodeAuthFailed)
	}
}

func TestListAssetsStopsOnACursorCycle(t *testing.T) {
	calls := 0
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls++
		next := "b"
		if r.URL.Query().Get("cursor") == "b" {
			next = "a"
		}
		_, _ = w.Write([]byte(`{"items":[{"nodeUuid":"n"}],"nextCursor":"` + next + `"}`))
	}))
	defer srv.Close()

	c := New(Config{BaseURL: srv.URL, APIKey: "k", AgentID: "pixel"})
	_, truncated, err := c.ListAssets(context.Background(), "")
	if err != nil {
		t.Fatal(err)
	}
	if truncated {
		t.Fatal("truncated = true for a cursor cycle")
	}
	if calls != 3 {
		t.Fatalf("calls = %d, want 3 (first page, then a and b once each)", calls)
	}
}

// assetPagesServer serves pages of MaxAssetPageSize items with a fresh cursor
// each time, ending after lastPage pages (0 = never ends).
func assetPagesServer(t *testing.T, lastPage int) (*httptest.Server, *int) {
	t.Helper()
	calls := 0
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls++
		var b strings.Builder
		b.WriteString(`{"items":[`)
		for i := 0; i < MaxAssetPageSize; i++ {
			if i > 0 {
				b.WriteByte(',')
			}
			b.WriteString(`{"nodeUuid":"n"}`)
		}
		next := fmt.Sprintf("c%d", calls)
		if lastPage > 0 && calls == lastPage {
			next = ""
		}
		b.WriteString(`],"nextCursor":"` + next + `"}`)
		_, _ = w.Write([]byte(b.String()))
	}))
	t.Cleanup(srv.Close)
	return srv, &calls
}

func TestListAssetsFlagsTruncationAtThePageCap(t *testing.T) {
	srv, calls := assetPagesServer(t, 0)
	c := New(Config{BaseURL: srv.URL, APIKey: "k", AgentID: "pixel"})
	items, truncated, err := c.ListAssets(context.Background(), "")
	if err != nil {
		t.Fatal(err)
	}
	if want := maxAssetPages * MaxAssetPageSize; len(items) != want {
		t.Fatalf("items = %d, want %d", len(items), want)
	}
	if !truncated {
		t.Fatal("truncated = false, want true: the server still offered a cursor")
	}
	if *calls != maxAssetPages {
		t.Fatalf("calls = %d, want %d", *calls, maxAssetPages)
	}
}

func TestListAssetsNotTruncatedWhenTheLastAllowedPageEnds(t *testing.T) {
	srv, _ := assetPagesServer(t, maxAssetPages)
	c := New(Config{BaseURL: srv.URL, APIKey: "k", AgentID: "pixel"})
	items, truncated, err := c.ListAssets(context.Background(), "")
	if err != nil {
		t.Fatal(err)
	}
	if want := maxAssetPages * MaxAssetPageSize; len(items) != want {
		t.Fatalf("items = %d, want %d", len(items), want)
	}
	if truncated {
		t.Fatal("truncated = true, want false: the last allowed page had no next cursor")
	}
}

func TestListAssetsNonJSON200IsServerUnsupported(t *testing.T) {
	html := "<!doctype html><html><body>" + strings.Repeat("x", 2*MaxErrorBodyBytes) + "</body></html>"
	for name, contentType := range map[string]string{
		"html content type":         "text/html; charset=utf-8",
		"json type, html body":      "application/json",
		"json type with parameters": "application/json; charset=utf-8",
	} {
		t.Run(name, func(t *testing.T) {
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				w.Header().Set("Content-Type", contentType)
				_, _ = w.Write([]byte(html))
			}))
			defer srv.Close()
			c := New(Config{BaseURL: srv.URL, APIKey: "k", AgentID: "pixel"})
			_, errPage := c.ListAssetsPage(context.Background(), "", 0, "")
			_, _, errAll := c.ListAssets(context.Background(), "")
			for fn, err := range map[string]error{"ListAssetsPage": errPage, "ListAssets": errAll} {
				var ce *ClientError
				if !errors.As(err, &ce) || ce.Code != CodeServerUnsupported || ce.StatusCode != http.StatusOK {
					t.Fatalf("%s: err = %v, want SERVER_UNSUPPORTED with status 200", fn, err)
				}
				if strings.Contains(err.Error(), "unmarshal response failed") || strings.Contains(ce.Message, "<") {
					t.Errorf("%s: error text %q leaks the unmarshal failure or HTML", fn, err.Error())
				}
				if len(ce.Body) > MaxErrorBodyBytes {
					t.Errorf("%s: Body is %d bytes, want at most %d", fn, len(ce.Body), MaxErrorBodyBytes)
				}
			}
		})
	}
}

func TestNonJSON200KeepsUnmarshalErrorOnOtherEndpoints(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/html")
		_, _ = w.Write([]byte("<!doctype html><html></html>"))
	}))
	defer srv.Close()
	c := New(Config{BaseURL: srv.URL, APIKey: "k", AgentID: "pixel"})
	_, err := c.CheckContent(context.Background(), "", strings.Repeat("a", 64))
	if err == nil || !strings.HasPrefix(err.Error(), "unmarshal response failed") {
		t.Fatalf("err = %v, want text starting unmarshal response failed", err)
	}
	var ce *ClientError
	if errors.As(err, &ce) {
		t.Fatalf("err = %v, want no ClientError on other endpoints", err)
	}
}

func TestHandshakeRecordsDeleteDefault(t *testing.T) {
	body := ""
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte(body))
	}))
	defer srv.Close()
	c := New(Config{BaseURL: srv.URL, APIKey: "k", AgentID: "a"})
	if got := c.DeleteAction(); got != "" {
		t.Fatalf("known before any handshake: %q", got)
	}
	for _, tc := range []struct{ body, want string }{
		{`{"ok":true,"deleteDefault":"ask"}`, "ask"},
		{`{"ok":true,"deleteDefault":"trash"}`, "trash"},
		{`{"ok":true,"deleteDefault":"ignore"}`, "ignore"},
		{`{"ok":true,"deleteDefault":"bogus"}`, ""}, // unknown value: treated as unknown
		{`{"ok":true,"deleteDefault":"ignore","deleteAction":"ignore"}`, "ignore"},
		{`{"ok":true,"deleteDefault":"trash","deleteAction":"trash"}`, "trash"},
		{`{"ok":true,"deleteDefault":"ask","deleteAction":"ask"}`, "ask"},
		{`{"ok":true,"deleteDefault":"ask","deleteAction":"hide_and_review"}`, "hide_and_review"},
		{`{"ok":true,"deleteDefault":"trash","deleteAction":"bogus"}`, "trash"},
		{`{"ok":true,"deleteDefault":"hide_and_review"}`, ""}, // only deleteAction carries it
		{`{"ok":true,"deleteDefault":"ask"}`, "ask"},
		{`{"ok":true}`, ""}, // an older server: unknown again
	} {
		body = tc.body
		if _, err := c.Handshake(context.Background(), ""); err != nil {
			t.Fatal(err)
		}
		if got := c.DeleteAction(); got != tc.want {
			t.Fatalf("%s: got %q, want %q", tc.body, got, tc.want)
		}
		legacy := tc.want
		if legacy == "hide_and_review" {
			legacy = "ask"
		}
		if got := c.DeleteDefault(); got != legacy {
			t.Fatalf("%s: DeleteDefault = %q, want %q", tc.body, got, legacy)
		}
	}
}
