package ledger_test

import (
	"context"
	"errors"
	"sync"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/l-tting/moneta/backend/internal/ledger"
	"github.com/l-tting/moneta/backend/internal/ledger/ledgertest"
	"github.com/l-tting/moneta/backend/internal/store"
)

// These tests exercise the database's own integrity enforcement with raw SQL
// that bypasses the Go services: the DB is the last line of defence.

func sqlState(err error) string {
	var pgErr *pgconn.PgError
	if errors.As(err, &pgErr) {
		return pgErr.Code
	}
	return ""
}

func wantState(t *testing.T, err error, state string) {
	t.Helper()
	if got := sqlState(err); got != state {
		t.Fatalf("SQLSTATE = %q (err %v), want %q", got, err, state)
	}
}

type fixture struct {
	pool   *pgxpool.Pool
	user   uuid.UUID
	mpesa  uuid.UUID // ledger account of an M-Pesa financial account
	bank   uuid.UUID // ledger account of a bank financial account
	food   uuid.UUID // expense ledger account (category Food)
	foodID uuid.UUID // category id
}

func setup(t *testing.T) fixture {
	pool := ledgertest.Pool(t)
	f := fixture{pool: pool, user: ledgertest.User(t, pool)}
	ctx := context.Background()
	for _, p := range []struct {
		name string
		dst  *uuid.UUID
	}{{"M-Pesa", &f.mpesa}, {"Bank", &f.bank}} {
		if err := pool.QueryRow(ctx, `INSERT INTO ledger_accounts (user_id, name, type, currency)
			VALUES ($1, $2, 'asset', 'KES') RETURNING id`, f.user, p.name).Scan(p.dst); err != nil {
			t.Fatal(err)
		}
	}
	if err := pool.QueryRow(ctx, `SELECT id, ledger_account_id FROM categories WHERE user_id = $1 AND name = 'Food'`,
		f.user).Scan(&f.foodID, &f.food); err != nil {
		t.Fatal(err)
	}
	return f
}

// draft inserts a draft entry with the given (account, amount) lines.
func draft(t *testing.T, tx pgx.Tx, user uuid.UUID, kind string, reverses *uuid.UUID, lines ...[2]any) uuid.UUID {
	t.Helper()
	ctx := context.Background()
	var id uuid.UUID
	if err := tx.QueryRow(ctx, `INSERT INTO journal_entries (user_id, kind, entry_date, actor, reverses_entry_id)
		VALUES ($1, $2, current_date, 'system', $3) RETURNING id`, user, kind, reverses).Scan(&id); err != nil {
		t.Fatalf("insert entry: %v", err)
	}
	for i, l := range lines {
		if _, err := tx.Exec(ctx, `INSERT INTO journal_lines (user_id, journal_entry_id, line_no, ledger_account_id, amount, currency)
			VALUES ($1, $2, $3, $4, $5, 'KES')`, user, id, i+1, l[0], l[1]); err != nil {
			t.Fatalf("insert line: %v", err)
		}
	}
	return id
}

func post(tx pgx.Tx, id uuid.UUID) error {
	_, err := tx.Exec(context.Background(), `UPDATE journal_entries SET status = 'posted' WHERE id = $1`, id)
	return err
}

// postStandalone posts a balanced entry (no transaction) and commits.
func postStandalone(t *testing.T, f fixture, lines ...[2]any) uuid.UUID {
	t.Helper()
	ctx := context.Background()
	tx, err := f.pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = tx.Rollback(ctx) }()
	id := draft(t, tx, f.user, "standard", nil, lines...)
	if err := post(tx, id); err != nil {
		t.Fatalf("post: %v", err)
	}
	if err := tx.Commit(ctx); err != nil {
		t.Fatalf("commit: %v", err)
	}
	return id
}

