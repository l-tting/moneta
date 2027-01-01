package tests

import (
	"context"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/l-tting/moneta/backend/internal/recurring"
)

// Removal (D38) and reminder data (D39).

func statusOf(t *testing.T, u *user, m, expenseID string) map[string]any {
	t.Helper()
	return paymentFor(t, u.recurringMonth(m), expenseID)
}

func TestE2ERecurringRemoveKeepsHistory(t *testing.T) {
	e := newE2E(t)
	u := e.register(t)
	acct := u.createAccount("M-Pesa", "mpesa", 5_000_000)
	acctID := acct["id"].(string)
	now := today()
	nf := u.createRecurring(map[string]any{"name": "Netflix", "amount": 110_000,
		"category_id": u.categoryID("expense", "Subscriptions"), "due_day": 31, "first_month": month(now, -2)})
	id := nf["id"].(string)
	base := "/api/v1/recurring-expenses/" + id

	// History: m-2 paid; m-1 overdue, m and m+1 pending (unpaid).
	paidRec := statusOf(t, u, month(now, -2), id)
	paid := u.mustOK(u.idem("POST", "/api/v1/recurring-payments/"+paidRec["id"].(string)+"/pay",
		map[string]any{"account_id": acctID}), 200, "pay")
	txID := paid.str("transaction_id")
	unpaidID := statusOf(t, u, month(now, -1), id)["id"].(string)
	balanceBefore := u.balance(acctID)
	rowsBefore := e.paymentRows(t, id)
	expBefore := len(u.mustOK(u.get("/api/v1/transactions?type=expense"), 200, "tx").list("transactions"))

	// Remove.
	cur := u.mustOK(u.get(base), 200, "detail")
	removed := u.mustOK(u.send("POST", base+"/remove", map[string]any{"version": cur.num("version")}), 200, "remove")
	if removed.str("status") != "removed" || removed.Body["removed_at"] == nil || removed.Body["next_payment"] != nil {
		t.Errorf("removed = %s", removed.Raw)
	}

	// Nothing deleted, nothing posted, balance untouched.
	if got := e.paymentRows(t, id); got != rowsBefore {
		t.Errorf("payment records %d → %d", rowsBefore, got)
	}
	if u.balance(acctID) != balanceBefore {
		t.Error("removal changed a balance")
	}
	if n := len(u.mustOK(u.get("/api/v1/transactions?type=expense"), 200, "tx").list("transactions")); n != expBefore {
		t.Errorf("expenses %d → %d", expBefore, n)
	}
	tx := u.mustOK(u.get("/api/v1/transactions/"+txID), 200, "payment tx").Body
	if tx["status"] != "posted" || num(tx["amount"]) != 110_000 {
		t.Errorf("payment transaction changed: %v", tx)
	}

	// Paid month stays paid; unpaid months are cancelled and leave the totals.
	if p := statusOf(t, u, month(now, -2), id); p["status"] != "paid" || p["transaction_id"] != txID {
		t.Errorf("paid history = %v", p)
	}
	for _, m := range []string{month(now, -1), month(now, 0), month(now, 1)} {
		r := u.recurringMonth(m)
		if p := paymentFor(t, r, id); p["status"] != "cancelled" {
			t.Errorf("%s = %v, want cancelled", m, p)
		}
		if totalsOf(r) != [4]int64{0, 0, 0, 0} {
			t.Errorf("%s totals = %v", m, totalsOf(r))
		}
	}
	expectErr(t, u.idem("POST", "/api/v1/recurring-payments/"+unpaidID+"/pay", map[string]any{"account_id": acctID}),
		409, "payment_cancelled")

	// A removed expense is final and generates nothing more.
	v := removed.num("version")
	expectErr(t, u.send("PATCH", base, map[string]any{"name": "Again", "version": v}), 409, "expense_removed")
	expectErr(t, u.send("POST", base+"/resume", map[string]any{"version": v}), 409, "expense_removed")
	expectErr(t, u.send("POST", base+"/pause", map[string]any{"version": v}), 409, "expense_removed")
	expectErr(t, u.send("POST", base+"/remove", map[string]any{"version": v}), 409, "expense_removed")
	u.recurringMonth(month(now, 6))
	if err := recurring.NewRepo(e.pool).EnsureUser(context.Background(), uuid.MustParse(u.ID), time.Now()); err != nil {
		t.Fatal(err)
	}
	if got := e.paymentRows(t, id); got != rowsBefore {
		t.Errorf("removed expense generated records: %d → %d", rowsBefore, got)
	}
	if _, err := e.pool.Exec(context.Background(), `UPDATE recurring_expenses SET name = 'x' WHERE id = $1`, id); err == nil {
		t.Error("database allowed changing a removed expense")
	}

	// Lists: hidden by default, available on request, detail keeps history.
	if n := len(u.mustOK(u.get("/api/v1/recurring-expenses"), 200, "list").list("recurring_expenses")); n != 0 {
		t.Errorf("default list shows %d removed", n)
	}
	if n := len(u.mustOK(u.get("/api/v1/recurring-expenses?status=removed"), 200, "removed").list("recurring_expenses")); n != 1 {
		t.Errorf("removed list = %d", n)
	}
	if h := u.mustOK(u.get(base), 200, "detail").list("payments"); len(h) != rowsBefore {
		t.Errorf("history has %d, want %d", len(h), rowsBefore)
	}
	if n := len(u.mustOK(u.get("/api/v1/recurring-payments/upcoming"), 200, "upcoming").list("payments")); n != 0 {
		t.Errorf("removed expense still has %d upcoming reminders", n)
	}

	// Reversing the old payment later doesn't make a removed bill owed again.
	u.mustOK(u.idem("POST", "/api/v1/transactions/"+txID+"/reverse", map[string]any{"version": tx["version"]}), 200, "reverse")
	if p := statusOf(t, u, month(now, -2), id); p["status"] != "cancelled" {
		t.Errorf("after reversal = %v, want cancelled", p)
	}
	expectErr(t, u.idem("POST", "/api/v1/recurring-payments/"+paidRec["id"].(string)+"/pay", map[string]any{"account_id": acctID}),
		409, "payment_cancelled")
	if u.balance(acctID) != 5_000_000 {
		t.Errorf("balance after reversal = %d", u.balance(acctID))
	}
	ledgerSumsToZero(t, e, u.ID)
}

