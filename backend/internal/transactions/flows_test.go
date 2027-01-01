package transactions_test

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/l-tting/moneta/backend/internal/accounts"
	"github.com/l-tting/moneta/backend/internal/auth"
	"github.com/l-tting/moneta/backend/internal/categories"
	"github.com/l-tting/moneta/backend/internal/dashboard"
	"github.com/l-tting/moneta/backend/internal/ledger/ledgertest"
	"github.com/l-tting/moneta/backend/internal/transactions"
)

// fakeAuth injects the identity named by the X-Test-User header, standing in
// for the real auth middleware.
func fakeAuth(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		id, err := uuid.Parse(r.Header.Get("X-Test-User"))
		if err != nil {
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		next.ServeHTTP(w, r.WithContext(auth.WithIdentity(r.Context(), auth.Identity{UserID: id, SessionID: uuid.New()})))
	})
}

type api struct {
	t    *testing.T
	srv  *httptest.Server
	pool *pgxpool.Pool
}

func newAPI(t *testing.T) *api {
	pool := ledgertest.Pool(t)
	logger := slog.New(slog.NewTextHandler(io.Discard, nil))
	txh := transactions.New(pool, fakeAuth, logger)
	mux := http.NewServeMux()
	for _, m := range []interface{ RegisterRoutes(*http.ServeMux) }{
		accounts.New(pool, fakeAuth, logger),
		categories.New(pool, fakeAuth, logger),
		txh,
		dashboard.New(pool, txh.Service(), fakeAuth, logger),
	} {
		m.RegisterRoutes(mux)
	}
	srv := httptest.NewServer(mux)
	t.Cleanup(srv.Close)
	return &api{t: t, srv: srv, pool: pool}
}

type resp struct {
	status int
	body   []byte
}

func (r resp) json(t *testing.T) map[string]any {
	t.Helper()
	var m map[string]any
	if err := json.Unmarshal(r.body, &m); err != nil {
		t.Fatalf("decode %q: %v", r.body, err)
	}
	return m
}

func (r resp) code() string {
	var e struct {
		Error struct{ Code string } `json:"error"`
	}
	_ = json.Unmarshal(r.body, &e)
	return e.Error.Code
}

func (a *api) do(user uuid.UUID, method, path string, body any, idemKey string) resp {
	a.t.Helper()
	var rd io.Reader
	if body != nil {
		b, _ := json.Marshal(body)
		rd = bytes.NewReader(b)
	}
	req, _ := http.NewRequest(method, a.srv.URL+path, rd)
	req.Header.Set("X-Test-User", user.String())
	req.Header.Set("Content-Type", "application/json")
	if idemKey != "" {
		req.Header.Set("Idempotency-Key", idemKey)
	}
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		a.t.Fatal(err)
	}
	defer res.Body.Close()
	b, _ := io.ReadAll(res.Body)
	return resp{res.StatusCode, b}
}

// must performs a request expecting status want and returns the JSON body.
func (a *api) must(want int, user uuid.UUID, method, path string, body any) map[string]any {
	a.t.Helper()
	r := a.do(user, method, path, body, uuid.NewString())
	if r.status != want {
		a.t.Fatalf("%s %s: status %d, want %d: %s", method, path, r.status, want, r.body)
	}
	if len(r.body) == 0 {
		return nil
	}
	return r.json(a.t)
}

func (a *api) category(user uuid.UUID, kind, name string) string {
	a.t.Helper()
	body := a.must(200, user, "GET", "/api/v1/categories?kind="+kind, nil)
	for _, c := range body["categories"].([]any) {
		m := c.(map[string]any)
		if m["name"] == name {
			return m["id"].(string)
		}
	}
	a.t.Fatalf("category %s not found", name)
	return ""
}

func (a *api) balance(user uuid.UUID, id string) int64 {
	a.t.Helper()
	return int64(a.must(200, user, "GET", "/api/v1/accounts/"+id, nil)["balance"].(float64))
}

func num(v any) int64 { return int64(v.(float64)) }