func inTx(t *testing.T, pool *pgxpool.Pool, fn func(tx pgx.Tx) error) error {
	t.Helper()
	ctx := context.Background()
	tx, err := pool.Begin(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = tx.Rollback(ctx) }()
	if err := fn(tx); err != nil {
		return err
	}
	return tx.Commit(ctx)
}

func balance(t *testing.T, pool *pgxpool.Pool, ledgerAccount uuid.UUID) int64 {
	t.Helper()
	var b int64
	if err := pool.QueryRow(context.Background(), `SELECT balance FROM account_balances WHERE ledger_account_id = $1`,
		ledgerAccount).Scan(&b); err != nil {
		t.Fatal(err)
	}
	return b
}

func TestUnbalancedEntryRejected(t *testing.T) {
	f := setup(t)
	err := inTx(t, f.pool, func(tx pgx.Tx) error {
		return post(tx, draft(t, tx, f.user, "standard", nil, [2]any{f.mpesa, int64(100)}, [2]any{f.bank, int64(-99)}))
	})
	wantState(t, err, "MN001")

	err = inTx(t, f.pool, func(tx pgx.Tx) error {
		return post(tx, draft(t, tx, f.user, "standard", nil, [2]any{f.mpesa, int64(100)}))
	})
	wantState(t, err, "MN001") // a single line can't balance
}

func TestEntriesMustBeInsertedAsDrafts(t *testing.T) {
	f := setup(t)
	_, err := f.pool.Exec(context.Background(), `INSERT INTO journal_entries (user_id, entry_date, actor, status, posted_at)
		VALUES ($1, current_date, 'system', 'posted', now())`, f.user)
	wantState(t, err, "MN002")
}

func TestPostedEntriesAndLinesAreImmutable(t *testing.T) {
	f := setup(t)
	id := postStandalone(t, f, [2]any{f.mpesa, int64(500)}, [2]any{f.bank, int64(-500)})
	ctx := context.Background()
	for name, stmt := range map[string]string{
		"update entry": `UPDATE journal_entries SET description = 'x' WHERE id = $1`,
		"delete entry": `DELETE FROM journal_entries WHERE id = $1`,
		"update line":  `UPDATE journal_lines SET amount = amount * 2 WHERE journal_entry_id = $1`,
		"delete line":  `DELETE FROM journal_lines WHERE journal_entry_id = $1`,
	} {
		_, err := f.pool.Exec(ctx, stmt, id)
		if sqlState(err) != "MN002" {
			t.Errorf("%s: SQLSTATE %q (%v), want MN002", name, sqlState(err), err)
		}
	}
	_, err := f.pool.Exec(ctx, `INSERT INTO journal_lines (user_id, journal_entry_id, line_no, ledger_account_id, amount, currency)
		VALUES ($1, $2, 9, $3, 1, 'KES')`, f.user, id, f.mpesa)
	wantState(t, err, "MN002")
	ledgertest.AssertLedgerInvariants(t, f.pool)
}

func TestBalanceCacheCannotBeWrittenDirectly(t *testing.T) {
	f := setup(t)
	_, err := f.pool.Exec(context.Background(), `UPDATE account_balances SET balance = 1 WHERE ledger_account_id = $1`, f.mpesa)
	wantState(t, err, "MN002")
	_, err = f.pool.Exec(context.Background(), `DELETE FROM account_balances WHERE ledger_account_id = $1`, f.mpesa)
	wantState(t, err, "MN002")
}

