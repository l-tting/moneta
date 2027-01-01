package tests

import (
	"context"
	"errors"
	"net/http"
	"testing"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5/pgconn"

	"github.com/l-tting/moneta/backend/internal/ledger"
	"github.com/l-tting/moneta/backend/internal/store"
)

// Investment tracking (D30–D33): every figure checked here is derived from
// the ledger, so these tests also prove the accounting rules: contributions
// and withdrawals are transfers, valuation changes are gains/losses, and net
// worth counts every shilling exactly once.

func (u *user) createInvestment(body map[string]any) map[string]any {
	u.e.t.Helper()
	r := u.mustOK(u.idem("POST", "/api/v1/investments", body), 201, "create investment")
	requireFields(u.e.t, "Investment", r.Body, "id", "name", "kind", "institution", "currency", "current_value",
		"contributions", "withdrawals", "net_contributions", "gain_loss", "last_valuation", "status", "version")
	return r.Body
}

func (u *user) investment(id string) map[string]any {
	u.e.t.Helper()
	return u.mustOK(u.get("/api/v1/investments/"+id), 200, "get investment").Body
}

func (u *user) investments() resp {
	u.e.t.Helper()
	r := u.mustOK(u.get("/api/v1/investments"), 200, "list investments")
	requireFields(u.e.t, "InvestmentOverview", r.Body, "currency", "total_value", "total_contributions",
		"total_withdrawals", "total_net_contributions", "total_gain_loss", "investments")
	return r
}

// checkInvestment asserts the figures and the identity that ties them to the ledger.
func checkInvestment(t *testing.T, inv map[string]any, value, contributions, withdrawals, gain int64) {
	t.Helper()
	got := [4]int64{num(inv["current_value"]), num(inv["contributions"]), num(inv["withdrawals"]), num(inv["gain_loss"])}
	if want := [4]int64{value, contributions, withdrawals, gain}; got != want {
		t.Errorf("%v: value/contributions/withdrawals/gain = %v, want %v", inv["name"], got, want)
	}
	if num(inv["net_contributions"]) != contributions-withdrawals {
		t.Errorf("net_contributions = %d, want %d", num(inv["net_contributions"]), contributions-withdrawals)
	}
	if value != contributions-withdrawals+gain {
		t.Errorf("identity broken: %d != %d - %d + %d", value, contributions, withdrawals, gain)
	}
}

// ledgerSumsToZero checks the user's whole ledger balances (Σ balances = 0).
func ledgerSumsToZero(t *testing.T, e *e2e, userID string) {
	t.Helper()
	var sum int64
	if err := e.pool.QueryRow(context.Background(),
		`SELECT coalesce(sum(balance), 0)::bigint FROM account_balances WHERE user_id = $1`, userID).Scan(&sum); err != nil {
		t.Fatal(err)
	}
	if sum != 0 {
		t.Errorf("ledger out of balance by %d", sum)
	}
}

