package client

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/google/uuid"
)

func TestSubmitEvent(t *testing.T) {
	var receivedUUIDs []string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/agent/events" {
			http.NotFound(w, r)
			return
		}
		var req AgentEventRequest
		_ = json.NewDecoder(r.Body).Decode(&req)
		receivedUUIDs = append(receivedUUIDs, req.EventUUID)
		if req.EventUUID == "" {
			t.Error("expected non-empty EventUUID in request")
		}
		if req.EventType != "EVENT_EDGE_ATTACHED" {
			t.Errorf("unexpected event type: %s", req.EventType)
		}
		_ = json.NewEncoder(w).Encode(AgentEventResponse{EventID: "018f-evt"})
	}))
	defer server.Close()

	c := New(Config{BaseURL: server.URL, APIKey: "key", AgentID: "agent-1"})

	// 1. Explicit EventUUID is preserved across retries
	const stableUUID = "018f3a9b-8d76-7890-a123-456789abcdef"
	resp, err := c.SubmitEvent(context.Background(), stableUUID, "EVENT_EDGE_ATTACHED", `{"relation":"DERIVED_FROM"}`)
	if err != nil {
		t.Fatalf("SubmitEvent failed: %v", err)
	}
	if resp.EventID != "018f-evt" {
		t.Fatalf("unexpected eventID: %s", resp.EventID)
	}

	// Retry with the same stableUUID
	_, err = c.SubmitEvent(context.Background(), stableUUID, "EVENT_EDGE_ATTACHED", `{"relation":"DERIVED_FROM"}`)
	if err != nil {
		t.Fatalf("SubmitEvent retry failed: %v", err)
	}

	if len(receivedUUIDs) < 2 || receivedUUIDs[0] != stableUUID || receivedUUIDs[1] != stableUUID {
		t.Errorf("expected both attempts to reuse stableUUID %s, got %v", stableUUID, receivedUUIDs)
	}

	// 2. Omitting EventUUID generates a valid UUIDv7
	_, err = c.SubmitEvent(context.Background(), "", "EVENT_EDGE_ATTACHED", `{"relation":"DERIVED_FROM"}`)
	if err != nil {
		t.Fatalf("SubmitEvent with empty UUID failed: %v", err)
	}
	if len(receivedUUIDs) < 3 {
		t.Fatal("expected 3 requests received")
	}
	parsed, err := uuid.Parse(receivedUUIDs[2])
	if err != nil {
		t.Fatalf("auto-generated EventUUID not valid: %v", err)
	}
	if parsed.Version() != 7 {
		t.Errorf("expected UUID version 7, got %d", parsed.Version())
	}
}

func TestUploadStream_InvalidSourcePathHash(t *testing.T) {
	c := New(Config{BaseURL: "http://example.com", APIKey: "key"})
	// Test short hash
	_, err := c.UploadStream(context.Background(), bytes.NewReader([]byte("test")), 4, "test.dng", UploadOptions{
		SourcePathHash: "invalid_hash",
	})
	if err == nil {
		t.Fatal("expected error for invalid SourcePathHash, got nil")
	}

	// Test non-hex characters
	_, err = c.UploadStream(context.Background(), bytes.NewReader([]byte("test")), 4, "test.dng", UploadOptions{
		SourcePathHash: "zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz",
	})
	if err == nil {
		t.Fatal("expected error for non-hex SourcePathHash, got nil")
	}
}

