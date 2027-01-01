ALTER TABLE recurring_expenses DROP CONSTRAINT IF EXISTS recurring_expenses_reminders_check;
ALTER TABLE recurring_expenses DROP CONSTRAINT IF EXISTS recurring_expenses_reminder_days_check;
ALTER TABLE recurring_expenses DROP COLUMN IF EXISTS reminder_days;
