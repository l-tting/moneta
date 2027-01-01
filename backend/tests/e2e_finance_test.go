package tests

import (
	"fmt"
	"net/url"
	"testing"
)

// Journey 2: accounts lifecycle.
func TestE2EAccountsJourney(t *testing.T) {
	e := newE2E(t)
	u := e.register(t)

	mp := u.createAccount("M-Pesa", "mpesa", 500000)
	bk := u.createAccount("Equity Bank", "bank", 0)
	cs := u.createAccount("Wallet", "cash", 12345)
	if num(mp["balance"]) != 500000 || num(bk["balance"]) != 0 || num(cs["balance"]) != 12345 {
		t.Fatalf("opening balances wrong: %v %v %v", mp["balance"], bk["balance"], cs["balance"])
	}
	if mp["currency"] != "KES" || mp["status"] != "active" {
		t.Errorf("account = %v", mp)
	}

	// Invalid kind, duplicate name, negative opening balance.
	expectErr(t, u.idem("POST", "/api/v1/accounts", map[string]any{"name": "X", "kind": "savings"}), 422, "validation_failed")
	expectErr(t, u.idem("POST", "/api/v1/accounts", map[string]any{"name": "m-pesa", "kind": "mpesa"}), 409, "name_taken")
	expectErr(t, u.idem("POST", "/api/v1/accounts", map[string]any{"name": "Neg", "kind": "cash", "opening_balance": -1}), 422, "validation_failed")

	// Edit.
	id := mp["id"].(string)
	ed := u.mustOK(u.send("PATCH", "/api/v1/accounts/"+id, map[string]any{"name": "M-Pesa Main", "institution": "Safaricom", "version": num(mp["version"])}), 200, "edit")
	if ed.str("name") != "M-Pesa Main" || ed.str("institution") != "Safaricom" {
		t.Errorf("edited = %v", ed.Body)
	}
	expectErr(t, u.send("PATCH", "/api/v1/accounts/"+id, map[string]any{"name": "Stale", "version": num(mp["version"])}), 409, "version_conflict")
	expectErr(t, u.send("PATCH", "/api/v1/accounts/"+id, map[string]any{"kind": "bank", "version": ed.num("version")}), 400, "invalid_json")

	// Archive refused with a balance.
	expectErr(t, u.send("POST", "/api/v1/accounts/"+id+"/archive", map[string]any{"version": ed.num("version")}), 409, "account_not_empty")

	// Move the money out, then archive succeeds.
	u.mustPost(map[string]any{"type": "transfer", "from_account_id": id, "to_account_id": bk["id"], "amount": 500000})
	cur := u.account(id)
	if num(cur["balance"]) != 0 {
		t.Fatalf("balance after transfer out = %v", cur["balance"])
	}
	ar := u.mustOK(u.send("POST", "/api/v1/accounts/"+id+"/archive", map[string]any{"version": num(cur["version"])}), 200, "archive")
	if ar.str("status") != "archived" || ar.Body["archived_at"] == nil {
		t.Errorf("archived = %v", ar.Body)
	}

	// Archived account: hidden from default list, rejects transactions.
	for _, a := range u.mustOK(u.get("/api/v1/accounts"), 200, "list").list("accounts") {
		if a["id"] == id {
			t.Error("archived account in default (active) list")
		}
	}
	found := false
	for _, a := range u.mustOK(u.get("/api/v1/accounts?status=archived"), 200, "list archived").list("accounts") {
		found = found || a["id"] == id
	}
	if !found {
		t.Error("archived account missing from status=archived")
	}
	food := u.categoryID("expense", "Food")
	expectErr(t, u.post(map[string]any{"type": "expense", "account_id": id, "category_id": food, "amount": 100}), 422, "inactive_account")
	expectErr(t, u.post(map[string]any{"type": "transfer", "from_account_id": bk["id"], "to_account_id": id, "amount": 100}), 422, "inactive_account")

	// Unarchive.
	un := u.mustOK(u.send("POST", "/api/v1/accounts/"+id+"/unarchive", map[string]any{"version": ar.num("version")}), 200, "unarchive")
	if un.str("status") != "active" || un.Body["archived_at"] != nil {
		t.Errorf("unarchived = %v", un.Body)
	}
	u.mustPost(map[string]any{"type": "expense", "account_id": id, "category_id": food, "amount": 100})
	if b := u.balance(id); b != -100 {
		t.Errorf("overdraw allowed per contract; balance = %d, want -100", b)
	}
}

