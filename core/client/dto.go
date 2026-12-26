package client

import "strings"

type HandshakeRequest struct {
	AgentID                string `json:"agentId"`
	ClientVersion          string `json:"clientVersion"`
	LastProcessedEventUUID string `json:"lastProcessedEventUuid,omitempty"`
}

type HandshakeResponse struct {
	OK            bool   `json:"ok"`
	ServerVersion string `json:"serverVersion"`
	// ServerID identifies the server's database, whatever URL reaches it
	// ("" from a server without the field).
	ServerID string `json:"serverId"`
	// APIVersion is the server's agent contract version (0: a server that
	// predates it).
	APIVersion int `json:"apiVersion"`
	// Capabilities names the features the server supports. Nothing is
	// gated on it yet; missing or empty means "unknown", not "none". The
	// first feature that depends on one records it on Client in Handshake
	// (like recordDeleteAction) and checks it there.
	Capabilities []string `json:"capabilities"`
	// MinClientVersion is the lowest app version the server wants, "" when
	// unset. An older client is still served (RequiredClientVersion).
	MinClientVersion      string `json:"minClientVersion"`
	ServerTimeUnix        int64  `json:"serverTimeUnix"`
	AcknowledgedEventUUID string `json:"acknowledgedEventUuid,omitempty"`
	PendingEventsCount    int64  `json:"pendingEventsCount"`
	NamingTemplate        string `json:"namingTemplate,omitempty"`
	// CurrentKeyID is the id of the paired-device key the request
	// authenticated with (0 = omitted, not a paired-device key).
	CurrentKeyID int64 `json:"currentKeyId,omitempty"`
	// PendingRotation is set when the pairing has a newer active key than
	// the one the request used; Client.Handshake acts on it
	// (keyrotation.go).
	PendingRotation *PendingRotation `json:"pendingRotation,omitempty"`
	// StorageLocations are the server's active Tier-3 archive and Tier-0
	// staging locations, ordered by id. Nothing reads them yet.
	StorageLocations []StorageLocation `json:"storageLocations"`
	// IngestTarget is the disk an upload that names no target lands in
	// (branchDAM#1243). nil when the server does not say (an older server,
	// or no readable disk): that means "unknown", never "full".
	IngestTarget *IngestTarget `json:"ingestTarget,omitempty"`
	// DeleteDefault is this pairing's default for a delete event without a
	// scope (branchDAM#1260): "ignore", "trash" or "ask". Empty when the
	// server does not say (an older server).
	DeleteDefault string `json:"deleteDefault,omitempty"`
	// DeleteAction is the pairing's full setting: "ignore", "trash", "ask"
	// or "hide_and_review", which DeleteDefault sends as "ask". Empty from
	// a server without the field; such a server also rejects the "review"
	// delete scope.
	DeleteAction string `json:"deleteAction,omitempty"`
	// PendingRemovalsCount is how many removals the server holds for this
	// device after an "everywhere" trash (branchDAM#1261). nil when the
	// server does not say (an older server).
	PendingRemovalsCount *int64 `json:"pendingRemovalsCount,omitempty"`
	// FailedEventsCount is how many events this device posted that the
	// server marked permanently FAILED; a server admin re-queuing them
	// lowers it. nil when the server does not say (an older server).
	FailedEventsCount *int64 `json:"failedEventsCount,omitempty"`
}

// Removal is one pending removal from GET /api/v1/agent/removals.
type Removal struct {
	ID int64 `json:"id"`
	// NodeUUID is the uuid this device knows the node by (the one it
	// uploaded under, or an alias).
	NodeUUID string `json:"nodeUuid"`
	FileName string `json:"fileName"`
	// TrashedAt is Unix seconds.
	TrashedAt int64 `json:"trashedAt"`
}

// RemovalList is one page of GET /api/v1/agent/removals.
type RemovalList struct {
	Items      []Removal `json:"items"`
	NextCursor string    `json:"nextCursor,omitempty"`
}

// Removal results a device reports with AckRemovals.
const (
	RemovalRemoved      = "removed"
	RemovalDeclined     = "declined"
	RemovalNotFound     = "not_found"
	RemovalKeptModified = "kept_modified"
)

// RemovalResult is one entry of POST /api/v1/agent/removals/ack.
type RemovalResult struct {
	ID     int64  `json:"id"`
	Result string `json:"result"`
}

// RemovalAck is the body of POST /api/v1/agent/removals/ack.
type RemovalAck struct {
	Results []RemovalResult `json:"results"`
}

