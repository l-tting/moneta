package recurring

import (
	"context"
	"errors"
	"net/http"
	"sort"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/l-tting/moneta/backend/internal/httpx"
	"github.com/l-tting/moneta/backend/internal/idempotency"
	"github.com/l-tting/moneta/backend/internal/ledger"
	"github.com/l-tting/moneta/backend/internal/store"
	"github.com/l-tting/moneta/backend/internal/transactions"
)

// Repo is the recurring expenses repository.
type Repo struct{ db *pgxpool.Pool }

// NewRepo returns a Repo.
func NewRepo(db *pgxpool.Pool) *Repo { return &Repo{db: db} }

var (
	errAlreadyPaid = httpx.NewError(http.StatusConflict, "already_paid", "This payment is already marked as paid.")
	errSkipped     = httpx.NewError(http.StatusConflict, "payment_skipped",
		"This payment was skipped because the expense was paused. Resume the expense to pay it.")
	errRemoved = httpx.NewError(http.StatusConflict, "expense_removed",
		"This recurring expense was removed. Its history is kept, but it can't be changed.")
	errCancelled = httpx.NewError(http.StatusConflict, "payment_cancelled",
		"This payment was cancelled when the recurring expense was removed.")
	errMonthTooFar = httpx.NewError(http.StatusBadRequest, "invalid_parameter",
		"month can be at most 12 months ahead.")
)

// ensure generates the missing payment records of the user's active
// expenses up to and including period through. Idempotent and safe to run
// concurrently: duplicates are ignored by the (expense, period) unique key.
func ensure(ctx context.Context, q *store.Queries, userID uuid.UUID, through time.Time) error {
	defs, err := q.RecActiveForGeneration(ctx, userID)
	if err != nil {
		return err
	}
	for _, d := range defs {
		from := d.StartMonth
		if d.GenerateFrom.After(from) {
			from = d.GenerateFrom
		}
		for _, p := range Periods(from, through) {
			if err := q.RecPayInsert(ctx, store.RecPayInsertParams{
				UserID: userID, RecurringExpenseID: d.ID, PeriodStart: p, DueDate: DueDate(p, int(d.DueDay)),
				Name: d.Name, ExpectedAmount: d.Amount, Currency: d.Currency, CategoryID: d.CategoryID,
			}); err != nil {
				return err
			}
		}
	}
	return nil
}

// today returns the user's local date and current period.
func today(ctx context.Context, q *store.Queries, userID uuid.UUID, now time.Time) (time.Time, time.Time, error) {
	t, err := ledger.UserToday(ctx, q, userID, now)
	if err != nil {
		return time.Time{}, time.Time{}, err
	}
	return t, MonthStart(t), nil
}

// EnsureUser generates records through next month for one user (generator).
func (r *Repo) EnsureUser(ctx context.Context, userID uuid.UUID, now time.Time) error {
	return ledger.InTx(ctx, r.db, func(tx pgx.Tx) error {
		q := store.New(tx)
		_, cur, err := today(ctx, q, userID, now)
		if err != nil {
			return err
		}
		return ensure(ctx, q, userID, cur.AddDate(0, 1, 0))
	})
}

// UsersWithActive lists users that have active recurring expenses.
func (r *Repo) UsersWithActive(ctx context.Context) ([]uuid.UUID, error) {
	return store.New(r.db).RecUsersWithActive(ctx)
}

func payments(ctx context.Context, q *store.Queries, p store.RecPayListParams, todayDate time.Time) ([]Payment, error) {
	rows, err := q.RecPayList(ctx, p)
	if err != nil {
		return nil, err
	}
	out := make([]Payment, 0, len(rows))
	for _, row := range rows {
		out = append(out, toPayment(row, todayDate))
	}
	return out, nil
}

// withNext fills each expense's earliest unpaid, non-skipped payment.
func withNext(exps []Expense, ps []Payment) {
	idx := map[uuid.UUID]int{}
	for i := range exps {
		idx[exps[i].ID] = i
	}
	sort.SliceStable(ps, func(i, j int) bool { return ps[i].DueDate < ps[j].DueDate })
	for _, p := range ps {
		if p.Status == StatusPaid || p.Status == StatusSkipped || p.Status == StatusCancelled {
			continue
		}
		if i, ok := idx[p.RecurringExpenseID]; ok && exps[i].NextPayment == nil {
			exps[i].NextPayment = &NextPayment{ID: p.ID, DueDate: p.DueDate, ExpectedAmount: p.ExpectedAmount, Status: p.Status}
		}
	}
}

