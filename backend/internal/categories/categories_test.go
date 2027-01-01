package categories

import (
	"testing"

	"github.com/l-tting/moneta/backend/internal/httpx"
)

func TestValidateCreate(t *testing.T) {
	good, bad := "#AABBCC", "red"
	if _, err := ValidateCreate(CreateRequest{Name: "Chama", Kind: "expense", Color: &good}); err != nil {
		t.Errorf("valid: %v", err)
	}
	for _, r := range []CreateRequest{
		{Name: "", Kind: "expense"},
		{Name: "X", Kind: "asset"},
		{Name: "X", Kind: "income", Color: &bad},
	} {
		if e, ok := func() (*httpx.Error, bool) { _, err := ValidateCreate(r); e, ok := err.(*httpx.Error); return e, ok }(); !ok || e.Code != "validation_failed" {
			t.Errorf("%+v accepted", r)
		}
	}
}
