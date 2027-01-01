-- Recurring expenses (internal/recurring). Definitions and payment records
-- never touch the ledger; only RecPayMarkPaid links a posted expense.

-- name: RecInsert :one
INSERT INTO recurring_expenses (user_id, name, amount, currency, category_id, frequency, due_day, start_month, generate_from, notes, reminders_enabled, reminder_days, default_account_id)
VALUES (@user_id, @name, @amount, @currency, @category_id, @frequency, @due_day, @start_month, @start_month, sqlc.narg('notes'), @reminders_enabled, @reminder_days::smallint[], sqlc.narg('default_account_id'))
RETURNING *;

-- name: RecGet :one
SELECT * FROM recurring_expenses WHERE user_id = @user_id AND id = @id;

-- name: RecGetForUpdate :one
SELECT * FROM recurring_expenses WHERE user_id = @user_id AND id = @id FOR UPDATE;

-- name: RecList :many
SELECT * FROM recurring_expenses
 WHERE user_id = @user_id
   AND (CASE WHEN sqlc.narg('status')::text IS NULL THEN status <> 'removed' ELSE status = sqlc.narg('status')::text END)
 ORDER BY lower(name), id;

-- name: RecActiveForGeneration :many
-- FOR SHARE: an edit or pause waits until generation has committed, so
-- generated snapshots always match a committed definition.
SELECT * FROM recurring_expenses WHERE user_id = @user_id AND status = 'active' ORDER BY id FOR SHARE;

-- name: RecUsersWithActive :many
SELECT DISTINCT user_id FROM recurring_expenses WHERE status = 'active';

-- name: RecUpdate :one
UPDATE recurring_expenses
   SET name = @name, amount = @amount, category_id = @category_id, due_day = @due_day,
       notes = sqlc.narg('notes'), reminders_enabled = @reminders_enabled,
       reminder_days = @reminder_days::smallint[], default_account_id = sqlc.narg('default_account_id')
 WHERE user_id = @user_id AND id = @id AND version = @version
RETURNING *;

-- name: RecSetStatus :one
UPDATE recurring_expenses
   SET status = @status,
       paused_at = CASE WHEN @status = 'paused' THEN now() ELSE NULL END,
       generate_from = @generate_from
 WHERE user_id = @user_id AND id = @id AND version = @version
RETURNING *;

-- name: RecRemove :one
UPDATE recurring_expenses SET status = 'removed', removed_at = now(), paused_at = NULL
 WHERE user_id = @user_id AND id = @id AND version = @version
RETURNING *;

-- name: RecPayCancelUnpaid :many
-- On removal: unpaid records are cancelled (kept, never deleted).
UPDATE recurring_payments SET status = 'cancelled'
 WHERE user_id = @user_id AND recurring_expense_id = @recurring_expense_id AND status IN ('pending', 'skipped')
RETURNING id;

-- name: RecPayInsert :exec
-- Idempotent: one record per expense and period.
INSERT INTO recurring_payments (user_id, recurring_expense_id, period_start, due_date, name, expected_amount, currency, category_id)
VALUES (@user_id, @recurring_expense_id, @period_start, @due_date, @name, @expected_amount, @currency, @category_id)
ON CONFLICT (recurring_expense_id, period_start) DO NOTHING;

-- name: RecPayList :many
-- Payment records with the linked transaction's current values, so a
-- correction or reversal of the payment transaction is reflected here.
SELECT p.id, p.recurring_expense_id, p.period_start, p.due_date, p.name, p.expected_amount, p.currency,
       p.category_id, p.status, p.paid_amount, p.payment_date, p.financial_account_id, p.transaction_id,
       p.paid_recorded_at, p.version,
       t.status AS transaction_status, t.transaction_date AS transaction_date,
       tl.amount AS transaction_account_amount, tl.financial_account_id AS transaction_account_id,
       e.status AS expense_status, e.reminders_enabled, e.reminder_days, e.default_account_id
  FROM recurring_payments p
  JOIN recurring_expenses e ON e.id = p.recurring_expense_id
  LEFT JOIN transactions t ON t.id = p.transaction_id
  LEFT JOIN transaction_lines tl ON tl.transaction_id = p.transaction_id AND tl.financial_account_id IS NOT NULL
 WHERE p.user_id = @user_id
   AND (sqlc.narg('period_start')::date IS NULL OR p.period_start = sqlc.narg('period_start')::date)
   AND (sqlc.narg('recurring_expense_id')::uuid IS NULL OR p.recurring_expense_id = sqlc.narg('recurring_expense_id')::uuid)
   AND (sqlc.narg('id')::uuid IS NULL OR p.id = sqlc.narg('id')::uuid)
 ORDER BY p.period_start DESC, p.due_date, lower(p.name), p.id;

-- name: RecPayGetForUpdate :one
SELECT * FROM recurring_payments WHERE user_id = @user_id AND id = @id FOR UPDATE;

-- name: RecPayTransactionStatus :one
SELECT status FROM transactions WHERE user_id = @user_id AND id = @id;

-- name: RecPayRefresh :exec
-- Re-snapshots an unpaid record from its (edited or resumed) definition.
UPDATE recurring_payments
   SET name = @name, expected_amount = @expected_amount, category_id = @category_id, due_date = @due_date,
       status = @status
 WHERE user_id = @user_id AND id = @id AND status <> 'paid';

-- name: RecPayUnpaidFrom :many
-- Unpaid records of an expense from a period on (candidates for refresh).
SELECT * FROM recurring_payments
 WHERE user_id = @user_id AND recurring_expense_id = @recurring_expense_id
   AND period_start >= @from_period AND status <> 'paid'
 ORDER BY period_start;

-- name: RecPayMarkPaid :exec
UPDATE recurring_payments
   SET status = 'paid', paid_amount = @paid_amount, payment_date = @payment_date,
       financial_account_id = @financial_account_id, transaction_id = @transaction_id, paid_recorded_at = now()
 WHERE user_id = @user_id AND id = @id;

-- name: RecPayUpcoming :many
-- Unpaid records due in [from, through] of active expenses with reminders on
-- (the device schedules local notifications from this list).
SELECT p.id, p.recurring_expense_id, p.period_start, p.due_date, p.name, p.expected_amount, p.currency,
       p.category_id, p.status, p.paid_amount, p.payment_date, p.financial_account_id, p.transaction_id,
       p.paid_recorded_at, p.version,
       t.status AS transaction_status, t.transaction_date AS transaction_date,
       tl.amount AS transaction_account_amount, tl.financial_account_id AS transaction_account_id,
       e.status AS expense_status, e.reminders_enabled, e.reminder_days, e.default_account_id
  FROM recurring_payments p
  JOIN recurring_expenses e ON e.id = p.recurring_expense_id
  LEFT JOIN transactions t ON t.id = p.transaction_id
  LEFT JOIN transaction_lines tl ON tl.transaction_id = p.transaction_id AND tl.financial_account_id IS NOT NULL
 WHERE p.user_id = @user_id AND e.status = 'active' AND e.reminders_enabled
   AND p.status IN ('pending', 'paid') AND p.due_date BETWEEN @from_date AND @through_date
 ORDER BY p.due_date, p.id;
