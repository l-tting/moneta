-- Transactions (internal/transactions). Legs map one-for-one onto journal lines.

-- name: TxnInsert :exec
INSERT INTO transactions (id, user_id, type, transaction_date, description, payee, notes, current_entry_id)
VALUES (@id, @user_id, @type, @transaction_date, @description, sqlc.narg('payee'), sqlc.narg('notes'), @current_entry_id);

-- name: TxnInsertLine :exec
INSERT INTO transaction_lines (user_id, transaction_id, line_no, financial_account_id, category_id, ledger_account_id, amount, currency)
VALUES (@user_id, @transaction_id, @line_no, sqlc.narg('financial_account_id'), sqlc.narg('category_id'),
        sqlc.narg('ledger_account_id'), @amount, @currency);

-- name: TxnDeleteLines :exec
DELETE FROM transaction_lines WHERE user_id = @user_id AND transaction_id = @transaction_id;

-- name: TxnGet :one
SELECT * FROM transactions WHERE user_id = @user_id AND id = @id;

-- name: TxnGetForUpdate :one
SELECT * FROM transactions WHERE user_id = @user_id AND id = @id FOR UPDATE;

-- name: TxnUpdateText :one
UPDATE transactions SET description = @description, payee = sqlc.narg('payee'), notes = sqlc.narg('notes')
 WHERE user_id = @user_id AND id = @id
RETURNING *;

-- name: TxnUpdateCorrected :one
UPDATE transactions
   SET transaction_date = @transaction_date, description = @description, payee = sqlc.narg('payee'),
       notes = sqlc.narg('notes'), current_entry_id = @current_entry_id
 WHERE user_id = @user_id AND id = @id
RETURNING *;

-- name: TxnMarkReversed :one
UPDATE transactions SET status = 'reversed', reversed_at = now()
 WHERE user_id = @user_id AND id = @id AND status = 'posted'
RETURNING *;

-- name: TxnList :many
SELECT t.* FROM transactions t
 WHERE t.user_id = @user_id
   AND (sqlc.narg('type')::transaction_type IS NULL OR t.type = sqlc.narg('type')::transaction_type)
   AND (sqlc.narg('status')::transaction_status IS NULL OR t.status = sqlc.narg('status')::transaction_status)
   AND (sqlc.narg('from_date')::date IS NULL OR t.transaction_date >= sqlc.narg('from_date')::date)
   AND (sqlc.narg('to_date')::date IS NULL OR t.transaction_date <= sqlc.narg('to_date')::date)
   AND (sqlc.narg('account_id')::uuid IS NULL OR EXISTS (
         SELECT 1 FROM transaction_lines l WHERE l.transaction_id = t.id AND l.financial_account_id = sqlc.narg('account_id')::uuid))
   AND (sqlc.narg('category_id')::uuid IS NULL OR EXISTS (
         SELECT 1 FROM transaction_lines l WHERE l.transaction_id = t.id AND l.category_id = sqlc.narg('category_id')::uuid))
   AND (sqlc.narg('pattern')::text IS NULL
        OR t.description ILIKE sqlc.narg('pattern')::text
        OR t.payee ILIKE sqlc.narg('pattern')::text
        OR t.notes ILIKE sqlc.narg('pattern')::text)
   AND (sqlc.narg('cursor_date')::date IS NULL
        OR (t.transaction_date, t.id) < (sqlc.narg('cursor_date')::date, sqlc.narg('cursor_id')::uuid))
 ORDER BY t.transaction_date DESC, t.id DESC
 LIMIT @row_limit;

-- name: TxnLines :many
SELECT * FROM transaction_lines
 WHERE user_id = @user_id AND transaction_id = ANY(@transaction_ids::uuid[])
 ORDER BY transaction_id, line_no;

-- name: TxnEntries :many
SELECT id, entry_no, kind, entry_date, posted_at, reverses_entry_id
  FROM journal_entries
 WHERE user_id = @user_id AND transaction_id = @transaction_id AND status = 'posted'
 ORDER BY entry_no;

-- name: TxnEntryLines :many
SELECT jl.journal_entry_id, jl.line_no, jl.ledger_account_id, la.name AS ledger_account_name,
       fa.id AS financial_account_id, jl.category_id, jl.amount, jl.currency
  FROM journal_lines jl
  JOIN ledger_accounts la ON la.id = jl.ledger_account_id
  LEFT JOIN financial_accounts fa ON fa.ledger_account_id = jl.ledger_account_id
 WHERE jl.user_id = @user_id AND jl.journal_entry_id = ANY(@entry_ids::uuid[])
 ORDER BY jl.journal_entry_id, jl.line_no;