// IngestTarget is HandshakeResponse.IngestTarget: the server's free space on
// the disk uploads land in. The server caches the figures for about 30 s.
type IngestTarget struct {
	StorageLocationID int64 `json:"storageLocationId"`
	// FreeBytes is the space available to the server process.
	FreeBytes  int64 `json:"freeBytes"`
	TotalBytes int64 `json:"totalBytes"`
	// LowSpace is true under 10% or 20 GiB free.
	LowSpace bool `json:"lowSpace"`
}

// StorageLocation is one entry of HandshakeResponse.StorageLocations.
type StorageLocation struct {
	ID       int64  `json:"id"`
	Name     string `json:"name"`
	Tier     string `json:"tier"`
	RootPath string `json:"rootPath"`
	ReadOnly bool   `json:"readOnly"`
}

// PendingRotation mirrors branchDAM's pendingRotationDTO
// (internal/httpapi/routes.go in the server repo).
type PendingRotation struct {
	// KeyID is the new key's id, for logging only.
	KeyID int64 `json:"keyId"`
	// APIKey is always "": the new key is never sent in the clear, and a
	// non-empty value is ignored.
	APIKey string `json:"apiKey"`
	// SealedAPIKey is the new key sealed for this device (OpenRotatedKey).
	// Empty when the server cannot deliver it (no BRANCHDAM_SECRET_KEY,
	// or a rotation from before delivery existed): the device then has to
	// be paired again before PreviousKeyExpiresAtUnix.
	SealedAPIKey string `json:"sealedApiKey,omitempty"`
	// PreviousKeyExpiresAtUnix is when the request's key stops working
	// (0 = no expiry set).
	PreviousKeyExpiresAtUnix int64 `json:"previousKeyExpiresAtUnix"`
}

type AgentEventRequest struct {
	EventUUID string `json:"eventUuid,omitempty"`
	AgentID   string `json:"agentId"`
	EventType string `json:"eventType"`
	Payload   string `json:"payload"`
}

type AgentEventResponse struct {
	EventID string `json:"eventId"`
}

type NodeStatusRequest struct {
	NodeUUIDs []string `json:"nodeUuids"`
}

type NodeStatusItem struct {
	NodeUUID       string `json:"nodeUuid"`
	Found          bool   `json:"found"`
	LifecycleState string `json:"lifecycleState,omitempty"`
	Tier           string `json:"tier,omitempty"`
	Verified       bool   `json:"verified"`
	// FullHash is the server's stored BLAKE3-256 for the node's current bytes.
	FullHash string `json:"fullHash,omitempty"`
	// IngestFullHash is the original BLAKE3-256 retained after a server rewrite.
	IngestFullHash string `json:"ingestFullHash,omitempty"`
}

type NodeStatusResponse struct {
	Statuses []NodeStatusItem `json:"statuses"`
}

type MobileTelemetry struct {
	DeviceID          string `json:"deviceId"`
	DeviceName        string `json:"deviceName"`
	Platform          string `json:"platform"`
	MountPath         string `json:"mountPath,omitempty"`
	ClientVersion     string `json:"clientVersion"`
	TotalBytes        int64  `json:"totalBytes"`
	FreeBytes         int64  `json:"freeBytes"`
	UsedBytes         int64  `json:"usedBytes"`
	SafeToFreeBytes   int64  `json:"safeToFreeBytes"`
	PendingQueueCount int64  `json:"pendingQueueCount"`
	BatteryLevel      int    `json:"batteryLevel"`
	IsCharging        bool   `json:"isCharging"`
	NetworkType       string `json:"networkType"`
	TimestampUnix     int64  `json:"timestampUnix"`

	// FailedQueueCount, BackedUp* and SafeToFreeCount fill the rest of the
	// mobile block; SafeToFreeBytes and PendingQueueCount above feed it too.
	FailedQueueCount int64 `json:"failedQueueCount"`
	BackedUpBytes    int64 `json:"backedUpBytes"`
	BackedUpCount    int64 `json:"backedUpCount"`
	SafeToFreeCount  int64 `json:"safeToFreeCount"`
}

// Network types of the telemetry mobile block.
const (
	NetworkWiFi     = "wifi"
	NetworkCellular = "cellular"
	NetworkNone     = "none"
)

// NormalizeNetworkType maps a shell's connection label onto the three values
// the server accepts; anything unrecognised is reported as "none".
func NormalizeNetworkType(s string) string {
	switch strings.ToLower(strings.TrimSpace(s)) {
	case "wifi", "wi-fi", "ethernet":
		return NetworkWiFi
	case "cellular", "mobile":
		return NetworkCellular
	}
	return NetworkNone
}

