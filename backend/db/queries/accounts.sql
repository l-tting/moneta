-- Financial accounts (internal/accounts). Balances come from the ledger cache.
-- These queries cover everyday (liquid) accounts; investments are the
-- 'investment' class and live in investments.sql (D30).

-- name: AcctInsert :one
INSERT INTO financial_accounts (user_id, ledger_account_id, kind, name, institution, currency, sort_order)
VALUES (@user_id, @ledger_account_id, @kind, @name, sqlc.narg('institution'), @currency, @sort_order)
RETURNING id;

-- name: AcctGet :one
SELECT fa.id, fa.name, fa.kind, fa.institution, fa.currency, fa.status, fa.archived_at, fa.sort_order,
       fa.created_at, fa.updated_at, fa.version, fa.ledger_account_id, ab.balance
  FROM financial_accounts fa
  JOIN account_balances ab ON ab.ledger_account_id = fa.ledger_account_id
 WHERE fa.user_id = @user_id AND fa.id = @id AND fa.account_class = 'liquid';

-- name: AcctList :many
SELECT fa.id, fa.name, fa.kind, fa.institution, fa.currency, fa.status, fa.archived_at, fa.sort_order,
       fa.created_at, fa.updated_at, fa.version, fa.ledger_account_id, ab.balance
  FROM financial_accounts fa
  JOIN account_balances ab ON ab.ledger_account_id = fa.ledger_account_id
 WHERE fa.user_id = @user_id AND fa.account_class = 'liquid'
   AND (sqlc.narg('status')::record_status IS NULL OR fa.status = sqlc.narg('status')::record_status)
 ORDER BY fa.sort_order, lower(fa.name), fa.id;

-- name: AcctUpdate :one
UPDATE financial_accounts
   SET name = coalesce(sqlc.narg('name'), name),
       institution = CASE WHEN @set_institution::boolean THEN sqlc.narg('institution') ELSE institution END,
       sort_order = coalesce(sqlc.narg('sort_order'), sort_order)
 WHERE user_id = @user_id AND id = @id AND version = @version AND account_class = @account_class
RETURNING id;

-- name: AcctSetStatus :one
UPDATE financial_accounts
   SET status = @status,
       archived_at = CASE WHEN @status = 'archived'::record_status THEN now() ELSE NULL END
 WHERE user_id = @user_id AND id = @id AND version = @version AND status <> @status
   AND account_class = @account_class
RETURNING id;
