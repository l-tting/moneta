// Package ledger is the double-entry engine shared by the financial modules
// (accounts, categories, transactions, dashboard). It is repository-layer
// code: it runs sqlc queries inside a caller-supplied DB transaction and is
// the only place that creates journal entries and transactions.
//
// Posting protocol (ERD §0, §7.2): insert a draft entry and its lines, then
// mark it posted. Database triggers check that it balances, enforce
// immutability and update the balance cache in the same DB transaction, so a
// bug here can never store an unbalanced or mutated ledger.
package ledger

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"strconv"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"

	"github.com/l-tting/moneta/backend/internal/httpx"
	"github.com/l-tting/moneta/backend/internal/store"
)

// Currency is the only currency the MVP supports (D22).
const Currency = "KES"

// MaxAmount bounds every amount, matching the DB check (10^15 minor units).
const MaxAmount int64 = 1_000_000_000_000_000

// DefaultTimezone is used when a user's stored time zone can't be loaded.
const DefaultTimezone = "Africa/Nairobi"

// Beginner starts DB transactions; *pgxpool.Pool satisfies it.
type Beginner interface {
	Begin(ctx context.Context) (pgx.Tx, error)
}

// InTx runs fn in one DB transaction and commits it. Errors (including
// those raised by deferred constraint triggers at COMMIT) are mapped to API
// errors with MapError.
func InTx(ctx context.Context, db Beginner, fn func(tx pgx.Tx) error) error {
	tx, err := db.Begin(ctx)
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback(ctx) }() // no-op after a successful commit
	if err := fn(tx); err != nil {
		return MapError(err)
	}
	return MapError(tx.Commit(ctx))
}

// ErrNotFound is returned by repositories for rows that don't exist or belong
// to another user (indistinguishable by design).
var ErrNotFound = httpx.NewError(http.StatusNotFound, "not_found", "The requested resource does not exist.")

// VersionConflict is returned when an update carries a stale version (FI-10).
var VersionConflict = httpx.NewError(http.StatusConflict, "version_conflict",
	"The record was changed by another request. Reload it and try again.")

// MapError converts database errors with a defined API meaning (ERD §7.6)
// into *httpx.Error. Other errors are returned unchanged and become 500s.
func MapError(err error) error {
	if err == nil {
		return nil
	}
	if errors.Is(err, pgx.ErrNoRows) {
		return ErrNotFound
	}
	var pgErr *pgconn.PgError
	if !errors.As(err, &pgErr) {
		return err
	}
	switch pgErr.Code {
	case "MN001":
		return httpx.NewError(http.StatusUnprocessableEntity, "ledger_unbalanced", "The journal entry does not balance.")
	case "MN002":
		return httpx.NewError(http.StatusConflict, "immutable_record", "This record can no longer be changed.")
	case "MN003":
		return httpx.NewError(http.StatusUnprocessableEntity, "inactive_account",
			"An account or category used by this transaction is archived or can't be used here.")
	case "MN004":
		return httpx.NewError(http.StatusConflict, "invalid_reversal", "This entry can't be reversed.")
	case "MN007":
		return httpx.NewError(http.StatusConflict, "account_not_empty",
			"The account still has a balance. Transfer the money out before archiving it.")
	case "23505":
		switch pgErr.ConstraintName {
		case "journal_entries_reverses_entry_id_key":
			return httpx.NewError(http.StatusConflict, "already_reversed", "This transaction is already reversed.")
		case "financial_accounts_active_name_key", "categories_name_key":
			return httpx.NewError(http.StatusConflict, "name_taken", "That name is already in use.")
		}
	case "23503":
		return httpx.NewError(http.StatusUnprocessableEntity, "validation_failed", "A referenced record does not exist.")
	case "23514":
		return httpx.NewError(http.StatusUnprocessableEntity, "validation_failed", "The request violates a data rule.")
	}
	return err
}

// Date returns the calendar date of t as midnight UTC, the representation
// used for every `date` column.
func Date(t time.Time) time.Time {
	return time.Date(t.Year(), t.Month(), t.Day(), 0, 0, 0, 0, time.UTC)
}

// ParseDate parses YYYY-MM-DD.
func ParseDate(s string) (time.Time, error) {
	return time.ParseInLocation(time.DateOnly, s, time.UTC)
}

// FormatDate formats a date column value as YYYY-MM-DD.
func FormatDate(t time.Time) string { return t.Format(time.DateOnly) }

// UserLocation returns the user's time zone.
func UserLocation(ctx context.Context, q *store.Queries, userID uuid.UUID) (*time.Location, error) {
	tz, err := q.LedgerUserTimezone(ctx, userID)
	if err != nil {
		return nil, MapError(err)
	}
	loc, err := time.LoadLocation(tz)
	if err != nil {
		loc, err = time.LoadLocation(DefaultTimezone)
		if err != nil {
			return time.UTC, nil
		}
	}
	return loc, nil
}

// UserToday returns the user's local "today" as a date (FI-7, C19).
func UserToday(ctx context.Context, q *store.Queries, userID uuid.UUID, now time.Time) (time.Time, error) {
	loc, err := UserLocation(ctx, q, userID)
	if err != nil {
		return time.Time{}, err
	}
	return Date(now.In(loc)), nil
}

// FormatMinor formats KES minor units for messages, e.g. 123456 → "1,234.56".
func FormatMinor(minor int64) string {
	sign := ""
	u := uint64(minor)
	if minor < 0 {
		sign, u = "-", uint64(-(minor+1))+1 // safe for math.MinInt64
	}
	whole := strconv.FormatUint(u/100, 10)
	for i := len(whole) - 3; i > 0; i -= 3 {
		whole = whole[:i] + "," + whole[i:]
	}
	return fmt.Sprintf("%s%s.%02d", sign, whole, u%100)
}
