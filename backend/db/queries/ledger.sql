-- Ledger posting primitives (internal/ledger). Posting protocol (ERD §7.2):
-- insert a draft entry and its lines, then mark it posted; triggers check the
-- balance and update account_balances.

-- name: LedgerInsertAccount :one
INSERT INTO ledger_accounts (user_id, name, type, currency, system_role)
VALUES (@user_id, @name, @type, sqlc.narg('currency'), sqlc.narg('system_role'))
RETURNING id;

-- name: LedgerRenameAccount :exec
UPDATE ledger_accounts SET name = @name WHERE user_id = @user_id AND id = @id AND name <> @name;

-- name: LedgerSystemAccount :one
SELECT id FROM ledger_accounts WHERE user_id = @user_id AND system_role = @system_role;

-- name: LedgerUserTimezone :one
SELECT timezone FROM users WHERE id = @id;

-- name: LedgerFinancialAccountRef :one
SELECT id, ledger_account_id, currency, status, account_class FROM financial_accounts
WHERE user_id = @user_id AND id = @id;

-- name: LedgerCategoryRef :one
SELECT id, ledger_account_id, kind, status FROM categories
WHERE user_id = @user_id AND id = @id;

-- name: LedgerInsertEntry :one
INSERT INTO journal_entries (user_id, kind, entry_date, description, transaction_id, reverses_entry_id, actor, request_id)
VALUES (@user_id, @kind, @entry_date, @description, sqlc.narg('transaction_id'), sqlc.narg('reverses_entry_id'),
        @actor, sqlc.narg('request_id'))
RETURNING id;

-- name: LedgerInsertLine :exec
INSERT INTO journal_lines (user_id, journal_entry_id, line_no, ledger_account_id, category_id, amount, currency)
VALUES (@user_id, @journal_entry_id, @line_no, @ledger_account_id, sqlc.narg('category_id'), @amount, @currency);

-- name: LedgerInsertMirrorLines :exec
INSERT INTO journal_lines (user_id, journal_entry_id, line_no, ledger_account_id, category_id, amount, currency)
SELECT src.user_id, @reversal_entry_id::uuid, src.line_no, src.ledger_account_id, src.category_id, -src.amount, src.currency
  FROM journal_lines src
 WHERE src.journal_entry_id = @original_entry_id::uuid AND src.user_id = @owner_id::uuid
 ORDER BY src.line_no;

-- name: LedgerPostEntry :exec
UPDATE journal_entries SET status = 'posted' WHERE user_id = @user_id AND id = @id;

-- name: LedgerEntryDate :one
SELECT entry_date FROM journal_entries WHERE user_id = @user_id AND id = @id;

-- name: LedgerAccountBalance :one
SELECT balance FROM account_balances WHERE ledger_account_id = @ledger_account_id;