// MobileBlockDTO mirrors the mobile sub-object of POST /api/v1/agent/telemetry.
type MobileBlockDTO struct {
	PendingQueueCount int64  `json:"pendingQueueCount"`
	FailedQueueCount  int64  `json:"failedQueueCount"`
	BackedUpBytes     int64  `json:"backedUpBytes"`
	BackedUpCount     int64  `json:"backedUpCount"`
	SafeToFreeBytes   int64  `json:"safeToFreeBytes"`
	SafeToFreeCount   int64  `json:"safeToFreeCount"`
	BatteryLevel      int    `json:"batteryLevel"`
	IsCharging        bool   `json:"isCharging"`
	NetworkType       string `json:"networkType"`
}

// DefaultAndroidMountPath is the primary external storage root on Android.
const DefaultAndroidMountPath = "/storage/emulated/0"

// DefaultIOSMountPath is the standard application container sandbox root on iOS.
const DefaultIOSMountPath = "/var/mobile"

// DefaultMobileMountPath retains backwards-compatibility for callers referencing the legacy symbol.
const DefaultMobileMountPath = DefaultAndroidMountPath

// ScratchStorageDTO mirrors the scratchStorage sub-object of POST /api/v1/agent/telemetry.
type ScratchStorageDTO struct {
	MountPath            string `json:"mountPath"`
	TotalBytes           int64  `json:"totalBytes"`
	FreeBytes            int64  `json:"freeBytes"`
	UsedBytes            int64  `json:"usedBytes"`
	MirrorsSizeBytes     int64  `json:"mirrorsSizeBytes"`
	RenderCacheSizeBytes int64  `json:"renderCacheSizeBytes"`
	ProxiesSizeBytes     int64  `json:"proxiesSizeBytes"`
	PrunableBytes        int64  `json:"prunableBytes"`
}

// TelemetryInput is the request body sent to POST /api/v1/agent/telemetry.
type TelemetryInput struct {
	AgentID        string            `json:"agentId"`
	ClientVersion  string            `json:"clientVersion,omitempty"`
	TimestampUnix  int64             `json:"timestampUnix"`
	ScratchStorage ScratchStorageDTO `json:"scratchStorage"`
	Mobile         *MobileBlockDTO   `json:"mobile,omitempty"`
}

type UploadResponse struct {
	OK           bool   `json:"ok,omitempty"`
	NodeUUID     string `json:"nodeUuid"`
	FilePath     string `json:"filePath,omitempty"`
	Status       string `json:"status"`
	SizeBytes    int64  `json:"sizeBytes,omitempty"`
	BytesWritten int64  `json:"bytesWritten,omitempty"`
	Blake3Hash   string `json:"blake3Hash"`
	RelativePath string `json:"relativePath,omitempty"`
	IsDedup      bool   `json:"isDedup,omitempty"`
	// LifecycleState is the server's lifecycle state of NodeUUID when it
	// answers DEDUPLICATED ("TRASHED" for content in the server's trash);
	// "" when the server does not say.
	LifecycleState string `json:"lifecycleState,omitempty"`
}

// DedupResponse is returned when the server indicates the uploaded content
// already exists in the library (D1: X-Dedup: true response header).
type DedupResponse struct {
	NodeUUID string
	FilePath string
}

type DedupError struct {
	DedupResponse
}

func (e *DedupError) Error() string {
	return "server dedup: content already exists in library"
}

// AsDedupResponse checks whether err wraps a server dedup response and
// extracts the existing node identity. Returns (zero, false) for non-dedup errors.
func AsDedupResponse(err error) (DedupResponse, bool) {
	if err == nil {
		return DedupResponse{}, false
	}
	if deErr, ok := err.(*DedupError); ok {
		return deErr.DedupResponse, true
	}
	return DedupResponse{}, false
}

// ContentCheckResult is the response body for GET /api/v1/agent/check-content.
// RelativePath is location-relative and slash-separated; nothing reads it yet.
type ContentCheckResult struct {
	Found          bool   `json:"found"`
	NodeUUID       string `json:"nodeUuid,omitempty"`
	FilePath       string `json:"filePath,omitempty"`
	RelativePath   string `json:"relativePath,omitempty"`
	LifecycleState string `json:"lifecycleState,omitempty"`
	// Trashed is true when found is false only because the content sits in
	// the server's trash (not purged).
	Trashed bool `json:"trashed,omitempty"`
}

