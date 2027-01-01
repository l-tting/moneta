// Package recurring manages recurring expenses (bills such as rent, internet
// or Netflix) and their payment records, one per billing period (D34–D37).
//
// Accounting rule: nothing here touches the ledger except Pay. Creating or
// editing a recurring expense and generating its payment records are
// bookkeeping of obligations only; balances, spending and available-to-spend
// change when, and only when, the user confirms a payment, which posts an
// ordinary expense transaction through internal/ledger and links it.
//
// Payment records are generated idempotently (one per expense and period,
// enforced by a unique key) whenever the API reads them and by a periodic
// server-side generator, so history never depends on when the app is opened.
// "Overdue" is derived from the due date and the user's local today.
package recurring

import (
	"net/http"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/google/uuid"

	"github.com/l-tting/moneta/backend/internal/httpx"
	"github.com/l-tting/moneta/backend/internal/ledger"
	"github.com/l-tting/moneta/backend/internal/store"
)

// Frequencies. Only monthly is supported; the schedule functions below are
// the single place a new frequency would add its period arithmetic.
const FrequencyMonthly = "monthly"

// Payment statuses as returned by the API. Stored statuses are pending, paid
// and skipped; overdue is derived; a paid record whose transaction was
// reversed is pending (or overdue) again.
const (
	StatusPending = "pending"
	StatusOverdue = "overdue"
	StatusPaid    = "paid"
	StatusSkipped = "skipped"
	// StatusCancelled: the expense was removed before this was paid.
	StatusCancelled = "cancelled"
)

// Expense statuses.
const (
	ExpenseActive  = "active"
	ExpensePaused  = "paused"
	ExpenseRemoved = "removed"
)

// Reminder window: the device is given unpaid payments due within this many
// days (default) to schedule local notifications for (D39).
const (
	defaultReminderDays = 45
	maxReminderDays     = 92
)

// Generation window: payment records exist up to this many periods ahead of
// the current one, and a first billing period may be at most this far back.
const (
	maxMonthsAhead = 12
	maxMonthsBack  = 24
)

// ---------------------------------------------------------------- schedule

// MonthStart returns the first day of d's month (dates are midnight UTC).
func MonthStart(d time.Time) time.Time {
	return time.Date(d.Year(), d.Month(), 1, 0, 0, 0, 0, time.UTC)
}

// DueDate is the due date in the monthly period starting at period: the due
// day, or the month's last day when the month is shorter (31 → 30 April,
// 28 or 29 February in leap years).
func DueDate(period time.Time, dueDay int) time.Time {
	last := period.AddDate(0, 1, -1).Day()
	if dueDay > last {
		dueDay = last
	}
	return time.Date(period.Year(), period.Month(), dueDay, 0, 0, 0, 0, time.UTC)
}

// FirstPeriod is the period of the next due date on or after today.
func FirstPeriod(today time.Time, dueDay int) time.Time {
	m := MonthStart(today)
	if today.After(DueDate(m, dueDay)) {
		return m.AddDate(0, 1, 0)
	}
	return m
}

// Periods lists the period starts from..through inclusive.
func Periods(from, through time.Time) []time.Time {
	var out []time.Time
	for m := MonthStart(from); !m.After(through); m = m.AddDate(0, 1, 0) {
		out = append(out, m)
	}
	return out
}

// ParseMonth parses "YYYY-MM" to the month's first day.
func ParseMonth(s string) (time.Time, bool) {
	if len(s) != 7 {
		return time.Time{}, false
	}
	m, err := time.ParseInLocation("2006-01", s, time.UTC)
	return m, err == nil
}

// FormatMonth formats a period start as "YYYY-MM".
func FormatMonth(t time.Time) string { return t.Format("2006-01") }

