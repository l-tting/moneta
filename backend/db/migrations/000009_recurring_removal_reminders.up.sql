-- Migration 9: removing recurring expenses and per-expense reminders (D38–D39).
--
-- Removal is a soft delete: the expense becomes 'removed' (terminal), stops
-- generating payment records, and its unpaid records become 'cancelled'.
-- Paid records and their ledger transactions are never touched.
-- reminders_enabled is the user's choice per expense; reminders themselves
-- are local notifications scheduled on the device.

ALTER TABLE recurring_expenses ADD COLUMN reminders_enabled boolean NOT NULL DEFAULT true;
ALTER TABLE recurring_expenses ADD COLUMN removed_at timestamptz;
ALTER TABLE recurring_expenses DROP CONSTRAINT recurring_expenses_status_check;
ALTER TABLE recurring_expenses ADD CONSTRAINT recurring_expenses_status_check
    CHECK (status IN ('active', 'paused', 'removed'));
ALTER TABLE recurring_expenses ADD CONSTRAINT recurring_expenses_removed_check
    CHECK ((status = 'removed') = (removed_at IS NOT NULL));

ALTER TABLE recurring_payments DROP CONSTRAINT recurring_payments_status_check;
ALTER TABLE recurring_payments ADD CONSTRAINT recurring_payments_status_check
    CHECK (status IN ('pending', 'paid', 'skipped', 'cancelled'));

-- A removed expense is final: no edits, no resuming.
CREATE OR REPLACE FUNCTION recurring_expenses_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF OLD.status = 'removed' THEN
        RAISE EXCEPTION 'recurring expense % was removed and can''t be changed', OLD.id USING ERRCODE = 'MN002';
    END IF;
    IF NEW.user_id <> OLD.user_id OR NEW.frequency <> OLD.frequency OR NEW.currency <> OLD.currency
       OR NEW.start_month <> OLD.start_month THEN
        RAISE EXCEPTION 'recurring expense user, frequency, currency and start are immutable' USING ERRCODE = 'MN002';
    END IF;
    RETURN NEW;
END;
$$;
