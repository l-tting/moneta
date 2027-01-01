package tests

import (
	"context"
	"net/http"
	"sync"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/l-tting/moneta/backend/internal/recurring"
)

// Recurring expenses (D34–D37). Dates are relative to the user's today
// (Africa/Nairobi), so these tests hold on any day: due day 31 always falls
// on or after today in the current month (pending), and earlier months are
// overdue.

func month(t time.Time, add int) string {
	return time.Date(t.Year(), t.Month(), 1, 0, 0, 0, 0, time.UTC).AddDate(0, add, 0).Format("2006-01")
}

func lastDay(t time.Time, add int) string {
	m := time.Date(t.Year(), t.Month(), 1, 0, 0, 0, 0, time.UTC).AddDate(0, add, 0)
	return m.AddDate(0, 1, -1).Format("2006-01-02")
}

func (u *user) createRecurring(body map[string]any) map[string]any {
	u.e.t.Helper()
	r := u.mustOK(u.idem("POST", "/api/v1/recurring-expenses", body), 201, "create recurring")
	requireFields(u.e.t, "RecurringExpenseDetail", r.Body, "id", "name", "amount", "currency", "category_id",
		"frequency", "due_day", "start_month", "status", "next_payment", "version", "payments")
	return r.Body
}

func (u *user) recurringMonth(m string) resp {
	u.e.t.Helper()
	r := u.mustOK(u.get("/api/v1/recurring-payments?month="+m), 200, "recurring month "+m)
	requireFields(u.e.t, "RecurringMonth", r.Body, "month", "currency", "today", "totals", "payments")
	return r
}

func paymentFor(t *testing.T, r resp, expenseID string) map[string]any {
	t.Helper()
	for _, p := range r.list("payments") {
		if p["recurring_expense_id"] == expenseID {
			return p
		}
	}
	t.Fatalf("no payment for %s in %s", expenseID, r.Raw)
	return nil
}

func totalsOf(r resp) [4]int64 {
	tot, _ := r.Body["totals"].(map[string]any)
	return [4]int64{num(tot["expected"]), num(tot["paid"]), num(tot["pending"]), num(tot["overdue"])}
}

func (e *e2e) paymentRows(t *testing.T, expenseID string) int {
	t.Helper()
	var n int
	if err := e.pool.QueryRow(context.Background(),
		`SELECT count(*) FROM recurring_payments WHERE recurring_expense_id = $1`, expenseID).Scan(&n); err != nil {
		t.Fatal(err)
	}
	return n
}

