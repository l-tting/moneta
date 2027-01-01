package auth

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"net/mail"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/l-tting/moneta/backend/internal/config"
	"github.com/l-tting/moneta/backend/internal/httpx"
)

// UserProvisioner creates a new user's default financial setup (ledger
// accounts, default categories) inside the registration transaction, so a
// user never exists without it. Implemented by *ledger.Provisioner.
type UserProvisioner interface {
	ProvisionUser(ctx context.Context, tx pgx.Tx, userID uuid.UUID) error
}

const (
	minPasswordLen = 8
	maxPasswordLen = 128
	// sessionTouchInterval throttles last_used_at writes.
	sessionTouchInterval = time.Minute
)

// API errors returned by the service.
var (
	errInvalidCredentials = httpx.NewError(http.StatusUnauthorized, "invalid_credentials", "The email or password is incorrect.")
	errInvalidRefresh     = httpx.NewError(http.StatusUnauthorized, "invalid_refresh_token", "The refresh token is invalid or expired. Sign in again.")
	errUnauthorized       = httpx.NewError(http.StatusUnauthorized, "unauthorized", "Authentication is required.")
	errEmailTakenAPI      = httpx.NewError(http.StatusConflict, "email_taken", "An account with this email already exists.")
	errVersionConflict    = httpx.NewError(http.StatusConflict, "version_conflict", "The profile was changed elsewhere. Reload and try again.")
	errSessionNotFound    = httpx.NewError(http.StatusNotFound, "not_found", "The requested resource does not exist.")
)

// rateLimitedError is a 429 that also carries Retry-After.
type rateLimitedError struct {
	apiErr     *httpx.Error
	retryAfter int
}

func (e *rateLimitedError) Error() string { return e.apiErr.Error() }
func (e *rateLimitedError) Unwrap() error { return e.apiErr }

func rateLimited(d time.Duration) error {
	return &rateLimitedError{
		apiErr:     httpx.NewError(http.StatusTooManyRequests, "rate_limited", "Too many attempts. Try again later."),
		retryAfter: retryAfterSeconds(d),
	}
}

// Service implements registration, login, token refresh, sessions and the
// profile. It holds no SQL; persistence goes through the repository.
type Service struct {
	repo      *repository
	tokens    *TokenIssuer
	prov      UserProvisioner
	cfg       config.AuthConfig
	now       func() time.Time
	logger    *slog.Logger
	ipLimit   *rateLimiter
	mailLimit *rateLimiter
}

func newService(repo *repository, cfg config.AuthConfig, prov UserProvisioner, logger *slog.Logger, now func() time.Time) *Service {
	if now == nil {
		now = time.Now
	}
	return &Service{
		repo:      repo,
		tokens:    NewTokenIssuer(cfg.TokenSecret, cfg.AccessTokenTTL, now),
		prov:      prov,
		cfg:       cfg,
		now:       now,
		logger:    logger,
		ipLimit:   newRateLimiter(cfg.RateLimitPerIP, cfg.RateLimitWindow, now),
		mailLimit: newRateLimiter(cfg.RateLimitPerEmail, cfg.RateLimitWindow, now),
	}
}

// AuthResult is a freshly issued token pair.
type AuthResult struct {
	AccessToken      string
	AccessExpiresAt  time.Time
	RefreshToken     string
	RefreshExpiresAt time.Time
	User             User
	sessionID        uuid.UUID
}

// RegisterInput is a registration request.
type RegisterInput struct {
	Email, Password, DisplayName, DeviceName string
	InstallationID                           *string
}

// LoginInput is a login request.
type LoginInput struct {
	Email, Password, DeviceName string
	InstallationID              *string
}

// ProfileUpdate is a PATCH /me request; nil fields are unchanged.
type ProfileUpdate struct {
	DisplayName *string
	Timezone    *string
	Version     *int64
}

func (s *Service) checkIP(ip string) error {
	if blocked, wait := s.ipLimit.blocked("ip:" + ip); blocked {
		return rateLimited(wait)
	}
	s.ipLimit.add("ip:" + ip)
	return nil
}

// normalizeEmail trims and lower-cases an email and checks it is a plain
// address (no display name).
func normalizeEmail(raw string) (string, bool) {
	email := strings.ToLower(strings.TrimSpace(raw))
	if len(email) < 3 || len(email) > 254 {
		return email, false
	}
	addr, err := mail.ParseAddress(email)
	if err != nil || addr.Address != email || !strings.Contains(email[strings.LastIndex(email, "@")+1:], ".") {
		return email, false
	}
	return email, true
}

