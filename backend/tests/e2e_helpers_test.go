package tests

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/l-tting/moneta/backend/internal/app"
	"github.com/l-tting/moneta/backend/internal/config"
	"github.com/l-tting/moneta/backend/internal/platform/database"
)

// e2e is one black-box test environment: the exact production handler
// (app.NewHandler) behind a real HTTP server, on a real PostgreSQL.
type e2e struct {
	t    *testing.T
	srv  *httptest.Server
	pool *pgxpool.Pool
}

var migrateOnce sync.Once
var migrateErr error

func newE2E(t *testing.T) *e2e {
	return newE2EWithAuth(t, nil)
}

func newE2EWithAuth(t *testing.T, tweak func(*config.AuthConfig)) *e2e {
	t.Helper()
	url := os.Getenv("TEST_DATABASE_URL")
	if url == "" {
		t.Skip("TEST_DATABASE_URL not set; skipping end-to-end test")
	}
	migrateOnce.Do(func() { migrateErr = database.MigrateUp(url) })
	if migrateErr != nil {
		t.Fatalf("migrate up: %v", migrateErr)
	}
	pool, err := database.Connect(context.Background(),
		config.DatabaseConfig{URL: url, MaxConns: 10, ConnectTimeout: 5 * time.Second}, "moneta-e2e")
	if err != nil {
		t.Fatalf("connect: %v", err)
	}
	secret := make([]byte, 48)
	_, _ = rand.Read(secret)
	cfg := config.AuthConfig{
		TokenSecret:       secret,
		AccessTokenTTL:    15 * time.Minute,
		RefreshTokenTTL:   720 * time.Hour,
		SessionTTL:        2160 * time.Hour,
		RateLimitPerIP:    100000, // every test request comes from 127.0.0.1
		RateLimitPerEmail: 10,
		RateLimitWindow:   15 * time.Minute,
	}
	if tweak != nil {
		tweak(&cfg)
	}
	h, err := app.NewHandler(pool, cfg, slog.New(slog.NewTextHandler(io.Discard, nil)))
	if err != nil {
		t.Fatalf("app.NewHandler: %v", err)
	}
	srv := httptest.NewServer(h)
	t.Cleanup(func() { srv.Close(); pool.Close() })
	return &e2e{t: t, srv: srv, pool: pool}
}

// resp is a decoded response.
type resp struct {
	Status int
	Header http.Header
	Raw    []byte
	Body   map[string]any
}

func (r resp) code() string {
	if e, ok := r.Body["error"].(map[string]any); ok {
		s, _ := e["code"].(string)
		return s
	}
	return ""
}

func (r resp) str(k string) string { s, _ := r.Body[k].(string); return s }
func (r resp) num(k string) int64  { return num(r.Body[k]) }
func (r resp) list(k string) []map[string]any {
	return asList(r.Body[k])
}

func asList(v any) []map[string]any {
	arr, _ := v.([]any)
	out := make([]map[string]any, 0, len(arr))
	for _, x := range arr {
		m, _ := x.(map[string]any)
		out = append(out, m)
	}
	return out
}

func num(v any) int64 {
	switch n := v.(type) {
	case json.Number:
		i, err := n.Int64()
		if err != nil {
			panic(fmt.Sprintf("not an int64: %v", n))
		}
		return i
	case nil:
		return 0
	default:
		panic(fmt.Sprintf("not a number: %T %v", v, v))
	}
}

// request sends method path with body (marshalled unless []byte/string) and
// headers, and checks the conventions every /api/v1 response must follow.
func (e *e2e) request(method, path, token string, body any, headers map[string]string) resp {
	e.t.Helper()
	var rdr io.Reader
	switch b := body.(type) {
	case nil:
	case []byte:
		rdr = bytes.NewReader(b)
	case string:
		rdr = strings.NewReader(b)
	default:
		raw, err := json.Marshal(b)
		if err != nil {
			e.t.Fatal(err)
		}
		rdr = bytes.NewReader(raw)
	}
	req, err := http.NewRequest(method, e.srv.URL+path, rdr)
	if err != nil {
		e.t.Fatal(err)
	}
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	for k, v := range headers {
		req.Header.Set(k, v)
	}
	hr, err := http.DefaultClient.Do(req)
	if err != nil {
		e.t.Fatalf("%s %s: %v", method, path, err)
	}
	defer hr.Body.Close()
	raw, _ := io.ReadAll(hr.Body)
	r := resp{Status: hr.StatusCode, Header: hr.Header, Raw: raw}
	if len(bytes.TrimSpace(raw)) > 0 {
		dec := json.NewDecoder(bytes.NewReader(raw))
		dec.UseNumber()
		if err := dec.Decode(&r.Body); err != nil {
			e.t.Fatalf("%s %s: non-JSON body (%d): %q", method, path, hr.StatusCode, raw)
		}
	}
	// Conventions from the contract.
	if hr.Header.Get("X-Request-ID") == "" {
		e.t.Errorf("%s %s: missing X-Request-ID", method, path)
	}
	if strings.HasPrefix(path, "/api/") && hr.Header.Get("Cache-Control") != "no-store" {
		e.t.Errorf("%s %s: Cache-Control = %q, want no-store", method, path, hr.Header.Get("Cache-Control"))
	}
	if r.Status >= 400 {
		eb, ok := r.Body["error"].(map[string]any)
		if !ok || eb["code"] == "" || eb["message"] == "" {
			e.t.Errorf("%s %s: %d without error envelope: %s", method, path, r.Status, raw)
		} else if eb["request_id"] != hr.Header.Get("X-Request-ID") {
			e.t.Errorf("%s %s: request_id %v != header %q", method, path, eb["request_id"], hr.Header.Get("X-Request-ID"))
		}
	}
	return r
}

