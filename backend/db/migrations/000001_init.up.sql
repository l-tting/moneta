-- Foundation migration: shared database objects used by later domain tables.
-- No financial tables are created here; those arrive in Phase 2 migrations.

-- set_updated_at keeps an updated_at column current on mutable tables.
-- Attach with:
--   CREATE TRIGGER <table>_set_updated_at BEFORE UPDATE ON <table>
--   FOR EACH ROW EXECUTE FUNCTION set_updated_at();
--
-- Append-only tables (journal entries, ledger entries, audit log) must NOT
-- have this trigger; they are never updated.
CREATE FUNCTION set_updated_at() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    NEW.updated_at := now();
    RETURN NEW;
END;
$$;
