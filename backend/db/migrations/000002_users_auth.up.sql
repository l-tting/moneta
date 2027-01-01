-- MVP migration 2: users, email/password credentials, sessions, rotating
-- refresh tokens, and the append-only audit log. Lean extract of ERD rev 2
-- §5.3, §5.13 and §5.15 (decision D21). Devices are folded into sessions for
-- the MVP (installation_id + device_name); Apple/Google identities arrive later
-- as a user_identities table without changing these tables (D24).

-- bump_version increments a row's optimistic-concurrency version on update.
-- Attach to mutable, user-editable tables together with set_updated_at().
CREATE FUNCTION bump_version() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    NEW.version := OLD.version + 1;
    RETURN NEW;
END;
$$;

-- reject_change makes a table append-only.
CREATE FUNCTION reject_change() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION '% on % is not allowed: the table is append-only', TG_OP, TG_TABLE_NAME
        USING ERRCODE = 'MN002';
END;
$$;

CREATE TABLE users (
    id                uuid        PRIMARY KEY DEFAULT uuidv7(),
    -- Nullable so Sign in with Apple without a shared email works later (C25);
    -- password credentials require it (service + trigger below).
    email             text        CONSTRAINT users_email_check
                                  CHECK (email = lower(email) AND length(email) BETWEEN 3 AND 254),
    email_verified_at timestamptz,
    display_name      text        NOT NULL DEFAULT ''
                                  CONSTRAINT users_display_name_check CHECK (length(display_name) <= 100),
    base_currency     char(3)     NOT NULL DEFAULT 'KES'
                                  CONSTRAINT users_base_currency_check CHECK (base_currency = 'KES'),
    timezone          text        NOT NULL DEFAULT 'Africa/Nairobi'
                                  CONSTRAINT users_timezone_check CHECK (length(timezone) BETWEEN 1 AND 64),
    status            text        NOT NULL DEFAULT 'active'
                                  CONSTRAINT users_status_check CHECK (status IN ('active', 'disabled')),
    created_at        timestamptz NOT NULL DEFAULT now(),
    updated_at        timestamptz NOT NULL DEFAULT now(),
    version           bigint      NOT NULL DEFAULT 1
);

CREATE UNIQUE INDEX users_email_key ON users (email) WHERE email IS NOT NULL;

CREATE TRIGGER users_set_updated_at BEFORE UPDATE ON users
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();
CREATE TRIGGER users_bump_version BEFORE UPDATE ON users
    FOR EACH ROW EXECUTE FUNCTION bump_version();

-- Users are never hard-deleted: they own financial records (FI-11).
CREATE TRIGGER users_no_delete BEFORE DELETE ON users
    FOR EACH ROW EXECUTE FUNCTION reject_change();

CREATE TABLE user_credentials (
    user_id             uuid        PRIMARY KEY REFERENCES users (id),
    password_hash       text        NOT NULL
                                    CONSTRAINT user_credentials_password_hash_check
                                    CHECK (password_hash LIKE '$argon2id$%'),
    password_changed_at timestamptz NOT NULL DEFAULT now(),
    created_at          timestamptz NOT NULL DEFAULT now(),
    updated_at          timestamptz NOT NULL DEFAULT now()
);

CREATE TRIGGER user_credentials_set_updated_at BEFORE UPDATE ON user_credentials
    FOR EACH ROW EXECUTE FUNCTION set_updated_at();

-- A password login needs an email to log in with.
CREATE FUNCTION user_credentials_require_email() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM users WHERE id = NEW.user_id AND email IS NOT NULL) THEN
        RAISE EXCEPTION 'user % has no email; password credentials require one', NEW.user_id
            USING ERRCODE = 'MN003';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER user_credentials_require_email BEFORE INSERT OR UPDATE ON user_credentials
    FOR EACH ROW EXECUTE FUNCTION user_credentials_require_email();

-- One session per sign-in; each session owns one refresh-token family.
CREATE TABLE sessions (
    id              uuid        PRIMARY KEY DEFAULT uuidv7(),
    user_id         uuid        NOT NULL REFERENCES users (id),
    auth_method     text        NOT NULL
                                CONSTRAINT sessions_auth_method_check
                                CHECK (auth_method IN ('password', 'apple', 'google')),
    -- Generated once per app install and kept in the Keychain (C26).
    installation_id uuid,
    device_name     text        NOT NULL DEFAULT ''
                                CONSTRAINT sessions_device_name_check CHECK (length(device_name) <= 100),
    created_at      timestamptz NOT NULL DEFAULT now(),
    last_used_at    timestamptz NOT NULL DEFAULT now(),
    -- Absolute lifetime; refreshing never extends it.
    expires_at      timestamptz NOT NULL,
    revoked_at      timestamptz,
    revoke_reason   text
                    CONSTRAINT sessions_revoke_reason_check
                    CHECK (revoke_reason IN ('logout', 'remote_logout', 'reuse_detected', 'password_changed')),
    CONSTRAINT sessions_revoked_check CHECK ((revoked_at IS NULL) = (revoke_reason IS NULL)),
    CONSTRAINT sessions_expiry_check CHECK (expires_at > created_at),
    CONSTRAINT sessions_user_id_id_key UNIQUE (user_id, id)
);

CREATE INDEX sessions_user_active_idx ON sessions (user_id) WHERE revoked_at IS NULL;

CREATE TABLE refresh_tokens (
    id             uuid        PRIMARY KEY DEFAULT uuidv7(),
    user_id        uuid        NOT NULL,
    session_id     uuid        NOT NULL,
    -- SHA-256 of a 256-bit random token; the token itself is never stored.
    token_hash     bytea       NOT NULL
                               CONSTRAINT refresh_tokens_token_hash_check CHECK (length(token_hash) = 32),
    issued_at      timestamptz NOT NULL DEFAULT now(),
    expires_at     timestamptz NOT NULL,
    used_at        timestamptz,
    replaced_by_id uuid        REFERENCES refresh_tokens (id),
    CONSTRAINT refresh_tokens_token_hash_key UNIQUE (token_hash),
    CONSTRAINT refresh_tokens_rotation_check CHECK ((used_at IS NULL) = (replaced_by_id IS NULL)),
    CONSTRAINT refresh_tokens_session_fkey FOREIGN KEY (user_id, session_id)
        REFERENCES sessions (user_id, id)
);

CREATE INDEX refresh_tokens_session_idx ON refresh_tokens (session_id);

-- Who did what to mutable records. The journal (later migrations) is the
-- audit trail of money; this table records actions. Append-only.
CREATE TABLE audit_events (
    id          uuid        PRIMARY KEY DEFAULT uuidv7(),
    user_id     uuid        REFERENCES users (id),
    occurred_at timestamptz NOT NULL DEFAULT now(),
    actor       text        NOT NULL
                            CONSTRAINT audit_events_actor_check
                            CHECK (actor IN ('user', 'system', 'import', 'recurring', 'sync', 'assistant')),
    action      text        NOT NULL CONSTRAINT audit_events_action_check CHECK (length(action) BETWEEN 1 AND 100),
    entity_type text        NOT NULL CONSTRAINT audit_events_entity_type_check CHECK (length(entity_type) BETWEEN 1 AND 50),
    entity_id   uuid,
    request_id  text,
    changes     jsonb
);

CREATE INDEX audit_events_user_idx ON audit_events (user_id, occurred_at DESC);
CREATE INDEX audit_events_entity_idx ON audit_events (entity_type, entity_id);

CREATE TRIGGER audit_events_append_only BEFORE UPDATE OR DELETE ON audit_events
    FOR EACH ROW EXECUTE FUNCTION reject_change();
