package auth

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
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
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/l-tting/moneta/backend/internal/config"
	"github.com/l-tting/moneta/backend/internal/platform/database"
	"github.com/l-tting/moneta/backend/internal/server"
)

// ---- harness

var (
	poolOnce sync.Once
	testPool *pgxpool.Pool
	poolErr  error
)

func integrationPool(t *testing.T) *pgxpool.Pool {
	t.Helper()
	url := os.Getenv("TEST_DATABASE_URL")
	if url == "" {
		t.Skip("TEST_DATABASE_URL not set; skipping integration test")
	}
	poolOnce.Do(func() {
		if poolErr = database.MigrateUp(url); poolErr != nil {
			return
		}
		testPool, poolErr = database.Connect(context.Background(),
			config.DatabaseConfig{URL: url, MaxConns: 4, ConnectTimeout: 5 * time.Second}, "moneta-test")
	})
	if poolErr != nil {
		t.Fatalf("test database: %v", poolErr)
	}
	return testPool
}

type fakeProvisioner struct {
	mu    sync.Mutex
	calls []uuid.UUID
	err   error
}

func (f *fakeProvisioner) ProvisionUser(_ context.Context, tx pgx.Tx, userID uuid.UUID) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	if tx == nil {
		return errors.New("nil tx")
	}
	f.calls = append(f.calls, userID)
	return f.err
}

type harness struct {
	t     *testing.T
	h     http.Handler
	clk   *safeClock
	prov  *fakeProvisioner
	pool  *pgxpool.Pool
	limit config.AuthConfig
}

type safeClock struct {
	mu sync.Mutex
	t  time.Time
}

func (c *safeClock) now() time.Time { c.mu.Lock(); defer c.mu.Unlock(); return c.t }
func (c *safeClock) advance(d time.Duration) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.t = c.t.Add(d)
}

func testAuthConfig() config.AuthConfig {
	return config.AuthConfig{
		TokenSecret:       []byte("integration-test-secret-0123456789abcdef"),
		AccessTokenTTL:    15 * time.Minute,
		RefreshTokenTTL:   720 * time.Hour,
		SessionTTL:        2160 * time.Hour,
		RateLimitPerIP:    1000,
		RateLimitPerEmail: 10,
		RateLimitWindow:   15 * time.Minute,
	}
}

func newHarness(t *testing.T, mutate func(*config.AuthConfig)) *harness {
	t.Helper()
	pool := integrationPool(t)
	cfg := testAuthConfig()
	if mutate != nil {
		mutate(&cfg)
	}
	clk := &safeClock{t: time.Now()}
	prov := &fakeProvisioner{}
	logger := slog.New(slog.NewTextHandler(io.Discard, nil))
	m, err := newModule(pool, cfg, prov, logger, clk.now)
	if err != nil {
		t.Fatal(err)
	}
	// A protected probe route, as a financial module would register it.
	probe := moduleFunc(func(mux *http.ServeMux) {
		mux.Handle("GET /api/v1/probe", m.RequireAuth(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			uid, ok := UserIDFrom(r.Context())
			if !ok {
				t.Error("no user in context")
			}
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(map[string]string{"user_id": uid.String()})
		})))
	})
	h := server.NewHandler(server.Deps{Logger: logger, DB: pool, Modules: []server.Module{m, probe}})
	return &harness{t: t, h: h, clk: clk, prov: prov, pool: pool, limit: cfg}
}

type moduleFunc func(*http.ServeMux)

func (f moduleFunc) RegisterRoutes(mux *http.ServeMux) { f(mux) }

type resp struct {
	code   int
	header http.Header
	body   map[string]any
	raw    string
}

func (r resp) errCode() string {
	e, _ := r.body["error"].(map[string]any)
	c, _ := e["code"].(string)
	return c
}