// Journey 3: categories.
func TestE2ECategoriesJourney(t *testing.T) {
	e := newE2E(t)
	u := e.register(t)

	inc := u.mustOK(u.get("/api/v1/categories?kind=income"), 200, "income").list("categories")
	exp := u.mustOK(u.get("/api/v1/categories?kind=expense"), 200, "expense").list("categories")
	if len(inc) != 8 || len(exp) != 10 {
		t.Fatalf("default categories: %d income, %d expense; want 8 and 10", len(inc), len(exp))
	}
	for _, c := range append(inc, exp...) {
		requireFields(t, "Category", c, "id", "name", "kind", "is_default", "status", "sort_order", "created_at", "updated_at", "version")
		if c["is_default"] != true {
			t.Errorf("default category not flagged: %v", c)
		}
	}

	c := u.mustOK(u.send("POST", "/api/v1/categories", map[string]any{"name": "Side hustle", "kind": "income", "icon": "briefcase", "color": "#12AB34"}), 201, "create category").Body
	if c["is_default"] != false || c["kind"] != "income" {
		t.Errorf("created = %v", c)
	}
	cid := c["id"].(string)
	expectErr(t, u.send("POST", "/api/v1/categories", map[string]any{"name": "side HUSTLE", "kind": "income"}), 409, "name_taken")
	expectErr(t, u.send("POST", "/api/v1/categories", map[string]any{"name": "Bad", "kind": "expense", "color": "red"}), 422, "validation_failed")

	ed := u.mustOK(u.send("PATCH", "/api/v1/categories/"+cid, map[string]any{"name": "Gigs", "color": nil, "version": num(c["version"])}), 200, "edit category")
	if ed.str("name") != "Gigs" || ed.Body["color"] != nil {
		t.Errorf("edited = %v", ed.Body)
	}

	acct := u.createAccount("M-Pesa", "mpesa", 0)
	// Kind mismatch: an income category on an expense.
	expectErr(t, u.post(map[string]any{"type": "expense", "account_id": acct["id"], "category_id": cid, "amount": 100}), 422, "category_kind_mismatch")
	u.mustPost(map[string]any{"type": "income", "account_id": acct["id"], "category_id": cid, "amount": 100})

	ar := u.mustOK(u.send("POST", "/api/v1/categories/"+cid+"/archive", map[string]any{"version": ed.num("version")}), 200, "archive category")
	if ar.str("status") != "archived" {
		t.Errorf("archived = %v", ar.Body)
	}
	expectErr(t, u.post(map[string]any{"type": "income", "account_id": acct["id"], "category_id": cid, "amount": 100}), 422, "inactive_category")
	for _, x := range u.mustOK(u.get("/api/v1/categories?kind=income"), 200, "list").list("categories") {
		if x["id"] == cid {
			t.Error("archived category in default list")
		}
	}
	un := u.mustOK(u.send("POST", "/api/v1/categories/"+cid+"/unarchive", map[string]any{"version": ar.num("version")}), 200, "unarchive category")
	if un.str("status") != "active" {
		t.Errorf("unarchived = %v", un.Body)
	}
	u.mustPost(map[string]any{"type": "income", "account_id": acct["id"], "category_id": cid, "amount": 100})
}

