package ledger

import (
	"bytes"
	"encoding/json"
	"log/slog"
	"net/http"

	"github.com/google/uuid"

	"github.com/l-tting/moneta/backend/internal/auth"
	"github.com/l-tting/moneta/backend/internal/httpx"
)

// Patch is a tri-state JSON field for PATCH bodies: absent (Set=false),
// null (Set=true, Value=nil) or a value.
type Patch[T any] struct {
	Set   bool
	Value *T
}

// UnmarshalJSON implements json.Unmarshaler; it is called only when the key is present.
func (p *Patch[T]) UnmarshalJSON(b []byte) error {
	p.Set = true
	if bytes.Equal(bytes.TrimSpace(b), []byte("null")) {
		p.Value = nil
		return nil
	}
	var v T
	if err := json.Unmarshal(b, &v); err != nil {
		return err
	}
	p.Value = &v
	return nil
}

// MarshalJSON lets request structs containing a Patch be hashed for idempotency.
func (p Patch[T]) MarshalJSON() ([]byte, error) {
	if !p.Set {
		return []byte(`"__unset__"`), nil
	}
	return json.Marshal(p.Value)
}

// UserID returns the authenticated user or writes 401. Routes are behind the
// auth middleware, so a missing identity indicates misconfiguration.
func UserID(w http.ResponseWriter, r *http.Request) (uuid.UUID, bool) {
	id, ok := auth.UserIDFrom(r.Context())
	if !ok {
		httpx.WriteError(w, r, http.StatusUnauthorized, "unauthorized", "Authentication is required.")
	}
	return id, ok
}

// PathID parses the {id} path value; malformed IDs are reported as not found.
func PathID(w http.ResponseWriter, r *http.Request) (uuid.UUID, bool) {
	id, err := uuid.Parse(r.PathValue("id"))
	if err != nil {
		httpx.WriteErr(w, r, ErrNotFound, nil)
		return uuid.Nil, false
	}
	return id, true
}

// IdempotencyKey reads the required Idempotency-Key header (D26).
func IdempotencyKey(w http.ResponseWriter, r *http.Request) (string, bool) {
	k := r.Header.Get("Idempotency-Key")
	switch {
	case k == "":
		httpx.WriteError(w, r, http.StatusBadRequest, "idempotency_key_required", "The Idempotency-Key header is required.")
		return "", false
	case len(k) > 255:
		httpx.WriteError(w, r, http.StatusBadRequest, "invalid_parameter", "The Idempotency-Key header must be at most 255 characters.")
		return "", false
	}
	return k, true
}

// ErrorLogger returns a WriteErr log callback for unexpected errors.
func ErrorLogger(logger *slog.Logger) func(r *http.Request, err error) {
	return func(r *http.Request, err error) {
		logger.ErrorContext(r.Context(), "request failed",
			slog.String("request_id", httpx.RequestIDFrom(r.Context())),
			slog.String("method", r.Method),
			slog.String("path", r.URL.Path),
			slog.Any("error", err))
	}
}

// RequestID returns the request's ID for journal and audit tracing.
func RequestID(r *http.Request) string { return httpx.RequestIDFrom(r.Context()) }
