package tests

import (
	"context"
	"math/rand"
	"strings"
	"sync"
	"testing"

	"github.com/google/uuid"
)

// Journey 7: randomized operations across two users, then a ledger
// cross-check straight against the database, plus cross-user isolation.
func TestE2ELedgerInvariantsRandomized(t *testing.T) {
	e := newE2E(t)
	rng := rand.New(rand.NewSource(20261225))

	type state struct {
		u        *user
		accounts []string
		income   []string
		expense  []string
		txs      []map[string]any // posted, not reversed
	}
	mk := func() *state {
		u := e.register(t)
		s := &state{u: u}
		for i, k := range []string{"mpesa", "bank", "cash"} {
			s.accounts = append(s.accounts, u.createAccount(k+" acct", k, int64(rng.Intn(3))*100000*int64(i))["id"].(string))
		}
		for _, c := range u.mustOK(u.get("/api/v1/categories"), 200, "cats").list("categories") {
			if c["kind"] == "income" {
				s.income = append(s.income, c["id"].(string))
			} else {
				s.expense = append(s.expense, c["id"].(string))
			}
		}
		return s
	}
	users := []*state{mk(), mk()}
	date := today().Format("2006-01-02")
	pick := func(xs []string) string { return xs[rng.Intn(len(xs))] }

	for i := 0; i < 200; i++ {
		s := users[rng.Intn(2)]
		u := s.u
		amt := int64(1 + rng.Intn(500000))
		switch op := rng.Intn(10); {
		case op < 3:
			s.txs = append(s.txs, u.mustPost(map[string]any{"type": "income", "account_id": pick(s.accounts), "category_id": pick(s.income), "amount": amt}))
		case op < 6:
			s.txs = append(s.txs, u.mustPost(map[string]any{"type": "expense", "account_id": pick(s.accounts), "category_id": pick(s.expense), "amount": amt}))
		case op < 8:
			a := rng.Perm(3)
			body := map[string]any{"type": "transfer", "from_account_id": s.accounts[a[0]], "to_account_id": s.accounts[a[1]], "amount": amt}
			if rng.Intn(2) == 0 {
				body["fee_amount"] = int64(rng.Intn(5000))
			}
			s.txs = append(s.txs, u.mustPost(body))
		case op == 8 && len(s.txs) > 0:
			j := rng.Intn(len(s.txs))
			tx := s.txs[j]
			body := map[string]any{"amount": int64(1 + rng.Intn(500000)), "transaction_date": date, "version": num(tx["version"]), "description": "corrected"}
			switch tx["type"] {
			case "transfer":
				a := rng.Perm(3)
				body["from_account_id"], body["to_account_id"] = s.accounts[a[0]], s.accounts[a[1]]
			case "income":
				body["account_id"], body["category_id"] = pick(s.accounts), pick(s.income)
			case "expense":
				body["account_id"], body["category_id"] = pick(s.accounts), pick(s.expense)
			}
			s.txs[j] = u.mustOK(u.idem("PUT", "/api/v1/transactions/"+tx["id"].(string), body), 200, "random correction").Body
		case op == 9 && len(s.txs) > 0:
			j := rng.Intn(len(s.txs))
			tx := s.txs[j]
			u.mustOK(u.idem("POST", "/api/v1/transactions/"+tx["id"].(string)+"/reverse", map[string]any{"version": num(tx["version"])}), 200, "random reverse")
			s.txs = append(s.txs[:j], s.txs[j+1:]...)
		}
	}

	ctx := context.Background()
	for _, s := range users {
		// Every posted entry balances.
		var unbalanced int
		if err := e.pool.QueryRow(ctx, `
			SELECT count(*) FROM (
			  SELECT e.id FROM journal_entries e JOIN journal_lines l ON l.journal_entry_id = e.id
			   WHERE e.user_id = $1 AND e.status = 'posted'
			   GROUP BY e.id HAVING sum(l.amount) <> 0 OR count(*) < 2) x`, s.u.ID).Scan(&unbalanced); err != nil {
			t.Fatal(err)
		}
		if unbalanced != 0 {
			t.Errorf("user %s has %d unbalanced entries", s.u.ID, unbalanced)
		}
		// Cache == ledger for every ledger account; API balance == ledger.
		var drift int
		if err := e.pool.QueryRow(ctx, `
			SELECT count(*) FROM account_balances b
			 WHERE b.user_id = $1 AND b.balance <> coalesce((
			   SELECT sum(l.amount) FROM journal_lines l JOIN journal_entries e ON e.id = l.journal_entry_id
			    WHERE l.ledger_account_id = b.ledger_account_id AND e.status = 'posted'), 0)`, s.u.ID).Scan(&drift); err != nil {
			t.Fatal(err)
		}
		if drift != 0 {
			t.Errorf("user %s: %d balance cache rows drift from the ledger", s.u.ID, drift)
		}
		var total int64
		for _, a := range s.accounts {
			var ledger int64
			if err := e.pool.QueryRow(ctx, `
				SELECT coalesce(sum(l.amount), 0) FROM financial_accounts f
				  JOIN journal_lines l ON l.ledger_account_id = f.ledger_account_id
				  JOIN journal_entries e ON e.id = l.journal_entry_id AND e.status = 'posted'
				 WHERE f.id = $1`, a).Scan(&ledger); err != nil {
				t.Fatal(err)
			}
			if got := s.u.balance(a); got != ledger {
				t.Errorf("account %s API balance %d != ledger %d", a, got, ledger)
			}
			total += ledger
		}
		if d := s.u.dashboard(); d.num("total_balance") != total {
			t.Errorf("dashboard total %d != Σ ledger %d", d.num("total_balance"), total)
		}
		// Income/expense: dashboard equals Σ of current non-reversed transactions' category legs this month.
		var wantInc, wantExp int64
		for _, tx := range s.txs {
			for _, l := range asList(tx["lines"]) {
				if l["category_id"] == nil {
					continue
				}
				if tx["type"] == "income" {
					wantInc += num(l["amount"])
				} else {
					wantExp += num(l["amount"])
				}
			}
		}
		d := s.u.dashboard()
		if d.num("monthly_income") != wantInc || d.num("monthly_expenses") != wantExp {
			t.Errorf("dashboard income/expenses %d/%d, want %d/%d", d.num("monthly_income"), d.num("monthly_expenses"), wantInc, wantExp)
		}
	}

	// Isolation: A can't see or use B's resources.
	a, b := users[0], users[1]
	expectErr(t, a.u.get("/api/v1/accounts/"+b.accounts[0]), 404, "not_found")
	expectErr(t, a.u.get("/api/v1/categories/"+b.expense[0]), 404, "not_found")
	if len(b.txs) > 0 {
		bt := b.txs[0]["id"].(string)
		expectErr(t, a.u.get("/api/v1/transactions/"+bt), 404, "not_found")
		r := a.u.idem("POST", "/api/v1/transactions/"+bt+"/reverse", map[string]any{"version": num(b.txs[0]["version"])})
		expectErr(t, r, 404, "not_found")
	}
	expectErr(t, a.u.send("PATCH", "/api/v1/accounts/"+b.accounts[0], map[string]any{"name": "pwned", "version": 1}), 404, "not_found")
	r := a.u.post(map[string]any{"type": "expense", "account_id": b.accounts[0], "category_id": a.expense[0], "amount": 1})
	if r.Status != 422 && r.Status != 404 {
		t.Errorf("using B's account: %d %s", r.Status, r.Raw)
	}
	r = a.u.post(map[string]any{"type": "transfer", "from_account_id": a.accounts[0], "to_account_id": b.accounts[0], "amount": 1})
	if r.Status != 422 && r.Status != 404 {
		t.Errorf("transfer into B's account: %d %s", r.Status, r.Raw)
	}
	r = a.u.post(map[string]any{"type": "expense", "account_id": a.accounts[0], "category_id": b.expense[0], "amount": 1})
	if r.Status != 422 && r.Status != 404 {
		t.Errorf("using B's category: %d %s", r.Status, r.Raw)
	}
	for _, tx := range a.u.mustOK(a.u.get("/api/v1/transactions?limit=100&account_id="+b.accounts[0]), 200, "filter by B account").list("transactions") {
		t.Errorf("A sees B's transaction %v", tx["id"])
	}
}