func TestUploadStream(t *testing.T) {
	testPayload := []byte("branchdam raw image payload bytes for testing upload")
	var receivedBytes []byte
	var capturedBlake3 string
	var capturedCamera string
	var capturedSourcePathHash string

	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/v1/agent/upload" {
			http.NotFound(w, r)
			return
		}
		capturedBlake3 = r.Header.Get("X-Blake3-Hash")
		capturedCamera = r.Header.Get("X-Camera-Model")
		capturedSourcePathHash = r.Header.Get("X-Source-Path-Hash")
		filename := r.Header.Get("X-Filename")
		if filename != "PXL_TEST.dng" {
			t.Errorf("unexpected filename header: %s", filename)
		}

		var err error
		receivedBytes, err = io.ReadAll(r.Body)
		if err != nil {
			http.Error(w, "failed read", http.StatusInternalServerError)
			return
		}

		w.WriteHeader(http.StatusCreated)
		_ = json.NewEncoder(w).Encode(UploadResponse{
			OK:           true,
			NodeUUID:     "018f-node-uuid",
			FilePath:     "/storage/archive/2026/2026-08-29_Pixel-Fold/PXL_TEST.dng",
			Status:       "UPLOADED",
			SizeBytes:    int64(len(receivedBytes)),
			BytesWritten: int64(len(receivedBytes)),
			Blake3Hash:   capturedBlake3,
			RelativePath: "2026/2026-08-29_Pixel-Fold/PXL_TEST.dng",
		})
	}))
	defer server.Close()

	c := New(Config{BaseURL: server.URL, APIKey: "key", AgentID: "agent-1"})

	var progressCalled int64
	opts := UploadOptions{
		CameraModel:    "Pixel-Fold",
		Blake3Hash:     "fakeblake3hash",
		FastHash:       "fast1234",
		SourcePathHash: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", // pragma: allowlist secret
		CapturedAtUnix: 1724000000,
		ProgressFn: func(bytesSent int64, totalBytes int64) {
			atomic.AddInt64(&progressCalled, 1)
		},
	}

	resp, err := c.UploadStream(
		context.Background(),
		bytes.NewReader(testPayload),
		int64(len(testPayload)),
		"PXL_TEST.dng",
		opts,
	)
	if err != nil {
		t.Fatalf("UploadStream failed: %v", err)
	}

	if !resp.OK || resp.NodeUUID != "018f-node-uuid" || resp.RelativePath != "2026/2026-08-29_Pixel-Fold/PXL_TEST.dng" {
		t.Fatalf("unexpected upload response: %+v", resp)
	}
	if !bytes.Equal(receivedBytes, testPayload) {
		t.Fatal("received payload on server did not match sent payload")
	}
	if capturedBlake3 != "fakeblake3hash" {
		t.Fatalf("blake3 header mismatch: %s", capturedBlake3)
	}
	if capturedCamera != "Pixel-Fold" {
		t.Fatalf("camera header mismatch: %s", capturedCamera)
	}
	if capturedSourcePathHash != "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855" { // pragma: allowlist secret
		t.Fatalf("source path hash header mismatch: %s", capturedSourcePathHash)
	}
	if atomic.LoadInt64(&progressCalled) == 0 {
		t.Fatal("expected progress callback to be called")
	}
}

func TestUploadStreamError(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Error(w, `{"error":"blake3 mismatch"}`, http.StatusUnprocessableEntity)
	}))
	defer server.Close()

	c := New(Config{BaseURL: server.URL, APIKey: "key", AgentID: "agent-1"})
	_, err := c.UploadStream(
		context.Background(),
		bytes.NewReader([]byte("test")),
		4,
		"test.jpg",
		UploadOptions{},
	)
	if err == nil {
		t.Fatal("expected error on 422 Unprocessable Entity, got nil")
	}
}

func TestUploadStream_DedupHeader(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("X-Dedup", "true")
		resp := UploadResponse{
			OK:       true,
			NodeUUID: "existing-node-uuid",
			Status:   "EXISTS",
		}
		_ = json.NewEncoder(w).Encode(resp)
	}))
	defer server.Close()

	c := New(Config{BaseURL: server.URL, APIKey: "key", AgentID: "agent-1"})
	resp, err := c.UploadStream(
		context.Background(),
		bytes.NewReader([]byte("duplicate content")),
		17,
		"dup.jpg",
		UploadOptions{},
	)
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if !resp.IsDedup || resp.NodeUUID != "existing-node-uuid" {
		t.Fatalf("expected dedup response, got %+v", resp)
	}
}

func TestUploadStream_DedupConflictError(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusConflict)
		_ = json.NewEncoder(w).Encode(map[string]any{
			"nodeUuid": "conflict-node-uuid",
			"filePath": "/archive/conflict.jpg",
		})
	}))
	defer server.Close()

	c := New(Config{BaseURL: server.URL, APIKey: "key", AgentID: "agent-1"})
	_, err := c.UploadStream(
		context.Background(),
		bytes.NewReader([]byte("duplicate content")),
		17,
		"conflict.jpg",
		UploadOptions{},
	)
	if err == nil {
		t.Fatal("expected error on 409 conflict, got nil")
	}

	dedup, ok := AsDedupResponse(err)
	if !ok {
		t.Fatalf("expected AsDedupResponse true, got false (err: %v)", err)
	}
	if dedup.NodeUUID != "conflict-node-uuid" {
		t.Fatalf("unexpected node uuid: %s", dedup.NodeUUID)
	}
}

