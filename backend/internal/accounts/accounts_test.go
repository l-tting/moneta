package accounts

import (
	"encoding/json"
	"testing"

	"github.com/l-tting/moneta/backend/internal/httpx"
)

func code(err error) string {
	if e, ok := err.(*httpx.Error); ok {
		return e.Code
	}
	return ""
}

func TestValidateCreate(t *testing.T) {
	ob, neg, usd, kes := int64(100), int64(-1), "USD", "KES"
	if in, err := ValidateCreate(CreateRequest{Name: "  M-Pesa ", Kind: "mpesa", OpeningBalance: &ob, Currency: &kes}); err != nil || in.Name != "M-Pesa" || in.OpeningBalance != 100 {
		t.Errorf("valid: %+v %v", in, err)
	}
	for _, c := range []struct {
		req  CreateRequest
		code string
	}{
		{CreateRequest{Name: "", Kind: "bank"}, "validation_failed"},
		{CreateRequest{Name: "X", Kind: "loan"}, "validation_failed"},
		{CreateRequest{Name: "X", Kind: "cash", OpeningBalance: &neg}, "validation_failed"},
		{CreateRequest{Name: "X", Kind: "cash", Currency: &usd}, "unsupported_currency"},
	} {
		if _, err := ValidateCreate(c.req); code(err) != c.code {
			t.Errorf("%+v: %v, want %s", c.req, err, c.code)
		}
	}
}

func TestUpdateInstitutionTriState(t *testing.T) {
	var absent, null, set UpdateRequest
	_ = json.Unmarshal([]byte(`{"version":1}`), &absent)
	_ = json.Unmarshal([]byte(`{"version":1,"institution":null}`), &null)
	_ = json.Unmarshal([]byte(`{"version":1,"institution":"KCB"}`), &set)
	a, _ := ValidateUpdate(absent)
	n, _ := ValidateUpdate(null)
	s, _ := ValidateUpdate(set)
	if a.SetInstitution || !n.SetInstitution || n.Institution != nil || !s.SetInstitution || *s.Institution != "KCB" {
		t.Errorf("absent=%+v null=%+v set=%+v", a, n, s)
	}
	if _, err := ValidateUpdate(UpdateRequest{}); code(err) != "validation_failed" {
		t.Error("missing version accepted")
	}
}
