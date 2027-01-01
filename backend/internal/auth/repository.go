package auth

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/l-tting/moneta/backend/internal/httpx"
	"github.com/l-tting/moneta/backend/internal/store"
)

// Repository errors, translated from database errors so the service never
// inspects pgx or SQLSTATE values.
var (
	errNotFound   = errors.New("not found")
	errEmailTaken = errors.New("email taken")
)

// User is the profile returned by the API.
type User struct {
	ID           uuid.UUID
	Email        *string
	DisplayName  string
	BaseCurrency string
	Timezone     string
	Status       string
	CreatedAt    time.Time
	Version      int64
}

// Session is one sign-in.
type Session struct {
	ID         uuid.UUID
	UserID     uuid.UUID
	DeviceName string
	CreatedAt  time.Time
	LastUsedAt time.Time
	ExpiresAt  time.Time
	RevokedAt  *time.Time
}

type loginRecord struct {
	UserID       uuid.UUID
	Status       string
	PasswordHash string
}

type sessionAuth struct {
	ID         uuid.UUID
	UserID     uuid.UUID
	ExpiresAt  time.Time
	RevokedAt  *time.Time
	LastUsedAt time.Time
	UserStatus string
}

type refreshRecord struct {
	ID               uuid.UUID
	UserID           uuid.UUID
	SessionID        uuid.UUID
	ExpiresAt        time.Time
	UsedAt           *time.Time
	SessionExpiresAt time.Time
	SessionRevokedAt *time.Time
	UserStatus       string
}

type auditEvent struct {
	UserID   uuid.UUID
	Action   string
	EntityID uuid.UUID
	Entity   string
	Changes  any
}

// repository wraps the sqlc queries for authentication.
type repository struct {
	pool *pgxpool.Pool
	q    *store.Queries
}

func newRepository(pool *pgxpool.Pool) *repository {
	return &repository{pool: pool, q: store.New(pool)}
}

// txRepo is the repository bound to one database transaction.
type txRepo struct {
	tx pgx.Tx
	q  *store.Queries
}

// inTx runs fn in a database transaction, committing if it returns nil.
func (r *repository) inTx(ctx context.Context, fn func(*txRepo) error) error {
	tx, err := r.pool.Begin(ctx)
	if err != nil {
		return fmt.Errorf("begin: %w", err)
	}
	defer func() { _ = tx.Rollback(ctx) }() // no-op after commit
	if err := fn(&txRepo{tx: tx, q: store.New(tx)}); err != nil {
		return err
	}
	if err := tx.Commit(ctx); err != nil {
		return fmt.Errorf("commit: %w", err)
	}
	return nil
}

func notFound(err error) error {
	if errors.Is(err, pgx.ErrNoRows) {
		return errNotFound
	}
	return err
}

func toUser(u store.User) User {
	return User{ID: u.ID, Email: u.Email, DisplayName: u.DisplayName, BaseCurrency: u.BaseCurrency,
		Timezone: u.Timezone, Status: u.Status, CreatedAt: u.CreatedAt, Version: u.Version}
}

func toSession(s store.Session) Session {
	return Session{ID: s.ID, UserID: s.UserID, DeviceName: s.DeviceName, CreatedAt: s.CreatedAt,
		LastUsedAt: s.LastUsedAt, ExpiresAt: s.ExpiresAt, RevokedAt: s.RevokedAt}
}

// ---- reads outside a transaction

func (r *repository) getUser(ctx context.Context, id uuid.UUID) (User, error) {
	u, err := r.q.GetUserByID(ctx, id)
	if err != nil {
		return User{}, notFound(err)
	}
	return toUser(u), nil
}

func (r *repository) getLogin(ctx context.Context, email string) (loginRecord, error) {
	row, err := r.q.GetLoginByEmail(ctx, &email)
	if err != nil {
		return loginRecord{}, notFound(err)
	}
	return loginRecord{UserID: row.ID, Status: row.Status, PasswordHash: row.PasswordHash}, nil
}

func (r *repository) getSessionForAuth(ctx context.Context, id uuid.UUID) (sessionAuth, error) {
	s, err := r.q.GetSessionForAuth(ctx, id)
	if err != nil {
		return sessionAuth{}, notFound(err)
	}
	return sessionAuth{ID: s.ID, UserID: s.UserID, ExpiresAt: s.ExpiresAt, RevokedAt: s.RevokedAt,
		LastUsedAt: s.LastUsedAt, UserStatus: s.UserStatus}, nil
}

func (r *repository) touchSession(ctx context.Context, id uuid.UUID, now time.Time) error {
	return r.q.TouchSession(ctx, store.TouchSessionParams{ID: id, Now: now})
}

func (r *repository) listActiveSessions(ctx context.Context, userID uuid.UUID, now time.Time) ([]Session, error) {
	rows, err := r.q.ListActiveSessions(ctx, store.ListActiveSessionsParams{UserID: userID, Now: now})
	if err != nil {
		return nil, err
	}
	out := make([]Session, 0, len(rows))
	for _, s := range rows {
		out = append(out, toSession(s))
	}
	return out, nil
}