// EffectiveStatus derives the status shown to the user. expenseRemoved
// marks records of a removed expense: anything not paid is cancelled.
func EffectiveStatus(stored string, txStatus store.NullTransactionStatus, due, today time.Time, expenseRemoved bool) string {
	switch {
	case stored == StatusSkipped:
		return StatusSkipped
	case stored == StatusCancelled:
		return StatusCancelled
	case stored == StatusPaid && txStatus.Valid && txStatus.TransactionStatus == store.TransactionStatusPosted:
		return StatusPaid
	case expenseRemoved:
		// A reversed payment of a removed expense isn't owed any more.
		return StatusCancelled
	case due.Before(today):
		return StatusOverdue
	default:
		return StatusPending
	}
}

// ---------------------------------------------------------------- API types

// NextPayment summarizes an expense's earliest unpaid payment.
type NextPayment struct {
	ID             uuid.UUID `json:"id"`
	DueDate        string    `json:"due_date"`
	ExpectedAmount int64     `json:"expected_amount"`
	Status         string    `json:"status"`
}

// Expense is the API representation (openapi: RecurringExpense).
type Expense struct {
	ID         uuid.UUID  `json:"id"`
	Name       string     `json:"name"`
	Amount     int64      `json:"amount"`
	Currency   string     `json:"currency"`
	CategoryID uuid.UUID  `json:"category_id"`
	Frequency  string     `json:"frequency"`
	DueDay     int        `json:"due_day"`
	StartMonth string     `json:"start_month"`
	Status     string     `json:"status"`
	PausedAt   *time.Time `json:"paused_at"`
	Notes      *string    `json:"notes"`
	// RemindersEnabled: the user wants reminders 7 and 3 days before each
	// due date (scheduled as local notifications on the device).
	RemindersEnabled bool `json:"reminders_enabled"`
	// ReminderDays: which reminders are on, days before the due date
	// (any of 7 and 3; empty = none). D40.
	ReminderDays []int `json:"reminder_days"`
	// DefaultAccountID: the everyday account the user usually pays this
	// from (D42). A preference for preselecting; never posts anything.
	DefaultAccountID *uuid.UUID   `json:"default_account_id"`
	RemovedAt        *time.Time   `json:"removed_at"`
	NextPayment      *NextPayment `json:"next_payment"`
	CreatedAt        time.Time    `json:"created_at"`
	UpdatedAt        time.Time    `json:"updated_at"`
	Version          int64        `json:"version"`
}

// Payment is one billing period's record (openapi: RecurringPayment).
type Payment struct {
	ID                 uuid.UUID  `json:"id"`
	RecurringExpenseID uuid.UUID  `json:"recurring_expense_id"`
	Name               string     `json:"name"`
	Month              string     `json:"month"`
	DueDate            string     `json:"due_date"`
	ExpectedAmount     int64      `json:"expected_amount"`
	Currency           string     `json:"currency"`
	CategoryID         uuid.UUID  `json:"category_id"`
	Status             string     `json:"status"`
	PaidAmount         *int64     `json:"paid_amount"`
	PaymentDate        *string    `json:"payment_date"`
	AccountID          *uuid.UUID `json:"account_id"`
	TransactionID      *uuid.UUID `json:"transaction_id"`
	// ReminderDays is the expense's current reminder choice (D40).
	ReminderDays []int `json:"reminder_days"`
	// DefaultAccountID is the expense's current default "Paid from"
	// account (D42), so the app can preselect it when paying.
	DefaultAccountID *uuid.UUID `json:"default_account_id"`
	Version          int64      `json:"version"`
}

// ExpenseDetail is an expense with its full payment history, newest first.
type ExpenseDetail struct {
	Expense
	Payments []Payment `json:"payments"`
}

// MonthTotals are a month's figures (expected excludes skipped periods).
type MonthTotals struct {
	Expected int64 `json:"expected"`
	Paid     int64 `json:"paid"`
	Pending  int64 `json:"pending"`
	Overdue  int64 `json:"overdue"`
}

// MonthOverview is the body of GET /recurring-payments (openapi: RecurringMonth).
type MonthOverview struct {
	Month    string      `json:"month"`
	Currency string      `json:"currency"`
	Today    string      `json:"today"`
	Totals   MonthTotals `json:"totals"`
	Payments []Payment   `json:"payments"`
}