func TestE2EInvestmentsCreateEveryType(t *testing.T) {
	e := newE2E(t)
	u := e.register(t)
	mpesa := u.createAccount("M-Pesa", "mpesa", 10_000_000)

	r := u.investments()
	if len(r.list("investments")) != 0 || r.num("total_value") != 0 {
		t.Fatalf("new user has investments: %s", r.Raw)
	}

	// Each type, in the ways the creation flow allows.
	mmf := u.createInvestment(map[string]any{"name": "CIC MMF", "kind": "mmf", "institution": "CIC",
		"initial_contribution": 2_000_000, "funding_account_id": mpesa["id"]})
	tbill := u.createInvestment(map[string]any{"name": "91-day T-Bill", "kind": "treasury_bill",
		"initial_contribution": 5_000_000, "current_value": 5_100_000, "investment_date": today().AddDate(0, 0, -30).Format("2006-01-02")})
	bond := u.createInvestment(map[string]any{"name": "IFB 2032", "kind": "treasury_bond", "initial_contribution": 10_000_000})
	stock := u.createInvestment(map[string]any{"name": "Safaricom shares", "kind": "stock",
		"initial_contribution": 3_000_000, "current_value": 2_400_000})
	etf := u.createInvestment(map[string]any{"name": "S&P 500 ETF", "kind": "etf",
		"initial_contribution": 1_000_000, "current_value": 1_000_000})
	other := u.createInvestment(map[string]any{"name": "Chama shares", "kind": "other_investment"})

	checkInvestment(t, mmf, 2_000_000, 2_000_000, 0, 0)
	checkInvestment(t, tbill, 5_100_000, 5_000_000, 0, 100_000)
	checkInvestment(t, bond, 10_000_000, 10_000_000, 0, 0)
	checkInvestment(t, stock, 2_400_000, 3_000_000, 0, -600_000)
	checkInvestment(t, etf, 1_000_000, 1_000_000, 0, 0)
	checkInvestment(t, other, 0, 0, 0, 0)
	if mmf["last_valuation"] != nil || etf["last_valuation"] == nil {
		t.Errorf("last_valuation: mmf %v (want null), etf %v (want the recorded value)", mmf["last_valuation"], etf["last_valuation"])
	}
	if mmf["kind"] != "mmf" || mmf["institution"] != "CIC" || mmf["currency"] != "KES" {
		t.Errorf("mmf = %v", mmf)
	}

	// Funding moved money (a transfer); the others were held before tracking.
	if got := u.balance(mpesa["id"].(string)); got != 8_000_000 {
		t.Errorf("M-Pesa balance = %d, want 8,000,000 after funding the MMF", got)
	}

	o := u.investments()
	if len(o.list("investments")) != 6 {
		t.Fatalf("listed %d investments, want 6", len(o.list("investments")))
	}
	if o.num("total_value") != 20_500_000 || o.num("total_contributions") != 21_000_000 ||
		o.num("total_withdrawals") != 0 || o.num("total_gain_loss") != -500_000 || o.num("total_net_contributions") != 21_000_000 {
		t.Errorf("overview totals: %s", o.Raw)
	}

	// Investments are not everyday accounts.
	accts := u.mustOK(u.get("/api/v1/accounts?status=all"), 200, "accounts").list("accounts")
	if len(accts) != 1 || accts[0]["id"] != mpesa["id"] {
		t.Errorf("accounts list includes investments: %v", accts)
	}
	expectErr(t, u.get("/api/v1/accounts/"+mmf["id"].(string)), 404, "not_found")

	// Dashboard: valuation changes and opening balances are not income.
	d := u.dashboard()
	if d.num("monthly_income") != 0 || d.num("monthly_expenses") != 0 {
		t.Errorf("investments affected income/expenses: %s", d.Raw)
	}

	// Validation.
	for _, tc := range []struct {
		body  map[string]any
		field string
	}{
		{map[string]any{"name": "", "kind": "mmf"}, "name"},
		{map[string]any{"name": "X", "kind": "crypto"}, "kind"},
		{map[string]any{"name": "X", "kind": "mmf", "initial_contribution": -1}, "initial_contribution"},
		{map[string]any{"name": "X", "kind": "mmf", "current_value": 5}, "current_value"},
		{map[string]any{"name": "X", "kind": "mmf", "funding_account_id": mpesa["id"]}, "funding_account_id"},
		{map[string]any{"name": "X", "kind": "mmf", "investment_date": "2026-13-01"}, "investment_date"},
	} {
		r := u.idem("POST", "/api/v1/investments", tc.body)
		expectErr(t, r, 422, "validation_failed")
		if !hasDetail(r, tc.field) {
			t.Errorf("%v: no detail for %s: %s", tc.body, tc.field, r.Raw)
		}
	}
	expectErr(t, u.idem("POST", "/api/v1/investments", map[string]any{"name": "X", "kind": "mmf", "currency": "USD"}),
		422, "unsupported_currency")
	expectErr(t, u.idem("POST", "/api/v1/investments", map[string]any{"name": "X", "kind": "mmf",
		"initial_contribution": 1, "investment_date": today().AddDate(0, 0, 2).Format("2006-01-02")}), 422, "future_date")
	// Funding must be an everyday account, not another investment.
	r = u.idem("POST", "/api/v1/investments", map[string]any{"name": "X", "kind": "mmf",
		"initial_contribution": 1, "funding_account_id": bond["id"]})
	expectErr(t, r, 422, "validation_failed")
	if !hasDetail(r, "funding_account_id") {
		t.Errorf("funding from an investment: %s", r.Raw)
	}
	ledgerSumsToZero(t, e, u.ID)
}