// ---- transactional operations

func (t *txRepo) createUser(ctx context.Context, email, displayName string) (User, error) {
	u, err := t.q.CreateUser(ctx, store.CreateUserParams{Email: &email, DisplayName: displayName})
	if err != nil {
		var pgErr *pgconn.PgError
		if errors.As(err, &pgErr) && pgErr.Code == "23505" && pgErr.ConstraintName == "users_email_key" {
			return User{}, errEmailTaken
		}
		return User{}, err
	}
	return toUser(u), nil
}

func (t *txRepo) createCredentials(ctx context.Context, userID uuid.UUID, hash string) error {
	return t.q.CreateUserCredentials(ctx, store.CreateUserCredentialsParams{UserID: userID, PasswordHash: hash})
}

func (t *txRepo) getUser(ctx context.Context, id uuid.UUID) (User, error) {
	u, err := t.q.GetUserByID(ctx, id)
	if err != nil {
		return User{}, notFound(err)
	}
	return toUser(u), nil
}

// updateProfile applies the update only if version matches; errNotFound means
// the version was stale (the caller has already confirmed the user exists).
func (t *txRepo) updateProfile(ctx context.Context, id uuid.UUID, version int64, displayName, timezone string) (User, error) {
	u, err := t.q.UpdateUserProfile(ctx, store.UpdateUserProfileParams{
		ID: id, Version: version, DisplayName: displayName, Timezone: timezone,
	})
	if err != nil {
		return User{}, notFound(err)
	}
	return toUser(u), nil
}

func (t *txRepo) createSession(ctx context.Context, userID uuid.UUID, installationID *uuid.UUID, deviceName string, expiresAt time.Time) (Session, error) {
	s, err := t.q.CreateSession(ctx, store.CreateSessionParams{
		UserID: userID, AuthMethod: "password", InstallationID: installationID,
		DeviceName: deviceName, ExpiresAt: expiresAt,
	})
	if err != nil {
		return Session{}, err
	}
	return toSession(s), nil
}

func (t *txRepo) getUserSession(ctx context.Context, userID, id uuid.UUID) (Session, error) {
	s, err := t.q.GetUserSession(ctx, store.GetUserSessionParams{ID: id, UserID: userID})
	if err != nil {
		return Session{}, notFound(err)
	}
	return toSession(s), nil
}

// revokeSession revokes a live session; it reports whether it changed one.
func (t *txRepo) revokeSession(ctx context.Context, userID, id uuid.UUID, reason string, now time.Time) (bool, error) {
	n, err := t.q.RevokeSession(ctx, store.RevokeSessionParams{ID: id, UserID: userID, Reason: &reason, Now: &now})
	return n > 0, err
}

func (t *txRepo) createRefreshToken(ctx context.Context, userID, sessionID uuid.UUID, hash []byte, expiresAt time.Time) (uuid.UUID, error) {
	return t.q.CreateRefreshToken(ctx, store.CreateRefreshTokenParams{
		UserID: userID, SessionID: sessionID, TokenHash: hash, ExpiresAt: expiresAt,
	})
}

func (t *txRepo) lockRefreshToken(ctx context.Context, hash []byte) (refreshRecord, error) {
	r, err := t.q.GetRefreshTokenForUpdate(ctx, hash)
	if err != nil {
		return refreshRecord{}, notFound(err)
	}
	return refreshRecord{ID: r.ID, UserID: r.UserID, SessionID: r.SessionID, ExpiresAt: r.ExpiresAt,
		UsedAt: r.UsedAt, SessionExpiresAt: r.SessionExpiresAt, SessionRevokedAt: r.SessionRevokedAt,
		UserStatus: r.UserStatus}, nil
}

func (t *txRepo) markRefreshTokenUsed(ctx context.Context, id, replacedBy uuid.UUID, now time.Time) error {
	return t.q.MarkRefreshTokenUsed(ctx, store.MarkRefreshTokenUsedParams{ID: id, ReplacedByID: &replacedBy, Now: &now})
}

// audit records an event in the current transaction. It never includes
// passwords or tokens.
func (t *txRepo) audit(ctx context.Context, e auditEvent) error {
	var changes []byte
	if e.Changes != nil {
		b, err := json.Marshal(e.Changes)
		if err != nil {
			return fmt.Errorf("marshal audit changes: %w", err)
		}
		changes = b
	}
	var reqID *string
	if id := httpx.RequestIDFrom(ctx); id != "" {
		reqID = &id
	}
	uid, eid := e.UserID, e.EntityID
	return t.q.InsertAuditEvent(ctx, store.InsertAuditEventParams{
		UserID: &uid, Actor: "user", Action: e.Action, EntityType: e.Entity,
		EntityID: &eid, RequestID: reqID, Changes: changes,
	})
}
