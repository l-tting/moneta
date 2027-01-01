-- Rolls back migration 9: removed expenses become paused and cancelled
-- records become skipped (the closest earlier states); nothing is deleted.
ALTER TABLE recurring_expenses DISABLE TRIGGER USER;
ALTER TABLE recurring_payments DISABLE TRIGGER USER;
UPDATE recurring_expenses SET status = 'paused', paused_at = removed_at, removed_at = NULL WHERE status = 'removed';
UPDATE recurring_payments SET status = 'skipped' WHERE status = 'cancelled';
ALTER TABLE recurring_payments ENABLE TRIGGER USER;
ALTER TABLE recurring_expenses ENABLE TRIGGER USER;

ALTER TABLE recurring_payments DROP CONSTRAINT recurring_payments_status_check;
ALTER TABLE recurring_payments ADD CONSTRAINT recurring_payments_status_check
    CHECK (status IN ('pending', 'paid', 'skipped'));
ALTER TABLE recurring_expenses DROP CONSTRAINT recurring_expenses_removed_check;
ALTER TABLE recurring_expenses DROP CONSTRAINT recurring_expenses_status_check;
ALTER TABLE recurring_expenses ADD CONSTRAINT recurring_expenses_status_check
    CHECK (status IN ('active', 'paused'));
ALTER TABLE recurring_expenses DROP COLUMN removed_at;
ALTER TABLE recurring_expenses DROP COLUMN reminders_enabled;

CREATE OR REPLACE FUNCTION recurring_expenses_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.user_id <> OLD.user_id OR NEW.frequency <> OLD.frequency OR NEW.currency <> OLD.currency
       OR NEW.start_month <> OLD.start_month THEN
        RAISE EXCEPTION 'recurring expense user, frequency, currency and start are immutable' USING ERRCODE = 'MN002';
    END IF;
    RETURN NEW;
END;
$$;
