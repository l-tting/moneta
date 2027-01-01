// Package auth implements authentication: registration, login, password
// hashing, access tokens, rotating refresh tokens and session revocation.
//
// This file is the cross-module contract: financial modules read the
// authenticated user from the request context with UserIDFrom and never parse
// tokens themselves. Their tests inject a user with WithIdentity.
package auth

import (
	"context"

	"github.com/google/uuid"
)

type ctxKey int

const identityKey ctxKey = iota

// Identity is the authenticated principal of a request.
type Identity struct {
	UserID    uuid.UUID
	SessionID uuid.UUID
}

// WithIdentity returns a context carrying id. Used by the auth middleware and
// by tests of modules that depend on an authenticated user.
func WithIdentity(ctx context.Context, id Identity) context.Context {
	return context.WithValue(ctx, identityKey, id)
}

// IdentityFrom returns the authenticated identity, if any.
func IdentityFrom(ctx context.Context) (Identity, bool) {
	id, ok := ctx.Value(identityKey).(Identity)
	return id, ok && id.UserID != uuid.Nil
}

// UserIDFrom returns the authenticated user's ID. Handlers behind the auth
// middleware can rely on ok being true.
func UserIDFrom(ctx context.Context) (uuid.UUID, bool) {
	id, ok := IdentityFrom(ctx)
	return id.UserID, ok
}