func (h *harness) do(method, path, token string, body any) resp {
	h.t.Helper()
	var rd io.Reader
	switch b := body.(type) {
	case nil:
	case string:
		rd = strings.NewReader(b)
	default:
		buf, _ := json.Marshal(b)
		rd = bytes.NewReader(buf)
	}
	req := httptest.NewRequest(method, path, rd)
	req.RemoteAddr = "192.0.2.10:1234"
	if rd != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	rec := httptest.NewRecorder()
	h.h.ServeHTTP(rec, req)
	out := resp{code: rec.Code, header: rec.Header(), raw: rec.Body.String()}
	if rec.Body.Len() > 0 {
		_ = json.Unmarshal(rec.Body.Bytes(), &out.body)
	}
	return out
}

func uniqueEmail() string { return "user-" + uuid.NewString()[:13] + "@example.com" }

type tokens struct{ access, refresh, userID string }

func (h *harness) register(email, password string) tokens {
	h.t.Helper()
	r := h.do("POST", "/api/v1/auth/register", "", map[string]any{
		"email": email, "password": password, "display_name": "Test", "device_name": "iPhone",
		"installation_id": uuid.NewString(),
	})
	if r.code != http.StatusCreated {
		h.t.Fatalf("register: %d %s", r.code, r.raw)
	}
	return tokensFrom(h.t, r)
}

func (h *harness) login(email, password string) tokens {
	h.t.Helper()
	r := h.do("POST", "/api/v1/auth/login", "", map[string]any{"email": email, "password": password, "device_name": "Mac"})
	if r.code != http.StatusOK {
		h.t.Fatalf("login: %d %s", r.code, r.raw)
	}
	return tokensFrom(h.t, r)
}

func tokensFrom(t *testing.T, r resp) tokens {
	t.Helper()
	user, _ := r.body["user"].(map[string]any)
	tk := tokens{access: str(r.body["access_token"]), refresh: str(r.body["refresh_token"]), userID: str(user["id"])}
	if tk.access == "" || tk.refresh == "" || tk.userID == "" || r.body["token_type"] != "Bearer" {
		t.Fatalf("bad auth response: %s", r.raw)
	}
	return tk
}

func str(v any) string { s, _ := v.(string); return s }

// ---- tests

func TestRegisterLoginAndProfile(t *testing.T) {
	h := newHarness(t, nil)
	email := uniqueEmail()
	tk := h.register("  "+strings.ToUpper(email)+" ", "s3cret-password")

	if len(h.prov.calls) != 1 || h.prov.calls[0].String() != tk.userID {
		t.Errorf("provisioner calls = %v, want [%s]", h.prov.calls, tk.userID)
	}

	me := h.do("GET", "/api/v1/me", tk.access, nil)
	if me.code != 200 || me.body["email"] != email || me.body["display_name"] != "Test" ||
		me.body["base_currency"] != "KES" || me.body["timezone"] != "Africa/Nairobi" {
		t.Fatalf("GET /me: %d %s", me.code, me.raw)
	}
	if me.header.Get("Cache-Control") != "no-store" {
		t.Errorf("Cache-Control = %q", me.header.Get("Cache-Control"))
	}

	if r := h.do("GET", "/api/v1/probe", tk.access, nil); r.code != 200 || r.body["user_id"] != tk.userID {
		t.Errorf("probe: %d %s", r.code, r.raw)
	}

	tk2 := h.login(email, "s3cret-password")
	if tk2.userID != tk.userID {
		t.Error("login returned a different user")
	}

	var audits int
	if err := h.pool.QueryRow(context.Background(),
		"SELECT count(*) FROM audit_events WHERE user_id = $1 AND action IN ('user.registered','session.login')", tk.userID).Scan(&audits); err != nil || audits != 2 {
		t.Errorf("audit events = %d, %v; want 2", audits, err)
	}
	var stored string
	_ = h.pool.QueryRow(context.Background(), "SELECT password_hash FROM user_credentials WHERE user_id = $1", tk.userID).Scan(&stored)
	if !strings.HasPrefix(stored, "$argon2id$") || strings.Contains(stored, "s3cret") {
		t.Errorf("stored hash %q", stored)
	}
}