func TestE2ERecurringRemoveWithoutHistoryAndIsolation(t *testing.T) {
	e := newE2E(t)
	alice, bob := e.register(t), e.register(t)
	gym := alice.createRecurring(map[string]any{"name": "Gym", "amount": 400_000,
		"category_id": alice.categoryID("expense", "Healthcare"), "due_day": 31})
	base := "/api/v1/recurring-expenses/" + gym["id"].(string)
	expectErr(t, bob.send("POST", base+"/remove", map[string]any{"version": gym["version"]}), 404, "not_found")
	expectErr(t, alice.send("POST", base+"/remove", map[string]any{"version": 999}), 409, "version_conflict")
	r := alice.mustOK(alice.send("POST", base+"/remove", map[string]any{"version": gym["version"]}), 200, "remove")
	for _, p := range r.list("payments") {
		if p["status"] != "cancelled" {
			t.Errorf("unpaid record after removal = %v", p)
		}
	}
	// The name can be reused by a new recurring expense.
	alice.createRecurring(map[string]any{"name": "Gym", "amount": 450_000,
		"category_id": alice.categoryID("expense", "Healthcare"), "due_day": 31})
	if n := len(alice.mustOK(alice.get("/api/v1/recurring-expenses"), 200, "list").list("recurring_expenses")); n != 1 {
		t.Errorf("list = %d, want only the new one", n)
	}
	ledgerSumsToZero(t, e, alice.ID)
}

func TestE2ERecurringReminderData(t *testing.T) {
	e := newE2E(t)
	u := e.register(t)
	acct := u.createAccount("Bank", "bank", 5_000_000)
	now := today()
	// Due on the last day of this month: always today or later.
	bill := u.createRecurring(map[string]any{"name": "Internet", "amount": 300_000,
		"category_id": u.categoryID("expense", "Bills and utilities"), "due_day": 31, "first_month": month(now, -1)})
	id := bill["id"].(string)
	base := "/api/v1/recurring-expenses/" + id
	if bill["reminders_enabled"] != true {
		t.Errorf("reminders should default on: %v", bill["reminders_enabled"])
	}
	quiet := u.createRecurring(map[string]any{"name": "Quiet", "amount": 100, "reminders_enabled": false,
		"category_id": u.categoryID("expense", "Other"), "due_day": 31})
	if quiet["reminders_enabled"] != false {
		t.Errorf("reminders_enabled false ignored")
	}

	upcoming := func() []map[string]any {
		r := u.mustOK(u.get("/api/v1/recurring-payments/upcoming"), 200, "upcoming")
		requireFields(t, "RecurringUpcoming", r.Body, "today", "through", "payments")
		return r.list("payments")
	}
	ids := func(ps []map[string]any) map[string]string {
		out := map[string]string{}
		for _, p := range ps {
			out[p["recurring_expense_id"].(string)+"/"+p["month"].(string)] = p["status"].(string)
		}
		return out
	}
	got := ids(upcoming())
	if got[id+"/"+month(now, 0)] != "pending" {
		t.Errorf("this month's bill missing from upcoming: %v", got)
	}
	if _, ok := got[id+"/"+month(now, -1)]; ok {
		t.Error("an overdue (past) payment was offered for reminders")
	}
	for k := range got {
		if k[:len(quiet["id"].(string))] == quiet["id"].(string) {
			t.Error("expense with reminders off is in upcoming")
		}
	}

	// Turn reminders off and on.
	off := u.mustOK(u.send("PATCH", base, map[string]any{"reminders_enabled": false, "version": bill["version"]}), 200, "off")
	if off.Body["reminders_enabled"] != false || len(ids(upcoming())) != 0 {
		t.Errorf("reminders off: %v", ids(upcoming()))
	}
	on := u.mustOK(u.send("PATCH", base, map[string]any{"reminders_enabled": true, "version": off.num("version")}), 200, "on")
	if len(ids(upcoming())) == 0 {
		t.Error("reminders on: nothing upcoming")
	}

	// Paused: no reminders. Resumed: back.
	p := u.mustOK(u.send("POST", base+"/pause", map[string]any{"version": on.num("version")}), 200, "pause")
	for k := range ids(upcoming()) {
		if k != id+"/"+month(now, 0) {
			t.Errorf("paused expense still reminds for %s", k)
		}
	}
	u.mustOK(u.send("POST", base+"/resume", map[string]any{"version": p.num("version")}), 200, "resume")

	// Paid: no more reminders for that month.
	cur := paymentFor(t, u.recurringMonth(month(now, 0)), id)
	u.mustOK(u.idem("POST", "/api/v1/recurring-payments/"+cur["id"].(string)+"/pay", map[string]any{"account_id": acct["id"]}), 200, "pay")
	if _, ok := ids(upcoming())[id+"/"+month(now, 0)]; ok {
		t.Error("paid payment still in upcoming")
	}

	expectErr(t, u.get("/api/v1/recurring-payments/upcoming?days=0"), 400, "invalid_parameter")
	expectErr(t, u.get("/api/v1/recurring-payments/upcoming?days=93"), 400, "invalid_parameter")
	other := e.register(t)
	if n := len(other.mustOK(other.get("/api/v1/recurring-payments/upcoming"), 200, "other").list("payments")); n != 0 {
		t.Errorf("another user sees %d upcoming", n)
	}
}

