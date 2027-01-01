package server

import (
	"bytes"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/l-tting/moneta/backend/internal/httpx"
)

type echoModule struct{}

func (echoModule) RegisterRoutes(mux *http.ServeMux) {
	mux.HandleFunc("POST /api/v1/echo", func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		if err := httpx.DecodeJSON(w, r, &body); err != nil {
			httpx.WriteErr(w, r, err, nil)
			return
		}
		httpx.WriteJSON(w, http.StatusOK, body)
	})
	mux.HandleFunc("POST /api/v1/raw", func(w http.ResponseWriter, r *http.Request) {
		if _, err := io.ReadAll(r.Body); err != nil {
			httpx.WriteError(w, r, http.StatusRequestEntityTooLarge, "body_too_large", "too large")
			return
		}
		w.WriteHeader(http.StatusNoContent)
	})
}

func newModuleHandler() http.Handler {
	return NewHandler(Deps{Logger: discardLogger(), DB: fakePinger{}, Modules: []Module{echoModule{}}})
}

func TestMethodNotAllowedIsJSON(t *testing.T) {
	h := newModuleHandler()
	for _, tc := range []struct{ method, path, allow string }{
		{http.MethodPost, "/healthz", "GET, HEAD"},
		{http.MethodGet, "/api/v1/echo", "POST"},
		{http.MethodDelete, "/readyz", "GET, HEAD"},
	} {
		rec := do(t, h, tc.method, tc.path, nil)
		if rec.Code != http.StatusMethodNotAllowed {
			t.Fatalf("%s %s: status = %d, want 405", tc.method, tc.path, rec.Code)
		}
		if got := rec.Header().Get("Allow"); got != tc.allow {
			t.Errorf("%s %s: Allow = %q, want %q", tc.method, tc.path, got, tc.allow)
		}
		if body := decode[ErrorResponse](t, rec); body.Error.Code != "method_not_allowed" || body.Error.RequestID == "" {
			t.Errorf("body = %+v", body)
		}
	}
	// Unknown paths stay 404.
	if rec := do(t, h, http.MethodPost, "/api/v1/missing", nil); rec.Code != http.StatusNotFound {
		t.Errorf("unknown path status = %d, want 404", rec.Code)
	}
}

func TestNoStoreOnAPIResponses(t *testing.T) {
	h := newModuleHandler()
	if got := do(t, h, http.MethodGet, "/api/v1/nope", nil).Header().Get("Cache-Control"); got != "no-store" {
		t.Errorf("API Cache-Control = %q, want no-store", got)
	}
	req := httptest.NewRequest(http.MethodPost, "/api/v1/echo", strings.NewReader(`{"a":1}`))
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || rec.Header().Get("Cache-Control") != "no-store" {
		t.Errorf("echo: status %d, Cache-Control %q", rec.Code, rec.Header().Get("Cache-Control"))
	}
	if got := do(t, h, http.MethodGet, "/healthz", nil).Header().Get("Cache-Control"); got != "" {
		t.Errorf("healthz Cache-Control = %q, want unset", got)
	}
}

func TestBodyLimit(t *testing.T) {
	h := newModuleHandler()
	big := bytes.Repeat([]byte("a"), int(httpx.MaxBodyBytes)+1)

	// Declared length over the limit: rejected before the handler runs.
	req := httptest.NewRequest(http.MethodPost, "/api/v1/raw", bytes.NewReader(big))
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusRequestEntityTooLarge {
		t.Fatalf("declared oversize: status = %d, want 413", rec.Code)
	}
	if body := decode[ErrorResponse](t, rec); body.Error.Code != "body_too_large" {
		t.Errorf("code = %q", body.Error.Code)
	}

	// Unknown length (chunked): the reader stops at the limit.
	req = httptest.NewRequest(http.MethodPost, "/api/v1/raw", io.NopCloser(bytes.NewReader(big)))
	req.ContentLength = -1
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusRequestEntityTooLarge {
		t.Fatalf("chunked oversize: status = %d, want 413", rec.Code)
	}

	// JSON decoding reports oversize bodies as 413 too.
	jsonBig := `{"a":"` + strings.Repeat("x", int(httpx.MaxBodyBytes)) + `"}`
	req = httptest.NewRequest(http.MethodPost, "/api/v1/echo", io.NopCloser(strings.NewReader(jsonBig)))
	req.ContentLength = -1
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusRequestEntityTooLarge {
		t.Fatalf("json oversize: status = %d, want 413", rec.Code)
	}
}

func TestStrictJSONDecoding(t *testing.T) {
	h := newModuleHandler()
	for _, body := range []string{`{"a":1} {"b":2}`, `not json`, ``} {
		req := httptest.NewRequest(http.MethodPost, "/api/v1/echo", strings.NewReader(body))
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		if rec.Code != http.StatusBadRequest {
			t.Errorf("body %q: status = %d, want 400", body, rec.Code)
		}
	}
}
