// Package categories manages income and expense categories. Each category
// owns an income or expense ledger account (D23); journal lines keep a
// category_id snapshot, so renaming or archiving never rewrites history.
package categories

import (
	"context"
	"errors"
	"log/slog"
	"net/http"
	"regexp"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/l-tting/moneta/backend/internal/httpx"
	"github.com/l-tting/moneta/backend/internal/ledger"
	"github.com/l-tting/moneta/backend/internal/store"
)

// Category is the API representation (openapi: Category).
type Category struct {
	ID        uuid.UUID `json:"id"`
	Name      string    `json:"name"`
	Kind      string    `json:"kind"`
	Icon      *string   `json:"icon"`
	Color     *string   `json:"color"`
	IsDefault bool      `json:"is_default"`
	Status    string    `json:"status"`
	SortOrder int32     `json:"sort_order"`
	CreatedAt time.Time `json:"created_at"`
	UpdatedAt time.Time `json:"updated_at"`
	Version   int64     `json:"version"`
}

// CreateRequest is the body of POST /categories.
type CreateRequest struct {
	Name      string  `json:"name"`
	Kind      string  `json:"kind"`
	Icon      *string `json:"icon"`
	Color     *string `json:"color"`
	SortOrder *int32  `json:"sort_order"`
}

// UpdateRequest is the body of PATCH /categories/{id}.
type UpdateRequest struct {
	Name      *string              `json:"name"`
	Icon      ledger.Patch[string] `json:"icon"`
	Color     ledger.Patch[string] `json:"color"`
	SortOrder *int32               `json:"sort_order"`
	Version   *int64               `json:"version"`
}

var colorRE = regexp.MustCompile(`^#[0-9A-Fa-f]{6}$`)

func checkName(name string, errs *[]httpx.FieldError) string {
	n := strings.TrimSpace(name)
	if l := utf8.RuneCountInString(n); l < 1 || l > 60 {
		*errs = append(*errs, httpx.FieldError{Field: "name", Message: "must be 1–60 characters"})
	}
	return n
}

func checkIcon(icon *string, errs *[]httpx.FieldError) {
	if icon != nil && utf8.RuneCountInString(*icon) > 50 {
		*errs = append(*errs, httpx.FieldError{Field: "icon", Message: "must be at most 50 characters"})
	}
}

func checkColor(color *string, errs *[]httpx.FieldError) {
	if color != nil && !colorRE.MatchString(*color) {
		*errs = append(*errs, httpx.FieldError{Field: "color", Message: "must be a #RRGGBB hex color"})
	}
}

// ValidateCreate checks a creation request.
func ValidateCreate(req CreateRequest) (CreateRequest, error) {
	var errs []httpx.FieldError
	req.Name = checkName(req.Name, &errs)
	if req.Kind != "income" && req.Kind != "expense" {
		errs = append(errs, httpx.FieldError{Field: "kind", Message: "must be income or expense"})
	}
	checkIcon(req.Icon, &errs)
	checkColor(req.Color, &errs)
	if len(errs) > 0 {
		return req, httpx.Validation(errs...)
	}
	return req, nil
}

// ValidateUpdate checks an update request.
func ValidateUpdate(req UpdateRequest) (UpdateRequest, error) {
	var errs []httpx.FieldError
	if req.Version == nil {
		errs = append(errs, httpx.FieldError{Field: "version", Message: "is required"})
	}
	if req.Name != nil {
		n := checkName(*req.Name, &errs)
		req.Name = &n
	}
	checkIcon(req.Icon.Value, &errs)
	checkColor(req.Color.Value, &errs)
	if len(errs) > 0 {
		return req, httpx.Validation(errs...)
	}
	return req, nil
}

// ---------------------------------------------------------------- repository

// Repo is the categories repository.
type Repo struct{ db *pgxpool.Pool }

// NewRepo returns a Repo.
func NewRepo(db *pgxpool.Pool) *Repo { return &Repo{db: db} }

func fromRow(r store.CatGetRow) Category {
	return Category{
		ID: r.ID, Name: r.Name, Kind: string(r.Kind), Icon: r.Icon, Color: r.Color, IsDefault: r.IsDefault,
		Status: string(r.Status), SortOrder: r.SortOrder, CreatedAt: r.CreatedAt, UpdatedAt: r.UpdatedAt, Version: r.Version,
	}
}

func get(ctx context.Context, q *store.Queries, userID, id uuid.UUID) (Category, error) {
	row, err := q.CatGet(ctx, store.CatGetParams{UserID: userID, ID: id})
	if err != nil {
		return Category{}, ledger.MapError(err)
	}
	return fromRow(row), nil
}

