package tests

import (
	"net/http"
	"testing"

	"github.com/l-tting/moneta/backend/internal/config"
)

// Journey 1: register → login → /me; refresh rotation and reuse detection;
// logout; sessions list and remote revoke.
func TestE2EAuthJourney(t *testing.T) {
	e := newE2E(t)
	u := e.register(t)

	me := u.mustOK(u.get("/api/v1/me"), 200, "me")
	requireFields(t, "User", me.Body, "id", "email", "display_name", "base_currency", "timezone", "created_at", "version")
	if me.str("email") != u.Email || me.str("base_currency") != "KES" || me.str("timezone") != "Africa/Nairobi" {
		t.Errorf("me = %v", me.Body)
	}

	// Duplicate email (case-insensitive) → 409 email_taken.
	dup := e.request("POST", "/api/v1/auth/register", "", map[string]any{"email": "  " + upper(u.Email), "password": "another pass 1"}, nil)
	expectErr(t, dup, 409, "email_taken")

	// Wrong password and unknown email are indistinguishable.
	expectErr(t, e.request("POST", "/api/v1/auth/login", "", map[string]any{"email": u.Email, "password": "wrong password"}, nil), 401, "invalid_credentials")
	expectErr(t, e.request("POST", "/api/v1/auth/login", "", map[string]any{"email": "nobody-" + u.Email, "password": "wrong password"}, nil), 401, "invalid_credentials")

	// Short password → 422 validation_failed.
	expectErr(t, e.request("POST", "/api/v1/auth/register", "", map[string]any{"email": "x-" + u.Email, "password": "short"}, nil), 422, "validation_failed")

	// Second session via login.
	lr := e.request("POST", "/api/v1/auth/login", "", map[string]any{"email": u.Email, "password": "correct horse 1", "device_name": "Second"}, nil)
	u.mustOK(lr, 200, "login")
	second := &user{e: e, ID: u.ID, Email: u.Email, Token: lr.str("access_token"), Refresh: lr.str("refresh_token")}

	// Refresh rotation: new pair works; old refresh token is spent.
	rr := e.request("POST", "/api/v1/auth/refresh", "", map[string]any{"refresh_token": second.Refresh}, nil)
	u.mustOK(rr, 200, "refresh")
	if rr.str("refresh_token") == second.Refresh || rr.str("access_token") == "" {
		t.Fatalf("refresh did not rotate: %s", rr.Raw)
	}
	old := second.Refresh
	second.Token, second.Refresh = rr.str("access_token"), rr.str("refresh_token")
	u.mustOK(second.get("/api/v1/me"), 200, "me with refreshed token")

	// Reuse of the old refresh token revokes the whole session.
	expectErr(t, e.request("POST", "/api/v1/auth/refresh", "", map[string]any{"refresh_token": old}, nil), 401, "invalid_refresh_token")
	expectErr(t, second.get("/api/v1/me"), 401, "unauthorized")
	expectErr(t, e.request("POST", "/api/v1/auth/refresh", "", map[string]any{"refresh_token": second.Refresh}, nil), 401, "invalid_refresh_token")

	// First session is unaffected. Sessions list shows exactly it as current.
	sl := u.mustOK(u.get("/api/v1/auth/sessions"), 200, "sessions")
	sessions := sl.list("sessions")
	if len(sessions) != 1 || sessions[0]["current"] != true {
		t.Fatalf("sessions = %v", sessions)
	}
	requireFields(t, "Session", sessions[0], "id", "device_name", "created_at", "last_used_at", "expires_at", "current")

	// Third session, revoked remotely from the first.
	lr3 := e.request("POST", "/api/v1/auth/login", "", map[string]any{"email": u.Email, "password": "correct horse 1"}, nil)
	u.mustOK(lr3, 200, "login 3")
	third := &user{e: e, Token: lr3.str("access_token")}
	var thirdID string
	for _, s := range u.mustOK(u.get("/api/v1/auth/sessions"), 200, "sessions").list("sessions") {
		if s["current"] != true {
			thirdID = s["id"].(string)
		}
	}
	if thirdID == "" {
		t.Fatal("third session not listed")
	}
	if r := u.send("DELETE", "/api/v1/auth/sessions/"+thirdID, nil); r.Status != 204 {
		t.Fatalf("revoke: %d %s", r.Status, r.Raw)
	}
	expectErr(t, third.get("/api/v1/me"), 401, "unauthorized")

	// Another user can't revoke my session (404).
	other := e.register(t)
	var mySession string
	for _, s := range u.mustOK(u.get("/api/v1/auth/sessions"), 200, "sessions").list("sessions") {
		mySession = s["id"].(string)
	}
	expectErr(t, other.send("DELETE", "/api/v1/auth/sessions/"+mySession, nil), 404, "not_found")
	u.mustOK(u.get("/api/v1/me"), 200, "me still valid")

	// Profile update with version, then stale version → 409.
	v := me.num("version")
	up := u.mustOK(u.send("PATCH", "/api/v1/me", map[string]any{"display_name": "Renamed", "version": v}), 200, "patch me")
	if up.str("display_name") != "Renamed" || up.num("version") != v+1 {
		t.Errorf("patched = %v", up.Body)
	}
	expectErr(t, u.send("PATCH", "/api/v1/me", map[string]any{"display_name": "Again", "version": v}), 409, "version_conflict")

	// Logout invalidates the access token immediately.
	if r := u.send("POST", "/api/v1/auth/logout", nil); r.Status != 204 {
		t.Fatalf("logout: %d %s", r.Status, r.Raw)
	}
	expectErr(t, u.get("/api/v1/me"), 401, "unauthorized")
	expectErr(t, u.get("/api/v1/accounts"), 401, "unauthorized")
}

func TestE2ELoginRateLimit(t *testing.T) {
	e := newE2EWithAuth(t, func(c *config.AuthConfig) { c.RateLimitPerEmail = 3 })
	u := e.register(t)
	var last resp
	for i := 0; i < 5; i++ {
		last = e.request("POST", "/api/v1/auth/login", "", map[string]any{"email": u.Email, "password": "wrong password"}, nil)
	}
	expectErr(t, last, http.StatusTooManyRequests, "rate_limited")
	if last.Header.Get("Retry-After") == "" {
		t.Error("429 without Retry-After")
	}
}

func upper(s string) string {
	b := []byte(s)
	for i, c := range b {
		if c >= 'a' && c <= 'z' {
			b[i] = c - 32
		}
	}
	return string(b)
}