func TestE2ERecurringNoLedgerEffectUntilPaid(t *testing.T) {
	e := newE2E(t)
	u := e.register(t)
	mpesa := u.createAccount("M-Pesa", "mpesa", 5_000_000)
	subs := u.categoryID("expense", "Subscriptions")
	now := today()

	// Netflix, KES 1,100, due on the 31st (last day in short months), from two months ago.
	nf := u.createRecurring(map[string]any{"name": "Netflix", "amount": 110_000, "category_id": subs,
		"due_day": 31, "first_month": month(now, -2), "notes": "Family plan"})
	id := nf["id"].(string)
	if nf["frequency"] != "monthly" || num(nf["due_day"]) != 31 || nf["status"] != "active" || nf["currency"] != "KES" {
		t.Errorf("created = %v", nf)
	}

	// Records for every month from the first through next month; nothing posted.
	if got := e.paymentRows(t, id); got != 4 {
		t.Errorf("generated %d records, want 4 (m-2..m+1)", got)
	}
	if n := len(u.mustOK(u.get("/api/v1/transactions?type=expense"), 200, "tx").list("transactions")); n != 0 {
		t.Errorf("creating a recurring expense posted %d expenses", n)
	}
	if u.balance(mpesa["id"].(string)) != 5_000_000 {
		t.Error("unpaid bill reduced a balance")
	}
	d := u.dashboard()
	if d.num("monthly_expenses") != 0 || d.num("available_to_spend") != 5_000_000 {
		t.Errorf("unpaid bills changed the dashboard: %s", d.Raw)
	}

	// Repeated reads and the generator never duplicate records.
	for i := 0; i < 3; i++ {
		u.recurringMonth(month(now, 0))
		u.mustOK(u.get("/api/v1/recurring-expenses"), 200, "list")
	}
	userID := uuid.MustParse(u.ID)
	repo := recurring.NewRepo(e.pool)
	for i := 0; i < 2; i++ {
		if err := repo.EnsureUser(context.Background(), userID, time.Now()); err != nil {
			t.Fatal(err)
		}
	}
	var wg sync.WaitGroup
	for i := 0; i < 5; i++ {
		wg.Add(1)
		go func() { defer wg.Done(); _ = repo.EnsureUser(context.Background(), userID, time.Now()) }()
	}
	wg.Wait()
	if got := e.paymentRows(t, id); got != 4 {
		t.Errorf("after repeated generation: %d records, want 4", got)
	}

	// Statuses: earlier months overdue, this month pending (due on its last day).
	old := u.recurringMonth(month(now, -2))
	p := paymentFor(t, old, id)
	if p["status"] != "overdue" || p["due_date"] != lastDay(now, -2) || num(p["expected_amount"]) != 110_000 {
		t.Errorf("m-2 payment = %v", p)
	}
	cur := u.recurringMonth(month(now, 0))
	if p := paymentFor(t, cur, id); p["status"] != "pending" || p["due_date"] != lastDay(now, 0) {
		t.Errorf("current payment = %v", p)
	}
	if totalsOf(cur) != [4]int64{110_000, 0, 110_000, 0} {
		t.Errorf("current totals = %v", totalsOf(cur))
	}
	if totalsOf(old) != [4]int64{110_000, 0, 0, 110_000} {
		t.Errorf("old totals = %v", totalsOf(old))
	}
	// Months further ahead are generated on demand; beyond 12 months refused.
	ahead := u.recurringMonth(month(now, 5))
	if len(ahead.list("payments")) != 1 {
		t.Errorf("m+5: %s", ahead.Raw)
	}
	expectErr(t, u.get("/api/v1/recurring-payments?month="+month(now, 13)), 400, "invalid_parameter")
	expectErr(t, u.get("/api/v1/recurring-payments?month=2026-13"), 400, "invalid_parameter")
	// Before the first month there is nothing.
	if n := len(u.recurringMonth(month(now, -3)).list("payments")); n != 0 {
		t.Errorf("m-3 has %d payments", n)
	}

	// Default first month: the month of the next due date.
	rent := u.createRecurring(map[string]any{"name": "Rent", "amount": 2_500_000, "category_id": u.categoryID("expense", "Housing"), "due_day": 1})
	wantStart := month(now, 1)
	if now.Day() == 1 {
		wantStart = month(now, 0)
	}
	if rent["start_month"] != wantStart {
		t.Errorf("rent start = %v, want %s", rent["start_month"], wantStart)
	}
	ledgerSumsToZero(t, e, u.ID)
}