// Journey 8: idempotency.
func TestE2EIdempotency(t *testing.T) {
	e := newE2E(t)
	u := e.register(t)
	mp := u.createAccount("M-Pesa", "mpesa", 0)["id"].(string)
	food := u.categoryID("expense", "Food")
	body := map[string]any{"type": "expense", "account_id": mp, "category_id": food, "amount": 1234}
	key := uuid.NewString()
	h := map[string]string{"Idempotency-Key": key}

	first := e.request("POST", "/api/v1/transactions", u.Token, body, h)
	u.mustOK(first, 201, "first")
	replay := e.request("POST", "/api/v1/transactions", u.Token, body, h)
	if replay.Status != 201 || replay.str("id") != first.str("id") {
		t.Errorf("replay: %d id %q vs %q", replay.Status, replay.str("id"), first.str("id"))
	}
	if b := u.balance(mp); b != -1234 {
		t.Errorf("balance after replay = %d, want -1234 (posted once)", b)
	}
	diff := map[string]any{"type": "expense", "account_id": mp, "category_id": food, "amount": 9999}
	expectErr(t, e.request("POST", "/api/v1/transactions", u.Token, diff, h), 422, "idempotency_key_reused")
	expectErr(t, u.send("POST", "/api/v1/transactions", body), 400, "idempotency_key_required")
	expectErr(t, u.send("POST", "/api/v1/accounts", map[string]any{"name": "NoKey", "kind": "cash"}), 400, "idempotency_key_required")

	// Account creation replay creates one account.
	ah := map[string]string{"Idempotency-Key": uuid.NewString()}
	a1 := e.request("POST", "/api/v1/accounts", u.Token, map[string]any{"name": "Bank", "kind": "bank", "opening_balance": 500}, ah)
	a2 := e.request("POST", "/api/v1/accounts", u.Token, map[string]any{"name": "Bank", "kind": "bank", "opening_balance": 500}, ah)
	if a1.Status != 201 || a2.Status != 201 || a1.str("id") != a2.str("id") {
		t.Errorf("account replay: %d/%d %q/%q", a1.Status, a2.Status, a1.str("id"), a2.str("id"))
	}

	// Concurrent duplicates post exactly once.
	ckey := map[string]string{"Idempotency-Key": uuid.NewString()}
	cbody := map[string]any{"type": "expense", "account_id": mp, "category_id": food, "amount": 1000}
	var wg sync.WaitGroup
	ids := make([]string, 10)
	codes := make([]int, 10)
	for i := 0; i < 10; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			r := e.request("POST", "/api/v1/transactions", u.Token, cbody, ckey)
			ids[i], codes[i] = r.str("id"), r.Status
		}(i)
	}
	wg.Wait()
	for i := range ids {
		if codes[i] != 201 || ids[i] != ids[0] {
			t.Errorf("concurrent duplicate %d: %d %q (first %q)", i, codes[i], ids[i], ids[0])
		}
	}
	if b := u.balance(mp); b != -2234 {
		t.Errorf("balance after concurrent duplicates = %d, want -2234", b)
	}
	var n int
	if err := e.pool.QueryRow(context.Background(), `SELECT count(*) FROM transactions WHERE user_id = $1 AND type = 'expense'`, u.ID).Scan(&n); err != nil {
		t.Fatal(err)
	}
	if n != 2 {
		t.Errorf("expense transactions = %d, want 2", n)
	}
}