func TestUploadStream_DedupConflictError_NoNodeUUID(t *testing.T) {
	// Server returns 409 with no parseable nodeUuid in the body. The
	// audit found that the pre-B behaviour treated this as a soft
	// dedup (empty NodeUUID), which silently orphaned the asset.
	// Now: 409 + empty NodeUUID is a hard DEDUP_NO_NODE_UUID error
	// so the engine can fail loud and re-queue.
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusConflict)
		w.Write([]byte(`{"error":"duplicate"}`))
	}))
	defer server.Close()

	c := New(Config{BaseURL: server.URL, APIKey: "key", AgentID: "agent-1"})
	_, err := c.UploadStream(
		context.Background(),
		bytes.NewReader([]byte("duplicate")),
		9,
		"dup_no_uuid.jpg",
		UploadOptions{},
	)
	if err == nil {
		t.Fatal("expected error on 409 with no nodeUuid, got nil")
	}
	if _, ok := AsDedupResponse(err); ok {
		t.Fatalf("expected 409-without-nodeUuid NOT to be a DedupError, got one (err: %v)", err)
	}
	ce, ok := err.(*ClientError)
	if !ok {
		t.Fatalf("expected *ClientError, got %T: %v", err, err)
	}
	if ce.Code != CodeDedupNoNodeUUID {
		t.Fatalf("Code = %q, want %q", ce.Code, CodeDedupNoNodeUUID)
	}
}

// TestUploadStream_HashMismatch: B.2.6 — server returns a different
// BLAKE3 than we sent; the client surfaces HASH_MISMATCH.
func TestUploadStream_HashMismatch(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
		_ = json.NewEncoder(w).Encode(UploadResponse{
			OK:         true,
			NodeUUID:   "node-uuid-1",
			Blake3Hash: "b3_server_hash",
		})
	}))
	defer server.Close()

	c := New(Config{BaseURL: server.URL, APIKey: "key", AgentID: "agent"})
	_, err := c.UploadStream(
		context.Background(),
		bytes.NewReader([]byte("payload")),
		7,
		"hash_mismatch.dng",
		UploadOptions{Blake3Hash: "b3_client_hash"},
	)
	if err == nil {
		t.Fatal("expected error on hash mismatch, got nil")
	}
	ce, ok := err.(*ClientError)
	if !ok {
		t.Fatalf("error type = %T, want *ClientError", err)
	}
	if ce.Code != CodeHashMismatch {
		t.Fatalf("Code = %q, want %q", ce.Code, CodeHashMismatch)
	}
}

// TestUploadStream_HashAbsentFromResponse: the server returned no blake3
// hash at all. That is not a pass -- the server confirmed nothing -- so the
// client must refuse the response rather than record the upload as
// verified.
func TestUploadStream_HashAbsentFromResponse(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
		_ = json.NewEncoder(w).Encode(UploadResponse{
			OK:       true,
			NodeUUID: "node-uuid-1",
		})
	}))
	defer server.Close()

	c := New(Config{BaseURL: server.URL, APIKey: "key", AgentID: "agent"})
	_, err := c.UploadStream(
		context.Background(),
		bytes.NewReader([]byte("payload")),
		7,
		"no_hash.dng",
		UploadOptions{Blake3Hash: "b3_client_hash"},
	)
	if err == nil {
		t.Fatal("expected an error when the server confirmed nothing, got nil")
	}
	ce, ok := err.(*ClientError)
	if !ok {
		t.Fatalf("error type = %T, want *ClientError", err)
	}
	if ce.Code != CodeHashMismatch {
		t.Fatalf("Code = %q, want %q", ce.Code, CodeHashMismatch)
	}
}

