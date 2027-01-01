-- Rolls back migration 8. Payment transactions already posted are ordinary
-- expenses and stay in the ledger; only the recurring definitions and their
-- payment records are dropped.
DROP TABLE IF EXISTS recurring_payments;
DROP FUNCTION IF EXISTS recurring_payments_guard();
DROP TABLE IF EXISTS recurring_expenses;
DROP FUNCTION IF EXISTS recurring_expenses_guard();
