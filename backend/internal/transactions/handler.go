package transactions

import (
	"log/slog"
	"net/http"

	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/l-tting/moneta/backend/internal/httpx"
	"github.com/l-tting/moneta/backend/internal/idempotency"
	"github.com/l-tting/moneta/backend/internal/ledger"
)

// Handler serves /api/v1/transactions. It implements server.Module.
type Handler struct {
	svc         *Service
	requireAuth func(http.Handler) http.Handler
	logf        func(*http.Request, error)
}

// NewHandler returns a Handler.
func NewHandler(svc *Service, requireAuth func(http.Handler) http.Handler, logger *slog.Logger) *Handler {
	return &Handler{svc: svc, requireAuth: requireAuth, logf: ledger.ErrorLogger(logger)}
}

// New wires the module from a pool.
func New(pool *pgxpool.Pool, requireAuth func(http.Handler) http.Handler, logger *slog.Logger) *Handler {
	return NewHandler(NewService(NewRepo(pool)), requireAuth, logger)
}

// Service exposes the service (used by the dashboard for recent transactions).
func (h *Handler) Service() *Service { return h.svc }

// RegisterRoutes implements server.Module.
func (h *Handler) RegisterRoutes(mux *http.ServeMux) {
	handle := func(pattern string, f http.HandlerFunc) { mux.Handle(pattern, h.requireAuth(f)) }
	handle("GET /api/v1/transactions", h.list)
	handle("POST /api/v1/transactions", h.create)
	handle("GET /api/v1/transactions/{id}", h.get)
	handle("PUT /api/v1/transactions/{id}", h.correct)
	handle("POST /api/v1/transactions/{id}/reverse", h.reverse)
}

func (h *Handler) list(w http.ResponseWriter, r *http.Request) {
	userID, ok := ledger.UserID(w, r)
	if !ok {
		return
	}
	f, err := ParseFilter(r.URL.Query())
	if err != nil {
		httpx.WriteErr(w, r, err, h.logf)
		return
	}
	page, err := h.svc.List(r.Context(), userID, f)
	if err != nil {
		httpx.WriteErr(w, r, err, h.logf)
		return
	}
	httpx.WriteJSON(w, http.StatusOK, page)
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
	d, err := h.svc.Get(r.Context(), userID, id)
	if err != nil {
		httpx.WriteErr(w, r, err, h.logf)
		return
	}
	httpx.WriteJSON(w, http.StatusOK, d)
}

// decodeIdempotent reads the Idempotency-Key and the JSON body and builds
// the idempotency request (hash over method, path and canonical body).
func (h *Handler) decodeIdempotent(w http.ResponseWriter, r *http.Request, dst any) (idempotency.Request, bool) {
	key, ok := ledger.IdempotencyKey(w, r)
	if !ok {
		return idempotency.Request{}, false
	}
	if err := httpx.DecodeJSON(w, r, dst); err != nil {
		httpx.WriteErr(w, r, err, h.logf)
		return idempotency.Request{}, false
	}
	idem, err := idempotency.NewRequest(key, r.Method, r.URL.Path, dst)
	if err != nil {
		httpx.WriteErr(w, r, err, h.logf)
		return idempotency.Request{}, false
	}
	return idem, true
}

func (h *Handler) create(w http.ResponseWriter, r *http.Request) {
	userID, ok := ledger.UserID(w, r)
	if !ok {
		return
	}
	var req CreateRequest
	idem, ok := h.decodeIdempotent(w, r, &req)
	if !ok {
		return
	}
	resp, err := h.svc.Create(r.Context(), userID, idem, req, ledger.RequestID(r))
	if err != nil {
		httpx.WriteErr(w, r, err, h.logf)
		return
	}
	idempotency.Write(w, resp)
}

func (h *Handler) correct(w http.ResponseWriter, r *http.Request) {
	userID, ok := ledger.UserID(w, r)
	if !ok {
		return
	}
	id, ok := ledger.PathID(w, r)
	if !ok {
		return
	}
	var req CorrectRequest
	idem, ok := h.decodeIdempotent(w, r, &req)
	if !ok {
		return
	}
	resp, err := h.svc.Correct(r.Context(), userID, id, idem, req, ledger.RequestID(r))
	if err != nil {
		httpx.WriteErr(w, r, err, h.logf)
		return
	}
	idempotency.Write(w, resp)
}

func (h *Handler) reverse(w http.ResponseWriter, r *http.Request) {
	userID, ok := ledger.UserID(w, r)
	if !ok {
		return
	}
	id, ok := ledger.PathID(w, r)
	if !ok {
		return
	}
	var req ReverseRequest
	idem, ok := h.decodeIdempotent(w, r, &req)
	if !ok {
		return
	}
	resp, err := h.svc.Reverse(r.Context(), userID, id, idem, req, ledger.RequestID(r))
	if err != nil {
		httpx.WriteErr(w, r, err, h.logf)
		return
	}
	idempotency.Write(w, resp)
}
