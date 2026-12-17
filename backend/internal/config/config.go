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
}

type HTTPConfig struct {
	Addr            string
	ShutdownTimeout time.Duration
}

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
