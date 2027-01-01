package ledger

import (
	"math"
	"testing"
)

func TestFormatMinor(t *testing.T) {
	for in, want := range map[int64]string{
		0: "0.00", 5: "0.05", 123456: "1,234.56", 100000000: "1,000,000.00", -150: "-1.50",
		math.MinInt64: "-92,233,720,368,547,758.08",
	} {
		if got := FormatMinor(in); got != want {
			t.Errorf("FormatMinor(%d) = %q, want %q", in, got, want)
		}
	}
}
