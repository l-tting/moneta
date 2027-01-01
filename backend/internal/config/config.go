// Package config loads and validates process configuration from environment
// variables. Configuration is read once at startup; an invalid configuration
// is a fatal error so the process never runs half-configured.
package config

import (
	"errors"
	"fmt"
	"log/slog"
	"os"
	"strconv"
	"strings"
	"time"
)

// Environment identifies the deployment environment.
type Environment string

const (
	Development Environment = "development"
	Staging     Environment = "staging"
	Production  Environment = "production"
)

// Config is the complete process configuration.
type Config struct {
	Env      Environment
	HTTP     HTTPConfig
	Database DatabaseConfig
	Log      LogConfig
	Auth     AuthConfig
}

type HTTPConfig struct {
	Addr            string
	ShutdownTimeout time.Duration
	// TrustProxy makes the API take the client IP from X-Forwarded-For (the
	// entry appended by the reverse proxy). Enable only behind Nginx.
	TrustProxy bool
}

// AuthConfig configures authentication (D24).
type AuthConfig struct {
	// TokenSecret signs access tokens (HS256). Secret; never logged.
	TokenSecret     []byte
	AccessTokenTTL  time.Duration
	RefreshTokenTTL time.Duration
	SessionTTL      time.Duration
	// Rate limits for login/register within RateLimitWindow: all attempts
	// per client IP, failed logins per email.
	RateLimitPerIP    int
	RateLimitPerEmail int
	RateLimitWindow   time.Duration
	TrustProxy        bool
}

// DevTokenSecretPlaceholder is the value shipped in configs/.env.example. It
// is refused outside development.
const DevTokenSecretPlaceholder = "dev-only-insecure-token-secret-change-me-0123456789"

// minTokenSecretBytes is the minimum HS256 key length (256 bits).
const minTokenSecretBytes = 32

type DatabaseConfig struct {
	// URL is a PostgreSQL connection string. It contains credentials and must
	// never be logged.
	URL            string
	MaxConns       int32
	ConnectTimeout time.Duration
}

type LogConfig struct {
	Level  slog.Level
	Format string // "json" or "text"
}

// Load reads configuration from the process environment.
func Load() (Config, error) {
	return load(os.LookupEnv)
}

// load is the testable core of Load; lookup abstracts os.LookupEnv.
func load(lookup func(string) (string, bool)) (Config, error) {
	p := parser{lookup: lookup}

	cfg := Config{
		Env: Environment(p.str("APP_ENV", string(Development))),
		HTTP: HTTPConfig{
			Addr:            p.str("HTTP_ADDR", ":8080"),
			ShutdownTimeout: p.duration("HTTP_SHUTDOWN_TIMEOUT", 15*time.Second),
			TrustProxy:      p.boolean("HTTP_TRUST_PROXY", false),
		},
		Database: DatabaseConfig{
			URL:            p.required("DATABASE_URL"),
			MaxConns:       int32(p.positiveInt("DB_MAX_CONNS", 10)),
			ConnectTimeout: p.duration("DB_CONNECT_TIMEOUT", 5*time.Second),
		},
	}

	switch cfg.Env {
	case Development, Staging, Production:
	default:
		p.fail("APP_ENV", fmt.Errorf("must be one of development, staging, production; got %q", cfg.Env))
	}

	secret := p.required("AUTH_TOKEN_SECRET")
	if secret != "" && len(secret) < minTokenSecretBytes {
		p.fail("AUTH_TOKEN_SECRET", fmt.Errorf("must be at least %d bytes", minTokenSecretBytes))
	}
	if secret == DevTokenSecretPlaceholder && cfg.Env != Development {
		p.fail("AUTH_TOKEN_SECRET", errors.New("the development placeholder is not allowed outside development"))
	}
	cfg.Auth = AuthConfig{
		TokenSecret:       []byte(secret),
		AccessTokenTTL:    p.duration("AUTH_ACCESS_TOKEN_TTL", 15*time.Minute),
		RefreshTokenTTL:   p.duration("AUTH_REFRESH_TOKEN_TTL", 720*time.Hour),
		SessionTTL:        p.duration("AUTH_SESSION_TTL", 2160*time.Hour),
		RateLimitPerIP:    p.positiveInt("AUTH_RATE_LIMIT_PER_IP", 100),
		RateLimitPerEmail: p.positiveInt("AUTH_RATE_LIMIT_PER_EMAIL", 10),
		RateLimitWindow:   p.duration("AUTH_RATE_LIMIT_WINDOW", 15*time.Minute),
		TrustProxy:        cfg.HTTP.TrustProxy,
	}
	if cfg.Auth.RefreshTokenTTL > cfg.Auth.SessionTTL {
		p.fail("AUTH_REFRESH_TOKEN_TTL", errors.New("must not exceed AUTH_SESSION_TTL"))
	}

	// Human-readable logs locally, machine-parseable logs everywhere else.
	defaultFormat := "json"
	if cfg.Env == Development {
		defaultFormat = "text"
	}
	cfg.Log.Format = p.str("LOG_FORMAT", defaultFormat)
	if cfg.Log.Format != "json" && cfg.Log.Format != "text" {
		p.fail("LOG_FORMAT", fmt.Errorf("must be json or text; got %q", cfg.Log.Format))
	}

	levelText := p.str("LOG_LEVEL", "info")
	if err := cfg.Log.Level.UnmarshalText([]byte(levelText)); err != nil {
		p.fail("LOG_LEVEL", fmt.Errorf("must be debug, info, warn or error; got %q", levelText))
	}

	if err := errors.Join(p.errs...); err != nil {
		return Config{}, fmt.Errorf("invalid configuration: %w", err)
	}
	return cfg, nil
}