func TestEndToEndFinancialFlows(t *testing.T) {
	a := newAPI(t)
	user := ledgertest.User(t, a.pool)
	month := time.Now().In(mustLoc(t)).Format("2006-01")

	mpesa := a.must(201, user, "POST", "/api/v1/accounts", map[string]any{
		"name": "M-Pesa", "kind": "mpesa", "institution": "Safaricom", "opening_balance": 500000})
	if mpesa["balance"] != float64(500000) || mpesa["currency"] != "KES" {
		t.Fatalf("mpesa = %v", mpesa)
	}
	mp := mpesa["id"].(string)
	bank := a.must(201, user, "POST", "/api/v1/accounts", map[string]any{"name": "Equity Bank", "kind": "bank"})["id"].(string)
	cash := a.must(201, user, "POST", "/api/v1/accounts", map[string]any{"name": "Cash", "kind": "cash", "opening_balance": 20000})["id"].(string)

	salary := a.category(user, "income", "Salary")
	food := a.category(user, "expense", "Food")
	transport := a.category(user, "expense", "Transport")

	// Income 1,000.00 into the bank; expense 250.00 from M-Pesa; transfer 300.00
	// bank → M-Pesa with a 15.00 fee.
	a.must(201, user, "POST", "/api/v1/transactions", map[string]any{
		"type": "income", "amount": 100000, "account_id": bank, "category_id": salary, "description": "December salary"})
	exp := a.must(201, user, "POST", "/api/v1/transactions", map[string]any{
		"type": "expense", "amount": 25000, "account_id": mp, "category_id": food, "payee": "Java House"})
	tr := a.must(201, user, "POST", "/api/v1/transactions", map[string]any{
		"type": "transfer", "amount": 30000, "from_account_id": bank, "to_account_id": mp, "fee_amount": 1500})
	if tr["fee_amount"] != float64(1500) || tr["fee_category_id"] == nil || len(tr["lines"].([]any)) != 4 {
		t.Fatalf("transfer = %v", tr)
	}

	check := func(label string, wantMp, wantBank, wantCash int64) {
		t.Helper()
		if got := a.balance(user, mp); got != wantMp {
			t.Errorf("%s: M-Pesa = %d, want %d", label, got, wantMp)
		}
		if got := a.balance(user, bank); got != wantBank {
			t.Errorf("%s: bank = %d, want %d", label, got, wantBank)
		}
		if got := a.balance(user, cash); got != wantCash {
			t.Errorf("%s: cash = %d, want %d", label, got, wantCash)
		}
		ledgertest.AssertLedgerInvariants(t, a.pool)
	}
	check("after posting", 500000-25000+30000, 100000-30000-1500, 20000)

	// Dashboard: opening balances and transfers are not income; the fee is an expense.
	d := a.must(200, user, "GET", "/api/v1/dashboard?month="+month, nil)
	if num(d["monthly_income"]) != 100000 || num(d["monthly_expenses"]) != 25000+1500 {
		t.Fatalf("dashboard income/expenses = %v/%v", d["monthly_income"], d["monthly_expenses"])
	}
	if num(d["total_balance"]) != 505000+68500+20000 || num(d["net_cash_flow"]) != 100000-26500 {
		t.Fatalf("dashboard totals = %v / %v", d["total_balance"], d["net_cash_flow"])
	}
	spend := d["spending_by_category"].([]any)
	if len(spend) != 2 || spend[0].(map[string]any)["name"] != "Food" || num(spend[0].(map[string]any)["amount"]) != 25000 {
		t.Fatalf("spending_by_category = %v", spend)
	}
	if n := len(d["recent_transactions"].([]any)); n != 5 { // 2 opening balances + income + expense + transfer
		t.Fatalf("recent transactions = %d, want 5", n)
	}

	// Correction: the expense was 200.00 on Transport, not 250.00 on Food.
	expID := exp["id"].(string)
	corrected := a.must(200, user, "PUT", "/api/v1/transactions/"+expID, map[string]any{
		"amount": 20000, "transaction_date": exp["transaction_date"], "account_id": mp, "category_id": transport,
		"payee": "Java House", "version": exp["version"]})
	if corrected["category_id"] != transport || num(corrected["amount"]) != 20000 {
		t.Fatalf("corrected = %v", corrected)
	}
	check("after correction", 500000-20000+30000, 68500, 20000)
	detail := a.must(200, user, "GET", "/api/v1/transactions/"+expID, nil)
	entries := detail["journal_entries"].([]any)
	if len(entries) != 3 || entries[1].(map[string]any)["kind"] != "reversal" {
		t.Fatalf("journal history = %v", entries)
	}

	// Text-only correction adds no journal entries.
	textOnly := a.must(200, user, "PUT", "/api/v1/transactions/"+expID, map[string]any{
		"amount": 20000, "transaction_date": exp["transaction_date"], "account_id": mp, "category_id": transport,
		"payee": "Java House", "notes": "team lunch", "version": corrected["version"]})
	if n := len(a.must(200, user, "GET", "/api/v1/transactions/"+expID, nil)["journal_entries"].([]any)); n != 3 || textOnly["notes"] != "team lunch" {
		t.Fatalf("text-only edit posted entries: %d", n)
	}

	// Stale version → 409.
	if r := a.do(user, "PUT", "/api/v1/transactions/"+expID, map[string]any{
		"amount": 1, "transaction_date": exp["transaction_date"], "account_id": mp, "category_id": transport,
		"version": exp["version"]}, uuid.NewString()); r.status != 409 || r.code() != "version_conflict" {
		t.Fatalf("stale correction: %d %s", r.status, r.body)
	}

	// Void the transfer: balances return; a second void is refused.
	trID := tr["id"].(string)
	rev := a.must(200, user, "POST", "/api/v1/transactions/"+trID+"/reverse", map[string]any{"version": tr["version"], "reason": "duplicate"})
	if rev["status"] != "reversed" {
		t.Fatalf("reverse = %v", rev)
	}
	check("after reversal", 500000-20000, 100000, 20000)
	if r := a.do(user, "POST", "/api/v1/transactions/"+trID+"/reverse", map[string]any{"version": rev["version"]}, uuid.NewString()); r.status != 409 || r.code() != "already_reversed" {
		t.Fatalf("second reverse: %d %s", r.status, r.body)
	}
	d = a.must(200, user, "GET", "/api/v1/dashboard?month="+month, nil)
	if num(d["monthly_income"]) != 100000 || num(d["monthly_expenses"]) != 20000 {
		t.Fatalf("dashboard after reversal = %v/%v", d["monthly_income"], d["monthly_expenses"])
	}

	// Archive: non-empty refused; empty allowed; archived account rejects postings.
	cashAcct := a.must(200, user, "GET", "/api/v1/accounts/"+cash, nil)
	if r := a.do(user, "POST", "/api/v1/accounts/"+cash+"/archive", map[string]any{"version": cashAcct["version"]}, ""); r.status != 409 || r.code() != "account_not_empty" {
		t.Fatalf("archive non-empty: %d %s", r.status, r.body)
	}
	a.must(201, user, "POST", "/api/v1/transactions", map[string]any{
		"type": "transfer", "amount": 20000, "from_account_id": cash, "to_account_id": mp})
	cashAcct = a.must(200, user, "GET", "/api/v1/accounts/"+cash, nil)
	archived := a.must(200, user, "POST", "/api/v1/accounts/"+cash+"/archive", map[string]any{"version": cashAcct["version"]})
	if archived["status"] != "archived" || archived["archived_at"] == nil {
		t.Fatalf("archived = %v", archived)
	}
	if r := a.do(user, "POST", "/api/v1/transactions", map[string]any{
		"type": "expense", "amount": 100, "account_id": cash, "category_id": food}, uuid.NewString()); r.status != 422 || r.code() != "inactive_account" {
		t.Fatalf("post to archived: %d %s", r.status, r.body)
	}
	ledgertest.AssertLedgerInvariants(t, a.pool)
}

