ALTER TABLE recurring_expenses DROP CONSTRAINT IF EXISTS recurring_expenses_default_account_fkey;
ALTER TABLE recurring_expenses DROP COLUMN IF EXISTS default_account_class;
ALTER TABLE recurring_expenses DROP COLUMN IF EXISTS default_account_id;