func TestReversalRules(t *testing.T) {
	f := setup(t)
	orig := postStandalone(t, f, [2]any{f.mpesa, int64(700)}, [2]any{f.bank, int64(-700)})

	// Not a mirror: wrong amount.
	err := inTx(t, f.pool, func(tx pgx.Tx) error {
		return post(tx, draft(t, tx, f.user, "reversal", &orig, [2]any{f.mpesa, int64(-600)}, [2]any{f.bank, int64(600)}))
	})
	wantState(t, err, "MN004")

	// Not a mirror: lines swapped across line numbers.
	err = inTx(t, f.pool, func(tx pgx.Tx) error {
		return post(tx, draft(t, tx, f.user, "reversal", &orig, [2]any{f.bank, int64(700)}, [2]any{f.mpesa, int64(-700)}))
	})
	wantState(t, err, "MN004")

	// Exact mirror posts and restores balances.
	var rev uuid.UUID
	if err := inTx(t, f.pool, func(tx pgx.Tx) error {
		rev = draft(t, tx, f.user, "reversal", &orig, [2]any{f.mpesa, int64(-700)}, [2]any{f.bank, int64(700)})
		return post(tx, rev)
	}); err != nil {
		t.Fatalf("mirror reversal: %v", err)
	}
	if b := balance(t, f.pool, f.mpesa); b != 0 {
		t.Errorf("balance after reversal = %d, want 0", b)
	}

	// A reversal of a reversal is refused.
	err = inTx(t, f.pool, func(tx pgx.Tx) error {
		return post(tx, draft(t, tx, f.user, "reversal", &rev, [2]any{f.mpesa, int64(700)}, [2]any{f.bank, int64(-700)}))
	})
	wantState(t, err, "MN004")
	ledgertest.AssertLedgerInvariants(t, f.pool)
}

func TestSecondReversalIsUniqueViolation(t *testing.T) {
	f := setup(t)
	orig := postStandalone(t, f, [2]any{f.mpesa, int64(50)}, [2]any{f.bank, int64(-50)})
	ctx := context.Background()
	if err := inTx(t, f.pool, func(tx pgx.Tx) error {
		return post(tx, draft(t, tx, f.user, "reversal", &orig, [2]any{f.mpesa, int64(-50)}, [2]any{f.bank, int64(50)}))
	}); err != nil {
		t.Fatal(err)
	}
	_, err := f.pool.Exec(ctx, `INSERT INTO journal_entries (user_id, kind, entry_date, actor, reverses_entry_id)
		VALUES ($1, 'reversal', current_date, 'system', $2)`, f.user, orig)
	wantState(t, err, "23505")
	if got := ledger.MapError(err).Error(); got != "409 already_reversed: This transaction is already reversed." {
		t.Errorf("mapped error = %q", got)
	}
}

func TestCrossUserReferencesRejected(t *testing.T) {
	f := setup(t)
	other := ledgertest.User(t, f.pool)
	ctx := context.Background()
	// A line of another user's entry can't point at this user's account.
	err := inTx(t, f.pool, func(tx pgx.Tx) error {
		var id uuid.UUID
		if err := tx.QueryRow(ctx, `INSERT INTO journal_entries (user_id, entry_date, actor) VALUES ($1, current_date, 'system') RETURNING id`,
			other).Scan(&id); err != nil {
			return err
		}
		_, err := tx.Exec(ctx, `INSERT INTO journal_lines (user_id, journal_entry_id, line_no, ledger_account_id, amount, currency)
			VALUES ($1, $2, 1, $3, 10, 'KES')`, other, id, f.mpesa)
		return err
	})
	wantState(t, err, "23503")
	// A category can't reference another user's ledger account.
	var fresh uuid.UUID
	if err := f.pool.QueryRow(ctx, `INSERT INTO ledger_accounts (user_id, name, type) VALUES ($1, 'Mine', 'expense') RETURNING id`,
		f.user).Scan(&fresh); err != nil {
		t.Fatal(err)
	}
	_, err = f.pool.Exec(ctx, `INSERT INTO categories (user_id, kind, name, ledger_account_id) VALUES ($1, 'expense', 'Stolen', $2)`,
		other, fresh)
	wantState(t, err, "23503")
}

