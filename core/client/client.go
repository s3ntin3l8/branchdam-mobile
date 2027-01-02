package client

import (
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"encoding/hex"
	"fmt"
	"net"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"sync/atomic"
	"time"
)

// Config defines the client configuration.
// HTTPClient and UploadClient are optional overrides for testing or power-users.
// When nil, the default clients use TLS 1.2 minimum (MinVersion: tls.VersionTLS12)
// and refuse unsafe redirects (see refuseUnsafeRedirect).
// If injected, the caller MUST ensure the client enforces TLS 1.2+; the
// injected client is used as-is without validation.
type Config struct {
	BaseURL       string
	APIKey        string
	AgentID       string
	ClientVersion string
	// HTTPTimeout overrides the default 30s timeout on the default API
	// httpClient when > 0. Ignored when HTTPClient is injected.
	// UploadClient always keeps Timeout: 0 (request context controls upload
	// cancellation/deadlines).
	HTTPTimeout time.Duration
	// HTTPClient, when set, replaces the default API client as-is. It must
	// set CheckRedirect: refuseUnsafeRedirect itself; otherwise net/http
	// follows redirects to any host and copies X-API-Key onto them.
	HTTPClient *http.Client
	// UploadClient, when set, replaces the default upload client as-is.
	// Like HTTPClient, it must set CheckRedirect: refuseUnsafeRedirect
	// itself, or it loses the X-API-Key redirect guard.
	UploadClient *http.Client
}

type Client struct {
	baseURL string
	// apiKey can change during the client's life (rotated-key adoption,
	// keyrotation.go); it is guarded by keys.mu and every request reads it
	// once through currentKey.
	apiKey        string
	agentID       string
	clientVersion string
	httpClient    *http.Client
	uploadClient  *http.Client
	keys          keyState
	// minClientVersion is the latest handshake's minClientVersion
	// (string).
	minClientVersion atomic.Value
	// deleteSetting is the latest handshake's deleteSetting (unset until
	// one succeeds).
	deleteSetting atomic.Value
	// pendingRemovals is the latest handshake's pendingRemovalsCount plus
	// one: 0 unknown (no handshake yet, or a server without the field).
	pendingRemovals atomic.Int64
	// failedEvents is the latest handshake's failedEventsCount, 0 also
	// while unknown.
	failedEvents atomic.Int64
	// ingestTarget is the latest handshake's ingestTarget (*IngestTarget),
	// nil when unknown.
	ingestTarget atomic.Pointer[IngestTarget]
	// serverObserver is told each handshake's serverId (SetServerObserver).
	serverObserver func(serverID, apiKey string)
}

// CurrentKey is the API key requests are signed with now.
func (c *Client) CurrentKey() string {
	return c.currentKey()
}

// SetServerObserver installs f, called after every successful handshake with
// the server's id ("" from a server without one) and the API key the request
// was signed with. Install it before the client is used.
func (c *Client) SetServerObserver(f func(serverID, apiKey string)) {
	c.serverObserver = f
}

func newDefaultTransport() *http.Transport {
	tr := http.DefaultTransport.(*http.Transport).Clone()
	tr.TLSClientConfig = &tls.Config{MinVersion: tls.VersionTLS12}
	return tr
}

func New(cfg Config) *Client {
	baseURL := strings.TrimRight(cfg.BaseURL, "/")
	httpClient := cfg.HTTPClient
	if httpClient == nil {
		timeout := 30 * time.Second
		if cfg.HTTPTimeout > 0 {
			timeout = cfg.HTTPTimeout
		}
		httpClient = &http.Client{
			Timeout:       timeout,
			Transport:     newDefaultTransport(),
			CheckRedirect: refuseUnsafeRedirect,
		}
	}
	uploadClient := cfg.UploadClient
	if uploadClient == nil {
		// Upload transfers rely on request context for deadline/cancellation
		// rather than a static 30s client-level timeout that would cut off large media streams.
		uploadClient = &http.Client{
			Timeout:       0,
			Transport:     newDefaultTransport(),
			CheckRedirect: refuseUnsafeRedirect,
		}
	}
	return &Client{
		baseURL:       baseURL,
		apiKey:        cfg.APIKey,
		agentID:       cfg.AgentID,
		clientVersion: cfg.ClientVersion,
		httpClient:    httpClient,
		uploadClient:  uploadClient,
	}
}

// Close releases idle HTTP connections held by both the API and upload clients.
func (c *Client) Close() {
	if c == nil {
		return
	}
	if c.httpClient != nil {
		c.httpClient.CloseIdleConnections()
	}
	if c.uploadClient != nil {
		c.uploadClient.CloseIdleConnections()
	}
}

