package investments

import (
	"errors"
	"testing"

	"github.com/google/uuid"

	"github.com/l-tting/moneta/backend/internal/httpx"
)

func i64(v int64) *int64   { return &v }
func str(s string) *string { return &s }

func fieldsOf(t *testing.T, err error) map[string]bool {
	t.Helper()
	var e *httpx.Error
	if !errors.As(err, &e) {
		t.Fatalf("error = %v, want *httpx.Error", err)
	}
	out := map[string]bool{}
	for _, d := range e.Details {
		out[d.Field] = true
	}
	return out
}

func TestValidateCreate(t *testing.T) {
	acct := uuid.New()
	for kind := range Kinds {
		in, err := ValidateCreate(CreateRequest{Name: "  My " + kind + " ", Kind: kind, InitialContribution: i64(100), CurrentValue: i64(120)})
		if err != nil {
			t.Fatalf("%s: %v", kind, err)
		}
		if in.Name != "My "+kind || in.Contribution != 100 || *in.CurrentValue != 120 {
			t.Errorf("%s: %+v", kind, in)
		}
	}
	in, err := ValidateCreate(CreateRequest{Name: "Empty", Kind: "etf"})
	if err != nil || in.Contribution != 0 || in.CurrentValue != nil {
		t.Errorf("empty investment: %+v %v", in, err)
	}
	for name, tc := range map[string]struct {
		req   CreateRequest
		field string
	}{
		"blank name":          {CreateRequest{Name: " ", Kind: "mmf"}, "name"},
		"unknown kind":        {CreateRequest{Name: "X", Kind: "bank"}, "kind"},
		"negative":            {CreateRequest{Name: "X", Kind: "mmf", InitialContribution: i64(-1)}, "initial_contribution"},
		"too large":           {CreateRequest{Name: "X", Kind: "mmf", CurrentValue: i64(1_000_000_000_000_001)}, "current_value"},
		"bad date":            {CreateRequest{Name: "X", Kind: "mmf", InvestmentDate: str("25/12/2026")}, "investment_date"},
		"funding without sum": {CreateRequest{Name: "X", Kind: "mmf", FundingAccountID: &acct}, "funding_account_id"},
		"value without sum":   {CreateRequest{Name: "X", Kind: "mmf", CurrentValue: i64(5)}, "current_value"},
	} {
		_, err := ValidateCreate(tc.req)
		if !fieldsOf(t, err)[tc.field] {
			t.Errorf("%s: no error for %s (%v)", name, tc.field, err)
		}
	}
	if _, err := ValidateCreate(CreateRequest{Name: "X", Kind: "mmf", Currency: str("USD")}); err == nil {
		t.Error("USD accepted")
	}
}

func TestValidateMove(t *testing.T) {
	acct := uuid.New()
	m, err := ValidateMove(MoveRequest{Amount: i64(500), FromAccountID: &acct, Description: str(" Top-up ")}, true)
	if err != nil || m.AccountID != acct || m.Amount != 500 || m.Description != "Top-up" {
		t.Errorf("contribution: %+v %v", m, err)
	}
	if _, err := ValidateMove(MoveRequest{Amount: i64(500), ToAccountID: &acct}, false); err != nil {
		t.Errorf("withdrawal: %v", err)
	}
	f := fieldsOf(t, func() error {
		_, err := ValidateMove(MoveRequest{Amount: i64(0), ToAccountID: &acct}, true)
		return err
	}())
	if !f["amount"] || !f["from_account_id"] || !f["to_account_id"] {
		t.Errorf("contribution with zero amount and wrong side: %v", f)
	}
	f = fieldsOf(t, func() error { _, err := ValidateMove(MoveRequest{}, false); return err }())
	if !f["amount"] || !f["to_account_id"] {
		t.Errorf("empty withdrawal: %v", f)
	}
}

func TestValidateValuation(t *testing.T) {
	if v, err := ValidateValuation(ValuationRequest{Value: i64(0)}); err != nil || v.Value != 0 {
		t.Errorf("zero value is valid (an investment can be worth nothing): %v", err)
	}
	if !fieldsOf(t, func() error { _, err := ValidateValuation(ValuationRequest{}); return err }())["value"] {
		t.Error("missing value accepted")
	}
	if !fieldsOf(t, func() error { _, err := ValidateValuation(ValuationRequest{Value: i64(-5)}); return err }())["value"] {
		t.Error("negative value accepted")
	}
}

func TestSummaryAndOverview(t *testing.T) {
	a := Investment{Status: "active", CurrentValue: 1_150, Contributions: 1_500, Withdrawals: 500}
	summarize(&a)
	if a.NetContributions != 1_000 || a.GainLoss != 150 {
		t.Errorf("summary = %+v", a)
	}
	b := Investment{Status: "archived", CurrentValue: 0, Contributions: 1_000, Withdrawals: 900}
	summarize(&b)
	if b.GainLoss != -100 {
		t.Errorf("realized loss = %d", b.GainLoss)
	}
	o := overview([]Investment{a, b}, "active")
	if len(o.Investments) != 1 || o.TotalValue != 1_150 || o.TotalContributions != 2_500 ||
		o.TotalWithdrawals != 1_400 || o.TotalNetContributions != 1_100 || o.TotalGainLoss != 50 {
		t.Errorf("overview = %+v", o)
	}
	if o.TotalValue != o.TotalNetContributions+o.TotalGainLoss {
		t.Error("totals identity broken")
	}
	if n := len(overview([]Investment{a, b}, "all").Investments); n != 2 {
		t.Errorf("all = %d", n)
	}
}