func TestE2ERecurringPayment(t *testing.T) {
	e := newE2E(t)
	u := e.register(t)
	mpesa := u.createAccount("M-Pesa", "mpesa", 5_000_000)
	bank := u.createAccount("Bank", "bank", 1_000_000)
	mpesaID := mpesa["id"].(string)
	subs := u.categoryID("expense", "Subscriptions")
	now := today()
	nf := u.createRecurring(map[string]any{"name": "Netflix", "amount": 110_000, "category_id": subs,
		"due_day": 31, "first_month": month(now, -1)})
	id := nf["id"].(string)
	last := paymentFor(t, u.recurringMonth(month(now, -1)), id)
	payID := last["id"].(string)
	path := "/api/v1/recurring-payments/" + payID + "/pay"

	// Validation before anything is posted.
	expectErr(t, u.idem("POST", path, map[string]any{}), 422, "validation_failed")
	inv := u.createInvestment(map[string]any{"name": "MMF", "kind": "mmf", "initial_contribution": 100})
	expectErr(t, u.idem("POST", path, map[string]any{"account_id": inv["id"]}), 422, "validation_failed")
	expectErr(t, u.idem("POST", path, map[string]any{"account_id": mpesaID,
		"payment_date": today().AddDate(0, 0, 2).Format("2006-01-02")}), 422, "future_date")

	// Pay with an adjusted amount, from M-Pesa, dated today.
	key := map[string]string{"Idempotency-Key": uuid.NewString()}
	body := map[string]any{"account_id": mpesaID, "amount": 120_000, "notes": "Price went up"}
	first := e.request("POST", path, u.Token, body, key)
	if first.Status != 200 || first.str("status") != "paid" || first.num("paid_amount") != 120_000 ||
		first.str("account_id") != mpesaID || first.str("payment_date") != today().Format("2006-01-02") {
		t.Fatalf("pay = %d %s", first.Status, first.Raw)
	}
	txID := first.str("transaction_id")
	// Retry with the same key replays; a second tap with a new key is refused.
	replay := e.request("POST", path, u.Token, body, key)
	if replay.Status != 200 || replay.str("transaction_id") != txID {
		t.Errorf("replay = %s", replay.Raw)
	}
	expectErr(t, u.idem("POST", path, map[string]any{"account_id": mpesaID}), 409, "already_paid")

	// Exactly one expense, posted through the ledger.
	tx := u.mustOK(u.get("/api/v1/transactions/"+txID), 200, "payment tx").Body
	if tx["type"] != "expense" || num(tx["amount"]) != 120_000 || tx["account_id"] != mpesaID ||
		tx["category_id"] != subs || tx["description"] != "Netflix" {
		t.Errorf("payment transaction = %v", tx)
	}
	if n := len(u.mustOK(u.get("/api/v1/transactions?type=expense"), 200, "tx").list("transactions")); n != 1 {
		t.Errorf("%d expenses after paying once", n)
	}
	if u.balance(mpesaID) != 4_880_000 {
		t.Errorf("M-Pesa = %d, want 4,880,000", u.balance(mpesaID))
	}
	m := u.recurringMonth(month(now, -1))
	if totalsOf(m) != [4]int64{110_000, 120_000, 0, 0} {
		t.Errorf("totals after paying = %v", totalsOf(m))
	}

	// Concurrent taps on another month (different keys): one payment only.
	curPay := paymentFor(t, u.recurringMonth(month(now, 0)), id)["id"].(string)
	var wg sync.WaitGroup
	codes := make(chan int, 6)
	for i := 0; i < 6; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			r := e.request("POST", "/api/v1/recurring-payments/"+curPay+"/pay", u.Token,
				map[string]any{"account_id": bank["id"]}, map[string]string{"Idempotency-Key": uuid.NewString()})
			codes <- r.Status
		}()
	}
	wg.Wait()
	close(codes)
	ok := 0
	for c := range codes {
		if c == http.StatusOK {
			ok++
		} else if c != http.StatusConflict {
			t.Errorf("concurrent pay status %d", c)
		}
	}
	if ok != 1 || u.balance(bank["id"].(string)) != 1_000_000-110_000 {
		t.Errorf("concurrent pays: %d succeeded, bank = %d", ok, u.balance(bank["id"].(string)))
	}

	// Correcting the payment transaction is reflected; reversing it makes the bill owed again.
	fixed := u.mustOK(u.idem("PUT", "/api/v1/transactions/"+txID, map[string]any{
		"amount": 115_000, "account_id": mpesaID, "category_id": subs, "transaction_date": tx["transaction_date"],
		"description": "Netflix", "version": tx["version"]}), 200, "correct payment")
	if p := paymentFor(t, u.recurringMonth(month(now, -1)), id); num(p["paid_amount"]) != 115_000 || p["status"] != "paid" {
		t.Errorf("after correction = %v", p)
	}
	u.mustOK(u.idem("POST", "/api/v1/transactions/"+txID+"/reverse", map[string]any{"version": fixed.num("version")}), 200, "reverse")
	p := paymentFor(t, u.recurringMonth(month(now, -1)), id)
	if p["status"] != "overdue" || p["transaction_id"] != nil || u.balance(mpesaID) != 5_000_000 {
		t.Errorf("after reversal: %v, M-Pesa %d", p, u.balance(mpesaID))
	}
	again := u.mustOK(u.idem("POST", path, map[string]any{"account_id": mpesaID}), 200, "pay again")
	if again.str("transaction_id") == txID || again.num("paid_amount") != 110_000 || u.balance(mpesaID) != 4_890_000 {
		t.Errorf("pay again = %s, M-Pesa %d", again.Raw, u.balance(mpesaID))
	}
	d := u.dashboard()
	// Two payments today (m-1 re-paid, this month from the bank); the
	// reversed one nets to zero, so spending counts each payment once.
	if d.num("monthly_expenses") != 220_000 {
		t.Errorf("monthly expenses = %d, want 220,000", d.num("monthly_expenses"))
	}

	// A paid record can't be altered directly in the database.
	if _, err := e.pool.Exec(context.Background(), `UPDATE recurring_payments SET expected_amount = 1 WHERE id = $1`, payID); err == nil {
		t.Error("paid record was modified")
	}
	if _, err := e.pool.Exec(context.Background(), `DELETE FROM recurring_payments WHERE id = $1`, payID); err == nil {
		t.Error("payment record was deleted")
	}
	if _, err := e.pool.Exec(context.Background(), `INSERT INTO recurring_payments
		(user_id, recurring_expense_id, period_start, due_date, name, expected_amount, currency, category_id)
		SELECT user_id, recurring_expense_id, period_start, due_date, name, expected_amount, currency, category_id
		  FROM recurring_payments WHERE id = $1`, payID); err == nil {
		t.Error("duplicate period inserted")
	}
	ledgerSumsToZero(t, e, u.ID)
}