// List returns the user's recurring expenses ("" = all statuses).
func (r *Repo) List(ctx context.Context, userID uuid.UUID, status string, now time.Time) ([]Expense, error) {
	var out []Expense
	err := ledger.InTx(ctx, r.db, func(tx pgx.Tx) error {
		q := store.New(tx)
		t, cur, err := today(ctx, q, userID, now)
		if err != nil {
			return err
		}
		if err := ensure(ctx, q, userID, cur.AddDate(0, 1, 0)); err != nil {
			return err
		}
		p := store.RecListParams{UserID: userID}
		if status != "" {
			p.Status = &status
		}
		rows, err := q.RecList(ctx, p)
		if err != nil {
			return err
		}
		out = make([]Expense, 0, len(rows))
		for _, row := range rows {
			out = append(out, toExpense(row))
		}
		ps, err := payments(ctx, q, store.RecPayListParams{UserID: userID}, t)
		if err != nil {
			return err
		}
		withNext(out, ps)
		return nil
	})
	return out, err
}

func detail(ctx context.Context, q *store.Queries, userID, id uuid.UUID, t time.Time) (ExpenseDetail, error) {
	row, err := q.RecGet(ctx, store.RecGetParams{UserID: userID, ID: id})
	if err != nil {
		return ExpenseDetail{}, ledger.MapError(err)
	}
	ps, err := payments(ctx, q, store.RecPayListParams{UserID: userID, RecurringExpenseID: &id}, t)
	if err != nil {
		return ExpenseDetail{}, err
	}
	d := ExpenseDetail{Expense: toExpense(row), Payments: ps}
	exps := []Expense{d.Expense}
	withNext(exps, append([]Payment(nil), ps...))
	d.Expense = exps[0]
	return d, nil
}

// Get returns an expense with its payment history.
func (r *Repo) Get(ctx context.Context, userID, id uuid.UUID, now time.Time) (ExpenseDetail, error) {
	var out ExpenseDetail
	err := ledger.InTx(ctx, r.db, func(tx pgx.Tx) error {
		q := store.New(tx)
		t, cur, err := today(ctx, q, userID, now)
		if err != nil {
			return err
		}
		if err := ensure(ctx, q, userID, cur.AddDate(0, 1, 0)); err != nil {
			return err
		}
		out, err = detail(ctx, q, userID, id, t)
		return err
	})
	return out, err
}

// checkCategory requires an active expense category of the user.
func checkCategory(ctx context.Context, q *store.Queries, userID, id uuid.UUID) error {
	ref, err := q.LedgerCategoryRef(ctx, store.LedgerCategoryRefParams{UserID: userID, ID: id})
	if errors.Is(err, pgx.ErrNoRows) {
		return httpx.Validation(httpx.FieldError{Field: "category_id", Message: "category not found"})
	}
	if err != nil {
		return err
	}
	if ref.Kind != store.AccountTypeExpense {
		return httpx.NewError(http.StatusUnprocessableEntity, "category_kind_mismatch", "The category must be an expense category.")
	}
	if ref.Status != store.RecordStatusActive {
		return httpx.NewError(http.StatusUnprocessableEntity, "inactive_category", "The category is archived.")
	}
	return nil
}

// checkDefaultAccount requires an active everyday account of the user in the
// expense's currency (D42). The FK also enforces ownership and class.
func checkDefaultAccount(ctx context.Context, q *store.Queries, userID uuid.UUID, id *uuid.UUID) error {
	if id == nil {
		return nil
	}
	ref, err := q.LedgerFinancialAccountRef(ctx, store.LedgerFinancialAccountRefParams{UserID: userID, ID: *id})
	if errors.Is(err, pgx.ErrNoRows) {
		return httpx.Validation(httpx.FieldError{Field: "default_account_id", Message: "account not found"})
	}
	if err != nil {
		return err
	}
	switch {
	case ref.AccountClass != "liquid":
		return httpx.Validation(httpx.FieldError{Field: "default_account_id", Message: "must be an M-Pesa, bank or cash account"})
	case ref.Status != store.RecordStatusActive:
		return httpx.NewError(http.StatusUnprocessableEntity, "inactive_account", "The account is archived.")
	case ref.Currency != ledger.Currency:
		return httpx.Validation(httpx.FieldError{Field: "default_account_id", Message: "must be in the expense's currency"})
	}
	return nil
}