func toPayment(r store.RecPayListRow, today time.Time) Payment {
	p := Payment{
		ID: r.ID, RecurringExpenseID: r.RecurringExpenseID, Name: r.Name, Month: FormatMonth(r.PeriodStart),
		DueDate: ledger.FormatDate(r.DueDate), ExpectedAmount: r.ExpectedAmount, Currency: r.Currency,
		CategoryID: r.CategoryID, Version: r.Version, ReminderDays: days(r.ReminderDays),
		DefaultAccountID: r.DefaultAccountID,
		Status:           EffectiveStatus(r.Status, r.TransactionStatus, r.DueDate, today, r.ExpenseStatus == ExpenseRemoved),
	}
	if p.Status == StatusPaid {
		// Current values of the linked expense (reflects corrections).
		p.TransactionID = r.TransactionID
		p.AccountID = r.TransactionAccountID
		if r.TransactionAccountAmount != nil {
			paid := -*r.TransactionAccountAmount
			p.PaidAmount = &paid
		}
		if r.TransactionDate != nil {
			d := ledger.FormatDate(*r.TransactionDate)
			p.PaymentDate = &d
		}
	}
	return p
}

func totals(ps []Payment) MonthTotals {
	var t MonthTotals
	for _, p := range ps {
		if p.Status == StatusSkipped || p.Status == StatusCancelled {
			continue
		}
		t.Expected += p.ExpectedAmount
		switch p.Status {
		case StatusPaid:
			if p.PaidAmount != nil {
				t.Paid += *p.PaidAmount
			}
		case StatusOverdue:
			t.Overdue += p.ExpectedAmount
		default:
			t.Pending += p.ExpectedAmount
		}
	}
	return t
}

func toExpense(r store.RecurringExpense) Expense {
	return Expense{
		ID: r.ID, Name: r.Name, Amount: r.Amount, Currency: r.Currency, CategoryID: r.CategoryID,
		Frequency: r.Frequency, DueDay: int(r.DueDay), StartMonth: FormatMonth(r.StartMonth), Status: r.Status,
		PausedAt: r.PausedAt, Notes: r.Notes, RemindersEnabled: r.RemindersEnabled, ReminderDays: days(r.ReminderDays),
		DefaultAccountID: r.DefaultAccountID, RemovedAt: r.RemovedAt,
		CreatedAt: r.CreatedAt, UpdatedAt: r.UpdatedAt, Version: r.Version,
	}
}

// ---------------------------------------------------------------- requests

// CreateRequest is the body of POST /recurring-expenses.
type CreateRequest struct {
	Name       string     `json:"name"`
	Amount     *int64     `json:"amount"`
	Currency   *string    `json:"currency,omitempty"`
	CategoryID *uuid.UUID `json:"category_id"`
	Frequency  *string    `json:"frequency,omitempty"`
	DueDay     *int       `json:"due_day"`
	FirstMonth *string    `json:"first_month,omitempty"`
	Notes      *string    `json:"notes,omitempty"`
	// RemindersEnabled defaults to true (both reminders). ReminderDays, when
	// given, chooses reminders individually and takes precedence.
	RemindersEnabled *bool  `json:"reminders_enabled,omitempty"`
	ReminderDays     *[]int `json:"reminder_days,omitempty"`
	// DefaultAccountID: optional default "Paid from" account (D42).
	DefaultAccountID *uuid.UUID `json:"default_account_id,omitempty"`
}

