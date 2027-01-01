package recurring

import (
	"context"
	"log/slog"
	"net/http"
	"strconv"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/l-tting/moneta/backend/internal/httpx"
	"github.com/l-tting/moneta/backend/internal/idempotency"
	"github.com/l-tting/moneta/backend/internal/ledger"
)

// Service implements the recurring expense use cases.
type Service struct {
	repo *Repo
	now  func() time.Time
}

// NewService returns a Service.
func NewService(repo *Repo) *Service { return &Service{repo: repo, now: time.Now} }

// List returns recurring expenses filtered by status (active, paused, all).
func (s *Service) List(ctx context.Context, userID uuid.UUID, status string) ([]Expense, error) {
	switch status {
	case "", "all": // active and paused; removed ones only on request
		status = ""
	case ExpenseActive, ExpensePaused, ExpenseRemoved:
	default:
		return nil, httpx.NewError(http.StatusBadRequest, "invalid_parameter", "status must be active, paused, removed or all.")
	}
	return s.repo.List(ctx, userID, status, s.now())
}

// Get returns one expense with its payment history.
func (s *Service) Get(ctx context.Context, userID, id uuid.UUID) (ExpenseDetail, error) {
	return s.repo.Get(ctx, userID, id, s.now())
}

// Create registers a recurring expense.
func (s *Service) Create(ctx context.Context, userID uuid.UUID, idem idempotency.Request, in NewExpense, requestID string) (idempotency.Response, error) {
	return s.repo.Create(ctx, userID, idem, in, s.now(), requestID)
}

// Update edits a recurring expense.
func (s *Service) Update(ctx context.Context, userID, id uuid.UUID, c Changes, requestID string) (ExpenseDetail, error) {
	return s.repo.Update(ctx, userID, id, c, s.now(), requestID)
}

// SetStatus pauses ("paused") or resumes ("active").
func (s *Service) SetStatus(ctx context.Context, userID, id uuid.UUID, version int64, status, requestID string) (ExpenseDetail, error) {
	return s.repo.SetStatus(ctx, userID, id, version, status, s.now(), requestID)
}

// Remove soft-deletes a recurring expense.
func (s *Service) Remove(ctx context.Context, userID, id uuid.UUID, version int64, requestID string) (ExpenseDetail, error) {
	return s.repo.Remove(ctx, userID, id, version, s.now(), requestID)
}

// Upcoming returns unpaid payments due within days (default 45, max 92).
func (s *Service) Upcoming(ctx context.Context, userID uuid.UUID, days string) (Upcoming, error) {
	n := defaultReminderDays
	if days != "" {
		v, err := strconv.Atoi(days)
		if err != nil || v < 1 || v > maxReminderDays {
			return Upcoming{}, httpx.NewError(http.StatusBadRequest, "invalid_parameter", "days must be between 1 and 92.")
		}
		n = v
	}
	return s.repo.Upcoming(ctx, userID, n, s.now())
}

// Month returns a month's payments ("" = current month).
func (s *Service) Month(ctx context.Context, userID uuid.UUID, month string) (MonthOverview, error) {
	var m *time.Time
	if month != "" {
		t, ok := ParseMonth(month)
		if !ok {
			return MonthOverview{}, httpx.NewError(http.StatusBadRequest, "invalid_parameter", "month must be YYYY-MM.")
		}
		m = &t
	}
	return s.repo.Month(ctx, userID, m, s.now())
}

// Pay confirms a payment.
func (s *Service) Pay(ctx context.Context, userID, id uuid.UUID, idem idempotency.Request, in NewPayment, requestID string) (idempotency.Response, error) {
	return s.repo.Pay(ctx, userID, id, idem, in, s.now(), requestID)
}

// Handler serves /api/v1/recurring-expenses and /api/v1/recurring-payments.
type Handler struct {
	svc         *Service
	requireAuth func(http.Handler) http.Handler
	logf        func(*http.Request, error)
}

// New wires the module from a pool.
func New(pool *pgxpool.Pool, requireAuth func(http.Handler) http.Handler, logger *slog.Logger) *Handler {
	return &Handler{svc: NewService(NewRepo(pool)), requireAuth: requireAuth, logf: ledger.ErrorLogger(logger)}
}

// RegisterRoutes implements server.Module.
func (h *Handler) RegisterRoutes(mux *http.ServeMux) {
	handle := func(pattern string, f http.HandlerFunc) { mux.Handle(pattern, h.requireAuth(f)) }
	handle("GET /api/v1/recurring-expenses", h.list)
	handle("POST /api/v1/recurring-expenses", h.create)
	handle("GET /api/v1/recurring-expenses/{id}", h.get)
	handle("PATCH /api/v1/recurring-expenses/{id}", h.update)
	handle("POST /api/v1/recurring-expenses/{id}/pause", h.setStatus("paused"))
	handle("POST /api/v1/recurring-expenses/{id}/resume", h.setStatus("active"))
	handle("POST /api/v1/recurring-expenses/{id}/remove", h.setStatus(ExpenseRemoved))
	handle("GET /api/v1/recurring-payments/upcoming", h.upcoming)
	handle("GET /api/v1/recurring-payments", h.month)
	handle("POST /api/v1/recurring-payments/{id}/pay", h.pay)
}