func hasDetail(r resp, field string) bool {
	e, _ := r.Body["error"].(map[string]any)
	for _, d := range asList(e["details"]) {
		if d["field"] == field {
			return true
		}
	}
	return false
}

func TestE2EInvestmentFlowsAndNetWorth(t *testing.T) {
	e := newE2E(t)
	u := e.register(t)
	bank := u.createAccount("Equity", "bank", 50_000_000) // KES 500,000
	mpesa := u.createAccount("M-Pesa", "mpesa", 5_000_000)
	bankID, mpesaID := bank["id"].(string), mpesa["id"].(string)
	inv := u.createInvestment(map[string]any{"name": "Sanlam MMF", "kind": "mmf"})
	invID := inv["id"].(string)
	base := "/api/v1/investments/" + invID

	before := u.dashboard()
	if before.num("net_worth") != 55_000_000 || before.num("liquid_balance") != 55_000_000 ||
		before.num("investment_value") != 0 || before.num("available_to_spend") != 55_000_000 {
		t.Fatalf("dashboard before: %s", before.Raw)
	}

	// Contribution: a transfer, not an expense.
	c := u.mustOK(u.idem("POST", base+"/contributions", map[string]any{"amount": 20_000_000, "from_account_id": bankID}), 201, "contribute")
	if c.str("type") != "transfer" || c.str("from_account_id") != bankID || c.str("to_account_id") != invID || c.num("amount") != 20_000_000 {
		t.Errorf("contribution = %s", c.Raw)
	}
	if c.str("description") != "Contribution to Sanlam MMF" {
		t.Errorf("description = %q", c.str("description"))
	}
	u.mustOK(u.idem("POST", base+"/contributions", map[string]any{"amount": 1_000_000, "from_account_id": mpesaID,
		"description": "Top-up", "notes": "via paybill"}), 201, "contribute 2")

	d := u.dashboard()
	if d.num("monthly_expenses") != 0 || d.num("monthly_income") != 0 {
		t.Errorf("contribution counted as income/expense: %s", d.Raw)
	}
	if d.num("liquid_balance") != 34_000_000 || d.num("investment_value") != 21_000_000 ||
		d.num("total_assets") != 55_000_000 || d.num("net_worth") != 55_000_000 || d.num("total_liabilities") != 0 {
		t.Errorf("after contributions (no double counting): %s", d.Raw)
	}
	if d.num("available_to_spend") != 34_000_000 || d.num("total_balance") != 34_000_000 {
		t.Errorf("available to spend must exclude investments: %s", d.Raw)
	}
	for _, a := range d.list("accounts") {
		if a["id"] == invID {
			t.Errorf("dashboard accounts include the investment")
		}
	}

	// Valuation: a gain, separate from contributions; not income.
	v := u.mustOK(u.idem("POST", base+"/valuations", map[string]any{"value": 21_350_000, "notes": "Statement"}), 201, "value")
	requireFields(t, "InvestmentValuation", v.Body, "id", "investment_id", "valuation_date", "value", "previous_value", "change", "transaction_id", "status", "notes", "created_at")
	if v.num("previous_value") != 21_000_000 || v.num("change") != 350_000 || v.str("status") != "active" || v.str("transaction_id") == "" {
		t.Errorf("valuation = %s", v.Raw)
	}
	checkInvestment(t, u.investment(invID), 21_350_000, 21_000_000, 0, 350_000)
	d = u.dashboard()
	if d.num("monthly_income") != 0 || d.num("net_worth") != 55_350_000 || d.num("available_to_spend") != 34_000_000 {
		t.Errorf("after gain: %s", d.Raw)
	}

	// Withdrawal: a transfer back, not income; gain is unchanged by it.
	w := u.mustOK(u.idem("POST", base+"/withdrawals", map[string]any{"amount": 5_000_000, "to_account_id": mpesaID}), 201, "withdraw")
	if w.str("type") != "transfer" || w.str("from_account_id") != invID || w.str("to_account_id") != mpesaID {
		t.Errorf("withdrawal = %s", w.Raw)
	}
	checkInvestment(t, u.investment(invID), 16_350_000, 21_000_000, 5_000_000, 350_000)
	d = u.dashboard()
	if d.num("monthly_income") != 0 || d.num("liquid_balance") != 39_000_000 || d.num("investment_value") != 16_350_000 ||
		d.num("net_worth") != 55_350_000 {
		t.Errorf("after withdrawal: %s", d.Raw)
	}
	expectErr(t, u.idem("POST", base+"/withdrawals", map[string]any{"amount": 16_350_001, "to_account_id": mpesaID}), 422, "insufficient_value")

	// A loss.
	u.mustOK(u.idem("POST", base+"/valuations", map[string]any{"value": 16_000_000}), 201, "value down")
	checkInvestment(t, u.investment(invID), 16_000_000, 21_000_000, 5_000_000, 0)
	u.mustOK(u.idem("POST", base+"/valuations", map[string]any{"value": 15_900_000}), 201, "value down 2")
	checkInvestment(t, u.investment(invID), 15_900_000, 21_000_000, 5_000_000, -100_000)

	// No change: recorded in history, nothing posted.
	z := u.mustOK(u.idem("POST", base+"/valuations", map[string]any{"value": 15_900_000}), 201, "value same")
	if z.num("change") != 0 || z.Body["transaction_id"] != nil {
		t.Errorf("zero-change valuation = %s", z.Raw)
	}

	// Withdraw everything: realized result is the gain/loss.
	u.mustOK(u.idem("POST", base+"/withdrawals", map[string]any{"amount": 15_900_000, "to_account_id": bankID}), 201, "withdraw all")
	final := u.investment(invID)
	checkInvestment(t, final, 0, 21_000_000, 20_900_000, -100_000)
	d = u.dashboard()
	if d.num("investment_value") != 0 || d.num("net_worth") != 54_900_000 || d.num("liquid_balance") != 54_900_000 {
		t.Errorf("after full withdrawal: %s", d.Raw)
	}
	if d.num("monthly_income") != 0 || d.num("monthly_expenses") != 0 {
		t.Errorf("investment activity leaked into income/expenses: %s", d.Raw)
	}

	// Activity history for the investment (existing transactions API).
	h := u.mustOK(u.get("/api/v1/transactions?account_id="+invID+"&limit=100"), 200, "history").list("transactions")
	types := map[string]int{}
	for _, tx := range h {
		types[tx["type"].(string)]++
	}
	if types["transfer"] != 4 || types["valuation"] != 3 || len(h) != 7 {
		t.Errorf("history types = %v", types)
	}
	vals := u.mustOK(u.get(base+"/valuations"), 200, "valuations").list("valuations")
	if len(vals) != 4 {
		t.Errorf("valuation history has %d rows, want 4", len(vals))
	}
	only := u.mustOK(u.get("/api/v1/transactions?type=valuation"), 200, "filter").list("transactions")
	if len(only) != 3 || num(only[0]["amount"]) != -100_000 {
		t.Errorf("valuation filter/signed amount: %v", only)
	}

	// Archive once empty; archived investments accept nothing.
	inv = u.investment(invID)
	a := u.mustOK(u.send("POST", base+"/archive", map[string]any{"version": inv["version"]}), 200, "archive")
	if a.str("status") != "archived" {
		t.Errorf("archive: %s", a.Raw)
	}
	expectErr(t, u.idem("POST", base+"/contributions", map[string]any{"amount": 1, "from_account_id": bankID}), 422, "inactive_account")
	expectErr(t, u.idem("POST", base+"/valuations", map[string]any{"value": 1}), 422, "inactive_account")
	if n := len(u.investments().list("investments")); n != 0 {
		t.Errorf("archived investment listed as active")
	}
	if n := len(u.mustOK(u.get("/api/v1/investments?status=archived"), 200, "archived").list("investments")); n != 1 {
		t.Errorf("archived list has %d", n)
	}
	ledgerSumsToZero(t, e, u.ID)
}