// Create registers a recurring expense and generates its payment records.
// No transaction is posted.
func (r *Repo) Create(ctx context.Context, userID uuid.UUID, idem idempotency.Request, in NewExpense, now time.Time, requestID string) (idempotency.Response, error) {
	return idempotency.Run(ctx, r.db, userID, idem, func(tx pgx.Tx) (idempotency.Result, error) {
		q := store.New(tx)
		t, cur, err := today(ctx, q, userID, now)
		if err != nil {
			return idempotency.Result{}, err
		}
		if err := checkCategory(ctx, q, userID, in.CategoryID); err != nil {
			return idempotency.Result{}, err
		}
		if err := checkDefaultAccount(ctx, q, userID, in.DefaultAccountID); err != nil {
			return idempotency.Result{}, err
		}
		start := FirstPeriod(t, in.DueDay)
		if in.FirstMonth != nil {
			start = *in.FirstMonth
			if start.Before(cur.AddDate(0, -maxMonthsBack, 0)) || start.After(cur.AddDate(0, maxMonthsAhead, 0)) {
				return idempotency.Result{}, httpx.Validation(httpx.FieldError{Field: "first_month",
					Message: "must be within 24 months back and 12 months ahead"})
			}
		}
		row, err := q.RecInsert(ctx, store.RecInsertParams{
			UserID: userID, Name: in.Name, Amount: in.Amount, Currency: ledger.Currency, CategoryID: in.CategoryID,
			Frequency: FrequencyMonthly, DueDay: int16(in.DueDay), StartMonth: start, Notes: in.Notes,
			RemindersEnabled: len(in.Reminders) > 0, ReminderDays: in.Reminders,
			DefaultAccountID: in.DefaultAccountID,
		})
		if err != nil {
			return idempotency.Result{}, err
		}
		through := cur.AddDate(0, 1, 0)
		if start.After(through) {
			through = start
		}
		if err := ensure(ctx, q, userID, through); err != nil {
			return idempotency.Result{}, err
		}
		if err := ledger.Audit(ctx, q, userID, "recurring_expense.created", "recurring_expense", row.ID, requestID,
			map[string]any{"after": toExpense(row)}); err != nil {
			return idempotency.Result{}, err
		}
		d, err := detail(ctx, q, userID, row.ID, t)
		if err != nil {
			return idempotency.Result{}, err
		}
		return idempotency.Result{Status: http.StatusCreated, Value: d, ResourceType: "recurring_expense", ResourceID: row.ID}, nil
	})
}

// refresh re-snapshots the unpaid records of def from period from on,
// setting them to status (pending, or skipped when paused).
func refresh(ctx context.Context, q *store.Queries, def store.RecurringExpense, from time.Time, onlyStatus, status string) error {
	rows, err := q.RecPayUnpaidFrom(ctx, store.RecPayUnpaidFromParams{UserID: def.UserID, RecurringExpenseID: def.ID, FromPeriod: from})
	if err != nil {
		return err
	}
	for _, p := range rows {
		if onlyStatus != "" && p.Status != onlyStatus {
			continue
		}
		if err := q.RecPayRefresh(ctx, store.RecPayRefreshParams{
			Name: def.Name, ExpectedAmount: def.Amount, CategoryID: def.CategoryID,
			DueDate: DueDate(p.PeriodStart, int(def.DueDay)), Status: status, UserID: def.UserID, ID: p.ID,
		}); err != nil {
			return err
		}
	}
	return nil
}

