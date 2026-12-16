package queue

type UploadStatus string

const (
	UploadPending    UploadStatus = "PENDING"
	UploadInProgress UploadStatus = "IN_PROGRESS"
	UploadCompleted  UploadStatus = "COMPLETED"
	UploadFailed     UploadStatus = "FAILED"
)

type EventStatus string

const (
	EventPending EventStatus = "PENDING"
	EventSent    EventStatus = "SENT"
	EventFailed  EventStatus = "FAILED"
	// EventSkipped is terminal: the event was deliberately not sent
	// because there is nothing on the server it should act on (for
	// example a delete for media that was never uploaded, or for media
	// that was reclaimed and whose server master must be kept).
	EventSkipped EventStatus = "SKIPPED"
)

type UploadItem struct {
	ID              int64        `json:"id"`
	LocalPath       string       `json:"localPath"`
	TargetFilename  string       `json:"targetFilename"`
	TargetDir       string       `json:"targetDir"`
	FastHash        string       `json:"fastHash"`
	Blake3Hash      string       `json:"blake3Hash"`
	CameraModel     string       `json:"cameraModel,omitempty"`
	SourcePathHash  string       `json:"sourcePathHash,omitempty"`
	SizeBytes       int64        `json:"sizeBytes"`
	CapturedAtUnix  int64        `json:"capturedAtUnix"`
	Status          UploadStatus `json:"status"`
	RetryCount      int          `json:"retryCount"`
	LastAttemptUnix int64        `json:"lastAttemptUnix"`
	ErrorMsg        string       `json:"errorMsg,omitempty"`
	NodeUUID        string       `json:"nodeUuid,omitempty"`
	CreatedAtUnix   int64        `json:"createdAtUnix"`
	UpdatedAtUnix   int64        `json:"updatedAtUnix"`
	// ModTimeUnixNano is the file's modification time when it was hashed
	// for this row; 0 on rows queued before it was recorded.
	ModTimeUnixNano int64 `json:"modTimeUnixNano,omitempty"`
	// TusUploadURL is the tus upload the row's bytes are being resumed
	// into; empty when no resumable upload is open.
	TusUploadURL string `json:"-"`
}

type EventItem struct {
	ID              int64       `json:"id"`
	EventUUID       string      `json:"eventUuid"`
	EventType       string      `json:"eventType"`
	PayloadJSON     string      `json:"payloadJson"`
	Status          EventStatus `json:"status"`
	RetryCount      int         `json:"retryCount"`
	LastAttemptUnix int64       `json:"lastAttemptUnix"`
	ErrorMsg        string      `json:"errorMsg,omitempty"`
	CreatedAtUnix   int64       `json:"createdAtUnix"`
	UpdatedAtUnix   int64       `json:"updatedAtUnix"`
}

type LocalMediaState struct {
	LocalID        string `json:"localId"`
	NodeUUID       string `json:"nodeUuid"`
	Blake3Hash     string `json:"blake3Hash"`
	LifecycleState string `json:"lifecycleState"`
	IsOffloaded    bool   `json:"isOffloaded"`
	CreatedAtUnix  int64  `json:"createdAtUnix"`
	UpdatedAtUnix  int64  `json:"updatedAtUnix"`
	// SizeBytes and ModifiedUnix are the reclaim baseline: the original
	// item's size and modification time (unix seconds) as the shell read
	// them from the platform media store when Blake3Hash was recorded. 0
	// means unknown.
	SizeBytes    int64 `json:"sizeBytes"`
	ModifiedUnix int64 `json:"modifiedUnix"`
}

type ServerAssetRow struct {
	LocalID        string `json:"localId"`
	NodeUUID       string `json:"nodeUuid"`
	Blake3Hash     string `json:"blake3Hash"`
	Filename       string `json:"filename"`
	SizeBytes      int64  `json:"sizeBytes"`
	CapturedAtUnix int64  `json:"capturedAtUnix"`
	IsOffloaded    bool   `json:"isOffloaded"`
	LifecycleState string `json:"lifecycleState"`
}
