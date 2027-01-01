-- MVP migration 4: the double-entry journal (ERD §0, §7.2–§7.4).
-- Amounts are signed and debit-positive; an entry balances when Σ amount = 0
-- per currency. Posted entries and their lines are immutable (A9, FI-12).

CREATE TYPE journal_entry_kind AS ENUM ('standard', 'reversal');
CREATE TYPE journal_entry_status AS ENUM ('draft', 'posted');

CREATE TABLE journal_entries (
    id                uuid                 PRIMARY KEY DEFAULT uuidv7(),
    user_id           uuid                 NOT NULL REFERENCES users (id),
    entry_no          bigint               GENERATED ALWAYS AS IDENTITY
                                           CONSTRAINT journal_entries_entry_no_key UNIQUE,
    kind              journal_entry_kind   NOT NULL DEFAULT 'standard',
    status            journal_entry_status NOT NULL DEFAULT 'draft',
    entry_date        date                 NOT NULL,
    description       text                 NOT NULL DEFAULT ''
                                           CONSTRAINT journal_entries_description_check CHECK (length(description) <= 500),
    -- FK to transactions is added by the transactions migration (circular).
    transaction_id    uuid,
    reverses_entry_id uuid                 CONSTRAINT journal_entries_reverses_entry_id_key UNIQUE,
    actor             text                 NOT NULL
                                           CONSTRAINT journal_entries_actor_check
                                           CHECK (actor IN ('user', 'system', 'import', 'recurring', 'sync')),
    request_id        text,
    created_at        timestamptz          NOT NULL DEFAULT now(),
    posted_at         timestamptz,
    CONSTRAINT journal_entries_posted_check CHECK ((status = 'posted') = (posted_at IS NOT NULL)),
    CONSTRAINT journal_entries_reversal_check CHECK ((kind = 'reversal') = (reverses_entry_id IS NOT NULL)),
    CONSTRAINT journal_entries_user_id_id_key UNIQUE (user_id, id),
    CONSTRAINT journal_entries_reverses_fkey FOREIGN KEY (user_id, reverses_entry_id)
        REFERENCES journal_entries (user_id, id)
);

CREATE INDEX journal_entries_user_date_idx ON journal_entries (user_id, entry_date, entry_no);
CREATE INDEX journal_entries_transaction_idx ON journal_entries (transaction_id);

CREATE TABLE journal_lines (
    id                uuid        PRIMARY KEY DEFAULT uuidv7(),
    user_id           uuid        NOT NULL,
    journal_entry_id  uuid        NOT NULL,
    line_no           smallint    NOT NULL CONSTRAINT journal_lines_line_no_check CHECK (line_no >= 1),
    ledger_account_id uuid        NOT NULL,
    -- Snapshot of the classification at posting time (category reports).
    category_id       uuid,
    amount            bigint      NOT NULL,
    currency          char(3)     NOT NULL REFERENCES currencies (code),
    memo              text        CONSTRAINT journal_lines_memo_check CHECK (length(memo) <= 500),
    created_at        timestamptz NOT NULL DEFAULT now(),
    -- C10: integer literal bounds, never 1e15 (a numeric).
    CONSTRAINT journal_lines_bounds_check CHECK (amount BETWEEN -1000000000000000 AND 1000000000000000),
    CONSTRAINT journal_lines_nonzero_check CHECK (amount <> 0),
    CONSTRAINT journal_lines_entry_line_key UNIQUE (journal_entry_id, line_no),
    CONSTRAINT journal_lines_entry_fkey FOREIGN KEY (user_id, journal_entry_id)
        REFERENCES journal_entries (user_id, id) ON DELETE CASCADE,
    CONSTRAINT journal_lines_ledger_account_fkey FOREIGN KEY (user_id, ledger_account_id)
        REFERENCES ledger_accounts (user_id, id),
    CONSTRAINT journal_lines_category_fkey FOREIGN KEY (user_id, category_id)
        REFERENCES categories (user_id, id)
);

CREATE INDEX journal_lines_account_idx ON journal_lines (ledger_account_id, journal_entry_id);
CREATE INDEX journal_lines_category_idx ON journal_lines (category_id) WHERE category_id IS NOT NULL;

-- ---------------------------------------------------------------- entry triggers

