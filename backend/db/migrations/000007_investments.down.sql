-- Rolls back migration 7 (development use, like every down migration).
--
-- Investment history can't survive without the investment schema, so it is
-- removed in a ledger-consistent way: every transaction that touches an
-- investment (contributions, withdrawals, opening balances, valuations, and
-- their reversals and corrections) is deleted together with all of its
-- journal entries, and the balance cache is recomputed from the remaining
-- posted lines. Everyday accounts end up as if those transactions had never
-- been recorded, and every user's ledger still sums to zero.

ALTER TABLE journal_lines DISABLE TRIGGER USER;
ALTER TABLE journal_entries DISABLE TRIGGER USER;
ALTER TABLE transactions DISABLE TRIGGER USER;
ALTER TABLE transaction_lines DISABLE TRIGGER USER;
ALTER TABLE account_balances DISABLE TRIGGER USER;
ALTER TABLE ledger_accounts DISABLE TRIGGER USER;
ALTER TABLE financial_accounts DISABLE TRIGGER USER;

CREATE TEMP TABLE m7_ledger_accounts ON COMMIT DROP AS
SELECT ledger_account_id AS id FROM financial_accounts WHERE account_class = 'investment'
UNION
SELECT id FROM ledger_accounts WHERE system_role = 'valuation_gain_loss';

CREATE TEMP TABLE m7_transactions ON COMMIT DROP AS
SELECT DISTINCT e.transaction_id AS id
  FROM journal_entries e
  JOIN journal_lines jl ON jl.journal_entry_id = e.id
 WHERE e.transaction_id IS NOT NULL AND jl.ledger_account_id IN (SELECT id FROM m7_ledger_accounts)
UNION
SELECT id FROM transactions WHERE type::text = 'valuation';

DROP TABLE IF EXISTS investment_valuations;

DELETE FROM transaction_lines WHERE transaction_id IN (SELECT id FROM m7_transactions);
DELETE FROM transactions WHERE id IN (SELECT id FROM m7_transactions);
-- One statement, so a reversal and its original go together; lines cascade.
DELETE FROM journal_entries WHERE transaction_id IN (SELECT id FROM m7_transactions);
-- Check the deferred transaction/journal FKs now, so the tables can be altered.
SET CONSTRAINTS ALL IMMEDIATE;

UPDATE account_balances ab
   SET balance = coalesce(x.balance, 0),
       posted_line_count = coalesce(x.n, 0),
       last_posted_entry_id = x.last_entry,
       updated_at = now()
  FROM (SELECT la.id,
               sum(p.amount)::bigint AS balance,
               count(p.line_id) AS n,
               (array_agg(p.entry_id ORDER BY p.entry_no DESC) FILTER (WHERE p.entry_id IS NOT NULL))[1] AS last_entry
          FROM ledger_accounts la
          LEFT JOIN (SELECT jl.ledger_account_id, jl.id AS line_id, jl.amount, e.id AS entry_id, e.entry_no
                       FROM journal_lines jl
                       JOIN journal_entries e ON e.id = jl.journal_entry_id AND e.status = 'posted') p
            ON p.ledger_account_id = la.id
         GROUP BY la.id) x
 WHERE ab.ledger_account_id = x.id;

DELETE FROM account_balances WHERE ledger_account_id IN (SELECT id FROM m7_ledger_accounts);
DELETE FROM financial_accounts WHERE account_class = 'investment';
DELETE FROM ledger_accounts WHERE id IN (SELECT id FROM m7_ledger_accounts);

ALTER TABLE financial_accounts ENABLE TRIGGER USER;
ALTER TABLE ledger_accounts ENABLE TRIGGER USER;
ALTER TABLE account_balances ENABLE TRIGGER USER;
ALTER TABLE transaction_lines ENABLE TRIGGER USER;
ALTER TABLE transactions ENABLE TRIGGER USER;
ALTER TABLE journal_entries ENABLE TRIGGER USER;
ALTER TABLE journal_lines ENABLE TRIGGER USER;

