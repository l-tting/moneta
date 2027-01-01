// Package httpx holds the HTTP conventions shared by every module: the JSON
// response and error envelope (D8), strict request decoding, and the request
// ID carried in the context (D10). Handlers in domain modules use it so that
// every endpoint behaves identically; it contains no business logic.
package httpx

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
)

// MaxBodyBytes bounds every JSON request body. Moneta's largest request (a
// transaction) is a few hundred bytes; 64 KiB leaves ample headroom while
// stopping memory-exhaustion attempts.
const MaxBodyBytes int64 = 64 << 10

type ctxKey int

const requestIDKey ctxKey = iota

// WithRequestID returns a context carrying the request ID.
func WithRequestID(ctx context.Context, id string) context.Context {
	return context.WithValue(ctx, requestIDKey, id)
}

// RequestIDFrom returns the request ID stored in ctx, or "" if none.
func RequestIDFrom(ctx context.Context) string {
	id, _ := ctx.Value(requestIDKey).(string)
	return id
}

// ErrorResponse is the single error envelope returned by every endpoint:
//
//	{"error": {"code": "not_found", "message": "...", "request_id": "...", "details": [...]}}
//
// code is a stable machine-readable identifier clients may branch on;
// message is human-readable and may change. details is optional and lists
// per-field validation problems.
type ErrorResponse struct {
	Error ErrorBody `json:"error"`
}

type ErrorBody struct {
	Code      string       `json:"code"`
	Message   string       `json:"message"`
	RequestID string       `json:"request_id,omitempty"`
	Details   []FieldError `json:"details,omitempty"`
}

// FieldError describes one invalid request field.
type FieldError struct {
	Field   string `json:"field"`
	Message string `json:"message"`
}

// Error is an error that maps directly onto an HTTP error response. Services
// return these (or wrap them) for expected failures; anything else becomes a
// 500 internal_error whose details are logged, never returned.
type Error struct {
	Status  int
	Code    string
	Message string
	Details []FieldError
}

func (e *Error) Error() string { return fmt.Sprintf("%d %s: %s", e.Status, e.Code, e.Message) }

// NewError builds an *Error.
func NewError(status int, code, message string) *Error {
	return &Error{Status: status, Code: code, Message: message}
}

// Validation builds a 422 validation_failed error with field details.
func Validation(details ...FieldError) *Error {
	return &Error{Status: http.StatusUnprocessableEntity, Code: "validation_failed", Message: "The request is invalid.", Details: details}
}

// WriteJSON writes v as a JSON response with the given status.
func WriteJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	// The status line is already sent; an encode failure here means the
	// client went away, which there is nothing useful to do about.
	_ = json.NewEncoder(w).Encode(v)
}

// WriteError writes the standard error envelope.
func WriteError(w http.ResponseWriter, r *http.Request, status int, code, message string) {
	WriteJSON(w, status, ErrorResponse{Error: ErrorBody{
		Code:      code,
		Message:   message,
		RequestID: RequestIDFrom(r.Context()),
	}})
}

// WriteErr writes err as an error response. An *Error (possibly wrapped) is
// written as-is; any other error is reported through logf (if non-nil) and
// becomes a generic 500 so internal details never leak to clients.
func WriteErr(w http.ResponseWriter, r *http.Request, err error, logf func(r *http.Request, err error)) {
	var e *Error
	if errors.As(err, &e) {
		WriteJSON(w, e.Status, ErrorResponse{Error: ErrorBody{
			Code:      e.Code,
			Message:   e.Message,
			RequestID: RequestIDFrom(r.Context()),
			Details:   e.Details,
		}})
		return
	}
	if logf != nil {
		logf(r, err)
	}
	WriteError(w, r, http.StatusInternalServerError, "internal_error", "An unexpected error occurred.")
}

// DecodeJSON strictly decodes a single JSON object from the request body into
// dst: the body is size-limited (MaxBodyBytes), unknown fields are rejected and
// trailing data is an error. The returned error is always an *Error suitable
// for WriteErr.
func DecodeJSON(w http.ResponseWriter, r *http.Request, dst any) error {
	if ct := r.Header.Get("Content-Type"); ct != "" && !strings.HasPrefix(strings.ToLower(ct), "application/json") {
		return NewError(http.StatusUnsupportedMediaType, "unsupported_media_type", "Content-Type must be application/json.")
	}
	r.Body = http.MaxBytesReader(w, r.Body, MaxBodyBytes)
	dec := json.NewDecoder(r.Body)
	dec.DisallowUnknownFields()
	if err := dec.Decode(dst); err != nil {
		var maxErr *http.MaxBytesError
		switch {
		case errors.As(err, &maxErr):
			return NewError(http.StatusRequestEntityTooLarge, "body_too_large", "The request body is too large.")
		case errors.Is(err, io.EOF):
			return NewError(http.StatusBadRequest, "invalid_json", "The request body must be a JSON object.")
		default:
			return NewError(http.StatusBadRequest, "invalid_json", "The request body is not valid JSON for this endpoint: "+sanitize(err))
		}
	}
	if dec.More() {
		return NewError(http.StatusBadRequest, "invalid_json", "The request body must contain a single JSON object.")
	}
	if _, err := dec.Token(); err != io.EOF {
		return NewError(http.StatusBadRequest, "invalid_json", "The request body must contain a single JSON object.")
	}
	return nil
}

// sanitize keeps decoder messages short and free of request content beyond
// field names and types.
func sanitize(err error) string {
	var typeErr *json.UnmarshalTypeError
	if errors.As(err, &typeErr) {
		return fmt.Sprintf("field %q has the wrong type", typeErr.Field)
	}
	msg := err.Error()
	if strings.HasPrefix(msg, "json: unknown field ") {
		return "unknown field " + strings.TrimPrefix(msg, "json: unknown field ")
	}
	return "malformed JSON"
}
