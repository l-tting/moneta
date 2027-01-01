package transactions

import (
	"net/url"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/l-tting/moneta/backend/internal/httpx"
	"github.com/l-tting/moneta/backend/internal/ledger"
)

func ptr[T any](v T) *T { return &v }

func errCode(err error) string {
	if e, ok := err.(*httpx.Error); ok {
		return e.Code
	}
	return ""
}

// journalSum maps legs to journal amounts (income category legs are credits)
// and sums them; every leg set the service builds must balance.
func journalSum(legs []ledger.Leg) int64 {
	var sum int64
	for _, l := range legs {
		if l.ExpectKind == "income" {
			sum -= l.Amount
		} else {
			sum += l.Amount
		}
	}
	return sum
}

func TestLegsAlwaysBalance(t *testing.T) {
	a, b, c := uuid.New(), uuid.New(), uuid.New()
	shapes := map[string]Shape{
		ledger.TypeIncome:         {Amount: 500, AccountID: &a, CategoryID: &c},
		ledger.TypeExpense:        {Amount: 500, AccountID: &a, CategoryID: &c},
		ledger.TypeTransfer:       {Amount: 500, FromAccountID: &a, ToAccountID: &b, FeeAmount: 25, FeeCategoryID: &c},
		ledger.TypeOpeningBalance: {Amount: 500, AccountID: &a},
	}
	for typ, s := range shapes {
		if sum := journalSum(Legs(typ, s)); sum != 0 {
			t.Errorf("%s legs sum to %d", typ, sum)
		}
	}
	// A transfer never carries an income leg, and its fee leg is a positive expense (FI-3, C11).
	for _, l := range Legs(ledger.TypeTransfer, shapes[ledger.TypeTransfer]) {
		if l.ExpectKind == "income" || (l.CategoryID != nil && l.Amount <= 0) {
			t.Errorf("transfer leg %+v", l)
		}
	}
	if n := len(Legs(ledger.TypeTransfer, Shape{Amount: 1, FromAccountID: &a, ToAccountID: &b})); n != 2 {
		t.Errorf("fee-less transfer has %d legs", n)
	}
}

func TestValidateCreate(t *testing.T) {
	a, b, c := uuid.New(), uuid.New(), uuid.New()
	ok := []CreateRequest{
		{Type: "income", Amount: ptr[int64](1), AccountID: &a, CategoryID: &c},
		{Type: "expense", Amount: ptr[int64](ledger.MaxAmount), AccountID: &a, CategoryID: &c, TransactionDate: ptr("2026-01-31")},
		{Type: "transfer", Amount: ptr[int64](10), FromAccountID: &a, ToAccountID: &b, FeeAmount: ptr[int64](0)},
	}
	for i, r := range ok {
		if _, err := ValidateCreate(r); err != nil {
			t.Errorf("ok[%d]: %v", i, err)
		}
	}
	bad := []struct {
		req  CreateRequest
		code string
	}{
		{CreateRequest{Type: "loan", Amount: ptr[int64](1)}, "validation_failed"},
		{CreateRequest{Type: "income", AccountID: &a, CategoryID: &c}, "validation_failed"},
		{CreateRequest{Type: "income", Amount: ptr[int64](-5), AccountID: &a, CategoryID: &c}, "validation_failed"},
		{CreateRequest{Type: "income", Amount: ptr(ledger.MaxAmount + 1), AccountID: &a, CategoryID: &c}, "validation_failed"},
		{CreateRequest{Type: "expense", Amount: ptr[int64](1), AccountID: &a}, "validation_failed"},
		{CreateRequest{Type: "expense", Amount: ptr[int64](1), AccountID: &a, CategoryID: &c, FromAccountID: &b}, "validation_failed"},
		{CreateRequest{Type: "expense", Amount: ptr[int64](1), AccountID: &a, CategoryID: &c, TransactionDate: ptr("31/01/2026")}, "validation_failed"},
		{CreateRequest{Type: "transfer", Amount: ptr[int64](1), FromAccountID: &a, ToAccountID: &a}, "same_account"},
		{CreateRequest{Type: "transfer", Amount: ptr[int64](1), FromAccountID: &a, ToAccountID: &b, FeeAmount: ptr[int64](-1)}, "validation_failed"},
		{CreateRequest{Type: "transfer", Amount: ptr[int64](1), FromAccountID: &a, ToAccountID: &b, CategoryID: &c}, "validation_failed"},
		{CreateRequest{Type: "income", Amount: ptr[int64](1), AccountID: &a, CategoryID: &c, Currency: ptr("USD")}, "unsupported_currency"},
		{CreateRequest{Type: "opening_balance", Amount: ptr[int64](1)}, "validation_failed"},
	}
	for i, c := range bad {
		if _, err := ValidateCreate(c.req); errCode(err) != c.code {
			t.Errorf("bad[%d]: got %v, want %s", i, err, c.code)
		}
	}
}

