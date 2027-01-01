-- MVP migration 3: chart of accounts, balance cache, financial accounts and
-- categories (ERD §0; D21–D23). Single currency KES (D22); flat chart (D23).

CREATE TYPE account_type AS ENUM ('asset', 'liability', 'equity', 'income', 'expense');
CREATE TYPE record_status AS ENUM ('active', 'archived');

CREATE TABLE currencies (
    code        char(3)     PRIMARY KEY CONSTRAINT currencies_code_check CHECK (code ~ '^[A-Z]{3}$'),
    name        text        NOT NULL CONSTRAINT currencies_name_check CHECK (length(name) BETWEEN 1 AND 60),
    minor_units smallint    NOT NULL CONSTRAINT currencies_minor_units_check CHECK (minor_units BETWEEN 0 AND 4),
    is_active   boolean     NOT NULL DEFAULT true,
    created_at  timestamptz NOT NULL DEFAULT now()
);

INSERT INTO currencies (code, name, minor_units) VALUES ('KES', 'Kenyan shilling', 2);

-- Changing minor_units would reinterpret every stored amount.
CREATE FUNCTION currencies_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.code <> OLD.code OR NEW.minor_units <> OLD.minor_units THEN
        RAISE EXCEPTION 'currency code and minor_units are immutable' USING ERRCODE = 'MN002';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER currencies_guard BEFORE UPDATE ON currencies
    FOR EACH ROW EXECUTE FUNCTION currencies_guard();
CREATE TRIGGER currencies_no_delete BEFORE DELETE ON currencies
    FOR EACH ROW EXECUTE FUNCTION reject_change();

-- ---------------------------------------------------------------- ledger_accounts
CREATE TABLE ledger_accounts (
    id          uuid          PRIMARY KEY DEFAULT uuidv7(),
    user_id     uuid          NOT NULL REFERENCES users (id),
    name        text          NOT NULL CONSTRAINT ledger_accounts_name_check CHECK (length(name) BETWEEN 1 AND 100),
    type        account_type  NOT NULL,
    currency    char(3)       REFERENCES currencies (code),
    system_role text          CONSTRAINT ledger_accounts_system_role_check
                              CHECK (system_role IN ('opening_balance_equity')),
    status      record_status NOT NULL DEFAULT 'active',
    created_at  timestamptz   NOT NULL DEFAULT now(),
    updated_at  timestamptz   NOT NULL DEFAULT now(),
    version     bigint        NOT NULL DEFAULT 1,
    -- Balance-sheet accounts hold one currency; P&L and equity accept any.
    CONSTRAINT ledger_accounts_currency_check CHECK ((type IN ('asset', 'liability')) = (currency IS NOT NULL)),
    CONSTRAINT ledger_accounts_user_id_id_key UNIQUE (user_id, id),
    CONSTRAINT ledger_accounts_user_id_id_type_key UNIQUE (user_id, id, type),
    CONSTRAINT ledger_accounts_user_id_id_type_currency_key UNIQUE (user_id, id, type, currency)
);

CREATE UNIQUE INDEX ledger_accounts_user_system_role_key ON ledger_accounts (user_id, system_role)
    WHERE system_role IS NOT NULL;

CREATE TRIGGER ledger_accounts_set_updated_at BEFORE UPDATE ON ledger_accounts
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();
CREATE TRIGGER ledger_accounts_bump_version BEFORE UPDATE ON ledger_accounts
    FOR EACH ROW EXECUTE FUNCTION bump_version();
CREATE TRIGGER ledger_accounts_no_delete BEFORE DELETE ON ledger_accounts
    FOR EACH ROW EXECUTE FUNCTION reject_change();

-- ---------------------------------------------------------------- account_balances
-- Cache of Σ posted journal_lines.amount per ledger account (FI-13). Written
-- only by triggers: the posting trigger and the ledger_accounts insert trigger.
CREATE TABLE account_balances (
    ledger_account_id    uuid        PRIMARY KEY,
    user_id              uuid        NOT NULL,
    balance              bigint      NOT NULL DEFAULT 0,
    posted_line_count    bigint      NOT NULL DEFAULT 0,
    last_posted_entry_id uuid,
    updated_at           timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT account_balances_ledger_account_fkey FOREIGN KEY (user_id, ledger_account_id)
        REFERENCES ledger_accounts (user_id, id)
);