// Get returns one category.
func (r *Repo) Get(ctx context.Context, userID, id uuid.UUID) (Category, error) {
	return get(ctx, store.New(r.db), userID, id)
}

// List returns categories; empty filters mean all.
func (r *Repo) List(ctx context.Context, userID uuid.UUID, kind, status string) ([]Category, error) {
	p := store.CatListParams{UserID: userID}
	if kind != "" {
		p.Kind = store.NullAccountType{AccountType: store.AccountType(kind), Valid: true}
	}
	if status != "" {
		p.Status = store.NullRecordStatus{RecordStatus: store.RecordStatus(status), Valid: true}
	}
	rows, err := store.New(r.db).CatList(ctx, p)
	if err != nil {
		return nil, err
	}
	out := make([]Category, 0, len(rows))
	for _, row := range rows {
		out = append(out, fromRow(store.CatGetRow(row)))
	}
	return out, nil
}

// Create creates a category with its ledger account.
func (r *Repo) Create(ctx context.Context, userID uuid.UUID, req CreateRequest, requestID string) (Category, error) {
	var out Category
	err := ledger.InTx(ctx, r.db, func(tx pgx.Tx) error {
		q := store.New(tx)
		var sort int32
		if req.SortOrder != nil {
			sort = *req.SortOrder
		}
		id, err := ledger.CreateCategory(ctx, q, ledger.CategoryInput{
			UserID: userID, Kind: req.Kind, Name: req.Name, Icon: req.Icon, Color: req.Color, SortOrder: sort,
		})
		if err != nil {
			return err
		}
		if out, err = get(ctx, q, userID, id); err != nil {
			return err
		}
		return ledger.Audit(ctx, q, userID, "category.created", "category", id, requestID, map[string]any{"after": out})
	})
	return out, err
}

// Update edits a category with an optimistic version check; a rename also
// renames its ledger account (journal history keeps the category_id).
func (r *Repo) Update(ctx context.Context, userID, id uuid.UUID, req UpdateRequest, requestID string) (Category, error) {
	var out Category
	err := ledger.InTx(ctx, r.db, func(tx pgx.Tx) error {
		q := store.New(tx)
		before, err := get(ctx, q, userID, id)
		if err != nil {
			return err
		}
		row, err := q.CatUpdate(ctx, store.CatUpdateParams{
			Name: req.Name, SetIcon: req.Icon.Set, Icon: req.Icon.Value, SetColor: req.Color.Set, Color: req.Color.Value,
			SortOrder: req.SortOrder, UserID: userID, ID: id, Version: *req.Version,
		})
		if errors.Is(err, pgx.ErrNoRows) {
			return ledger.VersionConflict // existence was checked above
		}
		if err != nil {
			return err
		}
		if err := q.LedgerRenameAccount(ctx, store.LedgerRenameAccountParams{Name: row.Name, UserID: userID, ID: row.LedgerAccountID}); err != nil {
			return err
		}
		if out, err = get(ctx, q, userID, id); err != nil {
			return err
		}
		return ledger.Audit(ctx, q, userID, "category.updated", "category", id, requestID, map[string]any{"before": before, "after": out})
	})
	return out, err
}

// SetStatus archives or unarchives a category.
func (r *Repo) SetStatus(ctx context.Context, userID, id uuid.UUID, version int64, status, requestID string) (Category, error) {
	var out Category
	err := ledger.InTx(ctx, r.db, func(tx pgx.Tx) error {
		q := store.New(tx)
		cur, err := get(ctx, q, userID, id)
		if err != nil {
			return err
		}
		if cur.Version != version {
			return ledger.VersionConflict
		}
		if cur.Status == status {
			out = cur
			return nil
		}
		if _, err := q.CatSetStatus(ctx, store.CatSetStatusParams{Status: store.RecordStatus(status), UserID: userID, ID: id, Version: version}); err != nil {
			if errors.Is(err, pgx.ErrNoRows) {
				return ledger.VersionConflict
			}
			return err
		}
		if out, err = get(ctx, q, userID, id); err != nil {
			return err
		}
		action := "category.archived"
		if status == "active" {
			action = "category.unarchived"
		}
		return ledger.Audit(ctx, q, userID, action, "category", id, requestID, nil)
	})
	return out, err
}

// ---------------------------------------------------------------- service

// Service implements the category use cases.
type Service struct{ repo *Repo }

// NewService returns a Service.
func NewService(repo *Repo) *Service { return &Service{repo: repo} }