func lockVersion(ctx context.Context, q *store.Queries, userID, id uuid.UUID, version int64) (store.RecurringExpense, error) {
	cur, err := q.RecGetForUpdate(ctx, store.RecGetForUpdateParams{UserID: userID, ID: id})
	if err != nil {
		return cur, ledger.MapError(err)
	}
	if cur.Status == ExpenseRemoved {
		return cur, errRemoved
	}
	if cur.Version != version {
		return cur, ledger.VersionConflict
	}
	return cur, nil
}

// Update edits the definition. Unpaid records from the current period on
// take the new values; earlier and paid records keep their history.
func (r *Repo) Update(ctx context.Context, userID, id uuid.UUID, c Changes, now time.Time, requestID string) (ExpenseDetail, error) {
	var out ExpenseDetail
	err := ledger.InTx(ctx, r.db, func(tx pgx.Tx) error {
		q := store.New(tx)
		t, cur, err := today(ctx, q, userID, now)
		if err != nil {
			return err
		}
		before, err := lockVersion(ctx, q, userID, id, c.Version)
		if err != nil {
			return err
		}
		p := store.RecUpdateParams{Name: before.Name, Amount: before.Amount, CategoryID: before.CategoryID,
			DueDay: before.DueDay, Notes: before.Notes, ReminderDays: before.ReminderDays,
			DefaultAccountID: before.DefaultAccountID, UserID: userID, ID: id, Version: c.Version}
		if c.SetDefaultAccount {
			// Re-checked only when it changes, so an archived default can stay
			// while other fields are edited.
			if c.DefaultAccountID != nil && (before.DefaultAccountID == nil || *before.DefaultAccountID != *c.DefaultAccountID) {
				if err := checkDefaultAccount(ctx, q, userID, c.DefaultAccountID); err != nil {
					return err
				}
			}
			p.DefaultAccountID = c.DefaultAccountID
		}
		if c.Reminders != nil {
			p.ReminderDays = *c.Reminders
		}
		p.RemindersEnabled = len(p.ReminderDays) > 0
		if c.Name != nil {
			p.Name = *c.Name
		}
		if c.Amount != nil {
			p.Amount = *c.Amount
		}
		if c.CategoryID != nil && *c.CategoryID != before.CategoryID {
			if err := checkCategory(ctx, q, userID, *c.CategoryID); err != nil {
				return err
			}
			p.CategoryID = *c.CategoryID
		}
		if c.DueDay != nil {
			p.DueDay = int16(*c.DueDay)
		}
		if c.SetNotes {
			p.Notes = c.Notes
		}
		after, err := q.RecUpdate(ctx, p)
		if err != nil {
			return ledger.MapError(err)
		}
		if err := refresh(ctx, q, after, cur, StatusPending, StatusPending); err != nil {
			return err
		}
		if err := refresh(ctx, q, after, cur, StatusSkipped, StatusSkipped); err != nil {
			return err
		}
		if out, err = detail(ctx, q, userID, id, t); err != nil {
			return err
		}
		return ledger.Audit(ctx, q, userID, "recurring_expense.updated", "recurring_expense", id, requestID,
			map[string]any{"before": toExpense(before), "after": out.Expense})
	})
	return out, err
}

// SetStatus pauses or resumes. Pausing keeps the current period (it may
// still be owed) and skips unpaid later periods. Resuming starts again from
// the period of the next due date; skipped periods from then on are owed
// again. Periods entirely within the pause get no record.
func (r *Repo) SetStatus(ctx context.Context, userID, id uuid.UUID, version int64, status string, now time.Time, requestID string) (ExpenseDetail, error) {
	var out ExpenseDetail
	err := ledger.InTx(ctx, r.db, func(tx pgx.Tx) error {
		q := store.New(tx)
		t, cur, err := today(ctx, q, userID, now)
		if err != nil {
			return err
		}
		def, err := lockVersion(ctx, q, userID, id, version)
		if err != nil {
			return err
		}
		if def.Status == status {
			out, err = detail(ctx, q, userID, id, t)
			return err
		}
		generateFrom := def.GenerateFrom
		if status == "paused" {
			// Make sure everything owed up to now exists before pausing.
			if err := ensure(ctx, q, userID, cur); err != nil {
				return err
			}
		} else {
			generateFrom = FirstPeriod(t, int(def.DueDay))
		}
		updated, err := q.RecSetStatus(ctx, store.RecSetStatusParams{
			Status: status, GenerateFrom: generateFrom, UserID: userID, ID: id, Version: version,
		})
		if err != nil {
			return ledger.MapError(err)
		}
		if status == "paused" {
			err = refresh(ctx, q, updated, cur.AddDate(0, 1, 0), StatusPending, StatusSkipped)
		} else {
			err = refresh(ctx, q, updated, generateFrom, StatusSkipped, StatusPending)
			if err == nil {
				err = ensure(ctx, q, userID, cur.AddDate(0, 1, 0))
			}
		}
		if err != nil {
			return err
		}
		if out, err = detail(ctx, q, userID, id, t); err != nil {
			return err
		}
		action := "recurring_expense.paused"
		if status == "active" {
			action = "recurring_expense.resumed"
		}
		return ledger.Audit(ctx, q, userID, action, "recurring_expense", id, requestID, nil)
	})
	return out, err
}