func (h *Handler) fail(w http.ResponseWriter, r *http.Request, err error) {
	httpx.WriteErr(w, r, err, h.logf)
}

func (h *Handler) idempotent(w http.ResponseWriter, r *http.Request, dst any) (idempotency.Request, bool) {
	key, ok := ledger.IdempotencyKey(w, r)
	if !ok {
		return idempotency.Request{}, false
	}
	if err := httpx.DecodeJSON(w, r, dst); err != nil {
		h.fail(w, r, err)
		return idempotency.Request{}, false
	}
	idem, err := idempotency.NewRequest(key, r.Method, r.URL.Path, dst)
	if err != nil {
		h.fail(w, r, err)
		return idempotency.Request{}, false
	}
	return idem, true
}

func (h *Handler) list(w http.ResponseWriter, r *http.Request) {
	userID, ok := ledger.UserID(w, r)
	if !ok {
		return
	}
	out, err := h.svc.List(r.Context(), userID, r.URL.Query().Get("status"))
	if err != nil {
		h.fail(w, r, err)
		return
	}
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"recurring_expenses": out})
}

func (h *Handler) get(w http.ResponseWriter, r *http.Request) {
	userID, ok := ledger.UserID(w, r)
	if !ok {
		return
	}
	id, ok := ledger.PathID(w, r)
	if !ok {
		return
	}
	out, err := h.svc.Get(r.Context(), userID, id)
	if err != nil {
		h.fail(w, r, err)
		return
	}
	httpx.WriteJSON(w, http.StatusOK, out)
}

func (h *Handler) create(w http.ResponseWriter, r *http.Request) {
	userID, ok := ledger.UserID(w, r)
	if !ok {
		return
	}
	var req CreateRequest
	idem, ok := h.idempotent(w, r, &req)
	if !ok {
		return
	}
	in, err := ValidateCreate(req)
	if err != nil {
		h.fail(w, r, err)
		return
	}
	resp, err := h.svc.Create(r.Context(), userID, idem, in, ledger.RequestID(r))
	if err != nil {
		h.fail(w, r, err)
		return
	}
	idempotency.Write(w, resp)
}

func (h *Handler) update(w http.ResponseWriter, r *http.Request) {
	userID, ok := ledger.UserID(w, r)
	if !ok {
		return
	}
	id, ok := ledger.PathID(w, r)
	if !ok {
		return
	}
	var req UpdateRequest
	if err := httpx.DecodeJSON(w, r, &req); err != nil {
		h.fail(w, r, err)
		return
	}
	c, err := ValidateUpdate(req)
	if err != nil {
		h.fail(w, r, err)
		return
	}
	out, err := h.svc.Update(r.Context(), userID, id, c, ledger.RequestID(r))
	if err != nil {
		h.fail(w, r, err)
		return
	}
	httpx.WriteJSON(w, http.StatusOK, out)
}

func (h *Handler) setStatus(status string) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		userID, ok := ledger.UserID(w, r)
		if !ok {
			return
		}
		id, ok := ledger.PathID(w, r)
		if !ok {
			return
		}
		var req VersionRequest
		if err := httpx.DecodeJSON(w, r, &req); err != nil {
			h.fail(w, r, err)
			return
		}
		if req.Version == nil {
			h.fail(w, r, httpx.Validation(httpx.FieldError{Field: "version", Message: "is required"}))
			return
		}
		var out ExpenseDetail
		var err error
		if status == ExpenseRemoved {
			out, err = h.svc.Remove(r.Context(), userID, id, *req.Version, ledger.RequestID(r))
		} else {
			out, err = h.svc.SetStatus(r.Context(), userID, id, *req.Version, status, ledger.RequestID(r))
		}
		if err != nil {
			h.fail(w, r, err)
			return
		}
		httpx.WriteJSON(w, http.StatusOK, out)
	}
}

func (h *Handler) month(w http.ResponseWriter, r *http.Request) {
	userID, ok := ledger.UserID(w, r)
	if !ok {
		return
	}
	out, err := h.svc.Month(r.Context(), userID, r.URL.Query().Get("month"))
	if err != nil {
		h.fail(w, r, err)
		return
	}
	httpx.WriteJSON(w, http.StatusOK, out)
}

func (h *Handler) upcoming(w http.ResponseWriter, r *http.Request) {
	userID, ok := ledger.UserID(w, r)
	if !ok {
		return
	}
	out, err := h.svc.Upcoming(r.Context(), userID, r.URL.Query().Get("days"))
	if err != nil {
		h.fail(w, r, err)
		return
	}
	httpx.WriteJSON(w, http.StatusOK, out)
}

func (h *Handler) pay(w http.ResponseWriter, r *http.Request) {
	userID, ok := ledger.UserID(w, r)
	if !ok {
		return
	}
	id, ok := ledger.PathID(w, r)
	if !ok {
		return
	}
	var req PayRequest
	idem, ok := h.idempotent(w, r, &req)
	if !ok {
		return
	}
	in, err := ValidatePay(req)
	if err != nil {
		h.fail(w, r, err)
		return
	}
	resp, err := h.svc.Pay(r.Context(), userID, id, idem, in, ledger.RequestID(r))
	if err != nil {
		h.fail(w, r, err)
		return
	}
	idempotency.Write(w, resp)
}
