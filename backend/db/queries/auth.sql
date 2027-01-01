-- Authentication, sessions and profile (internal/auth).

-- name: CreateUser :one
INSERT INTO users (email, display_name)
VALUES (sqlc.arg('email'), sqlc.arg('display_name'))
RETURNING *;

-- name: GetUserByID :one
SELECT * FROM users WHERE id = $1;

-- name: CreateUserCredentials :exec
INSERT INTO user_credentials (user_id, password_hash) VALUES ($1, $2);

-- name: GetLoginByEmail :one
SELECT u.id, u.status, c.password_hash
FROM users u
JOIN user_credentials c ON c.user_id = u.id
WHERE u.email = $1;

-- name: UpdateUserProfile :one
UPDATE users
SET display_name = sqlc.arg('display_name'),
    timezone     = sqlc.arg('timezone')
WHERE id = sqlc.arg('id') AND version = sqlc.arg('version')
RETURNING *;

-- name: CreateSession :one
INSERT INTO sessions (user_id, auth_method, installation_id, device_name, expires_at)
VALUES (sqlc.arg('user_id'), sqlc.arg('auth_method'), sqlc.narg('installation_id'),
        sqlc.arg('device_name'), sqlc.arg('expires_at'))
RETURNING *;

-- name: GetSessionForAuth :one
SELECT s.id, s.user_id, s.expires_at, s.revoked_at, s.last_used_at, u.status AS user_status
FROM sessions s
JOIN users u ON u.id = s.user_id
WHERE s.id = $1;

-- name: GetUserSession :one
SELECT * FROM sessions WHERE id = sqlc.arg('id') AND user_id = sqlc.arg('user_id');

-- name: TouchSession :exec
-- Throttled: writes at most once per minute per session.
UPDATE sessions SET last_used_at = sqlc.arg('now')
WHERE id = sqlc.arg('id') AND last_used_at < sqlc.arg('now')::timestamptz - interval '1 minute';

-- name: RevokeSession :execrows
UPDATE sessions SET revoked_at = sqlc.arg('now'), revoke_reason = sqlc.arg('reason')
WHERE id = sqlc.arg('id') AND user_id = sqlc.arg('user_id') AND revoked_at IS NULL;

-- name: ListActiveSessions :many
SELECT * FROM sessions
WHERE user_id = sqlc.arg('user_id') AND revoked_at IS NULL AND expires_at > sqlc.arg('now')
ORDER BY created_at DESC, id DESC;

-- name: CreateRefreshToken :one
INSERT INTO refresh_tokens (user_id, session_id, token_hash, expires_at)
VALUES ($1, $2, $3, $4)
RETURNING id;

-- name: GetRefreshTokenForUpdate :one
-- Locks the token and its session so concurrent refreshes serialize.
SELECT rt.id, rt.user_id, rt.session_id, rt.expires_at, rt.used_at,
       s.expires_at AS session_expires_at, s.revoked_at AS session_revoked_at,
       u.status AS user_status
FROM refresh_tokens rt
JOIN sessions s ON s.id = rt.session_id
JOIN users u ON u.id = rt.user_id
WHERE rt.token_hash = $1
FOR UPDATE OF rt, s;

-- name: MarkRefreshTokenUsed :exec
UPDATE refresh_tokens SET used_at = sqlc.arg('now'), replaced_by_id = sqlc.arg('replaced_by_id')
WHERE id = sqlc.arg('id');