CREATE OR REPLACE FUNCTION transaction_check_consistency(p_tx uuid) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    t  transactions;
    ce journal_entries;
    n_acct int; n_distinct_acct int; n_inc int; n_exp int; n_exp_nonpos int;
    n_sys int; n_sys_ob int; inc_sum bigint; legs_ok boolean;
BEGIN
    SELECT * INTO t FROM transactions WHERE id = p_tx;
    IF NOT FOUND THEN
        RETURN;  -- a dangling journal reference is caught by the deferred FK
    END IF;

    IF t.status = 'reversed' THEN
        IF EXISTS (SELECT 1 FROM journal_entries e
                    WHERE e.transaction_id = t.id AND e.kind = 'standard'
                      AND NOT EXISTS (SELECT 1 FROM journal_entries r
                                       WHERE r.reverses_entry_id = e.id AND r.status = 'posted')) THEN
            RAISE EXCEPTION 'reversed transaction % has an unreversed entry', t.id USING ERRCODE = 'MN005';
        END IF;
        RETURN;
    END IF;

    SELECT * INTO ce FROM journal_entries WHERE id = t.current_entry_id;
    IF ce.status IS DISTINCT FROM 'posted' OR ce.kind <> 'standard'
       OR ce.transaction_id IS DISTINCT FROM t.id OR ce.entry_date <> t.transaction_date THEN
        RAISE EXCEPTION 'transaction % current entry is not a posted standard entry of it dated %',
            t.id, t.transaction_date USING ERRCODE = 'MN005';
    END IF;
    IF EXISTS (SELECT 1 FROM journal_entries WHERE reverses_entry_id = ce.id) THEN
        RAISE EXCEPTION 'transaction % current entry is reversed', t.id USING ERRCODE = 'MN005';
    END IF;
    IF EXISTS (SELECT 1 FROM journal_entries e
                WHERE e.transaction_id = t.id AND e.kind = 'standard' AND e.id <> ce.id
                  AND NOT EXISTS (SELECT 1 FROM journal_entries r
                                   WHERE r.reverses_entry_id = e.id AND r.status = 'posted')) THEN
        RAISE EXCEPTION 'transaction % has a superseded entry that is not reversed', t.id USING ERRCODE = 'MN005';
    END IF;

    -- Legs ↔ current entry lines, one-for-one by line_no (C12).
    IF EXISTS (
        SELECT 1
          FROM (SELECT tl.line_no, tl.financial_account_id, tl.category_id, tl.ledger_account_id,
                       tl.currency, fa.ledger_account_id AS fa_ledger,
                       CASE WHEN c.kind = 'income' THEN -tl.amount ELSE tl.amount END AS jamount
                  FROM transaction_lines tl
                  LEFT JOIN financial_accounts fa ON fa.id = tl.financial_account_id
                  LEFT JOIN categories c ON c.id = tl.category_id
                 WHERE tl.transaction_id = t.id) x
          FULL JOIN (SELECT * FROM journal_lines WHERE journal_entry_id = ce.id) j
            ON j.line_no = x.line_no
         WHERE x.line_no IS NULL OR j.line_no IS NULL
            OR j.amount <> x.jamount OR j.currency <> x.currency
            OR (x.financial_account_id IS NOT NULL
                AND (j.ledger_account_id <> x.fa_ledger OR j.category_id IS NOT NULL))
            OR (x.category_id IS NOT NULL AND j.category_id IS DISTINCT FROM x.category_id)
            OR (x.ledger_account_id IS NOT NULL
                AND (j.ledger_account_id <> x.ledger_account_id OR j.category_id IS NOT NULL))
    ) THEN
        RAISE EXCEPTION 'transaction % legs do not match its journal entry', t.id USING ERRCODE = 'MN005';
    END IF;

    -- Leg rules per type (ERD §5.10.1; C11).
    SELECT count(*) FILTER (WHERE tl.financial_account_id IS NOT NULL),
           count(DISTINCT tl.financial_account_id),
           count(*) FILTER (WHERE c.kind = 'income'),
           count(*) FILTER (WHERE c.kind = 'expense'),
           count(*) FILTER (WHERE c.kind = 'expense' AND tl.amount <= 0),
           count(*) FILTER (WHERE tl.ledger_account_id IS NOT NULL),
           count(*) FILTER (WHERE la.system_role = 'opening_balance_equity'),
           coalesce(sum(tl.amount) FILTER (WHERE c.kind = 'income'), 0)
      INTO n_acct, n_distinct_acct, n_inc, n_exp, n_exp_nonpos, n_sys, n_sys_ob, inc_sum
      FROM transaction_lines tl
      LEFT JOIN categories c ON c.id = tl.category_id
      LEFT JOIN ledger_accounts la ON la.id = tl.ledger_account_id
     WHERE tl.transaction_id = t.id;

    legs_ok := CASE t.type
        WHEN 'income' THEN n_acct >= 1 AND n_inc >= 1 AND inc_sum > 0 AND n_exp_nonpos = 0 AND n_sys = 0
        WHEN 'expense' THEN n_acct >= 1 AND n_exp >= 1 AND n_inc = 0 AND n_sys = 0
        WHEN 'transfer' THEN n_distinct_acct >= 2 AND n_inc = 0 AND n_exp_nonpos = 0 AND n_sys = 0
        WHEN 'opening_balance' THEN n_acct = 1 AND n_sys = 1 AND n_sys_ob = 1 AND n_inc = 0 AND n_exp = 0
    END;
    IF NOT coalesce(legs_ok, false) THEN
        RAISE EXCEPTION 'transaction % violates the leg rules for type %', t.id, t.type USING ERRCODE = 'MN005';
    END IF;

    -- C24: at most one non-reversed opening balance per account.
    IF t.type = 'opening_balance' AND EXISTS (
        SELECT 1
          FROM transaction_lines mine
          JOIN transaction_lines other ON other.financial_account_id = mine.financial_account_id
          JOIN transactions ot ON ot.id = other.transaction_id
         WHERE mine.transaction_id = t.id AND ot.id <> t.id
           AND ot.type = 'opening_balance' AND ot.status = 'posted'
    ) THEN
        RAISE EXCEPTION 'account already has an opening balance' USING ERRCODE = 'MN005';
    END IF;