// maxRedirects matches net/http's default redirect limit.
const maxRedirects = 10

// refuseUnsafeRedirect is the default clients' CheckRedirect. net/http
// copies custom headers such as X-API-Key onto a redirected request (it
// strips only Authorization and cookies, and only across hosts), so a
// redirect could hand the API key to another host, or send it in cleartext
// after an https to http downgrade. Only same-host redirects that keep TLS
// are followed, up to net/http's default limit. Hosts compare
// case-insensitively, with an explicit default port (443 for https, 80 for
// http) treated as no port, so https://h/x -> https://h:443/x is the same host.
func refuseUnsafeRedirect(req *http.Request, via []*http.Request) error {
	if len(via) >= maxRedirects {
		return fmt.Errorf("stopped after %d redirects", maxRedirects)
	}
	if len(via) > 0 && !strings.EqualFold(redirectHostKey(req.URL), redirectHostKey(via[0].URL)) {
		return fmt.Errorf("refusing redirect from %s to %s: it would send the API key to another host",
			via[0].URL.Redacted(), req.URL.Redacted())
	}
	for _, prev := range via {
		if prev.URL.Scheme == "https" && req.URL.Scheme != "https" {
			return fmt.Errorf("refusing redirect from %s to %s: it would send the API key without TLS",
				prev.URL.Redacted(), req.URL.Redacted())
		}
	}
	return nil
}

// redirectHostKey is u's host for the same-host redirect check: the
// hostname, plus the port unless it is the scheme's default (443 for
// https, 80 for http), which is dropped so an explicit default port
// matches an omitted one.
func redirectHostKey(u *url.URL) string {
	host, port := u.Hostname(), u.Port()
	scheme := strings.ToLower(u.Scheme)
	if port == "" || (scheme == "https" && port == "443") || (scheme == "http" && port == "80") {
		if strings.Contains(host, ":") {
			// Keep IPv6 literals bracketed, as in URL.Host.
			return "[" + host + "]"
		}
		return host
	}
	return net.JoinHostPort(host, port)
}

func (c *Client) AgentID() string {
	return c.agentID
}

// BaseURL identifies the server this client reports to.
func (c *Client) BaseURL() string {
	return c.baseURL
}

func (c *Client) Version() string {
	if c.clientVersion != "" {
		return c.clientVersion
	}
	return "0.1.0"
}

// setHeaders sets the auth and identity headers. apiKey is the key this
// request is sent with, read once per request (currentKey) so the header
// and the signature always agree.
func (c *Client) setHeaders(req *http.Request, apiKey string) {
	// T2-6: send the API key only in the X-API-Key header. The
	// Authorization header is intentionally NOT set here; it is
	// reserved for future short-lived bearer tokens issued by the
	// handshake endpoint. Previously both X-API-Key and
	// "Authorization: Bearer <key>" were set, which doubled the
	// key's surface area in any log line, proxy log, or error
	// message.
	if apiKey != "" {
		req.Header.Set("X-API-Key", apiKey)
	}
	req.Header.Set("User-Agent", fmt.Sprintf("branchdam-mobile/%s (%s)", c.Version(), c.agentID))
	req.Header.Set("Content-Type", "application/json")
}

// signRequest computes the HMAC-SHA256 signature over the canonical string
// "method\npath\nnonce\ntimestamp\n" followed by the raw request body bytes,
// keyed by apiKey, the key the request is sent with. For GET requests, path
// includes the full query string.
func signRequest(apiKey, method, path, nonce, timestamp string, body []byte) string {
	mac := hmac.New(sha256.New, []byte(apiKey))
	mac.Write([]byte(method + "\n" + path + "\n" + nonce + "\n" + timestamp + "\n"))
	mac.Write(body)
	return hex.EncodeToString(mac.Sum(nil))
}

// newReplayProtectionFields returns a fresh (timestamp, nonce) pair for
// a single outgoing request. Timestamp is UnixNano as a base-10 string.
// Nonce is 16 random bytes hex-encoded. Returns error on crypto/rand failure
// rather than falling back to a deterministic nonce.
func newReplayProtectionFields() (timestamp, nonce string, err error) {
	ts := strconv.FormatInt(time.Now().UnixNano(), 10)
	var nonceBytes [16]byte
	if _, rerr := rand.Read(nonceBytes[:]); rerr != nil {
		return "", "", fmt.Errorf("branchdam: read crypto/rand for replay nonce: %w", rerr)
	}
	return ts, hex.EncodeToString(nonceBytes[:]), nil
}