func TestRegisterValidationAndDuplicates(t *testing.T) {
	h := newHarness(t, nil)
	email := uniqueEmail()
	h.register(email, "password-1")

	if r := h.do("POST", "/api/v1/auth/register", "", map[string]any{"email": strings.ToUpper(email), "password": "password-2"}); r.code != 409 || r.errCode() != "email_taken" {
		t.Errorf("duplicate: %d %s", r.code, r.raw)
	}
	r := h.do("POST", "/api/v1/auth/register", "", map[string]any{"email": "nope", "password": "short", "installation_id": "x"})
	if r.code != 422 || r.errCode() != "validation_failed" {
		t.Fatalf("invalid: %d %s", r.code, r.raw)
	}
	details, _ := r.body["error"].(map[string]any)["details"].([]any)
	if len(details) != 3 {
		t.Errorf("details = %v, want email, password and installation_id", details)
	}
	if r := h.do("POST", "/api/v1/auth/register", "", `{"email":"a@b.co","password":"password-1","admin":true}`); r.code != 400 || r.errCode() != "invalid_json" {
		t.Errorf("unknown field: %d %s", r.code, r.raw)
	}
	big := `{"email":"a@b.co","password":"` + strings.Repeat("x", 70000) + `"}`
	if r := h.do("POST", "/api/v1/auth/register", "", big); r.code != 413 || r.errCode() != "body_too_large" {
		t.Errorf("oversize: %d %s", r.code, r.raw)
	}
}

func TestRegisterRollsBackWhenProvisioningFails(t *testing.T) {
	h := newHarness(t, nil)
	h.prov.err = errors.New("ledger down")
	email := uniqueEmail()
	r := h.do("POST", "/api/v1/auth/register", "", map[string]any{"email": email, "password": "password-1"})
	if r.code != 500 || r.errCode() != "internal_error" || strings.Contains(r.raw, "ledger down") {
		t.Fatalf("register: %d %s", r.code, r.raw)
	}
	var n int
	_ = h.pool.QueryRow(context.Background(), "SELECT count(*) FROM users WHERE email = $1", email).Scan(&n)
	if n != 0 {
		t.Error("user persisted despite provisioning failure")
	}
}

func TestLoginFailuresAreIndistinguishable(t *testing.T) {
	h := newHarness(t, nil)
	email := uniqueEmail()
	h.register(email, "password-1")

	wrong := h.do("POST", "/api/v1/auth/login", "", map[string]any{"email": email, "password": "password-2"})
	unknown := h.do("POST", "/api/v1/auth/login", "", map[string]any{"email": uniqueEmail(), "password": "password-2"})
	for _, r := range []resp{wrong, unknown} {
		if r.code != 401 || r.errCode() != "invalid_credentials" {
			t.Errorf("got %d %s", r.code, r.raw)
		}
	}
	if wrong.body["error"].(map[string]any)["message"] != unknown.body["error"].(map[string]any)["message"] {
		t.Error("messages differ between wrong password and unknown email")
	}
	if r := h.do("POST", "/api/v1/auth/login", "", map[string]any{"email": "", "password": ""}); r.code != 422 {
		t.Errorf("empty login: %d", r.code)
	}
}

