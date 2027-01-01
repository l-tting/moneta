package tests

import (
	"testing"
)

// Default "Paid from" account on a recurring expense (D42): stored, returned
// on the expense and its payments, changeable and clearable; restricted to
// the user's active everyday accounts; never posts anything. Paying still
// names its own account, which may differ from the default.
func TestE2ERecurringDefaultAccount(t *testing.T) {
	e := newE2E(t)
	u := e.register(t)
	mpesa := u.createAccount("M-Pesa", "mpesa", 1_000_000)["id"].(string)
	bank := u.createAccount("Equity", "bank", 5_000_000)["id"].(string)
	cash := u.createAccount("Wallet", "cash", 0)
	cashID := cash["id"].(string)
	subs := u.categoryID("expense", "Subscriptions")
	now := today()
	expensesBefore := len(u.mustOK(u.get("/api/v1/transactions?type=expense"), 200, "tx").list("transactions"))

	// Create with the bank as default: stored, nothing posted, no balance moves.
	created := u.createRecurring(map[string]any{"name": "Internet", "amount": 300_000, "category_id": subs,
		"due_day": 10, "first_month": month(now, 0), "default_account_id": bank})
	id := created["id"].(string)
	if created["default_account_id"] != bank {
		t.Fatalf("default_account_id = %v, want bank", created["default_account_id"])
	}
	if u.balance(bank) != 5_000_000 || u.balance(mpesa) != 1_000_000 {
		t.Error("creating a schedule moved a balance")
	}
	if n := len(u.mustOK(u.get("/api/v1/transactions?type=expense"), 200, "tx").list("transactions")); n != expensesBefore {
		t.Errorf("expenses %d → %d on create", expensesBefore, n)
	}
	got := u.mustOK(u.get("/api/v1/recurring-expenses/"+id), 200, "detail")
	if got.str("default_account_id") != bank {
		t.Errorf("detail default = %v", got.Body["default_account_id"])
	}
	// Payments carry the expense's current default for preselection.
	p := paymentFor(t, u.recurringMonth(month(now, 0)), id)
	if p["default_account_id"] != bank {
		t.Errorf("payment default = %v", p["default_account_id"])
	}

	// Paying from a different account than the default: only that account moves.
	paid := u.mustOK(u.idem("POST", "/api/v1/recurring-payments/"+p["id"].(string)+"/pay",
		map[string]any{"account_id": mpesa}), 200, "pay")
	if paid.str("account_id") != mpesa || paid.str("status") != "paid" {
		t.Errorf("paid = %s", paid.Raw)
	}
	if u.balance(mpesa) != 700_000 || u.balance(bank) != 5_000_000 {
		t.Errorf("balances after pay: mpesa %d bank %d", u.balance(mpesa), u.balance(bank))
	}
	if again := u.mustOK(u.get("/api/v1/recurring-expenses/"+id), 200, "detail"); again.str("default_account_id") != bank {
		t.Error("paying from another account changed the default")
	}

	// Change the default to M-Pesa, then clear it; other fields untouched.
	v := got.num("version")
	ch := u.mustOK(u.send("PATCH", "/api/v1/recurring-expenses/"+id,
		map[string]any{"default_account_id": mpesa, "version": v}), 200, "patch")
	if ch.str("default_account_id") != mpesa || ch.num("amount") != 300_000 {
		t.Errorf("patched = %s", ch.Raw)
	}
	noop := u.mustOK(u.send("PATCH", "/api/v1/recurring-expenses/"+id,
		map[string]any{"name": "Home internet", "version": ch.num("version")}), 200, "rename")
	if noop.str("default_account_id") != mpesa {
		t.Error("an absent default_account_id must keep the value")
	}
	cl := u.mustOK(u.send("PATCH", "/api/v1/recurring-expenses/"+id,
		map[string]any{"default_account_id": nil, "version": noop.num("version")}), 200, "clear")
	if cl.Body["default_account_id"] != nil {
		t.Errorf("cleared default = %v", cl.Body["default_account_id"])
	}

	// Older-style creation without a default still works (null).
	plain := u.createRecurring(map[string]any{"name": "Gym", "amount": 250_000, "category_id": subs, "due_day": 5})
	if plain["default_account_id"] != nil {
		t.Errorf("no default = %v", plain["default_account_id"])
	}

	// Rejected: an investment, an archived account, another user's account.
	inv := u.createInvestment(map[string]any{"name": "CIC MMF", "kind": "mmf", "institution": "CIC"})["id"].(string)
	body := func(acct string) map[string]any {
		return map[string]any{"name": "Water", "amount": 100_000, "category_id": subs, "due_day": 3, "default_account_id": acct}
	}
	expectErr(t, u.idem("POST", "/api/v1/recurring-expenses", body(inv)), 422, "validation_failed")
	u.mustOK(u.send("POST", "/api/v1/accounts/"+cashID+"/archive", map[string]any{"version": cash["version"]}), 200, "archive cash")
	expectErr(t, u.idem("POST", "/api/v1/recurring-expenses", body(cashID)), 422, "inactive_account")
	other := e.register(t)
	otherAcct := other.createAccount("M-Pesa", "mpesa", 0)["id"].(string)
	expectErr(t, u.idem("POST", "/api/v1/recurring-expenses", body(otherAcct)), 422, "validation_failed")
	expectErr(t, u.send("PATCH", "/api/v1/recurring-expenses/"+id,
		map[string]any{"default_account_id": otherAcct, "version": cl.num("version")}), 422, "validation_failed")

	ledgerSumsToZero(t, e, u.ID)
}