func validateDevice(name string, installation *string, details []httpx.FieldError) (string, *uuid.UUID, []httpx.FieldError) {
	name = strings.TrimSpace(name)
	if utf8.RuneCountInString(name) > 100 {
		details = append(details, httpx.FieldError{Field: "device_name", Message: "must be at most 100 characters"})
	}
	var inst *uuid.UUID
	if installation != nil {
		id, err := uuid.Parse(*installation)
		if err != nil {
			details = append(details, httpx.FieldError{Field: "installation_id", Message: "must be a UUID"})
		} else {
			inst = &id
		}
	}
	return name, inst, details
}

// Register creates the user, their credentials, their default financial
// setup and a first session, all in one database transaction.
func (s *Service) Register(ctx context.Context, in RegisterInput, clientIP string) (AuthResult, error) {
	if err := s.checkIP(clientIP); err != nil {
		return AuthResult{}, err
	}
	var details []httpx.FieldError
	email, ok := normalizeEmail(in.Email)
	if !ok {
		details = append(details, httpx.FieldError{Field: "email", Message: "must be a valid email address"})
	}
	if n := utf8.RuneCountInString(in.Password); n < minPasswordLen || n > maxPasswordLen {
		details = append(details, httpx.FieldError{Field: "password", Message: fmt.Sprintf("must be %d–%d characters", minPasswordLen, maxPasswordLen)})
	}
	displayName := strings.TrimSpace(in.DisplayName)
	if utf8.RuneCountInString(displayName) > 100 {
		details = append(details, httpx.FieldError{Field: "display_name", Message: "must be at most 100 characters"})
	}
	device, inst, details := validateDevice(in.DeviceName, in.InstallationID, details)
	if len(details) > 0 {
		return AuthResult{}, httpx.Validation(details...)
	}

	hash, err := HashPassword(in.Password)
	if err != nil {
		return AuthResult{}, err
	}

	var res AuthResult
	err = s.repo.inTx(ctx, func(tx *txRepo) error {
		user, err := tx.createUser(ctx, email, displayName)
		if errors.Is(err, errEmailTaken) {
			return errEmailTakenAPI
		}
		if err != nil {
			return fmt.Errorf("create user: %w", err)
		}
		if err := tx.createCredentials(ctx, user.ID, hash); err != nil {
			return fmt.Errorf("create credentials: %w", err)
		}
		if s.prov != nil {
			if err := s.prov.ProvisionUser(ctx, tx.tx, user.ID); err != nil {
				return fmt.Errorf("provision user: %w", err)
			}
		}
		if err := tx.audit(ctx, auditEvent{UserID: user.ID, Action: "user.registered", Entity: "user", EntityID: user.ID}); err != nil {
			return err
		}
		res, err = s.startSession(ctx, tx, user, device, inst)
		return err
	})
	if err != nil {
		return AuthResult{}, err
	}
	return s.withAccessToken(res)
}

// Login verifies email and password and starts a session. Unknown emails and
// wrong passwords are indistinguishable, including in timing.
func (s *Service) Login(ctx context.Context, in LoginInput, clientIP string) (AuthResult, error) {
	if err := s.checkIP(clientIP); err != nil {
		return AuthResult{}, err
	}
	var details []httpx.FieldError
	email := strings.ToLower(strings.TrimSpace(in.Email))
	if email == "" || len(email) > 254 {
		details = append(details, httpx.FieldError{Field: "email", Message: "is required"})
	}
	if in.Password == "" || utf8.RuneCountInString(in.Password) > maxPasswordLen {
		details = append(details, httpx.FieldError{Field: "password", Message: "is required"})
	}
	device, inst, details := validateDevice(in.DeviceName, in.InstallationID, details)
	if len(details) > 0 {
		return AuthResult{}, httpx.Validation(details...)
	}

	mailKey := "email:" + email
	if blocked, wait := s.mailLimit.blocked(mailKey); blocked {
		return AuthResult{}, rateLimited(wait)
	}

	rec, err := s.repo.getLogin(ctx, email)
	switch {
	case errors.Is(err, errNotFound):
		_, _ = VerifyPassword(in.Password, dummyHash) // equalize timing
		s.mailLimit.add(mailKey)
		return AuthResult{}, errInvalidCredentials
	case err != nil:
		return AuthResult{}, fmt.Errorf("load login: %w", err)
	}
	ok, err := VerifyPassword(in.Password, rec.PasswordHash)
	if err != nil {
		return AuthResult{}, fmt.Errorf("verify password: %w", err)
	}
	if !ok || rec.Status != "active" {
		s.mailLimit.add(mailKey)
		return AuthResult{}, errInvalidCredentials
	}

	var res AuthResult
	err = s.repo.inTx(ctx, func(tx *txRepo) error {
		user, err := tx.getUser(ctx, rec.UserID)
		if err != nil {
			return fmt.Errorf("load user: %w", err)
		}
		res, err = s.startSession(ctx, tx, user, device, inst)
		if err != nil {
			return err
		}
		return tx.audit(ctx, auditEvent{UserID: user.ID, Action: "session.login", Entity: "session", EntityID: res.sessionID})
	})
	if err != nil {
		return AuthResult{}, err
	}
	return s.withAccessToken(res)
}