// Month returns the payments of one month with its totals.
func (r *Repo) Month(ctx context.Context, userID uuid.UUID, month *time.Time, now time.Time) (MonthOverview, error) {
	var out MonthOverview
	err := ledger.InTx(ctx, r.db, func(tx pgx.Tx) error {
		q := store.New(tx)
		t, cur, err := today(ctx, q, userID, now)
		if err != nil {
			return err
		}
		m := cur
		if month != nil {
			m = *month
		}
		if m.After(cur.AddDate(0, maxMonthsAhead, 0)) {
			return errMonthTooFar
		}
		through := cur.AddDate(0, 1, 0)
		if m.After(through) {
			through = m
		}
		if err := ensure(ctx, q, userID, through); err != nil {
			return err
		}
		ps, err := payments(ctx, q, store.RecPayListParams{UserID: userID, PeriodStart: &m}, t)
		if err != nil {
			return err
		}
		sort.SliceStable(ps, func(i, j int) bool { return ps[i].DueDate < ps[j].DueDate })
		out = MonthOverview{Month: FormatMonth(m), Currency: ledger.Currency, Today: ledger.FormatDate(t),
			Totals: totals(ps), Payments: ps}
		return nil
	})
	return out, err
}

// Pay confirms a payment: it posts one expense transaction from the chosen
// everyday account through the ledger and links it, in one DB transaction
// guarded by the Idempotency-Key. The record is locked, so a second tap with
// a new key gets 409 already_paid instead of a second expense.
func (r *Repo) Pay(ctx context.Context, userID, id uuid.UUID, idem idempotency.Request, in NewPayment, now time.Time, requestID string) (idempotency.Response, error) {
	return idempotency.Run(ctx, r.db, userID, idem, func(tx pgx.Tx) (idempotency.Result, error) {
		q := store.New(tx)
		t, _, err := today(ctx, q, userID, now)
		if err != nil {
			return idempotency.Result{}, err
		}
		p, err := q.RecPayGetForUpdate(ctx, store.RecPayGetForUpdateParams{UserID: userID, ID: id})
		if err != nil {
			return idempotency.Result{}, ledger.MapError(err)
		}
		switch p.Status {
		case StatusSkipped:
			return idempotency.Result{}, errSkipped
		case StatusCancelled:
			return idempotency.Result{}, errCancelled
		case StatusPaid:
			st, err := q.RecPayTransactionStatus(ctx, store.RecPayTransactionStatusParams{UserID: userID, ID: *p.TransactionID})
			if err != nil {
				return idempotency.Result{}, err
			}
			if st == store.TransactionStatusPosted {
				return idempotency.Result{}, errAlreadyPaid
			}
			// The earlier payment was reversed: it may be paid again,
			// unless the expense has been removed since.
			exp, err := q.RecGet(ctx, store.RecGetParams{UserID: userID, ID: p.RecurringExpenseID})
			if err != nil {
				return idempotency.Result{}, err
			}
			if exp.Status == ExpenseRemoved {
				return idempotency.Result{}, errCancelled
			}
		}
		date, err := transactions.ResolveDate(ctx, q, userID, in.Date, now)
		if err != nil {
			return idempotency.Result{}, err
		}
		amount := p.ExpectedAmount
		if in.Amount != nil {
			amount = *in.Amount
		}
		category := p.CategoryID
		if in.CategoryID != nil {
			category = *in.CategoryID
		}
		account := in.AccountID
		shape := transactions.Shape{Amount: amount, AccountID: &account, CategoryID: &category}
		txID, err := ledger.Post(ctx, q, ledger.Record{
			UserID: userID, Type: ledger.TypeExpense, Date: date, Description: p.Name, Notes: in.Notes,
			Legs: transactions.Legs(ledger.TypeExpense, shape), RequestID: requestID,
		})
		if err != nil {
			return idempotency.Result{}, err
		}
		if err := q.RecPayMarkPaid(ctx, store.RecPayMarkPaidParams{
			PaidAmount: &amount, PaymentDate: &date, FinancialAccountID: &account, TransactionID: &txID,
			UserID: userID, ID: id,
		}); err != nil {
			return idempotency.Result{}, err
		}
		rows, err := q.RecPayList(ctx, store.RecPayListParams{UserID: userID, ID: &id})
		if err != nil || len(rows) != 1 {
			return idempotency.Result{}, errors.Join(err, errors.New("recurring: payment not found after update"))
		}
		out := toPayment(rows[0], t)
		if err := ledger.Audit(ctx, q, userID, "recurring_payment.paid", "recurring_payment", id, requestID,
			map[string]any{"after": out}); err != nil {
			return idempotency.Result{}, err
		}
		return idempotency.Result{Status: http.StatusOK, Value: out, ResourceType: "recurring_payment", ResourceID: id}, nil
	})
}

