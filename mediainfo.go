package branchdam

import "encoding/json"

// LocalMediaInfoJSON describes a local item by what the queue recorded for it
// (see BindingGetLocalMediaInfo).
func (e *Engine) LocalMediaInfoJSON(localID string) (string, error) {
	if err := e.requireOpen(); err != nil {
		return "{}", err
	}
	nodeUUID, filename, err := e.queue.MediaInfo(localID)
	if err != nil {
		return "{}", newError(CodeDBError, "media info: %v", err)
	}
	b, err := json.Marshal(map[string]string{"nodeUuid": nodeUUID, "fileName": filename})
	if err != nil {
		return "{}", newError(CodeDBError, "encode media info: %v", err)
	}
	return string(b), nil
}

// BindingGetLocalMediaInfo returns {"fileName","nodeUuid"} for localID, each
// "" when unknown. A shell uses it to name an item that is no longer on the
// phone.
func BindingGetLocalMediaInfo(localID string) (string, error) {
	e, release, err := acquireBindingEngine()
	if err != nil {
		return "{}", err
	}
	defer release()
	return e.LocalMediaInfoJSON(localID)
}