// startSession creates a session and its first refresh token. The access
// token is issued after commit by withAccessToken; the session ID travels in
// the (unexported) sessionID field of AuthResult until then.
func (s *Service) startSession(ctx context.Context, tx *txRepo, user User, device string, inst *uuid.UUID) (AuthResult, error) {
	now := s.now().UTC()
	sess, err := tx.createSession(ctx, user.ID, inst, device, now.Add(s.cfg.SessionTTL))
	if err != nil {
		return AuthResult{}, fmt.Errorf("create session: %w", err)
	}
	token, hash, err := newRefreshToken()
	if err != nil {
		return AuthResult{}, err
	}
	exp := minTime(now.Add(s.cfg.RefreshTokenTTL), sess.ExpiresAt)
	if _, err := tx.createRefreshToken(ctx, user.ID, sess.ID, hash, exp); err != nil {
		return AuthResult{}, fmt.Errorf("create refresh token: %w", err)
	}
	return AuthResult{RefreshToken: token, RefreshExpiresAt: exp, User: user, sessionID: sess.ID}, nil
}

func (s *Service) withAccessToken(r AuthResult) (AuthResult, error) {
	tok, exp, err := s.tokens.Issue(r.User.ID, r.sessionID)
	if err != nil {
		return AuthResult{}, err
	}
	r.AccessToken, r.AccessExpiresAt = tok, exp
	return r, nil
}

// Refresh rotates a refresh token (ERD §5.15). Presenting a spent token
// revokes the whole session: someone else may hold its successor.
func (s *Service) Refresh(ctx context.Context, token string) (AuthResult, error) {
	if token == "" || len(token) > 128 {
		return AuthResult{}, errInvalidRefresh
	}
	var res AuthResult
	reused := false
	err := s.repo.inTx(ctx, func(tx *txRepo) error {
		now := s.now().UTC()
		rec, err := tx.lockRefreshToken(ctx, hashRefreshToken(token))
		if errors.Is(err, errNotFound) {
			return errInvalidRefresh
		}
		if err != nil {
			return fmt.Errorf("lock refresh token: %w", err)
		}
		if rec.UsedAt != nil {
			// Reuse: revoke and COMMIT (returning nil), then report 401.
			reused = true
			changed, err := tx.revokeSession(ctx, rec.UserID, rec.SessionID, "reuse_detected", now)
			if err != nil {
				return fmt.Errorf("revoke session: %w", err)
			}
			if changed {
				return tx.audit(ctx, auditEvent{UserID: rec.UserID, Action: "session.refresh_reuse_detected", Entity: "session", EntityID: rec.SessionID})
			}
			return nil
		}
		if rec.SessionRevokedAt != nil || !now.Before(rec.SessionExpiresAt) || !now.Before(rec.ExpiresAt) || rec.UserStatus != "active" {
			return errInvalidRefresh
		}
		next, hash, err := newRefreshToken()
		if err != nil {
			return err
		}
		exp := minTime(now.Add(s.cfg.RefreshTokenTTL), rec.SessionExpiresAt)
		nextID, err := tx.createRefreshToken(ctx, rec.UserID, rec.SessionID, hash, exp)
		if err != nil {
			return fmt.Errorf("create refresh token: %w", err)
		}
		if err := tx.markRefreshTokenUsed(ctx, rec.ID, nextID, now); err != nil {
			return fmt.Errorf("mark refresh token used: %w", err)
		}
		user, err := tx.getUser(ctx, rec.UserID)
		if err != nil {
			return fmt.Errorf("load user: %w", err)
		}
		res = AuthResult{RefreshToken: next, RefreshExpiresAt: exp, User: user, sessionID: rec.SessionID}
		return nil
	})
	if err != nil {
		return AuthResult{}, err
	}
	if reused {
		s.logger.WarnContext(ctx, "refresh token reuse detected; session revoked",
			slog.String("request_id", httpx.RequestIDFrom(ctx)))
		return AuthResult{}, errInvalidRefresh
	}
	return s.withAccessToken(res)
}