// TestUploadStream_HashCaseInsensitive: a server that returns the same
// digest in a different case is not claiming a different content hash. The
// client must not refuse the upload over casing alone -- that would break
// ingestion against a server that uppercases its hex.
func TestUploadStream_HashCaseInsensitive(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
		_ = json.NewEncoder(w).Encode(UploadResponse{
			OK:         true,
			NodeUUID:   "node-uuid-1",
			Blake3Hash: strings.ToUpper("b3_client_hash"),
		})
	}))
	defer server.Close()

	c := New(Config{BaseURL: server.URL, APIKey: "key", AgentID: "agent"})
	if _, err := c.UploadStream(
		context.Background(),
		bytes.NewReader([]byte("payload")),
		7,
		"case.dng",
		UploadOptions{Blake3Hash: "b3_client_hash"},
	); err != nil {
		t.Fatalf("UploadStream failed on a case-only difference: %v", err)
	}
}

// TestUploadStream_DeduplicatedHashMismatchOrEmpty: a DEDUPLICATED upload answer
// whose BLAKE3 differs from the client hash or is empty (e.g. metadata inheritance
// after in-place rewrite, issue #401) is accepted as already present.
func TestUploadStream_DeduplicatedHashMismatchOrEmpty(t *testing.T) {
	cases := map[string]struct {
		status   string
		header   string
		serverB3 string
	}{
		"status DEDUPLICATED with different hash": {status: "DEDUPLICATED", serverB3: "different_hash"},
		"status DEDUPLICATED with empty hash":     {status: "DEDUPLICATED", serverB3: ""},
		"header X-Dedup with different hash":      {header: "true", serverB3: "different_hash"},
		"header X-Dedup with empty hash":          {header: "1", serverB3: ""},
	}
	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if tc.header != "" {
					w.Header().Set("X-Dedup", tc.header)
				}
				w.WriteHeader(http.StatusOK)
				_ = json.NewEncoder(w).Encode(UploadResponse{
					OK:         true,
					NodeUUID:   "dedup-node-uuid",
					Status:     tc.status,
					Blake3Hash: tc.serverB3,
				})
			}))
			defer server.Close()

			c := New(Config{BaseURL: server.URL, APIKey: "key", AgentID: "agent"})
			res, err := c.UploadStream(
				context.Background(),
				bytes.NewReader([]byte("payload")),
				7,
				"dedup.dng",
				UploadOptions{Blake3Hash: "b3_client_hash"},
			)
			if err != nil {
				t.Fatalf("UploadStream unexpected error: %v", err)
			}
			if !res.IsDedup {
				t.Fatal("expected IsDedup to be true")
			}
			if res.NodeUUID != "dedup-node-uuid" {
				t.Fatalf("NodeUUID = %q, want %q", res.NodeUUID, "dedup-node-uuid")
			}
		})
	}
}

// TestSubmitEvent_NonSuccessKeepsStatusAndBody: a non-2xx answer surfaces
// the HTTP status and the (bounded) response body on the ClientError, so
// the engine can tell a terminal rejection from a transient failure and
// record why -- while Error() still never echoes the body (S-7).
func TestSubmitEvent_NonSuccessKeepsStatusAndBody(t *testing.T) {
	long := strings.Repeat("x", 2*MaxErrorBodyBytes)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusUnprocessableEntity)
		_, _ = io.WriteString(w, `{"detail":"eventType must be one of ..."}`+long)
	}))
	defer server.Close()

	c := New(Config{BaseURL: server.URL, APIKey: "key", AgentID: "agent-1"})
	_, err := c.SubmitEvent(context.Background(), "", "EVENT_NODE_DELETED", `{"nodeUuid":"x"}`)
	var ce *ClientError
	if !errors.As(err, &ce) {
		t.Fatalf("err = %v, want *ClientError", err)
	}
	if ce.StatusCode != http.StatusUnprocessableEntity {
		t.Errorf("StatusCode = %d, want 422", ce.StatusCode)
	}
	if !strings.HasPrefix(ce.Body, `{"detail":"eventType must be one of ..."}`) || len(ce.Body) > MaxErrorBodyBytes {
		t.Errorf("Body = %q (len %d), want the response body truncated to %d bytes", ce.Body[:min(len(ce.Body), 60)], len(ce.Body), MaxErrorBodyBytes)
	}
	if strings.Contains(err.Error(), "eventType must be one of") {
		t.Errorf("Error() echoes the response body: %s", err.Error())
	}
}