func TestLineValidation(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	// Category snapshot must match the account type: an expense category on an asset line.
	err := inTx(t, f.pool, func(tx pgx.Tx) error {
		var id uuid.UUID
		if err := tx.QueryRow(ctx, `INSERT INTO journal_entries (user_id, entry_date, actor) VALUES ($1, current_date, 'system') RETURNING id`,
			f.user).Scan(&id); err != nil {
			return err
		}
		_, err := tx.Exec(ctx, `INSERT INTO journal_lines (user_id, journal_entry_id, line_no, ledger_account_id, category_id, amount, currency)
			VALUES ($1, $2, 1, $3, $4, 10, 'KES')`, f.user, id, f.mpesa, f.foodID)
		return err
	})
	wantState(t, err, "MN003")
	// Zero and out-of-range amounts.
	for _, amt := range []int64{0, 1_000_000_000_000_001} {
		err = inTx(t, f.pool, func(tx pgx.Tx) error {
			draft(t, tx, f.user, "standard", nil)
			var id uuid.UUID
			_ = tx.QueryRow(ctx, `SELECT id FROM journal_entries WHERE user_id = $1 ORDER BY entry_no DESC LIMIT 1`, f.user).Scan(&id)
			_, err := tx.Exec(ctx, `INSERT INTO journal_lines (user_id, journal_entry_id, line_no, ledger_account_id, amount, currency)
				VALUES ($1, $2, 1, $3, $4, 'KES')`, f.user, id, f.mpesa, amt)
			return err
		})
		wantState(t, err, "23514")
	}
}

func TestArchiveRequiresZeroBalance(t *testing.T) {
	f := setup(t)
	postStandalone(t, f, [2]any{f.mpesa, int64(100)}, [2]any{f.bank, int64(-100)})
	_, err := f.pool.Exec(context.Background(), `UPDATE ledger_accounts SET status = 'archived' WHERE id = $1`, f.mpesa)
	wantState(t, err, "MN007")

	// Archived balance-sheet accounts accept no new lines.
	postStandalone(t, f, [2]any{f.mpesa, int64(-100)}, [2]any{f.bank, int64(100)})
	if _, err := f.pool.Exec(context.Background(), `UPDATE ledger_accounts SET status = 'archived' WHERE id = $1`, f.mpesa); err != nil {
		t.Fatalf("archive empty account: %v", err)
	}
	err = inTx(t, f.pool, func(tx pgx.Tx) error {
		id := draft(t, tx, f.user, "standard", nil)
		_, err := tx.Exec(context.Background(), `INSERT INTO journal_lines (user_id, journal_entry_id, line_no, ledger_account_id, amount, currency)
			VALUES ($1, $2, 1, $3, 1, 'KES')`, f.user, id, f.mpesa)
		return err
	})
	wantState(t, err, "MN003")
}

func TestTransactionJournalConsistencyCheckedAtCommit(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	var acct uuid.UUID
	if err := f.pool.QueryRow(ctx, `INSERT INTO financial_accounts (user_id, ledger_account_id, kind, name, currency)
		VALUES ($1, $2, 'mpesa', 'M-Pesa', 'KES') RETURNING id`, f.user, f.mpesa).Scan(&acct); err != nil {
		t.Fatal(err)
	}
	// Legs say 100 but the journal entry says 90: rejected at COMMIT (MN005).
	err := inTx(t, f.pool, func(tx pgx.Tx) error {
		txID := uuid.Must(uuid.NewV7())
		var entry uuid.UUID
		if err := tx.QueryRow(ctx, `INSERT INTO journal_entries (user_id, entry_date, actor, transaction_id)
			VALUES ($1, current_date, 'user', $2) RETURNING id`, f.user, txID).Scan(&entry); err != nil {
			return err
		}
		for i, l := range [][2]any{{f.food, int64(90)}, {f.mpesa, int64(-90)}} {
			if _, err := tx.Exec(ctx, `INSERT INTO journal_lines (user_id, journal_entry_id, line_no, ledger_account_id, amount, currency)
				VALUES ($1, $2, $3, $4, $5, 'KES')`, f.user, entry, i+1, l[0], l[1]); err != nil {
				return err
			}
		}
		if err := post(tx, entry); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `INSERT INTO transactions (id, user_id, type, transaction_date, current_entry_id)
			VALUES ($1, $2, 'expense', current_date, $3)`, txID, f.user, entry); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `INSERT INTO transaction_lines (user_id, transaction_id, line_no, category_id, amount, currency)
			VALUES ($1, $2, 1, $3, 100, 'KES')`, f.user, txID, f.foodID); err != nil {
			return err
		}
		_, err := tx.Exec(ctx, `INSERT INTO transaction_lines (user_id, transaction_id, line_no, financial_account_id, amount, currency)
			VALUES ($1, $2, 2, $3, -100, 'KES')`, f.user, txID, acct)
		return err
	})
	wantState(t, err, "MN005")
	ledgertest.AssertLedgerInvariants(t, f.pool)
}