func TestValidateCorrectOpeningBalance(t *testing.T) {
	a := uuid.New()
	if _, err := ValidateCorrect("opening_balance", CorrectRequest{Amount: ptr[int64](5), TransactionDate: ptr("2026-01-01"), Version: ptr[int64](1)}); err != nil {
		t.Errorf("valid opening correction: %v", err)
	}
	if _, err := ValidateCorrect("opening_balance", CorrectRequest{Amount: ptr[int64](5), TransactionDate: ptr("2026-01-01"), AccountID: &a, Version: ptr[int64](1)}); errCode(err) != "validation_failed" {
		t.Errorf("account change on opening balance accepted: %v", err)
	}
	if _, err := ValidateCorrect("income", CorrectRequest{Amount: ptr[int64](5), TransactionDate: ptr("2026-01-01")}); errCode(err) != "validation_failed" {
		t.Errorf("missing version accepted: %v", err)
	}
}

func TestSameMoney(t *testing.T) {
	a, b, c := uuid.New(), uuid.New(), uuid.New()
	x := Shape{Amount: 10, FromAccountID: &a, ToAccountID: &b}
	y := Shape{Amount: 10, FromAccountID: ptr(a), ToAccountID: ptr(b), FeeCategoryID: &c} // fee category irrelevant without a fee
	if !sameMoney(x, y) {
		t.Error("equal shapes reported different")
	}
	y.Amount = 11
	if sameMoney(x, y) {
		t.Error("different amounts reported equal")
	}
}

func TestParseFilterAndCursor(t *testing.T) {
	id := uuid.New()
	f, err := ParseFilter(url.Values{"type": {"expense"}, "status": {"posted"}, "account_id": {id.String()},
		"from": {"2026-01-01"}, "to": {"2026-01-31"}, "q": {"50%_off"}, "limit": {"10"}})
	if err != nil {
		t.Fatal(err)
	}
	if f.Type != "expense" || f.Status != "posted" || *f.AccountID != id || f.Limit != 10 || *f.Pattern != `%50\%\_off%` {
		t.Errorf("filter = %+v pattern %q", f, *f.Pattern)
	}
	for _, v := range []url.Values{{"type": {"x"}}, {"limit": {"0"}}, {"limit": {"101"}}, {"from": {"x"}}, {"cursor": {"!!"}}, {"account_id": {"nope"}}} {
		if _, err := ParseFilter(v); errCode(err) != "invalid_parameter" {
			t.Errorf("%v accepted", v)
		}
	}
	c := encodeCursor("2026-02-03", id)
	d, gotID, ok := decodeCursor(c)
	if !ok || gotID != id || !d.Equal(time.Date(2026, 2, 3, 0, 0, 0, 0, time.UTC)) {
		t.Errorf("cursor round trip: %v %v %v", d, gotID, ok)
	}
}
