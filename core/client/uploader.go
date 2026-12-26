package client

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"strconv"
	"strings"
)

type ProgressCallback func(bytesSent int64, totalBytes int64)

type UploadOptions struct {
	CameraModel    string
	FastHash       string
	Blake3Hash     string
	SourcePathHash string
	CapturedAtUnix int64
	ProgressFn     ProgressCallback
}

type progressReader struct {
	reader     io.Reader
	totalBytes int64
	bytesSent  int64
	progressFn ProgressCallback
}

func (pr *progressReader) Read(p []byte) (int, error) {
	n, err := pr.reader.Read(p)
	if n > 0 {
		pr.bytesSent += int64(n)
		if pr.progressFn != nil {
			pr.progressFn(pr.bytesSent, pr.totalBytes)
		}
	}
	return n, err
}

// UploadStream streams file bytes directly to POST /api/v1/agent/upload using the stream-optimized client.
func (c *Client) UploadStream(ctx context.Context, r io.Reader, sizeBytes int64, filename string, opts UploadOptions) (*UploadResponse, error) {
	var bodyReader io.Reader = r
	if opts.ProgressFn != nil {
		bodyReader = &progressReader{
			reader:     r,
			totalBytes: sizeBytes,
			progressFn: opts.ProgressFn,
		}
	}

	reqURL := c.baseURL + "/api/v1/agent/upload"
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, reqURL, bodyReader)
	if err != nil {
		return nil, fmt.Errorf("failed to create upload request: %w", err)
	}

	// The streamed body cannot be replayed, so a refused rotated key is
	// not retried here; observeAuth still reverts the client's key, so the
	// next request goes out with the previous key.
	apiKey := c.currentKey()
	c.setHeaders(req, apiKey)
	req.Header.Set("Content-Type", "application/octet-stream")
	req.Header.Set("X-Filename", filename)
	req.ContentLength = sizeBytes

	if opts.CameraModel != "" {
		req.Header.Set("X-Camera-Model", opts.CameraModel)
	}
	if opts.Blake3Hash != "" {
		req.Header.Set("X-Blake3-Hash", opts.Blake3Hash)
	}
	if opts.FastHash != "" {
		req.Header.Set("X-Fast-Hash", opts.FastHash)
	}
	if opts.SourcePathHash != "" {
		h := strings.ToLower(strings.TrimSpace(opts.SourcePathHash))
		if len(h) != 64 || !IsLowerHex(h) {
			return nil, fmt.Errorf("invalid SourcePathHash: must be 64 lowercase hex characters")
		}
		req.Header.Set("X-Source-Path-Hash", h)
	}
	if opts.CapturedAtUnix > 0 {
		req.Header.Set("X-Capture-Timestamp", strconv.FormatInt(opts.CapturedAtUnix, 10))
	}

	resp, err := c.uploadClient.Do(req)
	if err != nil {
		return nil, &ClientError{
			Code:    CodeNetworkError,
			Message: "upload transfer failed",
			Cause:   err,
		}
	}
	defer resp.Body.Close()
	c.observeAuth(ctx, apiKey, resp.StatusCode)

	// B.2.4: bound the response body. 1 MiB is generous for the
	// metadata responses /api/v1/agent/upload returns.
	respBody, err := readResponseBody(resp.Body)
	if err != nil {
		var ce *ClientError
		if errors.As(err, &ce) {
			return nil, ce
		}
		return nil, fmt.Errorf("failed to read upload response: %w", err)
	}

	// B.2.6: 409 handling. The audit found the pre-B behaviour
	// treated 409 as a soft dedup even with an empty NodeUUID, which
	// was the source of "asset permanently orphaned" reports. Now:
	//  - 409 + parseable NodeUUID  -> DedupError (existing soft case)
	//  - 409 + empty NodeUUID      -> DEDUP_NO_NODE_UUID (new hard error)
	// A 409 PATH_CONFLICT is not a dedup answer: it falls through to the
	// generic rejection below, which keeps its code.
	code := codeForResponse(resp.StatusCode, respBody)
	if resp.StatusCode == http.StatusConflict && code != CodePathConflict {
		var dedupResp UploadResponse
		_ = json.Unmarshal(respBody, &dedupResp)
		if dedupResp.NodeUUID == "" {
			return nil, &ClientError{
				Code:    CodeDedupNoNodeUUID,
				Message: "server returned 409 without a parseable nodeUuid",
			}
		}
		return nil, &DedupError{
			DedupResponse: DedupResponse{
				NodeUUID: dedupResp.NodeUUID,
				FilePath: dedupResp.FilePath,
			},
		}
	}

	if resp.StatusCode != http.StatusOK && resp.StatusCode != http.StatusCreated {
		body := respBody
		if len(body) > MaxErrorBodyBytes {
			body = body[:MaxErrorBodyBytes]
		}
		bodyMsg := strings.TrimSpace(strings.ToValidUTF8(string(body), ""))
		if bodyMsg != "" {
			logMsg := bodyMsg
			if len(logMsg) > 256 {
				logMsg = logMsg[:256] + "..."
			}
			slog.Warn("client: upload rejected by server", "status", resp.StatusCode, "response", logMsg)
		}
		serverCode := parseServerCode(respBody)
		if serverCode == serverCodeReadOnlyTarget {
			// Not a rejected credential: re-pairing would not help.
			code = CodeNetworkError
		}
		return nil, &ClientError{
			Code:       code,
			Message:    fmt.Sprintf("upload rejected with status %d", resp.StatusCode),
			StatusCode: resp.StatusCode,
			Body:       bodyMsg,
			ServerCode: serverCode,
		}
	}

	var uploadResp UploadResponse
	if err := json.Unmarshal(respBody, &uploadResp); err != nil {
		return nil, fmt.Errorf("failed to decode upload response: %w", err)
	}

	if uploadResp.NodeUUID == "" {
		return nil, &ClientError{
			Code:    CodeDedupNoNodeUUID,
			Message: "server upload response carried no nodeUuid",
		}
	}

	if resp.Header.Get("X-Dedup") == "true" || resp.Header.Get("X-Dedup") == "1" || strings.EqualFold(uploadResp.Status, "DEDUPLICATED") {
		uploadResp.IsDedup = true
	}
	if uploadResp.LifecycleState == "" {
		uploadResp.LifecycleState = resp.Header.Get("X-Lifecycle-State")
	}

	// B.2.6: server-claimed BLAKE3 verification. The server returns the
	// hash it computed over the bytes it stored -- agent_upload.go returns
	// it on both the UPLOADED and the DEDUPLICATED path -- so an ABSENT
	// hash means the server confirmed nothing, and it must not read as a
	// pass on UPLOADED responses. On a DEDUPLICATED answer, blake3Hash may carry
	// the node's current hash or be empty if rewritten in place (issue #401),
	// so hash verification is skipped for DEDUPLICATED responses.
	//
	// The comparison is case-insensitive: the server emits lowercase hex
	// today, but a case difference is not a different digest, and refusing
	// an upload over one would break ingestion against a server that
	// uppercases.
	if opts.Blake3Hash != "" && !uploadResp.IsDedup {
		if uploadResp.Blake3Hash == "" {
			return nil, &ClientError{
				Code:    CodeHashMismatch,
				Message: "server response carried no blake3 hash: the upload was not verified",
			}
		}
		if !strings.EqualFold(uploadResp.Blake3Hash, opts.Blake3Hash) {
			return nil, &ClientError{
				Code:    CodeHashMismatch,
				Message: fmt.Sprintf("server returned blake3 %q, expected %q", uploadResp.Blake3Hash, opts.Blake3Hash),
			}
		}
	}

	return &uploadResp, nil
}

// IsLowerHex reports whether s contains only lowercase hexadecimal ASCII characters.
func IsLowerHex(s string) bool {
	for i := 0; i < len(s); i++ {
		c := s[i]
		if (c < '0' || c > '9') && (c < 'a' || c > 'f') {
			return false
		}
	}
	return true
}
