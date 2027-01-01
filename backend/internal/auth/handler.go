package auth

import (
	"errors"
	"log/slog"
	"net"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/l-tting/moneta/backend/internal/config"
	"github.com/l-tting/moneta/backend/internal/httpx"
)

// Module is the auth HTTP module. It implements server.Module and provides
// RequireAuth for every other module's protected routes.
type Module struct {
	svc        *Service
	logger     *slog.Logger
	trustProxy bool
}

// NewModule builds the auth module. prov creates each new user's default
// financial setup inside the registration transaction.
func NewModule(pool *pgxpool.Pool, cfg config.AuthConfig, prov UserProvisioner, logger *slog.Logger) (*Module, error) {
	return newModule(pool, cfg, prov, logger, nil)
}

func newModule(pool *pgxpool.Pool, cfg config.AuthConfig, prov UserProvisioner, logger *slog.Logger, now func() time.Time) (*Module, error) {
	if len(cfg.TokenSecret) < 32 {
		return nil, errors.New("auth: token secret must be at least 32 bytes")
	}
	if pool == nil || logger == nil || prov == nil {
		return nil, errors.New("auth: pool, provisioner and logger are required")
	}
	if cfg.AccessTokenTTL <= 0 || cfg.RefreshTokenTTL <= 0 || cfg.SessionTTL <= 0 ||
		cfg.RateLimitPerIP <= 0 || cfg.RateLimitPerEmail <= 0 || cfg.RateLimitWindow <= 0 {
		return nil, errors.New("auth: TTLs and rate limits must be positive")
	}
	return &Module{
		svc:        newService(newRepository(pool), cfg, prov, logger, now),
		logger:     logger,
		trustProxy: cfg.TrustProxy,
	}, nil
}

// RegisterRoutes registers the auth and profile routes.
func (m *Module) RegisterRoutes(mux *http.ServeMux) {
	mux.HandleFunc("POST /api/v1/auth/register", m.register)
	mux.HandleFunc("POST /api/v1/auth/login", m.login)
	mux.HandleFunc("POST /api/v1/auth/refresh", m.refresh)
	mux.Handle("POST /api/v1/auth/logout", m.RequireAuth(http.HandlerFunc(m.logout)))
	mux.Handle("GET /api/v1/auth/sessions", m.RequireAuth(http.HandlerFunc(m.listSessions)))
	mux.Handle("DELETE /api/v1/auth/sessions/{id}", m.RequireAuth(http.HandlerFunc(m.revokeSession)))
	mux.Handle("GET /api/v1/me", m.RequireAuth(http.HandlerFunc(m.getMe)))
	mux.Handle("PATCH /api/v1/me", m.RequireAuth(http.HandlerFunc(m.updateMe)))
}

// RequireAuth admits only requests with a valid access token for a live
// session, and puts the Identity in the request context (auth.UserIDFrom).
func (m *Module) RequireAuth(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		token, ok := bearerToken(r)
		if !ok {
			m.unauthorized(w, r)
			return
		}
		id, err := m.svc.Authenticate(r.Context(), token)
		if err != nil {
			var apiErr *httpx.Error
			if errors.As(err, &apiErr) && apiErr.Status == http.StatusUnauthorized {
				m.unauthorized(w, r)
				return
			}
			m.writeErr(w, r, err)
			return
		}
		next.ServeHTTP(w, r.WithContext(WithIdentity(r.Context(), id)))
	})
}

func (m *Module) unauthorized(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("WWW-Authenticate", `Bearer realm="moneta"`)
	httpx.WriteErr(w, r, errUnauthorized, nil)
}

func bearerToken(r *http.Request) (string, bool) {
	h := r.Header.Get("Authorization")
	scheme, token, ok := strings.Cut(h, " ")
	if !ok || !strings.EqualFold(scheme, "Bearer") {
		return "", false
	}
	token = strings.TrimSpace(token)
	return token, token != "" && len(token) <= 4096
}

// clientIP returns the caller's IP for rate limiting. X-Forwarded-For is
// trusted only when configured (behind our own reverse proxy), and then only
// its last entry, which the proxy appended.
func (m *Module) clientIP(r *http.Request) string {
	if m.trustProxy {
		if xff := r.Header.Get("X-Forwarded-For"); xff != "" {
			parts := strings.Split(xff, ",")
			if ip := strings.TrimSpace(parts[len(parts)-1]); net.ParseIP(ip) != nil {
				return ip
			}
		}
	}
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		return r.RemoteAddr
	}
	return host
}

func (m *Module) writeErr(w http.ResponseWriter, r *http.Request, err error) {
	var rl *rateLimitedError
	if errors.As(err, &rl) {
		w.Header().Set("Retry-After", strconv.Itoa(rl.retryAfter))
	}
	httpx.WriteErr(w, r, err, func(r *http.Request, err error) {
		m.logger.ErrorContext(r.Context(), "auth request failed",
			slog.String("request_id", httpx.RequestIDFrom(r.Context())), slog.Any("error", err))
	})
}

// ---- wire types (OpenAPI schemas)

type userJSON struct {
	ID           uuid.UUID `json:"id"`
	Email        *string   `json:"email"`
	DisplayName  string    `json:"display_name"`
	BaseCurrency string    `json:"base_currency"`
	Timezone     string    `json:"timezone"`
	CreatedAt    time.Time `json:"created_at"`
	Version      int64     `json:"version"`
}

func toUserJSON(u User) userJSON {
	return userJSON{ID: u.ID, Email: u.Email, DisplayName: u.DisplayName, BaseCurrency: u.BaseCurrency,
		Timezone: u.Timezone, CreatedAt: u.CreatedAt.UTC(), Version: u.Version}
}