func TestRefreshRotationAndReuseDetection(t *testing.T) {
	h := newHarness(t, nil)
	tk := h.register(uniqueEmail(), "password-1")

	r := h.do("POST", "/api/v1/auth/refresh", "", map[string]any{"refresh_token": tk.refresh})
	if r.code != 200 {
		t.Fatalf("refresh: %d %s", r.code, r.raw)
	}
	tk2 := tokensFrom(t, r)
	if tk2.refresh == tk.refresh || tk2.userID != tk.userID {
		t.Fatal("refresh token not rotated")
	}
	if r := h.do("GET", "/api/v1/me", tk2.access, nil); r.code != 200 {
		t.Fatalf("new access token rejected: %d", r.code)
	}

	// Replaying the spent token revokes the session.
	if r := h.do("POST", "/api/v1/auth/refresh", "", map[string]any{"refresh_token": tk.refresh}); r.code != 401 || r.errCode() != "invalid_refresh_token" {
		t.Fatalf("reuse: %d %s", r.code, r.raw)
	}
	if r := h.do("GET", "/api/v1/me", tk2.access, nil); r.code != 401 || r.errCode() != "unauthorized" {
		t.Errorf("access token after reuse detection: %d", r.code)
	}
	if r := h.do("POST", "/api/v1/auth/refresh", "", map[string]any{"refresh_token": tk2.refresh}); r.code != 401 {
		t.Errorf("successor refresh token after reuse detection: %d", r.code)
	}
	var reason string
	_ = h.pool.QueryRow(context.Background(),
		"SELECT revoke_reason FROM sessions WHERE user_id = $1", tk.userID).Scan(&reason)
	if reason != "reuse_detected" {
		t.Errorf("revoke_reason = %q", reason)
	}
	for _, bad := range []string{"", "garbage", strings.Repeat("a", 200)} {
		if r := h.do("POST", "/api/v1/auth/refresh", "", map[string]any{"refresh_token": bad}); r.code != 401 {
			t.Errorf("refresh %q: %d", bad, r.code)
		}
	}
}

func TestConcurrentRefreshOnlyOneWins(t *testing.T) {
	h := newHarness(t, nil)
	tk := h.register(uniqueEmail(), "password-1")
	var wg sync.WaitGroup
	codes := make([]int, 4)
	for i := range codes {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			codes[i] = h.do("POST", "/api/v1/auth/refresh", "", map[string]any{"refresh_token": tk.refresh}).code
		}(i)
	}
	wg.Wait()
	ok := 0
	for _, c := range codes {
		if c == 200 {
			ok++
		}
	}
	if ok != 1 {
		t.Errorf("codes = %v, want exactly one 200", codes)
	}
}

func TestExpiry(t *testing.T) {
	h := newHarness(t, func(c *config.AuthConfig) { c.RefreshTokenTTL = time.Hour; c.SessionTTL = 2 * time.Hour })
	tk := h.register(uniqueEmail(), "password-1")

	h.clk.advance(16 * time.Minute)
	if r := h.do("GET", "/api/v1/me", tk.access, nil); r.code != 401 {
		t.Errorf("expired access token: %d", r.code)
	}
	r := h.do("POST", "/api/v1/auth/refresh", "", map[string]any{"refresh_token": tk.refresh})
	if r.code != 200 {
		t.Fatalf("refresh: %d %s", r.code, r.raw)
	}
	tk2 := tokensFrom(t, r)

	h.clk.advance(61 * time.Minute) // refresh token (1h) expired
	if r := h.do("POST", "/api/v1/auth/refresh", "", map[string]any{"refresh_token": tk2.refresh}); r.code != 401 {
		t.Errorf("expired refresh token: %d", r.code)
	}

	tk3 := h.login(stringEmail(h, tk.userID), "password-1")
	h.clk.advance(2*time.Hour + time.Minute) // session expired
	if r := h.do("POST", "/api/v1/auth/refresh", "", map[string]any{"refresh_token": tk3.refresh}); r.code != 401 {
		t.Errorf("refresh after session expiry: %d", r.code)
	}
}

func stringEmail(h *harness, userID string) string {
	var e string
	_ = h.pool.QueryRow(context.Background(), "SELECT email FROM users WHERE id = $1", userID).Scan(&e)
	return e
}

