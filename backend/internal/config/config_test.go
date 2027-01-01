package config

import (
	"log/slog"
	"strings"
	"testing"
	"time"
)

const testSecret = "0123456789abcdef0123456789abcdef-test"

func envFrom(m map[string]string) func(string) (string, bool) {
	if _, ok := m["AUTH_TOKEN_SECRET"]; !ok {
		m["AUTH_TOKEN_SECRET"] = testSecret
	}
	return func(k string) (string, bool) {
		v, ok := m[k]
		return v, ok
	}
}

func TestLoadDefaults(t *testing.T) {
	cfg, err := load(envFrom(map[string]string{
		"DATABASE_URL": "postgres://u:p@localhost:5432/db",
	}))
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}

	if cfg.Env != Development {
		t.Errorf("Env = %q, want development", cfg.Env)
	}
	if cfg.HTTP.Addr != ":8080" {
		t.Errorf("HTTP.Addr = %q, want :8080", cfg.HTTP.Addr)
	}
	if cfg.HTTP.ShutdownTimeout != 15*time.Second {
		t.Errorf("ShutdownTimeout = %v, want 15s", cfg.HTTP.ShutdownTimeout)
	}
	if cfg.Database.MaxConns != 10 {
		t.Errorf("MaxConns = %d, want 10", cfg.Database.MaxConns)
	}
	if cfg.Log.Format != "text" {
		t.Errorf("Log.Format = %q, want text in development", cfg.Log.Format)
	}
	if cfg.Log.Level != slog.LevelInfo {
		t.Errorf("Log.Level = %v, want info", cfg.Log.Level)
	}
}

func TestLoadOverrides(t *testing.T) {
	cfg, err := load(envFrom(map[string]string{
		"APP_ENV":            "production",
		"HTTP_ADDR":          "127.0.0.1:9000",
		"DATABASE_URL":       "postgres://x",
		"DB_MAX_CONNS":       "25",
		"DB_CONNECT_TIMEOUT": "2s",
		"LOG_LEVEL":          "debug",
	}))
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if cfg.Env != Production || cfg.HTTP.Addr != "127.0.0.1:9000" ||
		cfg.Database.MaxConns != 25 || cfg.Database.ConnectTimeout != 2*time.Second ||
		cfg.Log.Level != slog.LevelDebug {
		t.Errorf("overrides not applied: %+v", cfg)
	}
	if cfg.Log.Format != "json" {
		t.Errorf("Log.Format = %q, want json outside development", cfg.Log.Format)
	}
}

func TestLoadReportsAllErrors(t *testing.T) {
	_, err := load(envFrom(map[string]string{
		"APP_ENV":      "prod",
		"DB_MAX_CONNS": "-1",
		"LOG_FORMAT":   "xml",
		"LOG_LEVEL":    "loud",
	}))
	if err == nil {
		t.Fatal("expected error")
	}
	for _, key := range []string{"DATABASE_URL", "APP_ENV", "DB_MAX_CONNS", "LOG_FORMAT", "LOG_LEVEL"} {
		if !strings.Contains(err.Error(), key) {
			t.Errorf("error does not mention %s: %v", key, err)
		}
	}
}

func TestLoadRejectsInvalidDuration(t *testing.T) {
	_, err := load(envFrom(map[string]string{
		"DATABASE_URL":          "postgres://x",
		"HTTP_SHUTDOWN_TIMEOUT": "soon",
	}))
	if err == nil || !strings.Contains(err.Error(), "HTTP_SHUTDOWN_TIMEOUT") {
		t.Fatalf("expected HTTP_SHUTDOWN_TIMEOUT error, got %v", err)
	}
}

func TestAuthConfig(t *testing.T) {
	cfg, err := load(envFrom(map[string]string{"DATABASE_URL": "postgres://x"}))
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	a := cfg.Auth
	if string(a.TokenSecret) != testSecret || a.AccessTokenTTL != 15*time.Minute ||
		a.RefreshTokenTTL != 720*time.Hour || a.SessionTTL != 2160*time.Hour || a.TrustProxy {
		t.Errorf("auth defaults wrong: %+v", a)
	}

	for name, env := range map[string]map[string]string{
		"missing secret":         {"DATABASE_URL": "x", "AUTH_TOKEN_SECRET": ""},
		"short secret":           {"DATABASE_URL": "x", "AUTH_TOKEN_SECRET": "short"},
		"placeholder in prod":    {"DATABASE_URL": "x", "APP_ENV": "production", "AUTH_TOKEN_SECRET": DevTokenSecretPlaceholder},
		"refresh beyond session": {"DATABASE_URL": "x", "AUTH_REFRESH_TOKEN_TTL": "100h", "AUTH_SESSION_TTL": "10h"},
		"bad trust proxy":        {"DATABASE_URL": "x", "HTTP_TRUST_PROXY": "maybe"},
	} {
		if _, err := load(envFrom(env)); err == nil {
			t.Errorf("%s: expected error", name)
		}
	}
	if _, err := load(envFrom(map[string]string{"DATABASE_URL": "x", "AUTH_TOKEN_SECRET": DevTokenSecretPlaceholder})); err != nil {
		t.Errorf("placeholder must be allowed in development: %v", err)
	}
}