// AssetListItem is one entry of GET /api/v1/agent/assets: a live node the
// server holds, from any source. FullHash is "" while the server has no full
// hash for the node; CapturedAtUnix is 0 when the capture time is unknown.
type AssetListItem struct {
	NodeUUID       string `json:"nodeUuid"`
	FullHash       string `json:"fullHash"`
	FileName       string `json:"fileName"`
	SizeBytes      int64  `json:"sizeBytes"`
	MimeType       string `json:"mimeType"`
	CapturedAtUnix int64  `json:"capturedAtUnix"`
	IndexedAtUnix  int64  `json:"indexedAtUnix"`
	LifecycleState string `json:"lifecycleState"`
	Verified       bool   `json:"verified"`
	Tier           string `json:"tier"`
}

// AssetListPage is the response body for GET /api/v1/agent/assets.
// NextCursor is "" on the last page.
type AssetListPage struct {
	Items      []AssetListItem `json:"items"`
	NextCursor string          `json:"nextCursor"`
}

// AssetDetail is the response body for GET /api/v1/agent/assets/{nodeUuid}:
// every AssetListItem field plus capture, camera, dimension and tag detail.
// Optional fields are zero when the server has no value (CapturedAt and
// CaptureTimeSource "", Width/Height/DurationMs 0, Tags empty).
type AssetDetail struct {
	NodeUUID          string   `json:"nodeUuid"`
	FullHash          string   `json:"fullHash"`
	FileName          string   `json:"fileName"`
	SizeBytes         int64    `json:"sizeBytes"`
	MimeType          string   `json:"mimeType"`
	CapturedAtUnix    int64    `json:"capturedAtUnix"`
	IndexedAtUnix     int64    `json:"indexedAtUnix"`
	LifecycleState    string   `json:"lifecycleState"`
	Verified          bool     `json:"verified"`
	Tier              string   `json:"tier"`
	CapturedAt        string   `json:"capturedAt"`
	CaptureTimeSource string   `json:"captureTimeSource"`
	CameraMake        string   `json:"cameraMake"`
	CameraModel       string   `json:"cameraModel"`
	LensModel         string   `json:"lensModel"`
	Width             int      `json:"width"`
	Height            int      `json:"height"`
	DurationMs        int64    `json:"durationMs"`
	ThumbState        string   `json:"thumbState"`
	Tags              []string `json:"tags"`
}

// Collection is one entry of GET /api/v1/agent/collections: a saved search the
// device's owner can see. CapturedFrom and CapturedTo are the server's RFC 3339
// instants of the collection's half-open capture-date range, verbatim, "" when
// that bound is open. HasOtherFilters is true when the collection also filters
// on anything but dates (or holds hand-picked items), so the phone's date
// range only approximates it.
type Collection struct {
	ID              int64  `json:"id"`
	Name            string `json:"name"`
	Shared          bool   `json:"shared"`
	CapturedFrom    string `json:"capturedFrom"`
	CapturedTo      string `json:"capturedTo"`
	HasOtherFilters bool   `json:"hasOtherFilters"`
	QueryValid      bool   `json:"queryValid"`
}

// CollectionListResponse is the response body for GET /api/v1/agent/collections.
type CollectionListResponse struct {
	Items []Collection `json:"items"`
}

// ImportRunState values for ImportRunReport.State.
const (
	ImportRunRunning  = "running"
	ImportRunFinished = "finished"
	ImportRunFailed   = "failed"
)

// ImportRunReport is the body of PUT /api/v1/agent/imports/{runId}, which
// puts one upload batch on branchDAM's Ingest jobs page. Source is a label
// here ("Phone gallery"), not a path. The whole report is sent every time,
// so the next report for the same runId can recover a lost update.
type ImportRunReport struct {
	Source            string `json:"source"`
	State             string `json:"state"`
	StartedAt         string `json:"startedAt"`
	FilesDone         int64  `json:"filesDone"`
	FilesTotal        int64  `json:"filesTotal"`
	FilesFailed       int64  `json:"filesFailed"`
	FilesQueued       int64  `json:"filesQueued"`
	BytesDone         int64  `json:"bytesDone"`
	BytesTotal        int64  `json:"bytesTotal"`
	CurrentFile       string `json:"currentFile"`
	CurrentPhase      string `json:"currentPhase"`
	CurrentBytesDone  int64  `json:"currentBytesDone"`
	CurrentBytesTotal int64  `json:"currentBytesTotal"`
}
