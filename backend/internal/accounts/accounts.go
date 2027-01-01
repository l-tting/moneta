// Package accounts manages financial accounts (M-Pesa, bank, cash): the
// real-world places money lives. Each maps 1:1 to an asset ledger account;
// balances are read from the ledger's balance cache and change only through
// posted transactions.
package accounts

import (
	"context"
	"net/http"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/google/uuid"

	"github.com/l-tting/moneta/backend/internal/httpx"
	"github.com/l-tting/moneta/backend/internal/idempotency"
	"github.com/l-tting/moneta/backend/internal/ledger"
)

// Account is the API representation (openapi: Account).
type Account struct {
	ID          uuid.UUID  `json:"id"`
	Name        string     `json:"name"`
	Kind        string     `json:"kind"`
	Institution *string    `json:"institution"`
	Currency    string     `json:"currency"`
	Balance     int64      `json:"balance"`
	Status      string     `json:"status"`
	ArchivedAt  *time.Time `json:"archived_at"`
	SortOrder   int32      `json:"sort_order"`
	CreatedAt   time.Time  `json:"created_at"`
	UpdatedAt   time.Time  `json:"updated_at"`
	Version     int64      `json:"version"`
}

// CreateRequest is the body of POST /accounts.
type CreateRequest struct {
	Name           string  `json:"name"`
	Kind           string  `json:"kind"`
	Institution    *string `json:"institution,omitempty"`
	Currency       *string `json:"currency,omitempty"`
	OpeningBalance *int64  `json:"opening_balance,omitempty"`
	OpeningDate    *string `json:"opening_date,omitempty"`
	SortOrder      *int32  `json:"sort_order,omitempty"`
}

// UpdateRequest is the body of PATCH /accounts/{id}.
type UpdateRequest struct {
	Name        *string              `json:"name"`
	Institution ledger.Patch[string] `json:"institution"`
	SortOrder   *int32               `json:"sort_order"`
	Version     *int64               `json:"version"`
}

// VersionRequest is the body of archive/unarchive.
type VersionRequest struct {
	Version *int64 `json:"version"`
}

// NewAccount is a validated creation request.
type NewAccount struct {
	Name           string
	Kind           string
	Institution    *string
	OpeningBalance int64
	OpeningDate    *time.Time // nil = user's today
	SortOrder      int32
}

// Changes is a validated update.
type Changes struct {
	Name           *string
	SetInstitution bool
	Institution    *string
	SortOrder      *int32
	Version        int64
}

// Kinds supported in the MVP.
var Kinds = map[string]bool{"mpesa": true, "bank": true, "cash": true}

// ValidateCreate checks a creation request.
func ValidateCreate(req CreateRequest) (NewAccount, error) {
	var errs []httpx.FieldError
	out := NewAccount{Name: strings.TrimSpace(req.Name), Kind: req.Kind}
	if n := utf8.RuneCountInString(out.Name); n < 1 || n > 100 {
		errs = append(errs, httpx.FieldError{Field: "name", Message: "must be 1–100 characters"})
	}
	if !Kinds[req.Kind] {
		errs = append(errs, httpx.FieldError{Field: "kind", Message: "must be mpesa, bank or cash"})
	}
	if req.Institution != nil {
		inst := strings.TrimSpace(*req.Institution)
		if utf8.RuneCountInString(inst) > 100 {
			errs = append(errs, httpx.FieldError{Field: "institution", Message: "must be at most 100 characters"})
		}
		if inst != "" {
			out.Institution = &inst
		}
	}
	if req.OpeningBalance != nil {
		if *req.OpeningBalance < 0 || *req.OpeningBalance > ledger.MaxAmount {
			errs = append(errs, httpx.FieldError{Field: "opening_balance", Message: "must be between 0 and 10^15 minor units"})
		}
		out.OpeningBalance = *req.OpeningBalance
	}
	if req.OpeningDate != nil {
		d, err := ledger.ParseDate(*req.OpeningDate)
		if err != nil {
			errs = append(errs, httpx.FieldError{Field: "opening_date", Message: "must be a date (YYYY-MM-DD)"})
		} else {
			out.OpeningDate = &d
		}
	}
	if req.SortOrder != nil {
		out.SortOrder = *req.SortOrder
	}
	if len(errs) > 0 {
		return NewAccount{}, httpx.Validation(errs...)
	}
	if req.Currency != nil && *req.Currency != ledger.Currency {
		return NewAccount{}, httpx.NewError(http.StatusUnprocessableEntity, "unsupported_currency", "Only KES is supported.")
	}
	return out, nil
}

// ValidateUpdate checks an update request.
func ValidateUpdate(req UpdateRequest) (Changes, error) {
	var errs []httpx.FieldError
	c := Changes{SetInstitution: req.Institution.Set, SortOrder: req.SortOrder}
	if req.Version == nil {
		errs = append(errs, httpx.FieldError{Field: "version", Message: "is required"})
	} else {
		c.Version = *req.Version
	}
	if req.Name != nil {
		n := strings.TrimSpace(*req.Name)
		if l := utf8.RuneCountInString(n); l < 1 || l > 100 {
			errs = append(errs, httpx.FieldError{Field: "name", Message: "must be 1–100 characters"})
		}
		c.Name = &n
	}
	if req.Institution.Value != nil {
		inst := strings.TrimSpace(*req.Institution.Value)
		if utf8.RuneCountInString(inst) > 100 {
			errs = append(errs, httpx.FieldError{Field: "institution", Message: "must be at most 100 characters"})
		}
		if inst != "" {
			c.Institution = &inst
		}
	}
	if len(errs) > 0 {
		return Changes{}, httpx.Validation(errs...)
	}
	return c, nil
}

// Service implements the account use cases.
type Service struct {
	repo *Repo
	now  func() time.Time
}

// NewService returns a Service.
func NewService(repo *Repo) *Service { return &Service{repo: repo, now: time.Now} }

// List returns the user's accounts filtered by status ("active", "archived", "all").
func (s *Service) List(ctx context.Context, userID uuid.UUID, status string) ([]Account, error) {
	switch status {
	case "", "active":
		return s.repo.List(ctx, userID, "active")
	case "archived":
		return s.repo.List(ctx, userID, "archived")
	case "all":
		return s.repo.List(ctx, userID, "")
	}
	return nil, httpx.NewError(http.StatusBadRequest, "invalid_parameter", "status must be active, archived or all.")
}

// Get returns one account.
func (s *Service) Get(ctx context.Context, userID, id uuid.UUID) (Account, error) {
	return s.repo.Get(ctx, userID, id)
}

// Create creates an account (and its opening balance) idempotently.
func (s *Service) Create(ctx context.Context, userID uuid.UUID, idem idempotency.Request, in NewAccount, requestID string) (idempotency.Response, error) {
	return s.repo.Create(ctx, userID, idem, in, s.now(), requestID)
}

// Update edits descriptive fields.
func (s *Service) Update(ctx context.Context, userID, id uuid.UUID, c Changes, requestID string) (Account, error) {
	return s.repo.Update(ctx, userID, id, c, requestID)
}

// SetStatus archives or unarchives an account.
func (s *Service) SetStatus(ctx context.Context, userID, id uuid.UUID, version int64, status, requestID string) (Account, error) {
	return s.repo.SetStatus(ctx, userID, id, version, status, requestID)
}