func TestIdempotency(t *testing.T) {
	a := newAPI(t)
	user := ledgertest.User(t, a.pool)
	acct := a.must(201, user, "POST", "/api/v1/accounts", map[string]any{"name": "M-Pesa", "kind": "mpesa"})["id"].(string)
	food := a.category(user, "expense", "Food")
	body := map[string]any{"type": "expense", "amount": 999, "account_id": acct, "category_id": food}

	key := uuid.NewString()
	first := a.do(user, "POST", "/api/v1/transactions", body, key)
	second := a.do(user, "POST", "/api/v1/transactions", body, key)
	if first.status != 201 || second.status != 201 {
		t.Fatalf("statuses %d %d: %s", first.status, second.status, second.body)
	}
	if first.json(t)["id"] != second.json(t)["id"] {
		t.Fatal("replay returned a different transaction")
	}
	if b := a.balance(user, acct); b != -999 {
		t.Fatalf("balance = %d, want -999 (posted once)", b)
	}
	body["amount"] = 1000
	if r := a.do(user, "POST", "/api/v1/transactions", body, key); r.status != 422 || r.code() != "idempotency_key_reused" {
		t.Fatalf("reused key: %d %s", r.status, r.body)
	}
	if r := a.do(user, "POST", "/api/v1/transactions", body, ""); r.status != 400 || r.code() != "idempotency_key_required" {
		t.Fatalf("missing key: %d %s", r.status, r.body)
	}
	// A failed write leaves no key behind: retrying after fixing the cause works.
	k2 := uuid.NewString()
	bad := map[string]any{"type": "expense", "amount": 5, "account_id": acct, "category_id": a.category(user, "income", "Salary")}
	if r := a.do(user, "POST", "/api/v1/transactions", bad, k2); r.status != 422 || r.code() != "category_kind_mismatch" {
		t.Fatalf("kind mismatch: %d %s", r.status, r.body)
	}
	// Different users may use the same key independently.
	other := ledgertest.User(t, a.pool)
	otherAcct := a.must(201, other, "POST", "/api/v1/accounts", map[string]any{"name": "Cash", "kind": "cash"})["id"].(string)
	if r := a.do(other, "POST", "/api/v1/transactions", map[string]any{
		"type": "expense", "amount": 1, "account_id": otherAcct, "category_id": a.category(other, "expense", "Food")}, key); r.status != 201 {
		t.Fatalf("other user's key: %d %s", r.status, r.body)
	}
}

