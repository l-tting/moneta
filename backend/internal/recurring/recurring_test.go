package recurring

import (
	"testing"
	"time"

	"github.com/l-tting/moneta/backend/internal/store"
)

func d(s string) time.Time {
	t, err := time.ParseInLocation(time.DateOnly, s, time.UTC)
	if err != nil {
		panic(err)
	}
	return t
}

func TestDueDateClampsToMonthEnd(t *testing.T) {
	for _, tc := range []struct {
		period string
		day    int
		want   string
	}{
		{"2027-01-01", 31, "2027-01-31"},
		{"2027-02-01", 31, "2027-02-28"},
		{"2028-02-01", 31, "2028-02-29"}, // leap year
		{"2028-02-01", 29, "2028-02-29"},
		{"2027-02-01", 29, "2027-02-28"},
		{"2100-02-01", 30, "2100-02-28"}, // century, not a leap year
		{"2000-02-01", 30, "2000-02-29"}, // divisible by 400: leap year
		{"2027-04-01", 31, "2027-04-30"},
		{"2027-04-01", 4, "2027-04-04"},
		{"2027-12-01", 1, "2027-12-01"},
	} {
		if got := DueDate(d(tc.period), tc.day).Format(time.DateOnly); got != tc.want {
			t.Errorf("DueDate(%s, %d) = %s, want %s", tc.period, tc.day, got, tc.want)
		}
	}
}

func TestFirstPeriod(t *testing.T) {
	for _, tc := range []struct {
		today string
		day   int
		want  string
	}{
		{"2026-12-26", 4, "2027-01-01"},  // due day passed: next month
		{"2026-12-26", 26, "2026-12-01"}, // due today: this month
		{"2026-12-26", 31, "2026-12-01"},
		{"2027-02-28", 31, "2027-02-01"}, // clamped due date is today
		{"2027-01-31", 30, "2027-02-01"},
	} {
		if got := FirstPeriod(d(tc.today), tc.day).Format(time.DateOnly); got != tc.want {
			t.Errorf("FirstPeriod(%s, %d) = %s, want %s", tc.today, tc.day, got, tc.want)
		}
	}
}

func TestPeriodsAcrossYearEnd(t *testing.T) {
	ps := Periods(d("2026-11-15"), d("2027-02-01"))
	var got []string
	for _, p := range ps {
		got = append(got, FormatMonth(p))
	}
	want := []string{"2026-11", "2026-12", "2027-01", "2027-02"}
	if len(got) != len(want) {
		t.Fatalf("got %v", got)
	}
	for i := range want {
		if got[i] != want[i] {
			t.Errorf("got %v, want %v", got, want)
		}
	}
	if len(Periods(d("2027-03-01"), d("2027-02-01"))) != 0 {
		t.Error("empty range should yield nothing")
	}
}

func TestEffectiveStatus(t *testing.T) {
	posted := store.NullTransactionStatus{TransactionStatus: store.TransactionStatusPosted, Valid: true}
	reversed := store.NullTransactionStatus{TransactionStatus: store.TransactionStatusReversed, Valid: true}
	none := store.NullTransactionStatus{}
	today := d("2027-01-10")
	for _, tc := range []struct {
		stored string
		tx     store.NullTransactionStatus
		due    string
		want   string
	}{
		{"pending", none, "2027-01-10", StatusPending}, // due today is not overdue
		{"pending", none, "2027-01-09", StatusOverdue},
		{"pending", none, "2027-02-04", StatusPending},
		{"paid", posted, "2026-12-04", StatusPaid},
		{"paid", reversed, "2026-12-04", StatusOverdue}, // reversed payment: owed again
		{"paid", reversed, "2027-01-30", StatusPending},
		{"skipped", none, "2026-12-04", StatusSkipped},
		{"cancelled", none, "2026-12-04", StatusCancelled},
	} {
		if got := EffectiveStatus(tc.stored, tc.tx, d(tc.due), today, false); got != tc.want {
			t.Errorf("%s/%v due %s: %s, want %s", tc.stored, tc.tx, tc.due, got, tc.want)
		}
	}
}