func TestTransactionsCannotBeDeletedOrRetyped(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	var acct uuid.UUID
	if err := f.pool.QueryRow(ctx, `INSERT INTO financial_accounts (user_id, ledger_account_id, kind, name, currency)
		VALUES ($1, $2, 'cash', 'Cash', 'KES') RETURNING id`, f.user, f.mpesa).Scan(&acct); err != nil {
		t.Fatal(err)
	}
	var txID uuid.UUID
	if err := inTx(t, f.pool, func(tx pgx.Tx) error {
		var err error
		txID, err = ledger.Post(ctx, store.New(tx), ledger.Record{
			UserID: f.user, Type: ledger.TypeExpense, Date: ledger.Date(time.Now()),
			Legs: []ledger.Leg{{FinancialAccountID: &acct, Amount: -250}, {CategoryID: &f.foodID, Amount: 250}},
		})
		return err
	}); err != nil {
		t.Fatalf("post: %v", err)
	}
	_, err := f.pool.Exec(ctx, `DELETE FROM transactions WHERE id = $1`, txID)
	wantState(t, err, "MN002")
	_, err = f.pool.Exec(ctx, `UPDATE transactions SET type = 'income' WHERE id = $1`, txID)
	wantState(t, err, "MN002")
	// Future dates are refused by the DB backstop.
	_, err = f.pool.Exec(ctx, `UPDATE transactions SET transaction_date = current_date + 5 WHERE id = $1`, txID)
	wantState(t, err, "23514")
}

func TestConcurrentPostingsDoNotLoseUpdates(t *testing.T) {
	f := setup(t)
	ctx := context.Background()
	var acct uuid.UUID
	if err := f.pool.QueryRow(ctx, `INSERT INTO financial_accounts (user_id, ledger_account_id, kind, name, currency)
		VALUES ($1, $2, 'mpesa', 'M-Pesa', 'KES') RETURNING id`, f.user, f.mpesa).Scan(&acct); err != nil {
		t.Fatal(err)
	}
	var salary uuid.UUID
	if err := f.pool.QueryRow(ctx, `SELECT id FROM categories WHERE user_id = $1 AND name = 'Salary'`, f.user).Scan(&salary); err != nil {
		t.Fatal(err)
	}
	const n = 20
	var wg sync.WaitGroup
	errs := make(chan error, n)
	for i := 0; i < n; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			errs <- ledger.InTx(ctx, f.pool, func(tx pgx.Tx) error {
				_, err := ledger.Post(ctx, store.New(tx), ledger.Record{
					UserID: f.user, Type: ledger.TypeIncome, Date: ledger.Date(time.Now()),
					Legs: []ledger.Leg{{FinancialAccountID: &acct, Amount: 1000}, {CategoryID: &salary, Amount: 1000}},
				})
				return err
			})
		}()
	}
	wg.Wait()
	close(errs)
	for err := range errs {
		if err != nil {
			t.Fatalf("concurrent post: %v", err)
		}
	}
	if b := balance(t, f.pool, f.mpesa); b != n*1000 {
		t.Fatalf("balance = %d, want %d", b, n*1000)
	}
	ledgertest.AssertLedgerInvariants(t, f.pool)
}
