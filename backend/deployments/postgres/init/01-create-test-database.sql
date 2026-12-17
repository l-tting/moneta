-- Runs once, when the dev data volume is first initialised.
-- A separate database for integration tests, so tests can freely migrate
-- up/down and truncate without touching development data.
CREATE DATABASE finance_test OWNER finance;