type authResponse struct {
	TokenType             string    `json:"token_type"`
	AccessToken           string    `json:"access_token"`
	AccessTokenExpiresAt  time.Time `json:"access_token_expires_at"`
	RefreshToken          string    `json:"refresh_token"`
	RefreshTokenExpiresAt time.Time `json:"refresh_token_expires_at"`
	User                  userJSON  `json:"user"`
}

func toAuthResponse(r AuthResult) authResponse {
	return authResponse{TokenType: "Bearer", AccessToken: r.AccessToken, AccessTokenExpiresAt: r.AccessExpiresAt.UTC(),
		RefreshToken: r.RefreshToken, RefreshTokenExpiresAt: r.RefreshExpiresAt.UTC(), User: toUserJSON(r.User)}
}

type sessionJSON struct {
	ID         uuid.UUID `json:"id"`
	DeviceName string    `json:"device_name"`
	CreatedAt  time.Time `json:"created_at"`
	LastUsedAt time.Time `json:"last_used_at"`
	ExpiresAt  time.Time `json:"expires_at"`
	Current    bool      `json:"current"`
}

// ---- handlers (decode → service → encode; no business logic)

func (m *Module) register(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Email          string  `json:"email"`
		Password       string  `json:"password"`
		DisplayName    string  `json:"display_name"`
		DeviceName     string  `json:"device_name"`
		InstallationID *string `json:"installation_id"`
	}
	if err := httpx.DecodeJSON(w, r, &req); err != nil {
		m.writeErr(w, r, err)
		return
	}
	res, err := m.svc.Register(r.Context(), RegisterInput{
		Email: req.Email, Password: req.Password, DisplayName: req.DisplayName,
		DeviceName: req.DeviceName, InstallationID: req.InstallationID,
	}, m.clientIP(r))
	if err != nil {
		m.writeErr(w, r, err)
		return
	}
	httpx.WriteJSON(w, http.StatusCreated, toAuthResponse(res))
}

func (m *Module) login(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Email          string  `json:"email"`
		Password       string  `json:"password"`
		DeviceName     string  `json:"device_name"`
		InstallationID *string `json:"installation_id"`
	}
	if err := httpx.DecodeJSON(w, r, &req); err != nil {
		m.writeErr(w, r, err)
		return
	}
	res, err := m.svc.Login(r.Context(), LoginInput{
		Email: req.Email, Password: req.Password, DeviceName: req.DeviceName, InstallationID: req.InstallationID,
	}, m.clientIP(r))
	if err != nil {
		m.writeErr(w, r, err)
		return
	}
	httpx.WriteJSON(w, http.StatusOK, toAuthResponse(res))
}

func (m *Module) refresh(w http.ResponseWriter, r *http.Request) {
	var req struct {
		RefreshToken string `json:"refresh_token"`
	}
	if err := httpx.DecodeJSON(w, r, &req); err != nil {
		m.writeErr(w, r, err)
		return
	}
	res, err := m.svc.Refresh(r.Context(), req.RefreshToken)
	if err != nil {
		m.writeErr(w, r, err)
		return
	}
	httpx.WriteJSON(w, http.StatusOK, toAuthResponse(res))
}

func (m *Module) logout(w http.ResponseWriter, r *http.Request) {
	id, _ := IdentityFrom(r.Context())
	if err := m.svc.Logout(r.Context(), id); err != nil {
		m.writeErr(w, r, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (m *Module) listSessions(w http.ResponseWriter, r *http.Request) {
	id, _ := IdentityFrom(r.Context())
	sessions, err := m.svc.ListSessions(r.Context(), id.UserID)
	if err != nil {
		m.writeErr(w, r, err)
		return
	}
	out := make([]sessionJSON, 0, len(sessions))
	for _, s := range sessions {
		out = append(out, sessionJSON{ID: s.ID, DeviceName: s.DeviceName, CreatedAt: s.CreatedAt.UTC(),
			LastUsedAt: s.LastUsedAt.UTC(), ExpiresAt: s.ExpiresAt.UTC(), Current: s.ID == id.SessionID})
	}
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"sessions": out})
}

func (m *Module) revokeSession(w http.ResponseWriter, r *http.Request) {
	id, _ := IdentityFrom(r.Context())
	sid, err := uuid.Parse(r.PathValue("id"))
	if err != nil {
		m.writeErr(w, r, errSessionNotFound)
		return
	}
	if err := m.svc.RevokeSession(r.Context(), id, sid); err != nil {
		m.writeErr(w, r, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (m *Module) getMe(w http.ResponseWriter, r *http.Request) {
	uid, _ := UserIDFrom(r.Context())
	u, err := m.svc.GetMe(r.Context(), uid)
	if err != nil {
		m.writeErr(w, r, err)
		return
	}
	httpx.WriteJSON(w, http.StatusOK, toUserJSON(u))
}

func (m *Module) updateMe(w http.ResponseWriter, r *http.Request) {
	var req struct {
		DisplayName *string `json:"display_name"`
		Timezone    *string `json:"timezone"`
		Version     *int64  `json:"version"`
	}
	if err := httpx.DecodeJSON(w, r, &req); err != nil {
		m.writeErr(w, r, err)
		return
	}
	uid, _ := UserIDFrom(r.Context())
	u, err := m.svc.UpdateMe(r.Context(), uid, ProfileUpdate{DisplayName: req.DisplayName, Timezone: req.Timezone, Version: req.Version})
	if err != nil {
		m.writeErr(w, r, err)
		return
	}
	httpx.WriteJSON(w, http.StatusOK, toUserJSON(u))
}