// Journey 9: robustness of input handling.
func TestE2ERobustness(t *testing.T) {
	e := newE2E(t)
	u := e.register(t)
	mp := u.createAccount("M-Pesa", "mpesa", 0)["id"].(string)
	food := u.categoryID("expense", "Food")
	base := func(extra map[string]any) map[string]any {
		b := map[string]any{"type": "expense", "account_id": mp, "category_id": food, "amount": 100}
		for k, v := range extra {
			b[k] = v
		}
		return b
	}
	tomorrow := today().AddDate(0, 0, 1).Format("2006-01-02")
	expectErr(t, u.post(base(map[string]any{"transaction_date": tomorrow})), 422, "future_date")
	for _, amt := range []any{0, -5, int64(1000000000000001)} {
		if r := u.post(base(map[string]any{"amount": amt})); r.Status != 422 {
			t.Errorf("amount %v: %d %s", amt, r.Status, r.Raw)
		}
	}
	key := map[string]string{"Idempotency-Key": uuid.NewString()}
	expectErr(t, e.request("POST", "/api/v1/transactions", u.Token,
		`{"type":"expense","account_id":"`+mp+`","category_id":"`+food+`","amount":10.5}`, key), 400, "invalid_json")
	expectErr(t, u.post(base(map[string]any{"bogus": true})), 400, "invalid_json")
	expectErr(t, u.post(base(map[string]any{"currency": "USD"})), 422, "unsupported_currency")
	expectErr(t, e.request("POST", "/api/v1/transactions", u.Token, `{"type":`, map[string]string{"Idempotency-Key": uuid.NewString()}), 400, "invalid_json")
	big := `{"type":"expense","description":"` + strings.Repeat("x", 70*1024) + `"}`
	expectErr(t, e.request("POST", "/api/v1/transactions", u.Token, big, map[string]string{"Idempotency-Key": uuid.NewString()}), 413, "body_too_large")
	expectErr(t, u.post(base(map[string]any{"category_id": "not-a-uuid"})), 400, "invalid_json")

	r := u.send("DELETE", "/api/v1/transactions", nil)
	expectErr(t, r, 405, "method_not_allowed")
	if r.Header.Get("Allow") == "" {
		t.Error("405 without Allow header")
	}
	expectErr(t, u.send("DELETE", "/api/v1/accounts/"+mp, nil), 405, "method_not_allowed")
	expectErr(t, e.request("GET", "/api/v1/transactions", "", nil, nil), 401, "unauthorized")
	expectErr(t, e.request("GET", "/api/v1/dashboard", "not.a.jwt", nil, nil), 401, "unauthorized")
	expectErr(t, e.request("GET", "/api/v1/nope", u.Token, nil, nil), 404, "not_found")
	expectErr(t, u.get("/api/v1/accounts/not-a-uuid"), 404, "not_found")
	if b := u.balance(mp); b != 0 {
		t.Errorf("rejected requests changed the balance: %d", b)
	}
}
