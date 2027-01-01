-- Dashboard figures (internal/dashboard), from posted journal lines and the
-- balance cache. Transfers touch only asset accounts and opening balances
-- touch equity, so neither appears in income or expenses (FI-3). Investment
-- valuation changes post to the system valuation_gain_loss account, which is
-- excluded from operating income (D32).

-- name: DashMonthTotals :one
SELECT coalesce(-sum(l.amount) FILTER (WHERE la.type = 'income' AND la.system_role IS NULL), 0)::bigint AS income,
       coalesce(sum(l.amount) FILTER (WHERE la.type = 'expense'), 0)::bigint AS expenses
  FROM journal_lines l
  JOIN journal_entries e ON e.id = l.journal_entry_id
  JOIN ledger_accounts la ON la.id = l.ledger_account_id
 WHERE l.user_id = @user_id AND e.status = 'posted'
   AND e.entry_date >= @start_date AND e.entry_date < @end_date;

-- name: DashSpendingByCategory :many
SELECT c.id, c.name, c.icon, c.color, sum(l.amount)::bigint AS amount
  FROM journal_lines l
  JOIN journal_entries e ON e.id = l.journal_entry_id
  JOIN categories c ON c.id = l.category_id
 WHERE l.user_id = @user_id AND e.status = 'posted' AND c.kind = 'expense'
   AND e.entry_date >= @start_date AND e.entry_date < @end_date
 GROUP BY c.id, c.name, c.icon, c.color
HAVING sum(l.amount) <> 0
 ORDER BY sum(l.amount) DESC, c.name;

-- name: DashBalanceSheet :one
-- Liquid and investment balances from financial accounts; total assets and
-- liabilities straight from the ledger, so the split can be cross-checked.
SELECT coalesce((SELECT sum(ab.balance) FROM financial_accounts fa
                   JOIN account_balances ab ON ab.ledger_account_id = fa.ledger_account_id
                  WHERE fa.user_id = @user_id AND fa.account_class = 'liquid'), 0)::bigint AS liquid,
       coalesce((SELECT sum(ab.balance) FROM financial_accounts fa
                   JOIN account_balances ab ON ab.ledger_account_id = fa.ledger_account_id
                  WHERE fa.user_id = @user_id AND fa.account_class = 'investment'), 0)::bigint AS investments,
       coalesce((SELECT sum(ab.balance) FROM ledger_accounts la
                   JOIN account_balances ab ON ab.ledger_account_id = la.id
                  WHERE la.user_id = @user_id AND la.type = 'asset'), 0)::bigint AS assets,
       coalesce((SELECT -sum(ab.balance) FROM ledger_accounts la
                   JOIN account_balances ab ON ab.ledger_account_id = la.id
                  WHERE la.user_id = @user_id AND la.type = 'liability'), 0)::bigint AS liabilities;
