package transactions

import (
	"context"
	"encoding/base64"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/google/uuid"

	"github.com/l-tting/moneta/backend/internal/httpx"
	"github.com/l-tting/moneta/backend/internal/idempotency"
	"github.com/l-tting/moneta/backend/internal/ledger"
)

// Service implements the transaction use cases.
type Service struct {
	repo *Repo
	now  func() time.Time
}

// NewService returns a Service.
func NewService(repo *Repo) *Service { return &Service{repo: repo, now: time.Now} }

// Create records income, an expense or a transfer.
func (s *Service) Create(ctx context.Context, userID uuid.UUID, idem idempotency.Request, req CreateRequest, requestID string) (idempotency.Response, error) {
	spec, err := ValidateCreate(req)
	if err != nil {
		return idempotency.Response{}, err
	}
	return s.repo.Create(ctx, userID, idem, spec, s.now(), requestID)
}

// Correct replaces a posted transaction's values (D27).
func (s *Service) Correct(ctx context.Context, userID, id uuid.UUID, idem idempotency.Request, req CorrectRequest, requestID string) (idempotency.Response, error) {
	if req.Version == nil {
		return idempotency.Response{}, httpx.Validation(httpx.FieldError{Field: "version", Message: "is required"})
	}
	return s.repo.Correct(ctx, userID, id, idem, *req.Version,
		func(typ string) (Spec, error) { return ValidateCorrect(typ, req) }, s.now(), requestID)
}

// Reverse voids a posted transaction.
func (s *Service) Reverse(ctx context.Context, userID, id uuid.UUID, idem idempotency.Request, req ReverseRequest, requestID string) (idempotency.Response, error) {
	if req.Version == nil {
		return idempotency.Response{}, httpx.Validation(httpx.FieldError{Field: "version", Message: "is required"})
	}
	if req.Reason != nil && utf8.RuneCountInString(*req.Reason) > 500 {
		return idempotency.Response{}, httpx.Validation(httpx.FieldError{Field: "reason", Message: "must be at most 500 characters"})
	}
	return s.repo.Reverse(ctx, userID, id, idem, *req.Version, req.Reason, requestID)
}

// Get returns transaction details.
func (s *Service) Get(ctx context.Context, userID, id uuid.UUID) (Detail, error) {
	return s.repo.Get(ctx, userID, id)
}

// Page is one page of history.
type Page struct {
	Transactions []Transaction `json:"transactions"`
	NextCursor   *string       `json:"next_cursor"`
}

// List returns a page of history for the given filter.
func (s *Service) List(ctx context.Context, userID uuid.UUID, f Filter) (Page, error) {
	limit := f.Limit
	f.Limit = limit + 1 // one extra row tells us whether another page exists
	rows, err := s.repo.List(ctx, userID, f)
	if err != nil {
		return Page{}, err
	}
	page := Page{Transactions: rows}
	if int32(len(rows)) > limit {
		page.Transactions = rows[:limit]
		last := page.Transactions[limit-1]
		c := encodeCursor(last.TransactionDate, last.ID)
		page.NextCursor = &c
	}
	return page, nil
}

// Recent returns the n most recent transactions (dashboard).
func (s *Service) Recent(ctx context.Context, userID uuid.UUID, n int32) ([]Transaction, error) {
	return s.repo.List(ctx, userID, Filter{Limit: n})
}

func encodeCursor(date string, id uuid.UUID) string {
	return base64.RawURLEncoding.EncodeToString([]byte(date + "|" + id.String()))
}

func decodeCursor(c string) (time.Time, uuid.UUID, bool) {
	b, err := base64.RawURLEncoding.DecodeString(c)
	if err != nil {
		return time.Time{}, uuid.Nil, false
	}
	date, idStr, ok := strings.Cut(string(b), "|")
	if !ok {
		return time.Time{}, uuid.Nil, false
	}
	d, err := ledger.ParseDate(date)
	if err != nil {
		return time.Time{}, uuid.Nil, false
	}
	id, err := uuid.Parse(idStr)
	if err != nil {
		return time.Time{}, uuid.Nil, false
	}
	return d, id, true
}

// escapeLike escapes ILIKE wildcards so q is matched literally.
func escapeLike(s string) string {
	return strings.NewReplacer(`\`, `\\`, `%`, `\%`, `_`, `\_`).Replace(s)
}

// ParseFilter validates the list query parameters.
func ParseFilter(v url.Values) (Filter, error) {
	bad := func(msg string) (Filter, error) {
		return Filter{}, httpx.NewError(http.StatusBadRequest, "invalid_parameter", msg)
	}
	f := Filter{Limit: 50}
	switch t := v.Get("type"); t {
	case "", ledger.TypeIncome, ledger.TypeExpense, ledger.TypeTransfer, ledger.TypeOpeningBalance, ledger.TypeValuation:
		f.Type = t
	default:
		return bad("type must be income, expense, transfer, opening_balance or valuation.")
	}
	switch st := v.Get("status"); st {
	case "", "all":
	case "posted", "reversed":
		f.Status = st
	default:
		return bad("status must be posted, reversed or all.")
	}
	for _, p := range []struct {
		name string
		dst  **uuid.UUID
	}{{"account_id", &f.AccountID}, {"category_id", &f.CategoryID}} {
		if raw := v.Get(p.name); raw != "" {
			id, err := uuid.Parse(raw)
			if err != nil {
				return bad(p.name + " must be a UUID.")
			}
			*p.dst = &id
		}
	}
	for _, p := range []struct {
		name string
		dst  **time.Time
	}{{"from", &f.From}, {"to", &f.To}} {
		if raw := v.Get(p.name); raw != "" {
			d, err := ledger.ParseDate(raw)
			if err != nil {
				return bad(p.name + " must be a date (YYYY-MM-DD).")
			}
			*p.dst = &d
		}
	}
	if q := strings.TrimSpace(v.Get("q")); q != "" {
		if utf8.RuneCountInString(q) > 100 {
			return bad("q must be at most 100 characters.")
		}
		pat := "%" + escapeLike(q) + "%"
		f.Pattern = &pat
	}
	if raw := v.Get("limit"); raw != "" {
		n, err := strconv.Atoi(raw)
		if err != nil || n < 1 || n > 100 {
			return bad("limit must be between 1 and 100.")
		}
		f.Limit = int32(n)
	}
	if raw := v.Get("cursor"); raw != "" {
		d, id, ok := decodeCursor(raw)
		if !ok {
			return bad("cursor is invalid.")
		}
		f.CursorDate, f.CursorID = &d, &id
	}
	return f, nil
}
