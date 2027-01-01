-- Investments (internal/investments): financial accounts of class
-- 'investment' (D30). Value = the ledger balance; contributions, withdrawals
-- and gains are summed from the legs of posted transactions, which mirror the
-- current journal entries one-for-one (§7.5), so
-- value = contributions - withdrawals + gains.

-- name: InvInsert :one
INSERT INTO financial_accounts (user_id, ledger_account_id, kind, name, institution, currency, sort_order, account_class)
VALUES (@user_id, @ledger_account_id, @kind, @name, sqlc.narg('institution'), @currency, @sort_order, 'investment')
RETURNING id;

-- name: InvList :many
SELECT fa.id, fa.name, fa.kind, fa.institution, fa.currency, fa.status, fa.archived_at, fa.sort_order,
       fa.created_at, fa.updated_at, fa.version, ab.balance,
       coalesce(s.contributions, 0)::bigint AS contributions,
       coalesce(s.withdrawals, 0)::bigint AS withdrawals,
       coalesce(s.gains, 0)::bigint AS gains,
       (v.valuation_date IS NOT NULL)::boolean AS has_valuation,
       coalesce(v.valuation_date, '0001-01-01'::date)::date AS last_valuation_date,
       coalesce(v.value, 0)::bigint AS last_valuation_value
  FROM financial_accounts fa
  JOIN account_balances ab ON ab.ledger_account_id = fa.ledger_account_id
  LEFT JOIN LATERAL (
       SELECT sum(tl.amount) FILTER (WHERE t.type IN ('transfer', 'opening_balance') AND tl.amount > 0) AS contributions,
              -sum(tl.amount) FILTER (WHERE t.type = 'transfer' AND tl.amount < 0) AS withdrawals,
              sum(tl.amount) FILTER (WHERE t.type = 'valuation') AS gains
         FROM transaction_lines tl
         JOIN transactions t ON t.id = tl.transaction_id
        WHERE tl.financial_account_id = fa.id AND t.status = 'posted') s ON true
  LEFT JOIN LATERAL (
       SELECT iv.valuation_date, iv.value
         FROM investment_valuations iv
         LEFT JOIN transactions t ON t.id = iv.transaction_id
        WHERE iv.financial_account_id = fa.id AND (iv.transaction_id IS NULL OR t.status = 'posted')
        ORDER BY iv.valuation_date DESC, iv.created_at DESC, iv.id DESC
        LIMIT 1) v ON true
 WHERE fa.user_id = @user_id AND fa.account_class = 'investment'
   AND (sqlc.narg('id')::uuid IS NULL OR fa.id = sqlc.narg('id')::uuid)
   AND (sqlc.narg('status')::record_status IS NULL OR fa.status = sqlc.narg('status')::record_status)
 ORDER BY fa.sort_order, lower(fa.name), fa.id;

-- name: InvLockBalance :one
-- Locks the investment's balance row so a valuation or withdrawal computes
-- from a balance no concurrent posting can change before it commits.
SELECT fa.id, fa.name, fa.status, ab.balance
  FROM financial_accounts fa
  JOIN account_balances ab ON ab.ledger_account_id = fa.ledger_account_id
 WHERE fa.user_id = @user_id AND fa.id = @id AND fa.account_class = 'investment'
   FOR UPDATE OF ab;

-- name: InvLatestActivityDate :one
-- The latest date of a posted transaction or recorded valuation of the
-- investment; '0001-01-01' when there is none.
SELECT greatest(
         coalesce((SELECT max(t.transaction_date) FROM transactions t
                    WHERE t.user_id = @user_id AND t.status = 'posted'
                      AND EXISTS (SELECT 1 FROM transaction_lines tl
                                   WHERE tl.transaction_id = t.id AND tl.financial_account_id = @id)), '0001-01-01'::date),
         coalesce((SELECT max(iv.valuation_date) FROM investment_valuations iv
                     LEFT JOIN transactions t ON t.id = iv.transaction_id
                    WHERE iv.user_id = @user_id AND iv.financial_account_id = @id
                      AND (iv.transaction_id IS NULL OR t.status = 'posted')), '0001-01-01'::date)
       )::date AS latest;

-- name: InvInsertValuation :one
INSERT INTO investment_valuations (user_id, financial_account_id, valuation_date, value, previous_value, change,
                                   transaction_id, notes, request_id)
VALUES (@user_id, @financial_account_id, @valuation_date, @value, @previous_value, @change,
        sqlc.narg('transaction_id'), sqlc.narg('notes'), sqlc.narg('request_id'))
RETURNING id;

-- name: InvValuations :many
SELECT iv.id, iv.financial_account_id, iv.valuation_date, iv.value, iv.previous_value, iv.change,
       iv.transaction_id, iv.notes, iv.created_at, t.status AS transaction_status
  FROM investment_valuations iv
  LEFT JOIN transactions t ON t.id = iv.transaction_id
 WHERE iv.user_id = @user_id AND iv.financial_account_id = @financial_account_id
   AND (sqlc.narg('id')::uuid IS NULL OR iv.id = sqlc.narg('id')::uuid)
 ORDER BY iv.valuation_date DESC, iv.created_at DESC, iv.id DESC;