// Journey 4: income, expense, transfers and the dashboard.
func TestE2EMoneyMovementAndDashboard(t *testing.T) {
	e := newE2E(t)
	u := e.register(t)
	mp := u.createAccount("M-Pesa", "mpesa", 500000)["id"].(string)
	bk := u.createAccount("Bank", "bank", 1000000)["id"].(string)
	cs := u.createAccount("Cash", "cash", 0)["id"].(string)
	salary, food, transport := u.categoryID("income", "Salary"), u.categoryID("expense", "Food"), u.categoryID("expense", "Transport")
	fees := u.categoryID("expense", "Fees and charges")

	// Opening balances never count as income.
	d0 := u.dashboard()
	if d0.num("monthly_income") != 0 || d0.num("monthly_expenses") != 0 || d0.num("total_balance") != 1500000 {
		t.Fatalf("initial dashboard: %v", d0.Body)
	}

	inc := u.mustPost(map[string]any{"type": "income", "account_id": bk, "category_id": salary, "amount": 8000000, "description": "December salary"})
	if inc["account_id"] != bk || inc["category_id"] != salary || num(inc["amount"]) != 8000000 || inc["status"] != "posted" {
		t.Errorf("income = %v", inc)
	}
	u.mustPost(map[string]any{"type": "expense", "account_id": mp, "category_id": food, "amount": 45000, "payee": "Java"})
	u.mustPost(map[string]any{"type": "expense", "account_id": cs, "category_id": transport, "amount": 20000})
	tf := u.mustPost(map[string]any{"type": "transfer", "from_account_id": bk, "to_account_id": mp, "amount": 2000000, "fee_amount": 3300})
	if tf["from_account_id"] != bk || tf["to_account_id"] != mp || num(tf["fee_amount"]) != 3300 || tf["fee_category_id"] != fees {
		t.Errorf("transfer = %v", tf)
	}
	// Transfer lines: from -amount-fee, to +amount, fee category +fee; sums net only via fee.
	var acctSum, catSum int64
	for _, l := range asList(tf["lines"]) {
		if l["account_id"] != nil {
			acctSum += num(l["amount"])
		} else {
			catSum += num(l["amount"])
		}
	}
	if acctSum != -3300 || catSum != 3300 {
		t.Errorf("transfer legs: accounts %d, categories %d", acctSum, catSum)
	}
	u.mustPost(map[string]any{"type": "transfer", "from_account_id": mp, "to_account_id": cs, "amount": 100000})

	// Same account transfer rejected.
	expectErr(t, u.post(map[string]any{"type": "transfer", "from_account_id": mp, "to_account_id": mp, "amount": 1}), 422, "same_account")

	want := map[string]int64{
		mp: 500000 - 45000 + 2000000 - 100000,
		bk: 1000000 + 8000000 - 2000000 - 3300,
		cs: 0 - 20000 + 100000,
	}
	var total int64
	for id, w := range want {
		if got := u.balance(id); got != w {
			t.Errorf("balance %s = %d, want %d", id, got, w)
		}
		total += w
	}

	d := u.dashboard()
	if d.num("monthly_income") != 8000000 {
		t.Errorf("monthly_income = %d, want 8000000 (transfers/opening excluded)", d.num("monthly_income"))
	}
	if d.num("monthly_expenses") != 45000+20000+3300 {
		t.Errorf("monthly_expenses = %d, want %d (fee only from transfers)", d.num("monthly_expenses"), 45000+20000+3300)
	}
	if d.num("net_cash_flow") != d.num("monthly_income")-d.num("monthly_expenses") {
		t.Errorf("net_cash_flow = %d", d.num("net_cash_flow"))
	}
	if d.num("total_balance") != total {
		t.Errorf("total_balance = %d, want Σ balances %d", d.num("total_balance"), total)
	}
	var sumAccounts int64
	for _, a := range d.list("accounts") {
		sumAccounts += num(a["balance"])
	}
	if sumAccounts != total {
		t.Errorf("dashboard accounts sum %d != %d", sumAccounts, total)
	}
	spend := map[string]int64{}
	var order []int64
	for _, c := range d.list("spending_by_category") {
		spend[c["category_id"].(string)] = num(c["amount"])
		order = append(order, num(c["amount"]))
	}
	if len(spend) != 3 || spend[food] != 45000 || spend[transport] != 20000 || spend[fees] != 3300 {
		t.Errorf("spending_by_category = %v", spend)
	}
	for i := 1; i < len(order); i++ {
		if order[i] > order[i-1] {
			t.Errorf("spending_by_category not sorted desc: %v", order)
		}
	}
	if n := len(d.list("recent_transactions")); n != 7 { // 2 opening balances + 5 posted above
		t.Errorf("recent_transactions = %d, want 7", n)
	}

	// Another month has no flows.
	prev := today().AddDate(0, -1, 0).Format("2006-01")
	pd := u.mustOK(u.get("/api/v1/dashboard?month="+prev), 200, "prev month")
	if pd.num("monthly_income") != 0 || pd.num("monthly_expenses") != 0 {
		t.Errorf("previous month = %v", pd.Body)
	}
	expectErr(t, u.get("/api/v1/dashboard?month=2026-13"), 400, "invalid_parameter")
}

