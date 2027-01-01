-- MVP migration 5: user-facing transactions and their legs, linked to the
-- journal (ERD §0, §5.10–§5.11, §7.5). A transaction is the editable record;
-- the journal is the immutable accounting record.

CREATE TYPE transaction_type AS ENUM ('income', 'expense', 'transfer', 'opening_balance');
CREATE TYPE transaction_status AS ENUM ('posted', 'reversed');

CREATE TABLE transactions (
    id               uuid               PRIMARY KEY DEFAULT uuidv7(),
    user_id          uuid               NOT NULL REFERENCES users (id),
    type             transaction_type   NOT NULL,
    status           transaction_status NOT NULL DEFAULT 'posted',
    transaction_date date               NOT NULL,
    description      text               NOT NULL DEFAULT ''
                                        CONSTRAINT transactions_description_check CHECK (length(description) <= 500),
    payee            text               CONSTRAINT transactions_payee_check CHECK (length(payee) <= 200),
    notes            text               CONSTRAINT transactions_notes_check CHECK (length(notes) <= 5000),
    source           text               NOT NULL DEFAULT 'manual'
                                        CONSTRAINT transactions_source_check CHECK (source IN ('manual', 'system')),
    current_entry_id uuid               NOT NULL CONSTRAINT transactions_current_entry_id_key UNIQUE,
    posted_at        timestamptz        NOT NULL DEFAULT now(),
    reversed_at      timestamptz,
    created_at       timestamptz        NOT NULL DEFAULT now(),
    updated_at       timestamptz        NOT NULL DEFAULT now(),
    version          bigint             NOT NULL DEFAULT 1,
    CONSTRAINT transactions_reversed_check CHECK ((status = 'reversed') = (reversed_at IS NOT NULL)),
    -- C19 backstop: posted items are not in the future (UTC date + 1 covers
    -- every time zone; the service enforces the user's local today).
    CONSTRAINT transactions_future_date_check CHECK (status <> 'posted' OR transaction_date <= current_date + 1),
    CONSTRAINT transactions_user_id_id_key UNIQUE (user_id, id),
    CONSTRAINT transactions_current_entry_fkey FOREIGN KEY (user_id, current_entry_id)
        REFERENCES journal_entries (user_id, id)
);

CREATE INDEX transactions_history_idx ON transactions (user_id, transaction_date DESC, id DESC);

ALTER TABLE journal_entries
    ADD CONSTRAINT journal_entries_transaction_fkey FOREIGN KEY (user_id, transaction_id)
        REFERENCES transactions (user_id, id) DEFERRABLE INITIALLY DEFERRED;

CREATE TABLE transaction_lines (
    id                   uuid        PRIMARY KEY DEFAULT uuidv7(),
    user_id              uuid        NOT NULL,
    transaction_id       uuid        NOT NULL,
    line_no              smallint    NOT NULL CONSTRAINT transaction_lines_line_no_check CHECK (line_no >= 1),
    financial_account_id uuid,
    category_id          uuid,
    ledger_account_id    uuid,
    amount               bigint      NOT NULL,
    currency             char(3)     NOT NULL REFERENCES currencies (code),
    created_at           timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT transaction_lines_target_check
        CHECK (num_nonnulls(financial_account_id, category_id, ledger_account_id) = 1),
    CONSTRAINT transaction_lines_bounds_check CHECK (amount BETWEEN -1000000000000000 AND 1000000000000000),
    CONSTRAINT transaction_lines_nonzero_check CHECK (amount <> 0),
    CONSTRAINT transaction_lines_tx_line_key UNIQUE (transaction_id, line_no),
    CONSTRAINT transaction_lines_transaction_fkey FOREIGN KEY (user_id, transaction_id)
        REFERENCES transactions (user_id, id),
    -- The leg currency must equal the account currency.
    CONSTRAINT transaction_lines_financial_account_fkey FOREIGN KEY (user_id, financial_account_id, currency)
        REFERENCES financial_accounts (user_id, id, currency),
    CONSTRAINT transaction_lines_category_fkey FOREIGN KEY (user_id, category_id)
        REFERENCES categories (user_id, id),
    CONSTRAINT transaction_lines_ledger_account_fkey FOREIGN KEY (user_id, ledger_account_id)
        REFERENCES ledger_accounts (user_id, id)
);

CREATE INDEX transaction_lines_financial_account_idx ON transaction_lines (financial_account_id)
    WHERE financial_account_id IS NOT NULL;
CREATE INDEX transaction_lines_category_idx ON transaction_lines (category_id) WHERE category_id IS NOT NULL;

-- ---------------------------------------------------------------- guards

CREATE FUNCTION transactions_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.user_id <> OLD.user_id OR NEW.type <> OLD.type OR NEW.id <> OLD.id THEN
        RAISE EXCEPTION 'transaction user and type are immutable' USING ERRCODE = 'MN002';  -- C27
    END IF;
    IF OLD.status = 'reversed' THEN
        IF NEW.status <> OLD.status OR NEW.transaction_date <> OLD.transaction_date
           OR NEW.description <> OLD.description OR NEW.payee IS DISTINCT FROM OLD.payee
           OR NEW.current_entry_id <> OLD.current_entry_id OR NEW.reversed_at <> OLD.reversed_at THEN
            RAISE EXCEPTION 'reversed transaction % is frozen', OLD.id USING ERRCODE = 'MN002';
        END IF;
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER transactions_guard BEFORE UPDATE ON transactions
    FOR EACH ROW EXECUTE FUNCTION transactions_guard();
CREATE TRIGGER transactions_set_updated_at BEFORE UPDATE ON transactions
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();
CREATE TRIGGER transactions_bump_version BEFORE UPDATE ON transactions
    FOR EACH ROW EXECUTE FUNCTION bump_version();
CREATE TRIGGER transactions_no_delete BEFORE DELETE ON transactions
    FOR EACH ROW EXECUTE FUNCTION reject_change();

-- Legs of a reversed transaction are frozen.
CREATE FUNCTION transaction_lines_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    tx_id uuid := CASE WHEN TG_OP = 'DELETE' THEN OLD.transaction_id ELSE NEW.transaction_id END;
BEGIN
    IF EXISTS (SELECT 1 FROM transactions WHERE id = tx_id AND status = 'reversed') THEN
        RAISE EXCEPTION 'legs of reversed transaction % are frozen', tx_id USING ERRCODE = 'MN002';
    END IF;
    IF TG_OP = 'DELETE' THEN
        RETURN OLD;
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER transaction_lines_guard BEFORE INSERT OR UPDATE OR DELETE ON transaction_lines
    FOR EACH ROW EXECUTE FUNCTION transaction_lines_guard();

-- ---------------------------------------------------------------- consistency (§7.5)

CREATE FUNCTION transaction_check_consistency(p_tx uuid) RETURNS void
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

CREATE FUNCTION transactions_consistency_trg() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_TABLE_NAME = 'transaction_lines' AND TG_OP = 'DELETE' THEN
        PERFORM transaction_check_consistency(OLD.transaction_id);
    ELSIF TG_TABLE_NAME = 'transactions' THEN
        PERFORM transaction_check_consistency(NEW.id);
    ELSE
        PERFORM transaction_check_consistency(NEW.transaction_id);
    END IF;
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER transactions_consistency AFTER INSERT OR UPDATE ON transactions
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION transactions_consistency_trg();
CREATE CONSTRAINT TRIGGER transaction_lines_consistency AFTER INSERT OR UPDATE OR DELETE ON transaction_lines
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION transactions_consistency_trg();
-- Catches reversing or posting a transaction's entry without updating the transaction.
CREATE CONSTRAINT TRIGGER journal_entries_consistency AFTER UPDATE ON journal_entries
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW
    WHEN (NEW.status = 'posted' AND NEW.transaction_id IS NOT NULL)
    EXECUTE FUNCTION transactions_consistency_trg();