CREATE FUNCTION journal_entries_before_insert() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.status <> 'draft' OR NEW.posted_at IS NOT NULL THEN
        RAISE EXCEPTION 'journal entries must be inserted as drafts' USING ERRCODE = 'MN002';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER journal_entries_before_insert BEFORE INSERT ON journal_entries
    FOR EACH ROW EXECUTE FUNCTION journal_entries_before_insert();

-- §7.4: a reversal mirrors a posted standard entry of the same transaction.
CREATE FUNCTION journal_check_reversal(rev journal_entries) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
    orig journal_entries;
BEGIN
    SELECT * INTO orig FROM journal_entries WHERE id = rev.reverses_entry_id;
    IF orig.status IS DISTINCT FROM 'posted' THEN
        RAISE EXCEPTION 'reversed entry % is not posted', rev.reverses_entry_id USING ERRCODE = 'MN004';
    END IF;
    IF orig.kind <> 'standard' THEN
        RAISE EXCEPTION 'a reversal cannot be reversed' USING ERRCODE = 'MN004';
    END IF;
    IF orig.transaction_id IS DISTINCT FROM rev.transaction_id THEN
        RAISE EXCEPTION 'a reversal must belong to the same transaction as the original' USING ERRCODE = 'MN004';
    END IF;
    IF rev.entry_date < orig.entry_date THEN
        RAISE EXCEPTION 'a reversal cannot be dated before the original' USING ERRCODE = 'MN004';
    END IF;
    IF EXISTS (
        SELECT 1
          FROM (SELECT * FROM journal_lines WHERE journal_entry_id = orig.id) o
          FULL JOIN (SELECT * FROM journal_lines WHERE journal_entry_id = rev.id) r
            ON r.line_no = o.line_no
         WHERE o.id IS NULL OR r.id IS NULL
            OR r.ledger_account_id <> o.ledger_account_id
            OR r.category_id IS DISTINCT FROM o.category_id
            OR r.currency <> o.currency
            OR r.amount <> -o.amount
    ) THEN
        RAISE EXCEPTION 'reversal lines must mirror the original entry exactly' USING ERRCODE = 'MN004';
    END IF;
END;
$$;

CREATE FUNCTION journal_entries_before_update() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    n_lines int;
BEGIN
    IF OLD.status = 'posted' THEN
        RAISE EXCEPTION 'journal entry % is posted and immutable', OLD.id USING ERRCODE = 'MN002';
    END IF;
    IF NEW.id <> OLD.id OR NEW.user_id <> OLD.user_id OR NEW.kind <> OLD.kind
       OR NEW.entry_no <> OLD.entry_no OR NEW.actor <> OLD.actor
       OR NEW.transaction_id IS DISTINCT FROM OLD.transaction_id
       OR NEW.reverses_entry_id IS DISTINCT FROM OLD.reverses_entry_id THEN
        RAISE EXCEPTION 'only status, entry_date and description of a draft may change' USING ERRCODE = 'MN002';
    END IF;
    IF NEW.status = 'posted' THEN
        SELECT count(*) INTO n_lines FROM journal_lines WHERE journal_entry_id = NEW.id;
        IF n_lines < 2 THEN
            RAISE EXCEPTION 'journal entry % needs at least two lines', NEW.id USING ERRCODE = 'MN001';
        END IF;
        -- FI-2: every currency nets to zero (single-currency MVP: Σ amount = 0).
        IF EXISTS (SELECT 1 FROM journal_lines WHERE journal_entry_id = NEW.id
                    GROUP BY currency HAVING sum(amount) <> 0) THEN
            RAISE EXCEPTION 'journal entry % does not balance', NEW.id USING ERRCODE = 'MN001';
        END IF;
        IF NEW.kind = 'reversal' THEN
            PERFORM journal_check_reversal(NEW);
        END IF;
        NEW.posted_at := now();
    ELSE
        NEW.posted_at := NULL;
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER journal_entries_before_update BEFORE UPDATE ON journal_entries
    FOR EACH ROW EXECUTE FUNCTION journal_entries_before_update();

CREATE FUNCTION journal_entries_before_delete() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF OLD.status = 'posted' THEN
        RAISE EXCEPTION 'journal entry % is posted and cannot be deleted', OLD.id USING ERRCODE = 'MN002';
    END IF;
    RETURN OLD;
END;
$$;
CREATE TRIGGER journal_entries_before_delete BEFORE DELETE ON journal_entries
    FOR EACH ROW EXECUTE FUNCTION journal_entries_before_delete();