// UpdateRequest is the body of PATCH /recurring-expenses/{id}; absent fields
// keep their values.
type UpdateRequest struct {
	Name       *string              `json:"name"`
	Amount     *int64               `json:"amount"`
	CategoryID *uuid.UUID           `json:"category_id"`
	DueDay     *int                 `json:"due_day"`
	Notes      ledger.Patch[string] `json:"notes"`
	// RemindersEnabled turns both reminders on or off; ReminderDays chooses
	// them individually and takes precedence.
	RemindersEnabled *bool  `json:"reminders_enabled"`
	ReminderDays     *[]int `json:"reminder_days"`
	// DefaultAccountID sets the default "Paid from" account; null clears it.
	DefaultAccountID ledger.Patch[uuid.UUID] `json:"default_account_id"`
	Version          *int64                  `json:"version"`
}

// VersionRequest is the body of pause/resume.
type VersionRequest struct {
	Version *int64 `json:"version"`
}

// PayRequest is the body of POST /recurring-payments/{id}/pay.
type PayRequest struct {
	AccountID   *uuid.UUID `json:"account_id"`
	Amount      *int64     `json:"amount,omitempty"`
	PaymentDate *string    `json:"payment_date,omitempty"`
	CategoryID  *uuid.UUID `json:"category_id,omitempty"`
	Notes       *string    `json:"notes,omitempty"`
}

// NewExpense is a validated creation request.
type NewExpense struct {
	Name       string
	Amount     int64
	CategoryID uuid.UUID
	DueDay     int
	FirstMonth *time.Time // nil = the period of the next due date
	Notes      *string
	Reminders  []int16
	// DefaultAccountID: nil = no default.
	DefaultAccountID *uuid.UUID
}

// Changes is a validated update; nil fields are unchanged.
type Changes struct {
	Name       *string
	Amount     *int64
	CategoryID *uuid.UUID
	DueDay     *int
	SetNotes   bool
	Notes      *string
	Reminders  *[]int16 // nil = unchanged
	// SetDefaultAccount: DefaultAccountID replaces the default (nil clears).
	SetDefaultAccount bool
	DefaultAccountID  *uuid.UUID
	Version           int64
}

// NewPayment is a validated payment confirmation.
type NewPayment struct {
	AccountID  uuid.UUID
	Amount     *int64 // nil = the expected amount
	Date       *time.Time
	CategoryID *uuid.UUID // nil = the record's category
	Notes      *string
}

type errs []httpx.FieldError

func (e *errs) add(f, m string) { *e = append(*e, httpx.FieldError{Field: f, Message: m}) }
func (e errs) err() error {
	if len(e) == 0 {
		return nil
	}
	return httpx.Validation(e...)
}

func checkName(e *errs, v string) string {
	n := strings.TrimSpace(v)
	if l := utf8.RuneCountInString(n); l < 1 || l > 100 {
		e.add("name", "must be 1–100 characters")
	}
	return n
}

func checkAmount(e *errs, field string, v int64) {
	if v < 1 || v > ledger.MaxAmount {
		e.add(field, "must be between 1 and 10^15 minor units")
	}
}

func checkDueDay(e *errs, v int) {
	if v < 1 || v > 31 {
		e.add("due_day", "must be a day of the month (1–31)")
	}
}

func checkNotes(e *errs, v *string) *string {
	if v == nil {
		return nil
	}
	t := strings.TrimSpace(*v)
	if utf8.RuneCountInString(t) > 5000 {
		e.add("notes", "must be at most 5000 characters")
	}
	if t == "" {
		return nil
	}
	return &t
}

