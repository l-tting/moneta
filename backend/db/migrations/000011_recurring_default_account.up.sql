-- Migration 11: a recurring expense's default "Paid from" account (D42).
-- A preference only: creating or editing it never touches the ledger. The
-- pay request still names the account that actually paid, so this is used
-- by the app to preselect, never to post. The composite FK limits it to the
-- owner's everyday (liquid) accounts; NULL = no default (older schedules).
-- Adding columns with constant defaults rewrites no rows, so the update
-- guards on recurring_expenses don't fire.
ALTER TABLE recurring_expenses
    ADD COLUMN default_account_id uuid,
    ADD COLUMN default_account_class text NOT NULL DEFAULT 'liquid'
        CONSTRAINT recurring_expenses_default_account_class_check CHECK (default_account_class = 'liquid'),
    ADD CONSTRAINT recurring_expenses_default_account_fkey
        FOREIGN KEY (user_id, default_account_id, default_account_class)
        REFERENCES financial_accounts (user_id, id, account_class);
