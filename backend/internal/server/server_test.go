package server

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

type fakePinger struct{ err error }

func (f fakePinger) Ping(context.Context) error { return f.err }

func discardLogger() *slog.Logger { return slog.New(slog.NewTextHandler(io.Discard, nil)) }

func newTestHandler(db Pinger) http.Handler {
	return NewHandler(Deps{
		Logger: slog.New(slog.NewTextHandler(io.Discard, nil)),
		DB:     db,
	})
}

func do(t *testing.T, h http.Handler, method, path string, headers map[string]string) *httptest.ResponseRecorder {
	t.Helper()
	req := httptest.NewRequest(method, path, nil)
	for k, v := range headers {
		req.Header.Set(k, v)
	}
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	return rec
}

func decode[T any](t *testing.T, rec *httptest.ResponseRecorder) T {
	t.Helper()
	if ct := rec.Header().Get("Content-Type"); !strings.HasPrefix(ct, "application/json") {
		t.Fatalf("Content-Type = %q, want application/json", ct)
	}
	var v T
	if err := json.Unmarshal(rec.Body.Bytes(), &v); err != nil {
		t.Fatalf("decode body %q: %v", rec.Body.String(), err)
	}
	return v
}

func TestLiveness(t *testing.T) {
	// Liveness must succeed even when the database is down.
	rec := do(t, newTestHandler(fakePinger{err: errors.New("down")}), http.MethodGet, "/healthz", nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d, want 200", rec.Code)
	}
	if body := decode[healthResponse](t, rec); body.Status != "ok" {
		t.Errorf("status field = %q, want ok", body.Status)
	}
}

func TestReadiness(t *testing.T) {
	tests := []struct {
		name       string
		pingErr    error
		wantCode   int
		wantStatus string
		wantDB     string
	}{
		{"database reachable", nil, http.StatusOK, "ok", "ok"},
		{"database unreachable", errors.New("dial tcp 10.0.0.5:5432: connection refused"), http.StatusServiceUnavailable, "unavailable", "unavailable"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			rec := do(t, newTestHandler(fakePinger{err: tt.pingErr}), http.MethodGet, "/readyz", nil)
			if rec.Code != tt.wantCode {
				t.Fatalf("status = %d, want %d", rec.Code, tt.wantCode)
			}
			body := decode[healthResponse](t, rec)
			if body.Status != tt.wantStatus || body.Checks["database"] != tt.wantDB {
				t.Errorf("body = %+v", body)
			}
			if strings.Contains(rec.Body.String(), "10.0.0.5") {
				t.Error("readiness response leaks internal error details")
			}
		})
	}
}

func TestUnknownRouteReturnsJSONError(t *testing.T) {
	rec := do(t, newTestHandler(fakePinger{}), http.MethodGet, "/api/v1/nope", nil)
	if rec.Code != http.StatusNotFound {
		t.Fatalf("status = %d, want 404", rec.Code)
	}
	body := decode[ErrorResponse](t, rec)
	if body.Error.Code != "not_found" {
		t.Errorf("code = %q, want not_found", body.Error.Code)
	}
	if body.Error.RequestID == "" || body.Error.RequestID != rec.Header().Get(requestIDHeader) {
		t.Errorf("request_id %q does not match header %q", body.Error.RequestID, rec.Header().Get(requestIDHeader))
	}
}

func TestRequestID(t *testing.T) {
	h := newTestHandler(fakePinger{})

	t.Run("generated when absent", func(t *testing.T) {
		rec := do(t, h, http.MethodGet, "/healthz", nil)
		if got := rec.Header().Get(requestIDHeader); len(got) != 32 {
			t.Errorf("generated request ID = %q, want 32 hex chars", got)
		}
	})
	t.Run("honoured when well-formed", func(t *testing.T) {
		rec := do(t, h, http.MethodGet, "/healthz", map[string]string{requestIDHeader: "abc-123"})
		if got := rec.Header().Get(requestIDHeader); got != "abc-123" {
			t.Errorf("request ID = %q, want abc-123", got)
		}
	})
	t.Run("replaced when malformed", func(t *testing.T) {
		rec := do(t, h, http.MethodGet, "/healthz", map[string]string{requestIDHeader: "bad id\nwith newline"})
		if got := rec.Header().Get(requestIDHeader); got == "bad id\nwith newline" || len(got) != 32 {
			t.Errorf("malformed request ID not replaced: %q", got)
		}
	})
}

func TestRecovererReturnsJSON500(t *testing.T) {
	logger := slog.New(slog.NewTextHandler(io.Discard, nil))
	h := requestID(recoverer(logger)(http.HandlerFunc(func(http.ResponseWriter, *http.Request) {
		panic("boom")
	})))
	rec := do(t, h, http.MethodGet, "/", nil)
	if rec.Code != http.StatusInternalServerError {
		t.Fatalf("status = %d, want 500", rec.Code)
	}
	body := decode[ErrorResponse](t, rec)
	if body.Error.Code != "internal_error" || strings.Contains(rec.Body.String(), "boom") {
		t.Errorf("unexpected body: %s", rec.Body.String())
	}
}