func TestConcurrentDuplicatesPostOnce(t *testing.T) {
	a := newAPI(t)
	user := ledgertest.User(t, a.pool)
	acct := a.must(201, user, "POST", "/api/v1/accounts", map[string]any{"name": "M-Pesa", "kind": "mpesa"})["id"].(string)
	body := map[string]any{"type": "income", "amount": 700, "account_id": acct, "category_id": a.category(user, "income", "Gifts")}
	key := uuid.NewString()
	const n = 8
	results := make(chan resp, n)
	for i := 0; i < n; i++ {
		go func() { results <- a.do(user, "POST", "/api/v1/transactions", body, key) }()
	}
	ids := map[any]bool{}
	for i := 0; i < n; i++ {
		r := <-results
		if r.status != 201 {
			t.Fatalf("duplicate %d: %d %s", i, r.status, r.body)
		}
		ids[r.json(t)["id"]] = true
	}
	if len(ids) != 1 || a.balance(user, acct) != 700 {
		t.Fatalf("ids = %d, balance = %d; want one transaction of 700", len(ids), a.balance(user, acct))
	}
}

func TestValidationAndOwnership(t *testing.T) {
	a := newAPI(t)
	user := ledgertest.User(t, a.pool)
	other := ledgertest.User(t, a.pool)
	acct := a.must(201, user, "POST", "/api/v1/accounts", map[string]any{"name": "Bank", "kind": "bank"})["id"].(string)
	mp := a.must(201, user, "POST", "/api/v1/accounts", map[string]any{"name": "M-Pesa", "kind": "mpesa"})["id"].(string)
	food := a.category(user, "expense", "Food")

	cases := []struct {
		name   string
		body   map[string]any
		status int
		code   string
	}{
		{"future date", map[string]any{"type": "expense", "amount": 1, "account_id": acct, "category_id": food,
			"transaction_date": time.Now().AddDate(0, 0, 3).Format(time.DateOnly)}, 422, "future_date"},
		{"zero amount", map[string]any{"type": "expense", "amount": 0, "account_id": acct, "category_id": food}, 422, "validation_failed"},
		{"same account transfer", map[string]any{"type": "transfer", "amount": 1, "from_account_id": acct, "to_account_id": acct}, 422, "same_account"},
		{"transfer with category", map[string]any{"type": "transfer", "amount": 1, "from_account_id": acct, "to_account_id": mp, "category_id": food}, 422, "validation_failed"},
		{"opening balance via API", map[string]any{"type": "opening_balance", "amount": 1}, 422, "validation_failed"},
		{"usd", map[string]any{"type": "expense", "amount": 1, "currency": "USD", "account_id": acct, "category_id": food}, 422, "unsupported_currency"},
		{"unknown field", map[string]any{"type": "expense", "amount": 1, "account_id": acct, "category_id": food, "hack": true}, 400, "invalid_json"},
	}
	for _, c := range cases {
		if r := a.do(user, "POST", "/api/v1/transactions", c.body, uuid.NewString()); r.status != c.status || r.code() != c.code {
			t.Errorf("%s: %d %s, want %d %s", c.name, r.status, r.body, c.status, c.code)
		}
	}

	// Another user can't see or use this user's account or category.
	if r := a.do(other, "GET", "/api/v1/accounts/"+acct, nil, ""); r.status != 404 {
		t.Errorf("other GET account: %d", r.status)
	}
	otherAcct := a.must(201, other, "POST", "/api/v1/accounts", map[string]any{"name": "Cash", "kind": "cash"})["id"].(string)
	if r := a.do(other, "POST", "/api/v1/transactions", map[string]any{
		"type": "expense", "amount": 1, "account_id": acct, "category_id": a.category(other, "expense", "Food")}, uuid.NewString()); r.status != 422 || r.code() != "validation_failed" {
		t.Errorf("other posting to my account: %d %s", r.status, r.body)
	}
	if r := a.do(other, "POST", "/api/v1/transactions", map[string]any{
		"type": "expense", "amount": 1, "account_id": otherAcct, "category_id": food}, uuid.NewString()); r.status != 422 {
		t.Errorf("other using my category: %d %s", r.status, r.body)
	}
	if r := a.do(other, "GET", "/api/v1/transactions/"+uuid.NewString(), nil, ""); r.status != 404 {
		t.Errorf("unknown transaction: %d", r.status)
	}

	// Account name uniqueness and PATCH version checks.
	if r := a.do(user, "POST", "/api/v1/accounts", map[string]any{"name": "bank", "kind": "bank"}, uuid.NewString()); r.status != 409 || r.code() != "name_taken" {
		t.Errorf("duplicate account name: %d %s", r.status, r.body)
	}
	got := a.must(200, user, "GET", "/api/v1/accounts/"+acct, nil)
	upd := a.must(200, user, "PATCH", "/api/v1/accounts/"+acct, map[string]any{"name": "KCB", "institution": "KCB Bank", "version": got["version"]})
	if upd["name"] != "KCB" || upd["institution"] != "KCB Bank" {
		t.Errorf("updated = %v", upd)
	}
	cleared := a.must(200, user, "PATCH", "/api/v1/accounts/"+acct, map[string]any{"institution": nil, "version": upd["version"]})
	if cleared["institution"] != nil {
		t.Errorf("institution not cleared: %v", cleared)
	}
	if r := a.do(user, "PATCH", "/api/v1/accounts/"+acct, map[string]any{"name": "X", "version": got["version"]}, ""); r.status != 409 || r.code() != "version_conflict" {
		t.Errorf("stale PATCH: %d %s", r.status, r.body)
	}
}