// ValidateCreate checks a creation request.
func ValidateCreate(req CreateRequest) (NewExpense, error) {
	var e errs
	out := NewExpense{Name: checkName(&e, req.Name)}
	if req.Amount == nil {
		e.add("amount", "is required")
	} else {
		checkAmount(&e, "amount", *req.Amount)
		out.Amount = *req.Amount
	}
	if req.CategoryID == nil {
		e.add("category_id", "is required")
	} else {
		out.CategoryID = *req.CategoryID
	}
	if req.Frequency != nil && *req.Frequency != FrequencyMonthly {
		e.add("frequency", "only monthly is supported")
	}
	if req.DueDay == nil {
		e.add("due_day", "is required")
	} else {
		checkDueDay(&e, *req.DueDay)
		out.DueDay = *req.DueDay
	}
	if req.FirstMonth != nil {
		m, ok := ParseMonth(*req.FirstMonth)
		if !ok {
			e.add("first_month", "must be a month (YYYY-MM)")
		} else {
			out.FirstMonth = &m
		}
	}
	out.Notes = checkNotes(&e, req.Notes)
	out.DefaultAccountID = req.DefaultAccountID
	out.Reminders = reminderChoice(&e, req.ReminderDays, req.RemindersEnabled)
	if out.Reminders == nil {
		out.Reminders = append([]int16(nil), AllReminderDays...)
	}
	if err := e.err(); err != nil {
		return NewExpense{}, err
	}
	if req.Currency != nil && *req.Currency != ledger.Currency {
		return NewExpense{}, httpx.NewError(http.StatusUnprocessableEntity, "unsupported_currency", "Only KES is supported.")
	}
	return out, nil
}

// ValidateUpdate checks an update request.
func ValidateUpdate(req UpdateRequest) (Changes, error) {
	var e errs
	c := Changes{Amount: req.Amount, CategoryID: req.CategoryID, DueDay: req.DueDay, SetNotes: req.Notes.Set,
		SetDefaultAccount: req.DefaultAccountID.Set, DefaultAccountID: req.DefaultAccountID.Value}
	if r := reminderChoice(&e, req.ReminderDays, req.RemindersEnabled); r != nil {
		c.Reminders = &r
	}
	if req.Version == nil {
		e.add("version", "is required")
	} else {
		c.Version = *req.Version
	}
	if req.Name != nil {
		n := checkName(&e, *req.Name)
		c.Name = &n
	}
	if req.Amount != nil {
		checkAmount(&e, "amount", *req.Amount)
	}
	if req.DueDay != nil {
		checkDueDay(&e, *req.DueDay)
	}
	c.Notes = checkNotes(&e, req.Notes.Value)
	return c, e.err()
}

// ValidatePay checks a payment confirmation.
func ValidatePay(req PayRequest) (NewPayment, error) {
	var e errs
	var p NewPayment
	if req.AccountID == nil {
		e.add("account_id", "is required")
	} else {
		p.AccountID = *req.AccountID
	}
	if req.Amount != nil {
		checkAmount(&e, "amount", *req.Amount)
		p.Amount = req.Amount
	}
	if req.PaymentDate != nil {
		d, err := ledger.ParseDate(*req.PaymentDate)
		if err != nil {
			e.add("payment_date", "must be a date (YYYY-MM-DD)")
		} else {
			p.Date = &d
		}
	}
	p.CategoryID = req.CategoryID
	p.Notes = checkNotes(&e, req.Notes)
	return p, e.err()
}

// Upcoming lists unpaid payments the device should remind the user about
// (openapi: RecurringUpcoming).
type Upcoming struct {
	Today    string    `json:"today"`
	Through  string    `json:"through"`
	Payments []Payment `json:"payments"`
}

// AllReminderDays are the supported reminders, in days before the due date.
var AllReminderDays = []int16{7, 3}

// reminderChoice resolves the requested reminders: reminder_days if given
// (validated, deduplicated, 7 before 3), else reminders_enabled (all or
// none), else nil (no change / default).
func reminderChoice(e *errs, list *[]int, enabled *bool) []int16 {
	if list != nil {
		seen := map[int]bool{}
		for _, d := range *list {
			if d != 7 && d != 3 {
				e.add("reminder_days", "each value must be 7 or 3")
				return nil
			}
			seen[d] = true
		}
		out := []int16{}
		for _, d := range AllReminderDays {
			if seen[int(d)] {
				out = append(out, d)
			}
		}
		return out
	}
	if enabled != nil {
		if *enabled {
			return append([]int16(nil), AllReminderDays...)
		}
		return []int16{}
	}
	return nil
}

func days(v []int16) []int {
	out := make([]int, 0, len(v))
	for _, d := range v {
		out = append(out, int(d))
	}
	return out
}