-- FI-13: apply the entry to the balance cache in the posting transaction, in
-- ledger_account_id order so concurrent postings can't deadlock.
CREATE FUNCTION journal_entries_apply_balances() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    r record;
BEGIN
    FOR r IN SELECT ledger_account_id, sum(amount)::bigint AS total, count(*) AS n
               FROM journal_lines WHERE journal_entry_id = NEW.id
              GROUP BY ledger_account_id
              ORDER BY ledger_account_id
    LOOP
        UPDATE account_balances
           SET balance              = balance + r.total,
               posted_line_count    = posted_line_count + r.n,
               last_posted_entry_id = NEW.id,
               updated_at           = now()
         WHERE ledger_account_id = r.ledger_account_id;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'missing balance row for %', r.ledger_account_id USING ERRCODE = 'MN008';
        END IF;
    END LOOP;
    RETURN NULL;
END;
$$;
CREATE TRIGGER journal_entries_apply_balances AFTER UPDATE ON journal_entries
    FOR EACH ROW WHEN (OLD.status = 'draft' AND NEW.status = 'posted')
    EXECUTE FUNCTION journal_entries_apply_balances();

-- ---------------------------------------------------------------- line triggers

-- Lines change only while their entry is a draft. FOR SHARE conflicts with
-- the posting UPDATE, so no line can slip in while another session posts.
CREATE FUNCTION journal_lines_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    st journal_entry_status;
BEGIN
    IF TG_OP IN ('UPDATE', 'DELETE') THEN
        SELECT status INTO st FROM journal_entries WHERE id = OLD.journal_entry_id FOR SHARE;
        IF st = 'posted' THEN
            RAISE EXCEPTION 'lines of posted entry % are immutable', OLD.journal_entry_id USING ERRCODE = 'MN002';
        END IF;
    END IF;
    IF TG_OP IN ('INSERT', 'UPDATE') THEN
        SELECT status INTO st FROM journal_entries WHERE id = NEW.journal_entry_id FOR SHARE;
        IF st = 'posted' THEN
            RAISE EXCEPTION 'lines of posted entry % are immutable', NEW.journal_entry_id USING ERRCODE = 'MN002';
        END IF;
        RETURN NEW;
    END IF;
    RETURN OLD;
END;
$$;
CREATE TRIGGER journal_lines_guard BEFORE INSERT OR UPDATE OR DELETE ON journal_lines
    FOR EACH ROW EXECUTE FUNCTION journal_lines_guard();

-- §7.3 line validation (MN003). Locks the account FOR SHARE so it can't be
-- archived concurrently.
CREATE FUNCTION journal_lines_validate() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    acct ledger_accounts;
    cat categories;
    ekind journal_entry_kind;
BEGIN
    SELECT kind INTO ekind FROM journal_entries WHERE id = NEW.journal_entry_id;
    SELECT * INTO acct FROM ledger_accounts WHERE id = NEW.ledger_account_id FOR SHARE;
    IF acct.currency IS NOT NULL AND acct.currency <> NEW.currency THEN
        RAISE EXCEPTION 'line currency % does not match account currency %', NEW.currency, acct.currency
            USING ERRCODE = 'MN003';
    END IF;
    -- C3: reversals may hit archived P&L/equity accounts; archived balance-sheet
    -- accounts accept nothing.
    IF acct.status <> 'active'
       AND NOT (ekind = 'reversal' AND acct.type IN ('income', 'expense', 'equity')) THEN
        RAISE EXCEPTION 'ledger account % is archived', acct.id USING ERRCODE = 'MN003';
    END IF;
    IF NEW.category_id IS NOT NULL THEN
        SELECT * INTO cat FROM categories WHERE id = NEW.category_id;
        IF cat.kind <> acct.type THEN
            RAISE EXCEPTION 'category kind % does not match account type %', cat.kind, acct.type
                USING ERRCODE = 'MN003';
        END IF;
        IF cat.status <> 'active' AND ekind <> 'reversal' THEN
            RAISE EXCEPTION 'category % is archived', cat.id USING ERRCODE = 'MN003';
        END IF;
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER journal_lines_validate BEFORE INSERT OR UPDATE ON journal_lines
    FOR EACH ROW EXECUTE FUNCTION journal_lines_validate();
