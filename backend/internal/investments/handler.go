package investments

import (
	"context"
	"log/slog"
	"net/http"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/l-tting/moneta/backend/internal/httpx"
	"github.com/l-tting/moneta/backend/internal/idempotency"
	"github.com/l-tting/moneta/backend/internal/ledger"
)

// Service implements the investment use cases.
type Service struct {
	repo *Repo
	now  func() time.Time
}

// NewService returns a Service.
func NewService(repo *Repo) *Service { return &Service{repo: repo, now: time.Now} }

// Overview returns totals over all investments and the list filtered by
// status ("active" by default, "archived" or "all").
func (s *Service) Overview(ctx context.Context, userID uuid.UUID, status string) (Overview, error) {
	switch status {
	case "":
		status = "active"
	case "active", "archived", "all":
	default:
		return Overview{}, httpx.NewError(http.StatusBadRequest, "invalid_parameter", "status must be active, archived or all.")
	}
	all, err := s.repo.List(ctx, userID)
	if err != nil {
		return Overview{}, err
	}
	return overview(all, status), nil
}

// Get returns one investment.
func (s *Service) Get(ctx context.Context, userID, id uuid.UUID) (Investment, error) {
	return s.repo.Get(ctx, userID, id)
}

// Create adds an investment idempotently.
func (s *Service) Create(ctx context.Context, userID uuid.UUID, idem idempotency.Request, in NewInvestment, requestID string) (idempotency.Response, error) {
	return s.repo.Create(ctx, userID, idem, in, s.now(), requestID)
}

// Update edits the name, institution or sort order.
func (s *Service) Update(ctx context.Context, userID, id uuid.UUID, c Changes, requestID string) (Investment, error) {
	return s.repo.Update(ctx, userID, id, c, requestID)
}

// SetStatus archives or unarchives an investment.
func (s *Service) SetStatus(ctx context.Context, userID, id uuid.UUID, version int64, status, requestID string) (Investment, error) {
	return s.repo.SetStatus(ctx, userID, id, version, status, requestID)
}

// Move records a contribution or withdrawal.
func (s *Service) Move(ctx context.Context, userID, id uuid.UUID, idem idempotency.Request, m Move, contribution bool, requestID string) (idempotency.Response, error) {
	return s.repo.Move(ctx, userID, id, idem, m, contribution, s.now(), requestID)
}

// Value records a valuation.
func (s *Service) Value(ctx context.Context, userID, id uuid.UUID, idem idempotency.Request, v NewValuation, requestID string) (idempotency.Response, error) {
	return s.repo.Value(ctx, userID, id, idem, v, s.now(), requestID)
}

// Valuations returns the valuation history.
func (s *Service) Valuations(ctx context.Context, userID, id uuid.UUID) ([]Valuation, error) {
	return s.repo.Valuations(ctx, userID, id)
}

// Handler serves /api/v1/investments. It implements server.Module.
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
	handle("GET /api/v1/investments", h.list)
	handle("POST /api/v1/investments", h.create)
	handle("GET /api/v1/investments/{id}", h.get)
	handle("PATCH /api/v1/investments/{id}", h.update)
	handle("POST /api/v1/investments/{id}/archive", h.setStatus("archived"))
	handle("POST /api/v1/investments/{id}/unarchive", h.setStatus("active"))
	handle("POST /api/v1/investments/{id}/contributions", h.move(true))
	handle("POST /api/v1/investments/{id}/withdrawals", h.move(false))
	handle("GET /api/v1/investments/{id}/valuations", h.valuations)
	handle("POST /api/v1/investments/{id}/valuations", h.value)
}

func (h *Handler) fail(w http.ResponseWriter, r *http.Request, err error) {
	httpx.WriteErr(w, r, err, h.logf)
}

// ids returns the user and, when withPath, the {id} path value.
func ids(w http.ResponseWriter, r *http.Request, withPath bool) (uuid.UUID, uuid.UUID, bool) {
	userID, ok := ledger.UserID(w, r)
	if !ok || !withPath {
		return userID, uuid.Nil, ok
	}
	id, ok := ledger.PathID(w, r)
	return userID, id, ok
}

// idempotent reads the Idempotency-Key and the body, and hashes the request.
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
	userID, _, ok := ids(w, r, false)
	if !ok {
		return
	}
	o, err := h.svc.Overview(r.Context(), userID, r.URL.Query().Get("status"))
	if err != nil {
		h.fail(w, r, err)
		return
	}
	httpx.WriteJSON(w, http.StatusOK, o)
}

func (h *Handler) get(w http.ResponseWriter, r *http.Request) {
	userID, id, ok := ids(w, r, true)
	if !ok {
		return
	}
	inv, err := h.svc.Get(r.Context(), userID, id)
	if err != nil {
		h.fail(w, r, err)
		return
	}
	httpx.WriteJSON(w, http.StatusOK, inv)
}

func (h *Handler) create(w http.ResponseWriter, r *http.Request) {
	userID, _, ok := ids(w, r, false)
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
	userID, id, ok := ids(w, r, true)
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
	inv, err := h.svc.Update(r.Context(), userID, id, c, ledger.RequestID(r))
	if err != nil {
		h.fail(w, r, err)
		return
	}
	httpx.WriteJSON(w, http.StatusOK, inv)
}

func (h *Handler) setStatus(status string) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		userID, id, ok := ids(w, r, true)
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
		inv, err := h.svc.SetStatus(r.Context(), userID, id, *req.Version, status, ledger.RequestID(r))
		if err != nil {
			h.fail(w, r, err)
			return
		}
		httpx.WriteJSON(w, http.StatusOK, inv)
	}
}

func (h *Handler) move(contribution bool) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		userID, id, ok := ids(w, r, true)
		if !ok {
			return
		}
		var req MoveRequest
		idem, ok := h.idempotent(w, r, &req)
		if !ok {
			return
		}
		m, err := ValidateMove(req, contribution)
		if err != nil {
			h.fail(w, r, err)
			return
		}
		resp, err := h.svc.Move(r.Context(), userID, id, idem, m, contribution, ledger.RequestID(r))
		if err != nil {
			h.fail(w, r, err)
			return
		}
		idempotency.Write(w, resp)
	}
}

func (h *Handler) valuations(w http.ResponseWriter, r *http.Request) {
	userID, id, ok := ids(w, r, true)
	if !ok {
		return
	}
	vs, err := h.svc.Valuations(r.Context(), userID, id)
	if err != nil {
		h.fail(w, r, err)
		return
	}
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"valuations": vs})
}

func (h *Handler) value(w http.ResponseWriter, r *http.Request) {
	userID, id, ok := ids(w, r, true)
	if !ok {
		return
	}
	var req ValuationRequest
	idem, ok := h.idempotent(w, r, &req)
	if !ok {
		return
	}
	v, err := ValidateValuation(req)
	if err != nil {
		h.fail(w, r, err)
		return
	}
	resp, err := h.svc.Value(r.Context(), userID, id, idem, v, ledger.RequestID(r))
	if err != nil {
		h.fail(w, r, err)
		return
	}
	idempotency.Write(w, resp)
}