func TestLogoutAndSessions(t *testing.T) {
	h := newHarness(t, nil)
	email := uniqueEmail()
	phone := h.register(email, "password-1")
	mac := h.login(email, "password-1")

	r := h.do("GET", "/api/v1/auth/sessions", phone.access, nil)
	sessions, _ := r.body["sessions"].([]any)
	if r.code != 200 || len(sessions) != 2 {
		t.Fatalf("sessions: %d %s", r.code, r.raw)
	}
	var macSession string
	current := 0
	for _, s := range sessions {
		m := s.(map[string]any)
		if m["current"] == true {
			current++
		} else {
			macSession = str(m["id"])
		}
	}
	if current != 1 || macSession == "" {
		t.Fatalf("current flags wrong: %s", r.raw)
	}

	// Remote logout of the Mac.
	if r := h.do("DELETE", "/api/v1/auth/sessions/"+macSession, phone.access, nil); r.code != 204 {
		t.Fatalf("revoke: %d %s", r.code, r.raw)
	}
	if r := h.do("GET", "/api/v1/me", mac.access, nil); r.code != 401 {
		t.Errorf("revoked session's access token: %d", r.code)
	}
	if r := h.do("POST", "/api/v1/auth/refresh", "", map[string]any{"refresh_token": mac.refresh}); r.code != 401 {
		t.Errorf("revoked session's refresh token: %d", r.code)
	}
	if r := h.do("DELETE", "/api/v1/auth/sessions/"+macSession, phone.access, nil); r.code != 204 {
		t.Errorf("revoke again (idempotent): %d", r.code)
	}
	if r := h.do("DELETE", "/api/v1/auth/sessions/"+uuid.NewString(), phone.access, nil); r.code != 404 {
		t.Errorf("unknown session: %d", r.code)
	}
	if r := h.do("DELETE", "/api/v1/auth/sessions/not-a-uuid", phone.access, nil); r.code != 404 {
		t.Errorf("bad id: %d", r.code)
	}
	// Another user's session is not found.
	other := h.register(uniqueEmail(), "password-1")
	r = h.do("GET", "/api/v1/auth/sessions", other.access, nil)
	otherSession := str(r.body["sessions"].([]any)[0].(map[string]any)["id"])
	if r := h.do("DELETE", "/api/v1/auth/sessions/"+otherSession, phone.access, nil); r.code != 404 {
		t.Errorf("other user's session: %d", r.code)
	}

	// Logout takes effect immediately.
	if r := h.do("POST", "/api/v1/auth/logout", phone.access, nil); r.code != 204 {
		t.Fatalf("logout: %d %s", r.code, r.raw)
	}
	if r := h.do("GET", "/api/v1/me", phone.access, nil); r.code != 401 || r.header.Get("WWW-Authenticate") == "" {
		t.Errorf("access token after logout: %d", r.code)
	}
	if r := h.do("POST", "/api/v1/auth/refresh", "", map[string]any{"refresh_token": phone.refresh}); r.code != 401 {
		t.Errorf("refresh after logout: %d", r.code)
	}
}

func TestUnauthenticatedRequests(t *testing.T) {
	h := newHarness(t, nil)
	for _, tok := range []string{"", "garbage", "a.b.c"} {
		r := h.do("GET", "/api/v1/probe", tok, nil)
		if r.code != 401 || r.errCode() != "unauthorized" {
			t.Errorf("token %q: %d %s", tok, r.code, r.raw)
		}
	}
	// A validly signed token for a session that doesn't exist.
	iss := NewTokenIssuer(h.limit.TokenSecret, time.Minute, h.clk.now)
	forged, _, _ := iss.Issue(uuid.New(), uuid.New())
	if r := h.do("GET", "/api/v1/probe", forged, nil); r.code != 401 {
		t.Errorf("unknown session: %d", r.code)
	}
	// A token whose sub doesn't own the session.
	tk := h.register(uniqueEmail(), "password-1")
	id, _ := iss.Verify(tk.access)
	mismatched, _, _ := iss.Issue(uuid.New(), id.SessionID)
	if r := h.do("GET", "/api/v1/probe", mismatched, nil); r.code != 401 {
		t.Errorf("sub/session mismatch: %d", r.code)
	}
}