// Journey 5: corrections and reversals.
func TestE2ECorrectionsJourney(t *testing.T) {
	e := newE2E(t)
	u := e.register(t)
	mp := u.createAccount("M-Pesa", "mpesa", 1000000)["id"].(string)
	bk := u.createAccount("Bank", "bank", 1000000)["id"].(string)
	food, shopping := u.categoryID("expense", "Food"), u.categoryID("expense", "Shopping")
	date := today().Format("2006-01-02")

	tx := u.mustPost(map[string]any{"type": "expense", "account_id": mp, "category_id": food, "amount": 50000, "description": "Lunch", "transaction_date": date})
	id, v := tx["id"].(string), num(tx["version"])

	// Text-only edit: no ledger effect.
	r := u.mustOK(u.idem("PUT", "/api/v1/transactions/"+id, map[string]any{
		"amount": 50000, "transaction_date": date, "account_id": mp, "category_id": food,
		"description": "Team lunch", "notes": "with QA", "version": v}), 200, "text edit")
	v = r.num("version")
	det := u.mustOK(u.get("/api/v1/transactions/"+id), 200, "detail")
	if n := len(det.list("journal_entries")); n != 1 || det.str("description") != "Team lunch" {
		t.Fatalf("text edit: %d entries, desc %q", n, det.str("description"))
	}

	// Financial correction: amount, account and category change.
	r = u.mustOK(u.idem("PUT", "/api/v1/transactions/"+id, map[string]any{
		"amount": 70000, "transaction_date": date, "account_id": bk, "category_id": shopping,
		"description": "Shoes", "version": v}), 200, "correction")
	if r.num("amount") != 70000 || r.str("account_id") != bk || r.str("category_id") != shopping || r.str("status") != "posted" {
		t.Errorf("corrected = %v", r.Body)
	}
	v = r.num("version")
	det = u.mustOK(u.get("/api/v1/transactions/"+id), 200, "detail")
	requireFields(t, "TransactionDetail", det.Body, "journal_entries", "lines")
	entries := det.list("journal_entries")
	if len(entries) != 3 {
		t.Fatalf("journal entries = %d, want original + reversal + replacement", len(entries))
	}
	kinds := []any{entries[0]["kind"], entries[1]["kind"], entries[2]["kind"]}
	if fmt.Sprint(kinds) != "[standard reversal standard]" || entries[1]["reverses_entry_id"] != entries[0]["id"] {
		t.Errorf("entries kinds %v, reversal links %v→%v", kinds, entries[1]["reverses_entry_id"], entries[0]["id"])
	}
	for _, en := range entries {
		requireFields(t, "JournalEntry", en, "id", "entry_no", "kind", "entry_date", "posted_at", "lines")
		var s int64
		for _, l := range asList(en["lines"]) {
			requireFields(t, "JournalLine", l, "line_no", "ledger_account_id", "ledger_account_name", "amount", "currency")
			s += num(l["amount"])
		}
		if s != 0 {
			t.Errorf("entry %v unbalanced: %d", en["id"], s)
		}
	}
	if u.balance(mp) != 1000000 || u.balance(bk) != 1000000-70000 {
		t.Errorf("balances after correction: mp %d bk %d", u.balance(mp), u.balance(bk))
	}
	d := u.dashboard()
	sp := map[string]int64{}
	for _, c := range d.list("spending_by_category") {
		sp[c["category_id"].(string)] = num(c["amount"])
	}
	if _, ok := sp[food]; ok || sp[shopping] != 70000 || d.num("monthly_expenses") != 70000 {
		t.Errorf("dashboard after correction: spend %v expenses %d", sp, d.num("monthly_expenses"))
	}

	// Stale version.
	expectErr(t, u.idem("PUT", "/api/v1/transactions/"+id, map[string]any{"amount": 1, "transaction_date": date, "account_id": bk, "category_id": shopping, "version": v - 1}), 409, "version_conflict")
	// Type can't change: transfer fields on an expense are rejected.
	tc := u.idem("PUT", "/api/v1/transactions/"+id, map[string]any{"amount": 1, "transaction_date": date, "from_account_id": mp, "to_account_id": bk, "version": v})
	if tc.Status != 422 {
		t.Errorf("type change attempt: %d %s", tc.Status, tc.Raw)
	}

	// Reverse.
	rv := u.mustOK(u.idem("POST", "/api/v1/transactions/"+id+"/reverse", map[string]any{"version": v, "reason": "duplicate"}), 200, "reverse")
	if rv.str("status") != "reversed" || rv.Body["reversed_at"] == nil {
		t.Errorf("reversed = %v", rv.Body)
	}
	if u.balance(mp) != 1000000 || u.balance(bk) != 1000000 {
		t.Errorf("balances after reverse: %d %d", u.balance(mp), u.balance(bk))
	}
	d = u.dashboard()
	if d.num("monthly_expenses") != 0 || len(d.list("spending_by_category")) != 0 {
		t.Errorf("dashboard after reverse: %v", d.Body)
	}
	expectErr(t, u.idem("POST", "/api/v1/transactions/"+id+"/reverse", map[string]any{"version": rv.num("version")}), 409, "already_reversed")
	rput := u.idem("PUT", "/api/v1/transactions/"+id, map[string]any{"amount": 1, "transaction_date": date, "account_id": bk, "category_id": shopping, "version": rv.num("version")})
	if rput.Status != 409 {
		t.Errorf("editing a reversed transaction: %d %s", rput.Status, rput.Raw)
	}
	if n := len(u.mustOK(u.get("/api/v1/transactions/"+id), 200, "detail").list("journal_entries")); n != 4 {
		t.Errorf("entries after reverse = %d, want 4", n)
	}
}

