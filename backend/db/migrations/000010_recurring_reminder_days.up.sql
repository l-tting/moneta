-- Migration 10: choose each reminder separately (D40). reminder_days is a
-- subset of {7, 3} (days before the due date); reminders_enabled stays as
-- "any reminder chosen" so existing readers keep working.
ALTER TABLE recurring_expenses DISABLE TRIGGER recurring_expenses_guard;
ALTER TABLE recurring_expenses ADD COLUMN reminder_days smallint[] NOT NULL DEFAULT '{7,3}';
UPDATE recurring_expenses SET reminder_days = '{}' WHERE NOT reminders_enabled;
ALTER TABLE recurring_expenses ENABLE TRIGGER recurring_expenses_guard;
ALTER TABLE recurring_expenses ADD CONSTRAINT recurring_expenses_reminder_days_check
    CHECK (reminder_days <@ '{7,3}'::smallint[] AND cardinality(reminder_days) <= 2);
ALTER TABLE recurring_expenses ADD CONSTRAINT recurring_expenses_reminders_check
    CHECK (reminders_enabled = (cardinality(reminder_days) > 0));