// parser accumulates errors so a misconfigured process reports every problem
// at once instead of one per restart.
type parser struct {
	lookup func(string) (string, bool)
	errs   []error
}

func (p *parser) fail(key string, err error) {
	p.errs = append(p.errs, fmt.Errorf("%s: %w", key, err))
}

func (p *parser) str(key, def string) string {
	if v, ok := p.lookup(key); ok && strings.TrimSpace(v) != "" {
		return strings.TrimSpace(v)
	}
	return def
}

func (p *parser) required(key string) string {
	v := p.str(key, "")
	if v == "" {
		p.fail(key, errors.New("is required"))
	}
	return v
}

func (p *parser) positiveInt(key string, def int) int {
	raw := p.str(key, "")
	if raw == "" {
		return def
	}
	n, err := strconv.Atoi(raw)
	if err != nil || n <= 0 || n > 1000 {
		p.fail(key, fmt.Errorf("must be an integer between 1 and 1000; got %q", raw))
		return def
	}
	return n
}

func (p *parser) boolean(key string, def bool) bool {
	raw := p.str(key, "")
	if raw == "" {
		return def
	}
	b, err := strconv.ParseBool(raw)
	if err != nil {
		p.fail(key, fmt.Errorf("must be true or false; got %q", raw))
		return def
	}
	return b
}

func (p *parser) duration(key string, def time.Duration) time.Duration {
	raw := p.str(key, "")
	if raw == "" {
		return def
	}
	d, err := time.ParseDuration(raw)
	if err != nil || d <= 0 {
		p.fail(key, fmt.Errorf("must be a positive duration such as 5s; got %q", raw))
		return def
	}
	return d
}

// LoadDatabase reads only the database settings. Tools such as cmd/migrate use
// it so that they never need application secrets (least privilege).
func LoadDatabase() (DatabaseConfig, error) {
	p := parser{lookup: os.LookupEnv}
	cfg := DatabaseConfig{
		URL:            p.required("DATABASE_URL"),
		MaxConns:       int32(p.positiveInt("DB_MAX_CONNS", 10)),
		ConnectTimeout: p.duration("DB_CONNECT_TIMEOUT", 5*time.Second),
	}
	if err := errors.Join(p.errs...); err != nil {
		return DatabaseConfig{}, fmt.Errorf("invalid configuration: %w", err)
	}
	return cfg, nil
}
