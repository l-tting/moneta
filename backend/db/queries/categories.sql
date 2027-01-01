-- Categories (internal/categories). Each has its own ledger account (D23).

-- name: CatInsert :one
INSERT INTO categories (user_id, kind, name, ledger_account_id, icon, color, is_default, sort_order)
VALUES (@user_id, @kind, @name, @ledger_account_id, sqlc.narg('icon'), sqlc.narg('color'), @is_default, @sort_order)
RETURNING id;

-- name: CatGet :one
SELECT id, kind, name, ledger_account_id, icon, color, is_default, sort_order, status, created_at, updated_at, version
  FROM categories WHERE user_id = @user_id AND id = @id;

-- name: CatList :many
SELECT id, kind, name, ledger_account_id, icon, color, is_default, sort_order, status, created_at, updated_at, version
  FROM categories
 WHERE user_id = @user_id
   AND (sqlc.narg('kind')::account_type IS NULL OR kind = sqlc.narg('kind')::account_type)
   AND (sqlc.narg('status')::record_status IS NULL OR status = sqlc.narg('status')::record_status)
 ORDER BY kind, sort_order, lower(name), id;

-- name: CatUpdate :one
UPDATE categories
   SET name = coalesce(sqlc.narg('name'), name),
       icon = CASE WHEN @set_icon::boolean THEN sqlc.narg('icon') ELSE icon END,
       color = CASE WHEN @set_color::boolean THEN sqlc.narg('color') ELSE color END,
       sort_order = coalesce(sqlc.narg('sort_order'), sort_order)
 WHERE user_id = @user_id AND id = @id AND version = @version
RETURNING id, ledger_account_id, name;

-- name: CatSetStatus :one
UPDATE categories SET status = @status
 WHERE user_id = @user_id AND id = @id AND version = @version AND status <> @status
RETURNING id;

-- name: CatDefaultFeeCategory :one
SELECT id FROM categories
 WHERE user_id = @user_id AND kind = 'expense' AND is_default AND lower(name) = 'fees and charges'
 LIMIT 1;