// List validates filters and lists categories.
func (s *Service) List(ctx context.Context, userID uuid.UUID, kind, status string) ([]Category, error) {
	if kind != "" && kind != "income" && kind != "expense" {
		return nil, httpx.NewError(http.StatusBadRequest, "invalid_parameter", "kind must be income or expense.")
	}
	switch status {
	case "", "active":
		status = "active"
	case "archived":
	case "all":
		status = ""
	default:
		return nil, httpx.NewError(http.StatusBadRequest, "invalid_parameter", "status must be active, archived or all.")
	}
	return s.repo.List(ctx, userID, kind, status)
}

// Get returns one category.
func (s *Service) Get(ctx context.Context, userID, id uuid.UUID) (Category, error) {
	return s.repo.Get(ctx, userID, id)
}

// Create creates a validated category.
func (s *Service) Create(ctx context.Context, userID uuid.UUID, req CreateRequest, requestID string) (Category, error) {
	return s.repo.Create(ctx, userID, req, requestID)
}

// Update applies a validated update.
func (s *Service) Update(ctx context.Context, userID, id uuid.UUID, req UpdateRequest, requestID string) (Category, error) {
	return s.repo.Update(ctx, userID, id, req, requestID)
}

// SetStatus archives or unarchives. Archived categories keep their history
// but can't be used for new transactions.
func (s *Service) SetStatus(ctx context.Context, userID, id uuid.UUID, version int64, status, requestID string) (Category, error) {
	return s.repo.SetStatus(ctx, userID, id, version, status, requestID)
}

// ---------------------------------------------------------------- handler

// Handler serves /api/v1/categories. It implements server.Module.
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
	handle("GET /api/v1/categories", h.list)
	handle("POST /api/v1/categories", h.create)
	handle("GET /api/v1/categories/{id}", h.get)
	handle("PATCH /api/v1/categories/{id}", h.update)
	handle("POST /api/v1/categories/{id}/archive", h.setStatus("archived"))
	handle("POST /api/v1/categories/{id}/unarchive", h.setStatus("active"))
}

func (h *Handler) list(w http.ResponseWriter, r *http.Request) {
	userID, ok := ledger.UserID(w, r)
	if !ok {
		return
	}
	cats, err := h.svc.List(r.Context(), userID, r.URL.Query().Get("kind"), r.URL.Query().Get("status"))
	if err != nil {
		httpx.WriteErr(w, r, err, h.logf)
		return
	}
	httpx.WriteJSON(w, http.StatusOK, map[string]any{"categories": cats})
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
	c, err := h.svc.Get(r.Context(), userID, id)
	if err != nil {
		httpx.WriteErr(w, r, err, h.logf)
		return
	}
	httpx.WriteJSON(w, http.StatusOK, c)
}

func (h *Handler) create(w http.ResponseWriter, r *http.Request) {
	userID, ok := ledger.UserID(w, r)
	if !ok {
		return
	}
	var req CreateRequest
	if err := httpx.DecodeJSON(w, r, &req); err != nil {
		httpx.WriteErr(w, r, err, h.logf)
		return
	}
	req, err := ValidateCreate(req)
	if err != nil {
		httpx.WriteErr(w, r, err, h.logf)
		return
	}
	c, err := h.svc.Create(r.Context(), userID, req, ledger.RequestID(r))
	if err != nil {
		httpx.WriteErr(w, r, err, h.logf)
		return
	}
	httpx.WriteJSON(w, http.StatusCreated, c)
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
	req, err := ValidateUpdate(req)
	if err != nil {
		httpx.WriteErr(w, r, err, h.logf)
		return
	}
	c, err := h.svc.Update(r.Context(), userID, id, req, ledger.RequestID(r))
	if err != nil {
		httpx.WriteErr(w, r, err, h.logf)
		return
	}
	httpx.WriteJSON(w, http.StatusOK, c)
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
		var req struct {
			Version *int64 `json:"version"`
		}
		if err := httpx.DecodeJSON(w, r, &req); err != nil {
			httpx.WriteErr(w, r, err, h.logf)
			return
		}
		if req.Version == nil {
			httpx.WriteErr(w, r, httpx.Validation(httpx.FieldError{Field: "version", Message: "is required"}), h.logf)
			return
		}
		c, err := h.svc.SetStatus(r.Context(), userID, id, *req.Version, status, ledger.RequestID(r))
		if err != nil {
			httpx.WriteErr(w, r, err, h.logf)
			return
		}
		httpx.WriteJSON(w, http.StatusOK, c)
	}
}
