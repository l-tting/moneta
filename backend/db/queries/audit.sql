-- Shared by every module: services record an audit event in the same DB
-- transaction as the change it describes.

-- name: InsertAuditEvent :exec
INSERT INTO audit_events (user_id, actor, action, entity_type, entity_id, request_id, changes)
VALUES (sqlc.narg('user_id'), sqlc.arg('actor'), sqlc.arg('action'), sqlc.arg('entity_type'),
        sqlc.narg('entity_id'), sqlc.narg('request_id'), sqlc.narg('changes'));