-- Direct writes (trigger depth 1) are rejected; trigger-driven writes run at
-- depth ≥ 2. Keeps the cache derivable only from the ledger.
CREATE FUNCTION account_balances_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' OR pg_trigger_depth() < 2 THEN
        RAISE EXCEPTION 'account_balances is maintained by the ledger only' USING ERRCODE = 'MN002';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER account_balances_guard BEFORE INSERT OR UPDATE OR DELETE ON account_balances
    FOR EACH ROW EXECUTE FUNCTION account_balances_guard();

CREATE FUNCTION ledger_accounts_after_insert() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO account_balances (ledger_account_id, user_id) VALUES (NEW.id, NEW.user_id);
    RETURN NULL;
END;
$$;
CREATE TRIGGER ledger_accounts_after_insert AFTER INSERT ON ledger_accounts
    FOR EACH ROW EXECUTE FUNCTION ledger_accounts_after_insert();

-- ---------------------------------------------------------------- financial_accounts
CREATE TABLE financial_accounts (
    id                  uuid          PRIMARY KEY DEFAULT uuidv7(),
    user_id             uuid          NOT NULL REFERENCES users (id),
    ledger_account_id   uuid          NOT NULL CONSTRAINT financial_accounts_ledger_account_id_key UNIQUE,
    ledger_account_type account_type  NOT NULL DEFAULT 'asset'
                                      CONSTRAINT financial_accounts_ledger_account_type_check
                                      CHECK (ledger_account_type = 'asset'),
    kind                text          NOT NULL CONSTRAINT financial_accounts_kind_check
                                      CHECK (kind IN ('mpesa', 'bank', 'cash')),
    name                text          NOT NULL CONSTRAINT financial_accounts_name_check
                                      CHECK (length(name) BETWEEN 1 AND 100),
    institution         text          CONSTRAINT financial_accounts_institution_check
                                      CHECK (length(institution) <= 100),
    currency            char(3)       NOT NULL REFERENCES currencies (code),
    status              record_status NOT NULL DEFAULT 'active',
    archived_at         timestamptz,
    sort_order          integer       NOT NULL DEFAULT 0,
    created_at          timestamptz   NOT NULL DEFAULT now(),
    updated_at          timestamptz   NOT NULL DEFAULT now(),
    version             bigint        NOT NULL DEFAULT 1,
    CONSTRAINT financial_accounts_archived_check CHECK ((status = 'archived') = (archived_at IS NOT NULL)),
    CONSTRAINT financial_accounts_user_id_id_key UNIQUE (user_id, id),
    CONSTRAINT financial_accounts_user_id_id_currency_key UNIQUE (user_id, id, currency),
    -- Same user, right type, same currency: enforced declaratively (§7.1).
    CONSTRAINT financial_accounts_ledger_account_fkey
        FOREIGN KEY (user_id, ledger_account_id, ledger_account_type, currency)
        REFERENCES ledger_accounts (user_id, id, type, currency)
);

CREATE UNIQUE INDEX financial_accounts_active_name_key ON financial_accounts (user_id, lower(name))
    WHERE status = 'active';

CREATE FUNCTION financial_accounts_guard() RETURNS trigger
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
CREATE TRIGGER financial_accounts_guard BEFORE UPDATE ON financial_accounts
    FOR EACH ROW EXECUTE FUNCTION financial_accounts_guard();
CREATE TRIGGER financial_accounts_set_updated_at BEFORE UPDATE ON financial_accounts
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();
CREATE TRIGGER financial_accounts_bump_version BEFORE UPDATE ON financial_accounts
    FOR EACH ROW EXECUTE FUNCTION bump_version();
CREATE TRIGGER financial_accounts_no_delete BEFORE DELETE ON financial_accounts
    FOR EACH ROW EXECUTE FUNCTION reject_change();

-- Status and name changes cascade to the ledger account in the same
-- statement, so archiving inherits the ledger's zero-balance rule.
CREATE FUNCTION financial_accounts_cascade() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    UPDATE ledger_accounts SET status = NEW.status, name = NEW.name
     WHERE id = NEW.ledger_account_id AND (status <> NEW.status OR name <> NEW.name);
    RETURN NULL;
END;
$$;
CREATE TRIGGER financial_accounts_cascade AFTER UPDATE OF status, name ON financial_accounts
    FOR EACH ROW EXECUTE FUNCTION financial_accounts_cascade();