func TestE2ERecurringReminderDays(t *testing.T) {
	e := newE2E(t)
	u := e.register(t)
	cat := u.categoryID("expense", "Subscriptions")
	daysOf := func(v any) []int64 {
		var out []int64
		for _, d := range v.([]any) {
			out = append(out, num(d))
		}
		return out
	}
	eq := func(a []int64, b ...int64) bool {
		if len(a) != len(b) {
			return false
		}
		for i := range a {
			if a[i] != b[i] {
				return false
			}
		}
		return true
	}

	// Default: both reminders.
	both := u.createRecurring(map[string]any{"name": "Netflix", "amount": 110_000, "category_id": cat, "due_day": 31})
	if !eq(daysOf(both["reminder_days"]), 7, 3) || both["reminders_enabled"] != true {
		t.Errorf("default reminders = %v %v", both["reminder_days"], both["reminders_enabled"])
	}
	// Only 3 days; none.
	three := u.createRecurring(map[string]any{"name": "Rent", "amount": 1_000_000, "category_id": cat, "due_day": 31,
		"reminder_days": []int{3}})
	if !eq(daysOf(three["reminder_days"]), 3) || three["reminders_enabled"] != true {
		t.Errorf("3-day only = %v", three["reminder_days"])
	}
	none := u.createRecurring(map[string]any{"name": "Gym", "amount": 400_000, "category_id": cat, "due_day": 31,
		"reminder_days": []int{}})
	if len(daysOf(none["reminder_days"])) != 0 || none["reminders_enabled"] != false {
		t.Errorf("no reminders = %v %v", none["reminder_days"], none["reminders_enabled"])
	}
	expectErr(t, u.idem("POST", "/api/v1/recurring-expenses", map[string]any{"name": "X", "amount": 1, "category_id": cat,
		"due_day": 1, "reminder_days": []int{5}}), 422, "validation_failed")

	// Upcoming carries each expense's choice and leaves out "none".
	up := u.mustOK(u.get("/api/v1/recurring-payments/upcoming"), 200, "upcoming").list("payments")
	byExpense := map[string][]int64{}
	for _, p := range up {
		byExpense[p["recurring_expense_id"].(string)] = daysOf(p["reminder_days"])
	}
	if !eq(byExpense[both["id"].(string)], 7, 3) || !eq(byExpense[three["id"].(string)], 3) {
		t.Errorf("upcoming reminder days = %v", byExpense)
	}
	if _, ok := byExpense[none["id"].(string)]; ok {
		t.Error("an expense with no reminders is in upcoming")
	}

	// Edit: duplicates collapse; reminders_enabled=false clears both.
	ed := u.mustOK(u.send("PATCH", "/api/v1/recurring-expenses/"+both["id"].(string),
		map[string]any{"reminder_days": []int{3, 7, 3}, "version": both["version"]}), 200, "edit days")
	if !eq(daysOf(ed.Body["reminder_days"]), 7, 3) {
		t.Errorf("edited = %v", ed.Body["reminder_days"])
	}
	off := u.mustOK(u.send("PATCH", "/api/v1/recurring-expenses/"+both["id"].(string),
		map[string]any{"reminders_enabled": false, "version": ed.num("version")}), 200, "off")
	if len(daysOf(off.Body["reminder_days"])) != 0 || off.Body["reminders_enabled"] != false {
		t.Errorf("off = %v", off.Body["reminder_days"])
	}
	// Nothing posted by any of this.
	if n := len(u.mustOK(u.get("/api/v1/transactions?type=expense"), 200, "tx").list("transactions")); n != 0 {
		t.Errorf("%d expenses posted", n)
	}
}