// Journey 6: history, pagination and filters.
func TestE2EHistoryJourney(t *testing.T) {
	e := newE2E(t)
	u := e.register(t)
	mp := u.createAccount("M-Pesa", "mpesa", 0)["id"].(string)
	bk := u.createAccount("Bank", "bank", 0)["id"].(string)
	salary, food := u.categoryID("income", "Salary"), u.categoryID("expense", "Food")
	t0 := today()

	ids := map[string]bool{}
	for i := 0; i < 23; i++ {
		date := t0.AddDate(0, 0, -(i % 5)).Format("2006-01-02")
		var tx map[string]any
		switch i % 3 {
		case 0:
			tx = u.mustPost(map[string]any{"type": "income", "account_id": bk, "category_id": salary, "amount": 1000 + i, "transaction_date": date, "description": fmt.Sprintf("pay %d", i)})
		case 1:
			tx = u.mustPost(map[string]any{"type": "expense", "account_id": mp, "category_id": food, "amount": 100 + i, "transaction_date": date, "payee": "Naivas 50%_off"})
		default:
			tx = u.mustPost(map[string]any{"type": "transfer", "from_account_id": bk, "to_account_id": mp, "amount": 10 + i, "transaction_date": date})
		}
		ids[tx["id"].(string)] = true
	}

	// Pagination: every row exactly once, ordered date DESC, id DESC.
	seen := map[string]int{}
	cursor, pages := "", 0
	var prevDate, prevID string
	for {
		path := "/api/v1/transactions?limit=5"
		if cursor != "" {
			path += "&cursor=" + url.QueryEscape(cursor)
		}
		r := u.mustOK(u.get(path), 200, "page")
		pages++
		for _, tx := range r.list("transactions") {
			id, d := tx["id"].(string), tx["transaction_date"].(string)
			seen[id]++
			if prevDate != "" && (d > prevDate || (d == prevDate && id > prevID)) {
				t.Errorf("order violated: %s/%s after %s/%s", d, id, prevDate, prevID)
			}
			prevDate, prevID = d, id
		}
		nc, _ := r.Body["next_cursor"].(string)
		if nc == "" {
			break
		}
		cursor = nc
		if pages > 20 {
			t.Fatal("pagination does not terminate")
		}
	}
	if len(seen) != 23 || pages != 5 {
		t.Errorf("paginated %d distinct rows in %d pages, want 23 in 5", len(seen), pages)
	}
	for id, n := range seen {
		if n != 1 || !ids[id] {
			t.Errorf("row %s seen %d times (known=%v)", id, n, ids[id])
		}
	}

	count := func(q string) int {
		t.Helper()
		return len(u.mustOK(u.get("/api/v1/transactions?limit=100&"+q), 200, q).list("transactions"))
	}
	if n := count("type=income"); n != 8 {
		t.Errorf("type=income: %d, want 8", n)
	}
	if n := count("type=transfer"); n != 7 {
		t.Errorf("type=transfer: %d, want 7", n)
	}
	if n := count("account_id=" + mp); n != 15 {
		t.Errorf("account_id=mpesa: %d, want 15 (expenses + transfers)", n)
	}
	if n := count("category_id=" + food); n != 8 {
		t.Errorf("category_id=food: %d, want 8", n)
	}
	d := t0.Format("2006-01-02")
	if n := count("from=" + d + "&to=" + d); n != 5 {
		t.Errorf("from/to today: %d, want 5", n)
	}
	if n := count("q=PAY"); n != 8 {
		t.Errorf("q=PAY: %d, want 8", n)
	}
	if n := count("q=" + url.QueryEscape("50%_off")); n != 8 {
		t.Errorf("q literal wildcard chars: %d, want 8", n)
	}
	if n := count("q=" + url.QueryEscape("5%")); n != 0 {
		t.Errorf("q=5%% should match literally (none): %d", n)
	}
	if n := count("status=reversed"); n != 0 {
		t.Errorf("status=reversed: %d", n)
	}
	expectErr(t, u.get("/api/v1/transactions?limit=0"), 400, "invalid_parameter")
	expectErr(t, u.get("/api/v1/transactions?from=yesterday"), 400, "invalid_parameter")
	expectErr(t, u.get("/api/v1/transactions?cursor=garbage"), 400, "invalid_parameter")
	expectErr(t, u.get("/api/v1/transactions/00000000-0000-0000-0000-000000000000"), 404, "not_found")
}