// Authenticate verifies an access token and checks that its session is live,
// so logout and remote logout take effect immediately.
func (s *Service) Authenticate(ctx context.Context, token string) (Identity, error) {
	id, err := s.tokens.Verify(token)
	if err != nil {
		return Identity{}, errUnauthorized
	}
	sess, err := s.repo.getSessionForAuth(ctx, id.SessionID)
	if errors.Is(err, errNotFound) {
		return Identity{}, errUnauthorized
	}
	if err != nil {
		return Identity{}, fmt.Errorf("load session: %w", err)
	}
	now := s.now().UTC()
	if sess.UserID != id.UserID || sess.RevokedAt != nil || !now.Before(sess.ExpiresAt) || sess.UserStatus != "active" {
		return Identity{}, errUnauthorized
	}
	if now.Sub(sess.LastUsedAt) >= sessionTouchInterval {
		if err := s.repo.touchSession(ctx, sess.ID, now); err != nil {
			s.logger.WarnContext(ctx, "touch session failed", slog.Any("error", err))
		}
	}
	return id, nil
}

// Logout revokes the caller's current session.
func (s *Service) Logout(ctx context.Context, id Identity) error {
	return s.revoke(ctx, id.UserID, id.SessionID, "logout", "session.logout")
}

// RevokeSession revokes one of the user's sessions (remote logout). Revoking
// an already-revoked session succeeds; another user's session is not found.
func (s *Service) RevokeSession(ctx context.Context, id Identity, sessionID uuid.UUID) error {
	return s.revoke(ctx, id.UserID, sessionID, "remote_logout", "session.revoked")
}

func (s *Service) revoke(ctx context.Context, userID, sessionID uuid.UUID, reason, action string) error {
	return s.repo.inTx(ctx, func(tx *txRepo) error {
		if _, err := tx.getUserSession(ctx, userID, sessionID); errors.Is(err, errNotFound) {
			return errSessionNotFound
		} else if err != nil {
			return fmt.Errorf("load session: %w", err)
		}
		changed, err := tx.revokeSession(ctx, userID, sessionID, reason, s.now().UTC())
		if err != nil {
			return fmt.Errorf("revoke session: %w", err)
		}
		if !changed {
			return nil
		}
		return tx.audit(ctx, auditEvent{UserID: userID, Action: action, Entity: "session", EntityID: sessionID})
	})
}

// ListSessions returns the user's active sessions, newest first.
func (s *Service) ListSessions(ctx context.Context, userID uuid.UUID) ([]Session, error) {
	return s.repo.listActiveSessions(ctx, userID, s.now().UTC())
}

// GetMe returns the user's profile.
func (s *Service) GetMe(ctx context.Context, userID uuid.UUID) (User, error) {
	u, err := s.repo.getUser(ctx, userID)
	if errors.Is(err, errNotFound) {
		return User{}, errUnauthorized
	}
	return u, err
}

// UpdateMe edits the profile with optimistic concurrency.
func (s *Service) UpdateMe(ctx context.Context, userID uuid.UUID, in ProfileUpdate) (User, error) {
	var details []httpx.FieldError
	if in.Version == nil {
		details = append(details, httpx.FieldError{Field: "version", Message: "is required"})
	}
	if in.DisplayName != nil {
		trimmed := strings.TrimSpace(*in.DisplayName)
		in.DisplayName = &trimmed
		if utf8.RuneCountInString(trimmed) > 100 {
			details = append(details, httpx.FieldError{Field: "display_name", Message: "must be at most 100 characters"})
		}
	}
	if in.Timezone != nil {
		tz := strings.TrimSpace(*in.Timezone)
		in.Timezone = &tz
		if _, err := time.LoadLocation(tz); err != nil || tz == "" || tz == "Local" || len(tz) > 64 {
			details = append(details, httpx.FieldError{Field: "timezone", Message: "must be an IANA time zone name such as Africa/Nairobi"})
		}
	}
	if len(details) > 0 {
		return User{}, httpx.Validation(details...)
	}

	var out User
	err := s.repo.inTx(ctx, func(tx *txRepo) error {
		before, err := tx.getUser(ctx, userID)
		if errors.Is(err, errNotFound) {
			return errUnauthorized
		}
		if err != nil {
			return err
		}
		name, tz := before.DisplayName, before.Timezone
		if in.DisplayName != nil {
			name = *in.DisplayName
		}
		if in.Timezone != nil {
			tz = *in.Timezone
		}
		out, err = tx.updateProfile(ctx, userID, *in.Version, name, tz)
		if errors.Is(err, errNotFound) {
			return errVersionConflict
		}
		if err != nil {
			return fmt.Errorf("update profile: %w", err)
		}
		return tx.audit(ctx, auditEvent{UserID: userID, Action: "user.profile_updated", Entity: "user", EntityID: userID,
			Changes: map[string]any{
				"before": map[string]string{"display_name": before.DisplayName, "timezone": before.Timezone},
				"after":  map[string]string{"display_name": out.DisplayName, "timezone": out.Timezone},
			}})
	})
	return out, err
}

func minTime(a, b time.Time) time.Time {
	if a.Before(b) {
		return a
	}
	return b
}