func TestE2EInvestmentRulesCorrectionsAndHistory(t *testing.T) {
	e := newE2E(t)
	u := e.register(t)
	bank := u.createAccount("Bank", "bank", 10_000_000)
	cash := u.createAccount("Cash", "cash", 1_000_000)
	bankID, cashID := bank["id"].(string), cash["id"].(string)
	inv := u.createInvestment(map[string]any{"name": "Stocks", "kind": "stock"})
	invID := inv["id"].(string)
	base := "/api/v1/investments/" + invID
	salary := u.categoryID("income", "Salary")
	food := u.categoryID("expense", "Food")

	// The generic transactions API only touches everyday accounts.
	for _, body := range []map[string]any{
		{"type": "income", "amount": 100, "account_id": invID, "category_id": salary},
		{"type": "expense", "amount": 100, "account_id": invID, "category_id": food},
		{"type": "transfer", "amount": 100, "from_account_id": bankID, "to_account_id": invID},
		{"type": "transfer", "amount": 100, "from_account_id": invID, "to_account_id": bankID},
	} {
		expectErr(t, u.post(body), 422, "validation_failed")
	}
	// Contribution/withdrawal counterparties must be everyday accounts.
	other := u.createInvestment(map[string]any{"name": "Bonds", "kind": "treasury_bond", "initial_contribution": 500})
	expectErr(t, u.idem("POST", base+"/contributions", map[string]any{"amount": 1, "from_account_id": other["id"]}), 422, "validation_failed")
	expectErr(t, u.idem("POST", base+"/contributions", map[string]any{"amount": 1, "to_account_id": bankID}), 422, "validation_failed")
	expectErr(t, u.idem("POST", base+"/contributions", map[string]any{"amount": 0, "from_account_id": bankID}), 422, "validation_failed")

	// Correct a contribution (D27): reverses and re-posts, keeps it a contribution.
	c := u.mustOK(u.idem("POST", base+"/contributions", map[string]any{"amount": 4_000_000, "from_account_id": bankID}), 201, "contribute")
	cID := c.str("id")
	fixed := u.mustOK(u.idem("PUT", "/api/v1/transactions/"+cID, map[string]any{
		"amount": 3_000_000, "from_account_id": cashID, "to_account_id": invID,
		"transaction_date": c.str("transaction_date"), "version": c.num("version"),
	}), 200, "correct contribution")
	if fixed.num("amount") != 3_000_000 || fixed.str("from_account_id") != cashID {
		t.Errorf("corrected = %s", fixed.Raw)
	}
	if u.balance(bankID) != 10_000_000 || u.balance(cashID) != -2_000_000 {
		t.Errorf("balances after correction: bank %d cash %d", u.balance(bankID), u.balance(cashID))
	}
	checkInvestment(t, u.investment(invID), 3_000_000, 3_000_000, 0, 0)
	// It can't be turned into a plain transfer (the investment side keeps its class).
	expectErr(t, u.idem("PUT", "/api/v1/transactions/"+cID, map[string]any{
		"amount": 3_000_000, "from_account_id": cashID, "to_account_id": bankID,
		"transaction_date": c.str("transaction_date"), "version": fixed.num("version"),
	}), 422, "validation_failed")
	detail := u.mustOK(u.get("/api/v1/transactions/"+cID), 200, "detail")
	if n := len(detail.list("journal_entries")); n != 3 {
		t.Errorf("correction history has %d journal entries, want 3 (original, reversal, replacement)", n)
	}

	// Valuations: not editable, but reversible; history keeps both.
	v := u.mustOK(u.idem("POST", base+"/valuations", map[string]any{"value": 3_600_000}), 201, "value")
	vtx := v.str("transaction_id")
	vt := u.mustOK(u.get("/api/v1/transactions/"+vtx), 200, "valuation tx").Body
	if vt["type"] != "valuation" || num(vt["amount"]) != 600_000 || vt["account_id"] != invID {
		t.Errorf("valuation transaction = %v", vt)
	}
	expectErr(t, u.idem("PUT", "/api/v1/transactions/"+vtx, map[string]any{
		"amount": 1, "transaction_date": vt["transaction_date"], "version": vt["version"]}), 409, "not_correctable")
	u.mustOK(u.idem("POST", "/api/v1/transactions/"+vtx+"/reverse", map[string]any{"version": vt["version"], "reason": "typo"}), 200, "reverse valuation")
	checkInvestment(t, u.investment(invID), 3_000_000, 3_000_000, 0, 0)
	vals := u.mustOK(u.get(base+"/valuations"), 200, "valuations").list("valuations")
	if len(vals) != 1 || vals[0]["status"] != "reversed" || num(vals[0]["value"]) != 3_600_000 {
		t.Errorf("reversed valuation history = %v", vals)
	}
	if u.investment(invID)["last_valuation"] != nil {
		t.Errorf("a reversed valuation is not the last valuation")
	}

	// Reverse the contribution: money returns, nothing deleted.
	cur := u.mustOK(u.get("/api/v1/transactions/"+cID), 200, "contribution").Body
	u.mustOK(u.idem("POST", "/api/v1/transactions/"+cID+"/reverse", map[string]any{"version": cur["version"]}), 200, "reverse contribution")
	checkInvestment(t, u.investment(invID), 0, 0, 0, 0)
	if u.balance(cashID) != 1_000_000 {
		t.Errorf("cash after reversal = %d", u.balance(cashID))
	}
	rev := u.mustOK(u.get("/api/v1/transactions?account_id="+invID+"&status=reversed"), 200, "reversed").list("transactions")
	if len(rev) != 2 {
		t.Errorf("reversed history has %d, want 2", len(rev))
	}

	// Valuation dates follow the investment's activity; never in the future.
	u.mustOK(u.idem("POST", base+"/contributions", map[string]any{"amount": 1_000, "from_account_id": bankID}), 201, "contribute today")
	expectErr(t, u.idem("POST", base+"/valuations", map[string]any{"value": 1, "valuation_date": today().AddDate(0, 0, -1).Format("2006-01-02")}),
		422, "valuation_date_too_early")
	expectErr(t, u.idem("POST", base+"/valuations", map[string]any{"value": 1, "valuation_date": today().AddDate(0, 0, 2).Format("2006-01-02")}),
		422, "future_date")
	expectErr(t, u.idem("POST", base+"/valuations", map[string]any{"value": -1}), 422, "validation_failed")

	// Archiving needs a zero value.
	inv = u.investment(invID)
	expectErr(t, u.send("POST", base+"/archive", map[string]any{"version": inv["version"]}), 409, "account_not_empty")

	// Rename (editable name), with optimistic concurrency.
	ren := u.mustOK(u.send("PATCH", base, map[string]any{"name": "NSE stocks", "institution": "Faida", "version": inv["version"]}), 200, "rename")
	if ren.str("name") != "NSE stocks" || ren.str("institution") != "Faida" {
		t.Errorf("rename = %s", ren.Raw)
	}
	expectErr(t, u.send("PATCH", base, map[string]any{"name": "Again", "version": inv["version"]}), 409, "version_conflict")
	ledgerSumsToZero(t, e, u.ID)
}