// user is a registered, signed-in client.
type user struct {
	e       *e2e
	ID      string
	Email   string
	Token   string
	Refresh string
}

func (e *e2e) register(t *testing.T) *user {
	t.Helper()
	email := fmt.Sprintf("qa-%s@example.com", uuid.NewString()[:13])
	r := e.request("POST", "/api/v1/auth/register", "", map[string]any{
		"email": email, "password": "correct horse 1", "display_name": "QA",
		"device_name": "QA runner", "installation_id": uuid.NewString(),
	}, nil)
	if r.Status != http.StatusCreated {
		t.Fatalf("register: %d %s", r.Status, r.Raw)
	}
	requireFields(t, "AuthResponse", r.Body, "token_type", "access_token", "access_token_expires_at", "refresh_token", "refresh_token_expires_at", "user")
	u, _ := r.Body["user"].(map[string]any)
	return &user{e: e, ID: u["id"].(string), Email: email, Token: r.str("access_token"), Refresh: r.str("refresh_token")}
}

func (u *user) get(path string) resp {
	u.e.t.Helper()
	return u.e.request("GET", path, u.Token, nil, nil)
}
func (u *user) send(method, path string, body any) resp {
	u.e.t.Helper()
	return u.e.request(method, path, u.Token, body, nil)
}

// idem sends a request with a fresh Idempotency-Key.
func (u *user) idem(method, path string, body any) resp {
	u.e.t.Helper()
	return u.e.request(method, path, u.Token, body, map[string]string{"Idempotency-Key": uuid.NewString()})
}

func (u *user) mustOK(r resp, want int, what string) resp {
	u.e.t.Helper()
	if r.Status != want {
		u.e.t.Fatalf("%s: status %d, want %d: %s", what, r.Status, want, r.Raw)
	}
	return r
}

func (u *user) createAccount(name, kind string, opening int64) map[string]any {
	u.e.t.Helper()
	body := map[string]any{"name": name, "kind": kind}
	if opening != 0 {
		body["opening_balance"] = opening
	}
	r := u.mustOK(u.idem("POST", "/api/v1/accounts", body), 201, "create account "+name)
	requireFields(u.e.t, "Account", r.Body, "id", "name", "kind", "currency", "balance", "status", "sort_order", "created_at", "updated_at", "version")
	return r.Body
}

func (u *user) account(id string) map[string]any {
	u.e.t.Helper()
	return u.mustOK(u.get("/api/v1/accounts/"+id), 200, "get account").Body
}

func (u *user) balance(id string) int64 { u.e.t.Helper(); return num(u.account(id)["balance"]) }

func (u *user) categoryID(kind, name string) string {
	u.e.t.Helper()
	r := u.mustOK(u.get("/api/v1/categories?kind="+kind+"&status=all"), 200, "list categories")
	for _, c := range r.list("categories") {
		if c["name"] == name {
			return c["id"].(string)
		}
	}
	u.e.t.Fatalf("category %s/%s not found", kind, name)
	return ""
}

func (u *user) post(body map[string]any) resp {
	u.e.t.Helper()
	return u.idem("POST", "/api/v1/transactions", body)
}

func (u *user) mustPost(body map[string]any) map[string]any {
	u.e.t.Helper()
	r := u.mustOK(u.post(body), 201, fmt.Sprintf("post %v", body["type"]))
	requireFields(u.e.t, "Transaction", r.Body, "id", "type", "status", "transaction_date", "amount", "currency", "description", "lines", "created_at", "updated_at", "version")
	return r.Body
}

func (u *user) dashboard() resp {
	u.e.t.Helper()
	r := u.mustOK(u.get("/api/v1/dashboard"), 200, "dashboard")
	requireFields(u.e.t, "Dashboard", r.Body, "month", "currency", "total_balance", "monthly_income", "monthly_expenses", "net_cash_flow", "accounts", "recent_transactions", "spending_by_category")
	return r
}

func requireFields(t *testing.T, schema string, m map[string]any, fields ...string) {
	t.Helper()
	for _, f := range fields {
		if _, ok := m[f]; !ok {
			t.Errorf("%s missing required field %q: %v", schema, f, m)
		}
	}
}

func expectErr(t *testing.T, r resp, status int, code string) {
	t.Helper()
	if r.Status != status || r.code() != code {
		t.Errorf("got %d %q, want %d %q: %s", r.Status, r.code(), status, code, r.Raw)
	}
}

// today returns the user's local date (default zone Africa/Nairobi).
func today() time.Time {
	loc, err := time.LoadLocation("Africa/Nairobi")
	if err != nil {
		loc = time.FixedZone("EAT", 3*3600)
	}
	n := time.Now().In(loc)
	return time.Date(n.Year(), n.Month(), n.Day(), 0, 0, 0, 0, time.UTC)
}
