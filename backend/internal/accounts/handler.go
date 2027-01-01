package accounts

import (
	"log/slog"
	"net/http"

	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/l-tting/moneta/backend/internal/httpx"
	"github.com/l-tting/moneta/backend/internal/idempotency"
	"github.com/l-tting/moneta/backend/internal/ledger"
)

// Handler serves /api/v1/accounts. It implements server.Module.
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

// RegisterRoutes implements server.Module.
func (h *Handler) RegisterRoutes(mux *http.ServeMux) {
	handle := func(pattern string, f http.HandlerFunc) { mux.Handle(pattern, h.requireAuth(f)) }
	handle("GET /api/v1/accounts", h.list)
	handle("POST /api/v1/accounts", h.create)
	handle("GET /api/v1/accounts/{id}", h.get)
	handle("PATCH /api/v1/accounts/{id}", h.update)
	handle("POST /api/v1/accounts/{id}/archive", h.setStatus("archived"))
	handle("POST /api/v1/accounts/{id}/unarchive", h.setStatus("active"))
}

func (h *Handler) list(w http.ResponseWriter, r *http.Request) {
	userID, ok := ledger.UserID(w, r)
	if !ok {
		return
	}
	accts, err := h.svc.List(r.Context(), userID, r.URL.Query().Get("status"))
	if err != nil {
		httpx.WriteErr(w, r, err, h.logf)
		return
	}
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"accounts": accts})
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
	acct, err := h.svc.Get(r.Context(), userID, id)
	if err != nil {
		httpx.WriteErr(w, r, err, h.logf)
		return
	}
	httpx.WriteJSON(w, http.StatusOK, acct)
}

func (h *Handler) create(w http.ResponseWriter, r *http.Request) {
	userID, ok := ledger.UserID(w, r)
	if !ok {
		return
	}
	key, ok := ledger.IdempotencyKey(w, r)
	if !ok {
		return
	}
	var req CreateRequest
	if err := httpx.DecodeJSON(w, r, &req); err != nil {
		httpx.WriteErr(w, r, err, h.logf)
		return
	}
	in, err := ValidateCreate(req)
	if err != nil {
		httpx.WriteErr(w, r, err, h.logf)
		return
	}
	idem, err := idempotency.NewRequest(key, r.Method, r.URL.Path, req)
	if err != nil {
		httpx.WriteErr(w, r, err, h.logf)
		return
	}
	resp, err := h.svc.Create(r.Context(), userID, idem, in, ledger.RequestID(r))
	if err != nil {
		httpx.WriteErr(w, r, err, h.logf)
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
		httpx.WriteErr(w, r, err, h.logf)
		return
	}
	c, err := ValidateUpdate(req)
	if err != nil {
		httpx.WriteErr(w, r, err, h.logf)
		return
	}
	acct, err := h.svc.Update(r.Context(), userID, id, c, ledger.RequestID(r))
	if err != nil {
		httpx.WriteErr(w, r, err, h.logf)
		return
	}
	httpx.WriteJSON(w, http.StatusOK, acct)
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
			httpx.WriteErr(w, r, err, h.logf)
			return
		}
		if req.Version == nil {
			httpx.WriteErr(w, r, httpx.Validation(httpx.FieldError{Field: "version", Message: "is required"}), h.logf)
			return
		}
		acct, err := h.svc.SetStatus(r.Context(), userID, id, *req.Version, status, ledger.RequestID(r))
		if err != nil {
			httpx.WriteErr(w, r, err, h.logf)
			return
		}
		httpx.WriteJSON(w, http.StatusOK, acct)
	}
}