END;
$$;

-- Remove 'valuation' from transaction_type (Postgres can't drop enum values).
ALTER TYPE transaction_type RENAME TO transaction_type_v7;
CREATE TYPE transaction_type AS ENUM ('income', 'expense', 'transfer', 'opening_balance');
ALTER TABLE transactions ALTER COLUMN type TYPE transaction_type USING type::text::transaction_type;
DROP TYPE transaction_type_v7;

ALTER TABLE ledger_accounts DROP CONSTRAINT ledger_accounts_system_role_check;
ALTER TABLE ledger_accounts ADD CONSTRAINT ledger_accounts_system_role_check
    CHECK (system_role IN ('opening_balance_equity'));

CREATE OR REPLACE FUNCTION financial_accounts_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.user_id <> OLD.user_id OR NEW.kind <> OLD.kind OR NEW.currency <> OLD.currency
       OR NEW.ledger_account_id <> OLD.ledger_account_id THEN
        RAISE EXCEPTION 'financial account user, kind, currency and ledger account are immutable'
            USING ERRCODE = 'MN002';
    END IF;
    RETURN NEW;
END;
$$;
DROP INDEX IF EXISTS financial_accounts_user_class_idx;
ALTER TABLE financial_accounts DROP CONSTRAINT financial_accounts_user_id_id_class_key;
ALTER TABLE financial_accounts DROP CONSTRAINT financial_accounts_kind_check;
ALTER TABLE financial_accounts ADD CONSTRAINT financial_accounts_kind_check
    CHECK (kind IN ('mpesa', 'bank', 'cash'));
ALTER TABLE financial_accounts DROP COLUMN account_class;
