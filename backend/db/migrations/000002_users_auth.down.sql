DROP TABLE IF EXISTS audit_events;
DROP TABLE IF EXISTS refresh_tokens;
DROP TABLE IF EXISTS sessions;
DROP TABLE IF EXISTS user_credentials;
DROP FUNCTION IF EXISTS user_credentials_require_email();
DROP TABLE IF EXISTS users;
DROP FUNCTION IF EXISTS reject_change();
DROP FUNCTION IF EXISTS bump_version();
