package httpx

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

type sample struct {
	Name   string `json:"name"`
	Amount int64  `json:"amount"`
}

func decodeBody(t *testing.T, body, contentType string) error {
	t.Helper()
	req := httptest.NewRequest(http.MethodPost, "/", strings.NewReader(body))
	if contentType != "" {
		req.Header.Set("Content-Type", contentType)
	}
	var dst sample
	return DecodeJSON(httptest.NewRecorder(), req, &dst)
}

func TestDecodeJSON(t *testing.T) {
	tests := []struct {
		name, body, ct string
		wantStatus     int
		wantCode       string
	}{
		{"valid", `{"name":"a","amount":150000}`, "application/json", 0, ""},
		{"valid without content type", `{"name":"a"}`, "", 0, ""},
		{"unknown field", `{"name":"a","extra":1}`, "application/json", 400, "invalid_json"},
		{"float amount rejected", `{"amount":1.5}`, "application/json", 400, "invalid_json"},
		{"empty body", ``, "application/json", 400, "invalid_json"},
		{"malformed", `{"name":`, "application/json", 400, "invalid_json"},
		{"trailing object", `{"name":"a"}{"name":"b"}`, "application/json", 400, "invalid_json"},
		{"wrong content type", `{"name":"a"}`, "text/plain", 415, "unsupported_media_type"},
		{"too large", `{"name":"` + strings.Repeat("x", int(MaxBodyBytes)) + `"}`, "application/json", 413, "body_too_large"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			err := decodeBody(t, tt.body, tt.ct)
			if tt.wantStatus == 0 {
				if err != nil {
					t.Fatalf("unexpected error: %v", err)
				}
				return
			}
			var e *Error
			if !errors.As(err, &e) {
				t.Fatalf("error = %v, want *Error", err)
			}
			if e.Status != tt.wantStatus || e.Code != tt.wantCode {
				t.Errorf("got %d %s, want %d %s", e.Status, e.Code, tt.wantStatus, tt.wantCode)
			}
		})
	}
}

func TestWriteErr(t *testing.T) {
	req := httptest.NewRequest(http.MethodGet, "/", nil)
	req = req.WithContext(WithRequestID(req.Context(), "rid-1"))

	t.Run("typed error with details", func(t *testing.T) {
		rec := httptest.NewRecorder()
		WriteErr(rec, req, fmt.Errorf("wrapped: %w", Validation(FieldError{Field: "amount", Message: "must be positive"})), nil)
		if rec.Code != http.StatusUnprocessableEntity {
			t.Fatalf("status = %d", rec.Code)
		}
		var body ErrorResponse
		if err := json.Unmarshal(rec.Body.Bytes(), &body); err != nil {
			t.Fatal(err)
		}
		if body.Error.Code != "validation_failed" || body.Error.RequestID != "rid-1" ||
			len(body.Error.Details) != 1 || body.Error.Details[0].Field != "amount" {
			t.Errorf("body = %+v", body)
		}
	})

	t.Run("unexpected error is hidden and logged", func(t *testing.T) {
		rec := httptest.NewRecorder()
		var logged error
		WriteErr(rec, req, errors.New("pq: secret internals"), func(_ *http.Request, err error) { logged = err })
		if rec.Code != http.StatusInternalServerError || strings.Contains(rec.Body.String(), "secret") {
			t.Errorf("got %d %s", rec.Code, rec.Body.String())
		}
		if logged == nil {
			t.Error("error was not logged")
		}
	})
}