func TestE2EInvestmentIsolationAndIdempotency(t *testing.T) {
	e := newE2E(t)
	alice, bob := e.register(t), e.register(t)
	aBank := alice.createAccount("Bank", "bank", 10_000_000)
	bBank := bob.createAccount("Bank", "bank", 10_000_000)
	inv := alice.createInvestment(map[string]any{"name": "MMF", "kind": "mmf", "initial_contribution": 1_000_000,
		"funding_account_id": aBank["id"]})
	invID := inv["id"].(string)
	base := "/api/v1/investments/" + invID

	// Bob can't see or touch Alice's investment.
	expectErr(t, bob.get(base), 404, "not_found")
	expectErr(t, bob.get(base+"/valuations"), 404, "not_found")
	expectErr(t, bob.idem("POST", base+"/contributions", map[string]any{"amount": 1, "from_account_id": bBank["id"]}), 404, "not_found")
	expectErr(t, bob.idem("POST", base+"/withdrawals", map[string]any{"amount": 1, "to_account_id": bBank["id"]}), 404, "not_found")
	expectErr(t, bob.idem("POST", base+"/valuations", map[string]any{"value": 1}), 404, "not_found")
	expectErr(t, bob.send("PATCH", base, map[string]any{"name": "Mine", "version": inv["version"]}), 404, "not_found")
	expectErr(t, bob.send("POST", base+"/archive", map[string]any{"version": inv["version"]}), 404, "not_found")
	if n := len(bob.investments().list("investments")); n != 0 {
		t.Errorf("bob sees %d investments", n)
	}
	// Nor fund his investment from Alice's account, or pay Alice's account.
	bInv := bob.createInvestment(map[string]any{"name": "Bob MMF", "kind": "mmf"})
	r := bob.idem("POST", "/api/v1/investments/"+bInv["id"].(string)+"/contributions", map[string]any{"amount": 1, "from_account_id": aBank["id"]})
	expectErr(t, r, 422, "validation_failed")
	r = bob.idem("POST", "/api/v1/investments", map[string]any{"name": "Y", "kind": "etf", "initial_contribution": 1, "funding_account_id": aBank["id"]})
	expectErr(t, r, 422, "validation_failed")
	if alice.balance(aBank["id"].(string)) != 9_000_000 {
		t.Errorf("alice's bank changed")
	}

	// Duplicate requests: same key → one effect, same response.
	key := uuid.NewString()
	h := map[string]string{"Idempotency-Key": key}
	body := map[string]any{"amount": 2_000_000, "from_account_id": aBank["id"]}
	first := e.request("POST", base+"/contributions", alice.Token, body, h)
	second := e.request("POST", base+"/contributions", alice.Token, body, h)
	if first.Status != 201 || second.Status != 201 || first.str("id") != second.str("id") {
		t.Fatalf("replay: %d %s / %d %s", first.Status, first.Raw, second.Status, second.Raw)
	}
	expectErr(t, e.request("POST", base+"/contributions", alice.Token, map[string]any{"amount": 3, "from_account_id": aBank["id"]}, h),
		422, "idempotency_key_reused")

	vkey := map[string]string{"Idempotency-Key": uuid.NewString()}
	v1 := e.request("POST", base+"/valuations", alice.Token, map[string]any{"value": 3_500_000}, vkey)
	v2 := e.request("POST", base+"/valuations", alice.Token, map[string]any{"value": 3_500_000}, vkey)
	if v1.Status != 201 || v1.str("id") != v2.str("id") {
		t.Errorf("valuation replay: %s / %s", v1.Raw, v2.Raw)
	}
	ckey := map[string]string{"Idempotency-Key": uuid.NewString()}
	cb := map[string]any{"name": "Dup", "kind": "etf", "initial_contribution": 100}
	c1 := e.request("POST", "/api/v1/investments", alice.Token, cb, ckey)
	c2 := e.request("POST", "/api/v1/investments", alice.Token, cb, ckey)
	if c1.Status != 201 || c1.str("id") != c2.str("id") {
		t.Errorf("create replay: %s / %s", c1.Raw, c2.Raw)
	}
	expectErr(t, alice.post(map[string]any{"type": "income", "amount": 1, "account_id": invID,
		"category_id": alice.categoryID("income", "Salary")}), 422, "validation_failed")
	expectErr(t, alice.idem("POST", base+"/contributions", map[string]any{"amount": 1}), 422, "validation_failed")
	expectErr(t, e.request("POST", base+"/valuations", alice.Token, map[string]any{"value": 1}, nil), 400, "idempotency_key_required")

	checkInvestment(t, alice.investment(invID), 3_500_000, 3_000_000, 0, 500_000)
	if alice.balance(aBank["id"].(string)) != 7_000_000 {
		t.Errorf("duplicate contribution moved money twice")
	}
	if n := len(alice.mustOK(alice.get(base+"/valuations"), 200, "vals").list("valuations")); n != 1 {
		t.Errorf("duplicate valuation recorded %d times", n)
	}
	o := alice.investments()
	if len(o.list("investments")) != 2 || o.num("total_value") != 3_500_100 {
		t.Errorf("duplicate create: %s", o.Raw)
	}
	ledgerSumsToZero(t, e, alice.ID)
	ledgerSumsToZero(t, e, bob.ID)
}

