-- Migration 8: recurring expenses and their monthly payment records (D34–D37).
--
-- A recurring expense is a definition only: creating, editing or generating
-- payment records never touches the ledger. Each billing period gets one
-- recurring_payments row (unique per expense and period), holding a snapshot
-- of the name, amount, category and due date at generation time, so editing
-- the definition never rewrites history. Marking a payment as paid posts an
-- ordinary expense transaction through the ledger and links it here; that is
-- the only ledger effect. "Overdue" is derived (pending and due date before
-- the user's today), never stored.

CREATE TABLE recurring_expenses (
    id            uuid          PRIMARY KEY DEFAULT uuidv7(),
    user_id       uuid          NOT NULL REFERENCES users (id),
    name          text          NOT NULL CONSTRAINT recurring_expenses_name_check CHECK (length(name) BETWEEN 1 AND 100),
    amount        bigint        NOT NULL CONSTRAINT recurring_expenses_amount_check CHECK (amount BETWEEN 1 AND 1000000000000000),
    currency      char(3)       NOT NULL REFERENCES currencies (code),
    category_kind account_type  NOT NULL DEFAULT 'expense'
                                CONSTRAINT recurring_expenses_category_kind_check CHECK (category_kind = 'expense'),
    category_id   uuid          NOT NULL,
    -- Only monthly today; weekly/quarterly/yearly add values here plus their
    -- own anchor columns (e.g. due_weekday, due_month) later.
    frequency     text          NOT NULL DEFAULT 'monthly'
                                CONSTRAINT recurring_expenses_frequency_check CHECK (frequency IN ('monthly')),
    due_day       smallint      NOT NULL CONSTRAINT recurring_expenses_due_day_check CHECK (due_day BETWEEN 1 AND 31),
    -- First day of the first billing period.
    start_month   date          NOT NULL CONSTRAINT recurring_expenses_start_month_check CHECK (extract(day FROM start_month) = 1),
    -- Periods before this are never generated (moved forward on resume).
    generate_from date          NOT NULL CONSTRAINT recurring_expenses_generate_from_check CHECK (extract(day FROM generate_from) = 1),
    status        text          NOT NULL DEFAULT 'active'
                                CONSTRAINT recurring_expenses_status_check CHECK (status IN ('active', 'paused')),
    paused_at     timestamptz,
    notes         text          CONSTRAINT recurring_expenses_notes_check CHECK (length(notes) <= 5000),
    created_at    timestamptz   NOT NULL DEFAULT now(),
    updated_at    timestamptz   NOT NULL DEFAULT now(),
    version       bigint        NOT NULL DEFAULT 1,
    CONSTRAINT recurring_expenses_paused_check CHECK ((status = 'paused') = (paused_at IS NOT NULL)),
    CONSTRAINT recurring_expenses_user_id_id_key UNIQUE (user_id, id),
    CONSTRAINT recurring_expenses_category_fkey FOREIGN KEY (user_id, category_id, category_kind)
        REFERENCES categories (user_id, id, kind)
);

CREATE INDEX recurring_expenses_user_idx ON recurring_expenses (user_id, status);

CREATE FUNCTION recurring_expenses_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.user_id <> OLD.user_id OR NEW.frequency <> OLD.frequency OR NEW.currency <> OLD.currency
       OR NEW.start_month <> OLD.start_month THEN
        RAISE EXCEPTION 'recurring expense user, frequency, currency and start are immutable' USING ERRCODE = 'MN002';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER recurring_expenses_guard BEFORE UPDATE ON recurring_expenses
    FOR EACH ROW EXECUTE FUNCTION recurring_expenses_guard();
CREATE TRIGGER recurring_expenses_set_updated_at BEFORE UPDATE ON recurring_expenses
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();
CREATE TRIGGER recurring_expenses_bump_version BEFORE UPDATE ON recurring_expenses
    FOR EACH ROW EXECUTE FUNCTION bump_version();
CREATE TRIGGER recurring_expenses_no_delete BEFORE DELETE ON recurring_expenses
    FOR EACH ROW EXECUTE FUNCTION reject_change();

CREATE TABLE recurring_payments (
    id                   uuid        PRIMARY KEY DEFAULT uuidv7(),
    user_id              uuid        NOT NULL,
    recurring_expense_id uuid        NOT NULL,
    -- First day of the billing period (the month, for monthly).
    period_start         date        NOT NULL,
    due_date             date        NOT NULL,
    -- Snapshot of the definition when generated (refreshed only for
    -- unpaid current/future periods when the definition is edited).
    name                 text        NOT NULL CONSTRAINT recurring_payments_name_check CHECK (length(name) BETWEEN 1 AND 100),
    expected_amount      bigint      NOT NULL CONSTRAINT recurring_payments_expected_check CHECK (expected_amount BETWEEN 1 AND 1000000000000000),
    currency             char(3)     NOT NULL REFERENCES currencies (code),
    category_id          uuid        NOT NULL,
    -- pending: not confirmed; paid: confirmed with a transaction; skipped:
    -- the expense was paused before this period. Overdue is derived.
    status               text        NOT NULL DEFAULT 'pending'
                                     CONSTRAINT recurring_payments_status_check CHECK (status IN ('pending', 'paid', 'skipped')),
    -- Recorded when paid (what the user confirmed).
    paid_amount          bigint      CONSTRAINT recurring_payments_paid_amount_check CHECK (paid_amount BETWEEN 1 AND 1000000000000000),
    payment_date         date,
    financial_account_id uuid,
    transaction_id       uuid        CONSTRAINT recurring_payments_transaction_id_key UNIQUE,
    paid_recorded_at     timestamptz,
    created_at           timestamptz NOT NULL DEFAULT now(),
    updated_at           timestamptz NOT NULL DEFAULT now(),
    version              bigint      NOT NULL DEFAULT 1,
    CONSTRAINT recurring_payments_period_key UNIQUE (recurring_expense_id, period_start),
    CONSTRAINT recurring_payments_period_check CHECK (extract(day FROM period_start) = 1),
    CONSTRAINT recurring_payments_paid_check CHECK (
        (status = 'paid') = (transaction_id IS NOT NULL)
        AND (status = 'paid') = (paid_amount IS NOT NULL)
        AND (status = 'paid') = (payment_date IS NOT NULL)
        AND (status = 'paid') = (financial_account_id IS NOT NULL)
        AND (status = 'paid') = (paid_recorded_at IS NOT NULL)),
    CONSTRAINT recurring_payments_user_id_id_key UNIQUE (user_id, id),
    CONSTRAINT recurring_payments_expense_fkey FOREIGN KEY (user_id, recurring_expense_id)
        REFERENCES recurring_expenses (user_id, id),
    CONSTRAINT recurring_payments_category_fkey FOREIGN KEY (user_id, category_id)
        REFERENCES categories (user_id, id),
    CONSTRAINT recurring_payments_account_fkey FOREIGN KEY (user_id, financial_account_id)
        REFERENCES financial_accounts (user_id, id),
    CONSTRAINT recurring_payments_transaction_fkey FOREIGN KEY (user_id, transaction_id)
        REFERENCES transactions (user_id, id)
);

CREATE INDEX recurring_payments_user_period_idx ON recurring_payments (user_id, period_start, due_date);

-- Identity is immutable; a payment linked to a posted transaction can't be
-- changed (re-linking is allowed only after that transaction was reversed);
-- a linked transaction must be an expense of the same user.
CREATE FUNCTION recurring_payments_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    old_tx_status transaction_status;
    new_tx_type transaction_type;
BEGIN
    IF TG_OP = 'UPDATE' THEN
        IF NEW.user_id <> OLD.user_id OR NEW.recurring_expense_id <> OLD.recurring_expense_id
           OR NEW.period_start <> OLD.period_start THEN
            RAISE EXCEPTION 'recurring payment identity is immutable' USING ERRCODE = 'MN002';
        END IF;
        IF OLD.status = 'paid' THEN
            SELECT status INTO old_tx_status FROM transactions WHERE id = OLD.transaction_id;
            IF old_tx_status = 'posted' THEN
                RAISE EXCEPTION 'recurring payment % is paid and can''t be changed', OLD.id USING ERRCODE = 'MN002';
            END IF;
        END IF;
    END IF;
    IF NEW.transaction_id IS NOT NULL AND NEW.transaction_id IS DISTINCT FROM (CASE WHEN TG_OP = 'UPDATE' THEN OLD.transaction_id END) THEN
        SELECT type INTO new_tx_type FROM transactions WHERE id = NEW.transaction_id AND user_id = NEW.user_id;
        IF new_tx_type IS DISTINCT FROM 'expense' THEN
            RAISE EXCEPTION 'a recurring payment must link an expense transaction' USING ERRCODE = 'MN003';
        END IF;
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER recurring_payments_guard BEFORE INSERT OR UPDATE ON recurring_payments
    FOR EACH ROW EXECUTE FUNCTION recurring_payments_guard();
CREATE TRIGGER recurring_payments_set_updated_at BEFORE UPDATE ON recurring_payments
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();
CREATE TRIGGER recurring_payments_bump_version BEFORE UPDATE ON recurring_payments
    FOR EACH ROW EXECUTE FUNCTION bump_version();
CREATE TRIGGER recurring_payments_no_delete BEFORE DELETE ON recurring_payments
    FOR EACH ROW EXECUTE FUNCTION reject_change();