func TestE2ERecurringEditPauseResume(t *testing.T) {
	e := newE2E(t)
	u := e.register(t)
	acct := u.createAccount("Bank", "bank", 10_000_000)
	now := today()
	internet := u.createRecurring(map[string]any{"name": "Internet", "amount": 300_000,
		"category_id": u.categoryID("expense", "Bills and utilities"), "due_day": 31, "first_month": month(now, -2)})
	id := internet["id"].(string)
	base := "/api/v1/recurring-expenses/" + id

	// Pay m-2; leave m-1 overdue.
	paid := paymentFor(t, u.recurringMonth(month(now, -2)), id)
	u.mustOK(u.idem("POST", "/api/v1/recurring-payments/"+paid["id"].(string)+"/pay", map[string]any{"account_id": acct["id"]}), 200, "pay m-2")

	// Edit: new values apply from this month on; history is untouched.
	food := u.categoryID("expense", "Food")
	ed := u.mustOK(u.send("PATCH", base, map[string]any{"name": "Home fibre", "amount": 350_000, "due_day": 15,
		"category_id": food, "version": internet["version"]}), 200, "edit")
	if ed.str("name") != "Home fibre" || ed.num("amount") != 350_000 || ed.num("due_day") != 15 {
		t.Errorf("edited = %s", ed.Raw)
	}
	expectErr(t, u.send("PATCH", base, map[string]any{"name": "Stale", "version": internet["version"]}), 409, "version_conflict")
	p2 := paymentFor(t, u.recurringMonth(month(now, -2)), id)
	p1 := paymentFor(t, u.recurringMonth(month(now, -1)), id)
	p0 := paymentFor(t, u.recurringMonth(month(now, 0)), id)
	pNext := paymentFor(t, u.recurringMonth(month(now, 1)), id)
	if p2["name"] != "Internet" || num(p2["expected_amount"]) != 300_000 || p2["status"] != "paid" {
		t.Errorf("paid history changed: %v", p2)
	}
	if p1["name"] != "Internet" || num(p1["expected_amount"]) != 300_000 || p1["due_date"] != lastDay(now, -1) {
		t.Errorf("past unpaid history changed: %v", p1)
	}
	for _, p := range []map[string]any{p0, pNext} {
		if p["name"] != "Home fibre" || num(p["expected_amount"]) != 350_000 || p["category_id"] != food ||
			p["due_date"].(string)[8:] != "15" {
			t.Errorf("current/future not updated: %v", p)
		}
	}

	// Pause: this month stays owed; later months are skipped and excluded from totals.
	det := u.mustOK(u.get(base), 200, "detail")
	paused := u.mustOK(u.send("POST", base+"/pause", map[string]any{"version": det.num("version")}), 200, "pause")
	if paused.str("status") != "paused" {
		t.Errorf("pause = %s", paused.Raw)
	}
	if p := paymentFor(t, u.recurringMonth(month(now, 0)), id); p["status"] == "skipped" {
		t.Errorf("current month skipped on pause: %v", p)
	}
	next := u.recurringMonth(month(now, 1))
	skipped := paymentFor(t, next, id)
	if skipped["status"] != "skipped" || totalsOf(next) != [4]int64{0, 0, 0, 0} {
		t.Errorf("next month while paused: %s", next.Raw)
	}
	expectErr(t, u.idem("POST", "/api/v1/recurring-payments/"+skipped["id"].(string)+"/pay", map[string]any{"account_id": acct["id"]}),
		409, "payment_skipped")
	before := e.paymentRows(t, id)
	u.recurringMonth(month(now, 3)) // paused: no new records
	if err := recurring.NewRepo(e.pool).EnsureUser(context.Background(), uuid.MustParse(u.ID), time.Now()); err != nil {
		t.Fatal(err)
	}
	if after := e.paymentRows(t, id); after != before {
		t.Errorf("paused expense generated records: %d → %d", before, after)
	}
	if n := len(u.mustOK(u.get("/api/v1/recurring-expenses?status=paused"), 200, "paused list").list("recurring_expenses")); n != 1 {
		t.Errorf("paused list = %d", n)
	}

	// Resume: next month is owed again with current values.
	resumed := u.mustOK(u.send("POST", base+"/resume", map[string]any{"version": paused.num("version")}), 200, "resume")
	if resumed.str("status") != "active" {
		t.Errorf("resume = %s", resumed.Raw)
	}
	if p := paymentFor(t, u.recurringMonth(month(now, 1)), id); p["status"] != "pending" || num(p["expected_amount"]) != 350_000 {
		t.Errorf("after resume: %v", p)
	}
	history := u.mustOK(u.get(base), 200, "detail").list("payments")
	if len(history) < 4 || history[0]["month"].(string) < history[len(history)-1]["month"].(string) {
		t.Errorf("history not newest first: %v", history)
	}
	ledgerSumsToZero(t, e, u.ID)
}