func TestUpdateMe(t *testing.T) {
	h := newHarness(t, nil)
	tk := h.register(uniqueEmail(), "password-1")
	r := h.do("PATCH", "/api/v1/me", tk.access, map[string]any{"display_name": " Brian ", "timezone": "Europe/London", "version": 1})
	if r.code != 200 || r.body["display_name"] != "Brian" || r.body["timezone"] != "Europe/London" || r.body["version"] != float64(2) {
		t.Fatalf("update: %d %s", r.code, r.raw)
	}
	if r := h.do("PATCH", "/api/v1/me", tk.access, map[string]any{"display_name": "X", "version": 1}); r.code != 409 || r.errCode() != "version_conflict" {
		t.Errorf("stale version: %d %s", r.code, r.raw)
	}
	if r := h.do("PATCH", "/api/v1/me", tk.access, map[string]any{"display_name": "X"}); r.code != 422 {
		t.Errorf("missing version: %d %s", r.code, r.raw)
	}
	if r := h.do("PATCH", "/api/v1/me", tk.access, map[string]any{"timezone": "Mars/Base", "version": 2}); r.code != 422 {
		t.Errorf("bad timezone: %d %s", r.code, r.raw)
	}
	var n int
	_ = h.pool.QueryRow(context.Background(), "SELECT count(*) FROM audit_events WHERE user_id = $1 AND action = 'user.profile_updated' AND changes ? 'before'", tk.userID).Scan(&n)
	if n != 1 {
		t.Errorf("profile audit events = %d, want 1", n)
	}
}

func TestRateLimiting(t *testing.T) {
	h := newHarness(t, func(c *config.AuthConfig) { c.RateLimitPerEmail = 3 })
	email := uniqueEmail()
	h.register(email, "password-1")
	for i := 0; i < 3; i++ {
		if r := h.do("POST", "/api/v1/auth/login", "", map[string]any{"email": email, "password": "wrong-pass"}); r.code != 401 {
			t.Fatalf("attempt %d: %d", i, r.code)
		}
	}
	r := h.do("POST", "/api/v1/auth/login", "", map[string]any{"email": email, "password": "password-1"})
	if r.code != 429 || r.errCode() != "rate_limited" || r.header.Get("Retry-After") == "" {
		t.Fatalf("after limit: %d %s (Retry-After %q)", r.code, r.raw, r.header.Get("Retry-After"))
	}
	h.clk.advance(16 * time.Minute)
	if r := h.do("POST", "/api/v1/auth/login", "", map[string]any{"email": email, "password": "password-1"}); r.code != 200 {
		t.Errorf("after window: %d", r.code)
	}

	ip := newHarness(t, func(c *config.AuthConfig) { c.RateLimitPerIP = 2 })
	ip.do("POST", "/api/v1/auth/login", "", map[string]any{"email": uniqueEmail(), "password": "x-password"})
	ip.do("POST", "/api/v1/auth/register", "", map[string]any{"email": "bad", "password": "x"})
	if r := ip.do("POST", "/api/v1/auth/register", "", map[string]any{"email": uniqueEmail(), "password": "password-1"}); r.code != 429 {
		t.Errorf("per-IP limit: %d", r.code)
	}
}

func TestAuthRoutesMethodNotAllowed(t *testing.T) {
	h := newHarness(t, nil)
	r := h.do("GET", "/api/v1/auth/login", "", nil)
	if r.code != 405 || r.errCode() != "method_not_allowed" || r.header.Get("Allow") != "POST" {
		t.Errorf("GET login: %d %q %s", r.code, r.header.Get("Allow"), r.raw)
	}
	r = h.do("PUT", "/api/v1/me", "", nil)
	if r.code != 405 || r.header.Get("Allow") != "GET, HEAD, PATCH" {
		t.Errorf("PUT me: %d %q", r.code, r.header.Get("Allow"))
	}
	if r.header.Get("Cache-Control") != "no-store" {
		t.Error("405 lacks no-store")
	}
}