-- ---------------------------------------------------------------- categories
CREATE TABLE categories (
    id                uuid          PRIMARY KEY DEFAULT uuidv7(),
    user_id           uuid          NOT NULL REFERENCES users (id),
    kind              account_type  NOT NULL CONSTRAINT categories_kind_check CHECK (kind IN ('income', 'expense')),
    name              text          NOT NULL CONSTRAINT categories_name_check CHECK (length(name) BETWEEN 1 AND 60),
    ledger_account_id uuid          NOT NULL CONSTRAINT categories_ledger_account_id_key UNIQUE,
    icon              text          CONSTRAINT categories_icon_check CHECK (length(icon) <= 50),
    color             text          CONSTRAINT categories_color_check CHECK (color ~ '^#[0-9A-Fa-f]{6}$'),
    is_default        boolean       NOT NULL DEFAULT false,
    sort_order        integer       NOT NULL DEFAULT 0,
    status            record_status NOT NULL DEFAULT 'active',
    created_at        timestamptz   NOT NULL DEFAULT now(),
    updated_at        timestamptz   NOT NULL DEFAULT now(),
    version           bigint        NOT NULL DEFAULT 1,
    CONSTRAINT categories_user_id_id_key UNIQUE (user_id, id),
    CONSTRAINT categories_user_id_id_kind_key UNIQUE (user_id, id, kind),
    -- An income category maps to an income account of the same user, etc.
    CONSTRAINT categories_ledger_account_fkey FOREIGN KEY (user_id, ledger_account_id, kind)
        REFERENCES ledger_accounts (user_id, id, type)
);

CREATE UNIQUE INDEX categories_name_key ON categories (user_id, kind, lower(name));

CREATE FUNCTION categories_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'UPDATE' AND (NEW.user_id <> OLD.user_id OR NEW.kind <> OLD.kind) THEN
        RAISE EXCEPTION 'category user and kind are immutable' USING ERRCODE = 'MN002';
    END IF;
    -- C17: a category never posts to a system account.
    IF EXISTS (SELECT 1 FROM ledger_accounts WHERE id = NEW.ledger_account_id AND system_role IS NOT NULL) THEN
        RAISE EXCEPTION 'a category cannot map to a system ledger account' USING ERRCODE = 'MN003';
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER categories_guard BEFORE INSERT OR UPDATE ON categories
    FOR EACH ROW EXECUTE FUNCTION categories_guard();
CREATE TRIGGER categories_set_updated_at BEFORE UPDATE ON categories
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();
CREATE TRIGGER categories_bump_version BEFORE UPDATE ON categories
    FOR EACH ROW EXECUTE FUNCTION bump_version();
CREATE TRIGGER categories_no_delete BEFORE DELETE ON categories
    FOR EACH ROW EXECUTE FUNCTION reject_change();

-- ---------------------------------------------------------------- ledger account guard
-- Immutable identity, and the archive rules of §7.7 (C2).
CREATE FUNCTION ledger_accounts_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    bal bigint;
BEGIN
    IF NEW.user_id <> OLD.user_id OR NEW.type <> OLD.type
       OR NEW.currency IS DISTINCT FROM OLD.currency
       OR NEW.system_role IS DISTINCT FROM OLD.system_role THEN
        RAISE EXCEPTION 'ledger account user, type, currency and system role are immutable'
            USING ERRCODE = 'MN002';
    END IF;
    IF NEW.status = 'archived' AND OLD.status = 'active' THEN
        IF NEW.type IN ('asset', 'liability') THEN
            SELECT balance INTO bal FROM account_balances WHERE ledger_account_id = NEW.id;
            IF coalesce(bal, 0) <> 0 THEN
                RAISE EXCEPTION 'account % has a non-zero balance and cannot be archived', NEW.id
                    USING ERRCODE = 'MN007';
            END IF;
        ELSIF EXISTS (SELECT 1 FROM categories WHERE ledger_account_id = NEW.id AND status = 'active') THEN
            RAISE EXCEPTION 'ledger account % is used by an active category', NEW.id
                USING ERRCODE = 'MN007';
        END IF;
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER ledger_accounts_guard BEFORE UPDATE ON ledger_accounts
    FOR EACH ROW EXECUTE FUNCTION ledger_accounts_guard();