// TestInvestmentLegRulesEnforcedByDatabase bypasses the services and posts
// directly through the ledger: the database itself rejects a valuation on an
// everyday account and income into an investment (MN005 at commit).
func TestInvestmentLegRulesEnforcedByDatabase(t *testing.T) {
	e := newE2E(t)
	u := e.register(t)
	acct := u.createAccount("Cash", "cash", 1_000)
	inv := u.createInvestment(map[string]any{"name": "ETF", "kind": "etf", "initial_contribution": 1_000})
	userID := uuid.MustParse(u.ID)
	acctID, invID := uuid.MustParse(acct["id"].(string)), uuid.MustParse(inv["id"].(string))
	salary := uuid.MustParse(u.categoryID("income", "Salary"))

	cases := map[string]ledger.Record{
		"valuation on an everyday account": {UserID: userID, Type: ledger.TypeValuation, Date: today(), Legs: []ledger.Leg{
			{FinancialAccountID: &acctID, Amount: 10}, {SystemRole: ledger.RoleValuationGainLoss, Amount: -10}}},
		"income into an investment": {UserID: userID, Type: ledger.TypeIncome, Date: today(), Legs: []ledger.Leg{
			{FinancialAccountID: &invID, Amount: 10}, {CategoryID: &salary, Amount: 10}}},
		"valuation against opening balance equity": {UserID: userID, Type: ledger.TypeValuation, Date: today(), Legs: []ledger.Leg{
			{FinancialAccountID: &invID, Amount: 10}, {SystemRole: ledger.RoleOpeningBalanceEquity, Amount: -10}}},
	}
	for name, rec := range cases {
		t.Run(name, func(t *testing.T) {
			ctx := context.Background()
			tx, err := e.pool.Begin(ctx)
			if err != nil {
				t.Fatal(err)
			}
			defer func() { _ = tx.Rollback(ctx) }()
			if _, err := ledger.Post(ctx, store.New(tx), rec); err != nil {
				t.Fatalf("post: %v", err)
			}
			err = tx.Commit(ctx)
			var pgErr *pgconn.PgError
			if !errors.As(err, &pgErr) || pgErr.Code != "MN005" {
				t.Errorf("commit error = %v, want MN005", err)
			}
		})
	}
	// Valuation history is append-only.
	r := u.idem("POST", "/api/v1/investments/"+invID.String()+"/valuations", map[string]any{"value": 2_000})
	if r.Status != http.StatusCreated {
		t.Fatalf("value: %s", r.Raw)
	}
	if _, err := e.pool.Exec(context.Background(), `UPDATE investment_valuations SET notes = 'x' WHERE user_id = $1`, userID); err == nil {
		t.Errorf("updating valuation history succeeded")
	}
	if _, err := e.pool.Exec(context.Background(), `DELETE FROM investment_valuations WHERE user_id = $1`, userID); err == nil {
		t.Errorf("deleting valuation history succeeded")
	}
}
