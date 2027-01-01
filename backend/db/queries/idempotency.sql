-- Idempotency protocol (ERD §7.8, D26).

-- name: IdemClaim :one
INSERT INTO idempotency_keys (user_id, key, request_method, request_path, request_hash)
VALUES (@user_id, @key, @request_method, @request_path, @request_hash)
ON CONFLICT (user_id, key) DO NOTHING
RETURNING key;

-- name: IdemGet :one
SELECT request_method, request_path, request_hash, response_status, response_body
FROM idempotency_keys WHERE user_id = @user_id AND key = @key;

-- name: IdemComplete :exec
UPDATE idempotency_keys
   SET response_status = @response_status, response_body = @response_body,
       resource_type = sqlc.narg('resource_type'), resource_id = sqlc.narg('resource_id')
 WHERE user_id = @user_id AND key = @key;