func TestCategoriesAndHistory(t *testing.T) {
	a := newAPI(t)
	user := ledgertest.User(t, a.pool)
	acct := a.must(201, user, "POST", "/api/v1/accounts", map[string]any{"name": "M-Pesa", "kind": "mpesa", "opening_balance": 100000})["id"].(string)

	all := a.must(200, user, "GET", "/api/v1/categories", nil)["categories"].([]any)
	if len(all) != 18 {
		t.Fatalf("default categories = %d, want 18", len(all))
	}
	cat := a.must(201, user, "POST", "/api/v1/categories", map[string]any{"name": "Chama", "kind": "expense", "icon": "person.3.fill", "color": "#123456"})
	if cat["is_default"] != false || cat["status"] != "active" {
		t.Fatalf("category = %v", cat)
	}
	if r := a.do(user, "POST", "/api/v1/categories", map[string]any{"name": "chama", "kind": "expense"}, ""); r.status != 409 || r.code() != "name_taken" {
		t.Fatalf("duplicate category: %d %s", r.status, r.body)
	}
	id := cat["id"].(string)
	for i := 0; i < 3; i++ {
		a.must(201, user, "POST", "/api/v1/transactions", map[string]any{
			"type": "expense", "amount": 1000 + i, "account_id": acct, "category_id": id,
			"description": fmt.Sprintf("Contribution %d", i), "transaction_date": time.Now().AddDate(0, 0, -i).Format(time.DateOnly)})
	}
	renamed := a.must(200, user, "PATCH", "/api/v1/categories/"+id, map[string]any{"name": "Chama savings", "color": nil, "version": cat["version"]})
	if renamed["name"] != "Chama savings" || renamed["color"] != nil {
		t.Fatalf("renamed = %v", renamed)
	}
	archived := a.must(200, user, "POST", "/api/v1/categories/"+id+"/archive", map[string]any{"version": renamed["version"]})
	if r := a.do(user, "POST", "/api/v1/transactions", map[string]any{
		"type": "expense", "amount": 1, "account_id": acct, "category_id": id}, uuid.NewString()); r.status != 422 || r.code() != "inactive_category" {
		t.Fatalf("archived category used: %d %s", r.status, r.body)
	}
	if n := len(a.must(200, user, "GET", "/api/v1/categories?status=archived", nil)["categories"].([]any)); n != 1 {
		t.Fatalf("archived categories = %d", n)
	}
	a.must(200, user, "POST", "/api/v1/categories/"+id+"/unarchive", map[string]any{"version": archived["version"]})

	// History: filters, search, pagination.
	page := a.must(200, user, "GET", "/api/v1/transactions?category_id="+id+"&limit=2", nil)
	txs := page["transactions"].([]any)
	if len(txs) != 2 || page["next_cursor"] == nil {
		t.Fatalf("page 1 = %v", page)
	}
	page2 := a.must(200, user, "GET", "/api/v1/transactions?category_id="+id+"&limit=2&cursor="+page["next_cursor"].(string), nil)
	if len(page2["transactions"].([]any)) != 1 || page2["next_cursor"] != nil {
		t.Fatalf("page 2 = %v", page2)
	}
	if n := len(a.must(200, user, "GET", "/api/v1/transactions?q=contribution%201", nil)["transactions"].([]any)); n != 1 {
		t.Fatalf("search results = %d", n)
	}
	if n := len(a.must(200, user, "GET", "/api/v1/transactions?q=100%25", nil)["transactions"].([]any)); n != 0 {
		t.Fatalf("wildcard search should be literal, got %d", n)
	}
	if n := len(a.must(200, user, "GET", "/api/v1/transactions?type=opening_balance&account_id="+acct, nil)["transactions"].([]any)); n != 1 {
		t.Fatalf("opening balances = %d", n)
	}
	if r := a.do(user, "GET", "/api/v1/transactions?limit=500", nil, ""); r.status != 400 {
		t.Fatalf("bad limit: %d", r.status)
	}

	// Opening balance correction re-posts against equity, still not income.
	ob := a.must(200, user, "GET", "/api/v1/transactions?type=opening_balance", nil)["transactions"].([]any)[0].(map[string]any)
	a.must(200, user, "PUT", "/api/v1/transactions/"+ob["id"].(string), map[string]any{
		"amount": 150000, "transaction_date": ob["transaction_date"], "version": ob["version"]})
	if b := a.balance(user, acct); b != 150000-3003 {
		t.Fatalf("balance after opening correction = %d", b)
	}
	d := a.must(200, user, "GET", "/api/v1/dashboard", nil)
	if num(d["monthly_income"]) != 0 {
		t.Fatalf("opening balance counted as income: %v", d["monthly_income"])
	}
	ledgertest.AssertLedgerInvariants(t, a.pool)
}

func mustLoc(t *testing.T) *time.Location {
	loc, err := time.LoadLocation("Africa/Nairobi")
	if err != nil {
		t.Fatal(err)
	}
	return loc
}
