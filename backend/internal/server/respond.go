package server

import (
	"encoding/json"
	"net/http"
)

// ErrorResponse is the single error envelope returned by every endpoint:
//
//	{"error": {"code": "not_found", "message": "...", "request_id": "..."}}
//
// code is a stable machine-readable identifier clients may branch on;
// message is human-readable and may change.
type ErrorResponse struct {
	Error ErrorBody `json:"error"`
}

type ErrorBody struct {
	Code      string `json:"code"`
	Message   string `json:"message"`
	RequestID string `json:"request_id,omitempty"`
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	// The status line is already sent; an encode failure here means the
	// client went away, which there is nothing useful to do about.
	_ = json.NewEncoder(w).Encode(v)
}

func writeError(w http.ResponseWriter, r *http.Request, status int, code, message string) {
	writeJSON(w, status, ErrorResponse{Error: ErrorBody{
		Code:      code,
		Message:   message,
		RequestID: RequestIDFrom(r.Context()),
	}})
}