func TestEffectiveStatusOfRemovedExpense(t *testing.T) {
	posted := store.NullTransactionStatus{TransactionStatus: store.TransactionStatusPosted, Valid: true}
	reversed := store.NullTransactionStatus{TransactionStatus: store.TransactionStatusReversed, Valid: true}
	today := d("2027-01-10")
	if got := EffectiveStatus("paid", posted, d("2026-12-04"), today, true); got != StatusPaid {
		t.Errorf("paid history of a removed expense = %s, want paid", got)
	}
	if got := EffectiveStatus("paid", reversed, d("2026-12-04"), today, true); got != StatusCancelled {
		t.Errorf("reversed payment of a removed expense = %s, want cancelled", got)
	}
}

func TestTotals(t *testing.T) {
	paid := int64(1_200)
	tot := totals([]Payment{
		{Status: StatusPaid, ExpectedAmount: 1_100, PaidAmount: &paid},
		{Status: StatusPending, ExpectedAmount: 500},
		{Status: StatusOverdue, ExpectedAmount: 300},
		{Status: StatusSkipped, ExpectedAmount: 9_999},
		{Status: StatusCancelled, ExpectedAmount: 7_777},
	})
	if tot != (MonthTotals{Expected: 1_900, Paid: 1_200, Pending: 500, Overdue: 300}) {
		t.Errorf("totals = %+v", tot)
	}
}

func TestValidation(t *testing.T) {
	amt, day := int64(110_000), 4
	if _, err := ValidateCreate(CreateRequest{Name: "Netflix", Amount: &amt, DueDay: &day}); err == nil {
		t.Error("missing category accepted")
	}
	bad := 32
	monthly, weekly := "monthly", "weekly"
	for name, req := range map[string]CreateRequest{
		"due day 32": {Name: "X", Amount: &amt, DueDay: &bad},
		"weekly":     {Name: "X", Amount: &amt, DueDay: &day, Frequency: &weekly},
		"no name":    {Name: " ", Amount: &amt, DueDay: &day},
		"bad month":  {Name: "X", Amount: &amt, DueDay: &day, FirstMonth: &monthly},
	} {
		if _, err := ValidateCreate(req); err == nil {
			t.Errorf("%s accepted", name)
		}
	}
	zero := int64(0)
	if _, err := ValidatePay(PayRequest{Amount: &zero}); err == nil {
		t.Error("pay without account or with zero amount accepted")
	}
	if _, err := ValidateUpdate(UpdateRequest{}); err == nil {
		t.Error("update without version accepted")
	}
}

func TestReminderChoice(t *testing.T) {
	yes, no := true, false
	list := func(v ...int) *[]int { return &v }
	for _, tc := range []struct {
		name    string
		list    *[]int
		enabled *bool
		want    []int16
		err     bool
	}{
		{"unspecified", nil, nil, nil, false},
		{"enabled", nil, &yes, []int16{7, 3}, false},
		{"disabled", nil, &no, []int16{}, false},
		{"only 3", list(3), nil, []int16{3}, false},
		{"neither", list(), &yes, []int16{}, false}, // the list wins
		{"dedupe and order", list(3, 7, 3), nil, []int16{7, 3}, false},
		{"invalid", list(5), nil, nil, true},
	} {
		var e errs
		got := reminderChoice(&e, tc.list, tc.enabled)
		if (len(e) > 0) != tc.err {
			t.Errorf("%s: errors %v", tc.name, e)
		}
		if tc.want == nil && got != nil || tc.want != nil && (got == nil || len(got) != len(tc.want)) {
			t.Errorf("%s: got %v, want %v", tc.name, got, tc.want)
			continue
		}
		for i := range tc.want {
			if got[i] != tc.want[i] {
				t.Errorf("%s: got %v, want %v", tc.name, got, tc.want)
			}
		}
	}
}