// Remove soft-deletes a recurring expense (D38): it becomes 'removed'
// (final), generates nothing more and its unpaid records are cancelled.
// Paid records and their expense transactions are kept unchanged; nothing
// is deleted and the ledger isn't touched.
func (r *Repo) Remove(ctx context.Context, userID, id uuid.UUID, version int64, now time.Time, requestID string) (ExpenseDetail, error) {
	var out ExpenseDetail
	err := ledger.InTx(ctx, r.db, func(tx pgx.Tx) error {
		q := store.New(tx)
		t, _, err := today(ctx, q, userID, now)
		if err != nil {
			return err
		}
		if _, err := lockVersion(ctx, q, userID, id, version); err != nil {
			return err
		}
		if _, err := q.RecRemove(ctx, store.RecRemoveParams{UserID: userID, ID: id, Version: version}); err != nil {
			return ledger.MapError(err)
		}
		cancelled, err := q.RecPayCancelUnpaid(ctx, store.RecPayCancelUnpaidParams{UserID: userID, RecurringExpenseID: id})
		if err != nil {
			return err
		}
		if out, err = detail(ctx, q, userID, id, t); err != nil {
			return err
		}
		return ledger.Audit(ctx, q, userID, "recurring_expense.removed", "recurring_expense", id, requestID,
			map[string]any{"cancelled_payments": cancelled})
	})
	return out, err
}

// Upcoming returns unpaid payments due from today through today+days of
// active expenses with reminders on, generating records as needed.
func (r *Repo) Upcoming(ctx context.Context, userID uuid.UUID, days int, now time.Time) (Upcoming, error) {
	var out Upcoming
	err := ledger.InTx(ctx, r.db, func(tx pgx.Tx) error {
		q := store.New(tx)
		t, cur, err := today(ctx, q, userID, now)
		if err != nil {
			return err
		}
		through := t.AddDate(0, 0, days)
		genThrough := MonthStart(through)
		if next := cur.AddDate(0, 1, 0); next.After(genThrough) {
			genThrough = next
		}
		if err := ensure(ctx, q, userID, genThrough); err != nil {
			return err
		}
		rows, err := q.RecPayUpcoming(ctx, store.RecPayUpcomingParams{UserID: userID, FromDate: t, ThroughDate: through})
		if err != nil {
			return err
		}
		out = Upcoming{Today: ledger.FormatDate(t), Through: ledger.FormatDate(through), Payments: make([]Payment, 0, len(rows))}
		for _, row := range rows {
			p := toPayment(store.RecPayListRow(row), t)
			if p.Status == StatusPending || p.Status == StatusOverdue {
				out.Payments = append(out.Payments, p)
			}
		}
		return nil
	})
	return out, err
}
