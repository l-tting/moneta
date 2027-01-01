-- Migration 7: manual investment tracking (D30–D33; ERD §0.2, §15 R4/E14).
--
-- An investment is a financial account of class 'investment' backed by its own
-- asset ledger account, so its ledger balance is its current value and net
-- worth stays a plain sum of the ledger. Contributions and withdrawals are
-- transfers (never income or expense). Valuation updates post a 'valuation'
-- transaction against the user's system 'valuation_gain_loss' account and are
-- also kept, append-only, in investment_valuations.

-- ---------------------------------------------------------------- account class
ALTER TABLE financial_accounts ADD COLUMN account_class text NOT NULL DEFAULT 'liquid';
ALTER TABLE financial_accounts DROP CONSTRAINT financial_accounts_kind_check;
ALTER TABLE financial_accounts ADD CONSTRAINT financial_accounts_kind_check CHECK (
    (account_class = 'liquid' AND kind IN ('mpesa', 'bank', 'cash'))
    OR (account_class = 'investment'
        AND kind IN ('mmf', 'treasury_bill', 'treasury_bond', 'stock', 'etf', 'other_investment')));
ALTER TABLE financial_accounts ADD CONSTRAINT financial_accounts_user_id_id_class_key
    UNIQUE (user_id, id, account_class);

CREATE INDEX financial_accounts_user_class_idx ON financial_accounts (user_id, account_class);

CREATE OR REPLACE FUNCTION financial_accounts_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.user_id <> OLD.user_id OR NEW.kind <> OLD.kind OR NEW.currency <> OLD.currency
       OR NEW.ledger_account_id <> OLD.ledger_account_id OR NEW.account_class <> OLD.account_class THEN
        RAISE EXCEPTION 'financial account user, kind, class, currency and ledger account are immutable'
            USING ERRCODE = 'MN002';
    END IF;
    RETURN NEW;
END;
$$;

-- ---------------------------------------------------------------- gains account
-- One system income-type account per user receives valuation changes. It is
-- excluded from operating income (dashboard) by its system role.
ALTER TABLE ledger_accounts DROP CONSTRAINT ledger_accounts_system_role_check;
ALTER TABLE ledger_accounts ADD CONSTRAINT ledger_accounts_system_role_check
    CHECK (system_role IN ('opening_balance_equity', 'valuation_gain_loss'));

INSERT INTO ledger_accounts (user_id, name, type, system_role)
SELECT id, 'Investment gains and losses', 'income', 'valuation_gain_loss' FROM users;

-- ---------------------------------------------------------------- valuation type
ALTER TYPE transaction_type ADD VALUE 'valuation';

CREATE OR REPLACE FUNCTION transaction_check_consistency(p_tx uuid) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    t  transactions;
    ce journal_entries;
    n_acct int; n_distinct_acct int; n_inc int; n_exp int; n_exp_nonpos int;
    n_sys int; n_sys_ob int; n_sys_val int; n_inv int; inc_sum bigint; legs_ok boolean;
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
           count(*) FILTER (WHERE la.system_role = 'valuation_gain_loss'),
           count(*) FILTER (WHERE fa.account_class = 'investment'),
           coalesce(sum(tl.amount) FILTER (WHERE c.kind = 'income'), 0)
      INTO n_acct, n_distinct_acct, n_inc, n_exp, n_exp_nonpos, n_sys, n_sys_ob, n_sys_val, n_inv, inc_sum
      FROM transaction_lines tl
      LEFT JOIN categories c ON c.id = tl.category_id
      LEFT JOIN ledger_accounts la ON la.id = tl.ledger_account_id
      LEFT JOIN financial_accounts fa ON fa.id = tl.financial_account_id
     WHERE tl.transaction_id = t.id;

    legs_ok := CASE t.type
        -- Income and expenses touch everyday (liquid) accounts only (D31).
        WHEN 'income' THEN n_acct >= 1 AND n_inc >= 1 AND inc_sum > 0 AND n_exp_nonpos = 0 AND n_sys = 0 AND n_inv = 0
        WHEN 'expense' THEN n_acct >= 1 AND n_exp >= 1 AND n_inc = 0 AND n_sys = 0 AND n_inv = 0
        -- Contributions and withdrawals are transfers (asset ↔ asset).
        WHEN 'transfer' THEN n_distinct_acct >= 2 AND n_inc = 0 AND n_exp_nonpos = 0 AND n_sys = 0
        WHEN 'opening_balance' THEN n_acct = 1 AND n_sys = 1 AND n_sys_ob = 1 AND n_inc = 0 AND n_exp = 0
        -- A valuation moves one investment against valuation gains/losses (D32).
        WHEN 'valuation' THEN n_acct = 1 AND n_inv = 1 AND n_sys = 1 AND n_sys_val = 1
                              AND n_inc = 0 AND n_exp = 0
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

-- ---------------------------------------------------------------- valuation history
-- Append-only record of every manual valuation. `change` is posted as a
-- 'valuation' transaction; a zero change records the value without posting.
CREATE TABLE investment_valuations (
    id                   uuid        PRIMARY KEY DEFAULT uuidv7(),
    user_id              uuid        NOT NULL,
    financial_account_id uuid        NOT NULL,
    account_class        text        NOT NULL DEFAULT 'investment'
                                     CONSTRAINT investment_valuations_class_check CHECK (account_class = 'investment'),
    valuation_date       date        NOT NULL,
    value                bigint      NOT NULL
                                     CONSTRAINT investment_valuations_value_check CHECK (value BETWEEN 0 AND 1000000000000000),
    previous_value       bigint      NOT NULL,
    change               bigint      NOT NULL,
    transaction_id       uuid        CONSTRAINT investment_valuations_transaction_id_key UNIQUE,
    notes                text        CONSTRAINT investment_valuations_notes_check CHECK (length(notes) <= 5000),
    request_id           text,
    created_at           timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT investment_valuations_change_check CHECK (change = value - previous_value),
    CONSTRAINT investment_valuations_posting_check CHECK ((change = 0) = (transaction_id IS NULL)),
    -- Same user, and the account must be an investment.
    CONSTRAINT investment_valuations_account_fkey FOREIGN KEY (user_id, financial_account_id, account_class)
        REFERENCES financial_accounts (user_id, id, account_class),
    CONSTRAINT investment_valuations_transaction_fkey FOREIGN KEY (user_id, transaction_id)
        REFERENCES transactions (user_id, id)
);

CREATE INDEX investment_valuations_account_idx
    ON investment_valuations (financial_account_id, valuation_date DESC, id DESC);

CREATE TRIGGER investment_valuations_no_update BEFORE UPDATE OR DELETE ON investment_valuations
    FOR EACH ROW EXECUTE FUNCTION reject_change();