func TestE2ERecurringIsolationAndIdempotency(t *testing.T) {
	e := newE2E(t)
	alice, bob := e.register(t), e.register(t)
	aAcct := alice.createAccount("Bank", "bank", 1_000_000)
	bAcct := bob.createAccount("Bank", "bank", 1_000_000)
	now := today()
	key := map[string]string{"Idempotency-Key": uuid.NewString()}
	body := map[string]any{"name": "Gym", "amount": 400_000, "category_id": alice.categoryID("expense", "Healthcare"), "due_day": 31}
	c1 := e.request("POST", "/api/v1/recurring-expenses", alice.Token, body, key)
	c2 := e.request("POST", "/api/v1/recurring-expenses", alice.Token, body, key)
	if c1.Status != 201 || c1.str("id") != c2.str("id") {
		t.Fatalf("create replay: %s / %s", c1.Raw, c2.Raw)
	}
	if n := len(alice.mustOK(alice.get("/api/v1/recurring-expenses"), 200, "list").list("recurring_expenses")); n != 1 {
		t.Errorf("duplicate create made %d expenses", n)
	}
	id := c1.str("id")
	base := "/api/v1/recurring-expenses/" + id
	pay := paymentFor(t, alice.recurringMonth(month(now, 0)), id)["id"].(string)

	expectErr(t, bob.get(base), 404, "not_found")
	expectErr(t, bob.send("PATCH", base, map[string]any{"name": "Mine", "version": c1.num("version")}), 404, "not_found")
	expectErr(t, bob.send("POST", base+"/pause", map[string]any{"version": c1.num("version")}), 404, "not_found")
	expectErr(t, bob.idem("POST", "/api/v1/recurring-payments/"+pay+"/pay", map[string]any{"account_id": bAcct["id"]}), 404, "not_found")
	if n := len(bob.recurringMonth(month(now, 0)).list("payments")); n != 0 {
		t.Errorf("bob sees %d payments", n)
	}
	if n := len(bob.mustOK(bob.get("/api/v1/recurring-expenses"), 200, "list").list("recurring_expenses")); n != 0 {
		t.Errorf("bob sees %d expenses", n)
	}
	// Bob can't use Alice's category or pay from Alice's account.
	expectErr(t, bob.idem("POST", "/api/v1/recurring-expenses", body), 422, "validation_failed")
	expectErr(t, alice.idem("POST", "/api/v1/recurring-payments/"+pay+"/pay", map[string]any{"account_id": bAcct["id"]}), 422, "validation_failed")
	// An income category isn't allowed.
	expectErr(t, alice.idem("POST", "/api/v1/recurring-expenses", map[string]any{"name": "X", "amount": 1,
		"category_id": alice.categoryID("income", "Salary"), "due_day": 1}), 422, "category_kind_mismatch")
	if alice.balance(aAcct["id"].(string)) != 1_000_000 || bob.balance(bAcct["id"].(string)) != 1_000_000 {
		t.Error("balances changed")
	}
	ledgerSumsToZero(t, e, alice.ID)
	ledgerSumsToZero(t, e, bob.ID)
}
