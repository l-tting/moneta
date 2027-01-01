// Package dashboard serves the dashboard summary. All figures come from
// posted journal lines and the balance cache: monthly income and expenses
// read income/expense ledger accounts only, so transfers (asset ↔ asset),
// including investment contributions and withdrawals, and opening balances
// (asset ↔ equity) are excluded by construction (FI-3); investment valuation
// changes post to a system account that is excluded too (D32). Reversals net
// to zero in the month of the original.
//
// Balance sheet (D33): liquid money (everyday accounts) and investments are
// separate; total assets = liquid + investments; net worth = total assets -
// liabilities. Available to spend is liquid money only. Each figure reads
// each ledger account once, so nothing is counted twice.
package dashboard

import (
	"context"
	"fmt"
	"log/slog"
	"net/http"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/l-tting/moneta/backend/internal/httpx"
	"github.com/l-tting/moneta/backend/internal/ledger"
	"github.com/l-tting/moneta/backend/internal/store"
	"github.com/l-tting/moneta/backend/internal/transactions"
)

// AccountSummary is an active account with its balance.
type AccountSummary struct {
	ID      uuid.UUID `json:"id"`
	Name    string    `json:"name"`
	Kind    string    `json:"kind"`
	Balance int64     `json:"balance"`
}

// CategorySpend is net expense in one category for the month.
type CategorySpend struct {
	CategoryID uuid.UUID `json:"category_id"`
	Name       string    `json:"name"`
	Icon       *string   `json:"icon"`
	Color      *string   `json:"color"`
	Amount     int64     `json:"amount"`
}

// Dashboard is the API representation (openapi: Dashboard).
type Dashboard struct {
	Month    string `json:"month"`
	Currency string `json:"currency"`
	// TotalBalance is the sum of everyday accounts (= LiquidBalance); kept
	// for compatibility with v0.2 clients.
	TotalBalance       int64                      `json:"total_balance"`
	LiquidBalance      int64                      `json:"liquid_balance"`
	AvailableToSpend   int64                      `json:"available_to_spend"`
	InvestmentValue    int64                      `json:"investment_value"`
	TotalAssets        int64                      `json:"total_assets"`
	TotalLiabilities   int64                      `json:"total_liabilities"`
	NetWorth           int64                      `json:"net_worth"`
	MonthlyIncome      int64                      `json:"monthly_income"`
	MonthlyExpenses    int64                      `json:"monthly_expenses"`
	NetCashFlow        int64                      `json:"net_cash_flow"`
	Accounts           []AccountSummary           `json:"accounts"`
	RecentTransactions []transactions.Transaction `json:"recent_transactions"`
	SpendingByCategory []CategorySpend            `json:"spending_by_category"`
}

// RecentLister supplies recent transactions (implemented by *transactions.Service).
type RecentLister interface {
	Recent(ctx context.Context, userID uuid.UUID, n int32) ([]transactions.Transaction, error)
}

// Repo reads dashboard figures.
type Repo struct{ db *pgxpool.Pool }

// NewRepo returns a Repo.
func NewRepo(db *pgxpool.Pool) *Repo { return &Repo{db: db} }

// CurrentMonth returns the first day of the user's current month.
func (r *Repo) CurrentMonth(ctx context.Context, userID uuid.UUID, now time.Time) (time.Time, error) {
	today, err := ledger.UserToday(ctx, store.New(r.db), userID, now)
	if err != nil {
		return time.Time{}, err
	}
	return time.Date(today.Year(), today.Month(), 1, 0, 0, 0, 0, time.UTC), nil
}

// Figures fills the ledger-derived figures for the month starting at start,
// reading everything from one consistent snapshot (ERD §7.9).
func (r *Repo) Figures(ctx context.Context, userID uuid.UUID, start time.Time, d *Dashboard) error {
	tx, err := r.db.BeginTx(ctx, pgx.TxOptions{IsoLevel: pgx.RepeatableRead, AccessMode: pgx.ReadOnly})
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback(ctx) }()
	q := store.New(tx)
	end := start.AddDate(0, 1, 0)

	totals, err := q.DashMonthTotals(ctx, store.DashMonthTotalsParams{UserID: userID, StartDate: start, EndDate: end})
	if err != nil {
		return err
	}
	d.MonthlyIncome, d.MonthlyExpenses = totals.Income, totals.Expenses
	d.NetCashFlow = totals.Income - totals.Expenses

	spend, err := q.DashSpendingByCategory(ctx, store.DashSpendingByCategoryParams{UserID: userID, StartDate: start, EndDate: end})
	if err != nil {
		return err
	}
	d.SpendingByCategory = make([]CategorySpend, 0, len(spend))
	for _, s := range spend {
		d.SpendingByCategory = append(d.SpendingByCategory, CategorySpend{s.ID, s.Name, s.Icon, s.Color, s.Amount})
	}

	accts, err := q.AcctList(ctx, store.AcctListParams{
		UserID: userID, Status: store.NullRecordStatus{RecordStatus: store.RecordStatusActive, Valid: true},
	})
	if err != nil {
		return err
	}
	d.Accounts = make([]AccountSummary, 0, len(accts))
	for _, a := range accts {
		d.Accounts = append(d.Accounts, AccountSummary{a.ID, a.Name, a.Kind, a.Balance})
	}

	bs, err := q.DashBalanceSheet(ctx, userID)
	if err != nil {
		return err
	}
	if bs.Assets != bs.Liquid+bs.Investments {
		// Every asset ledger account belongs to exactly one financial account.
		return fmt.Errorf("dashboard: assets %d != liquid %d + investments %d", bs.Assets, bs.Liquid, bs.Investments)
	}
	d.LiquidBalance, d.InvestmentValue = bs.Liquid, bs.Investments
	d.TotalBalance = bs.Liquid
	d.AvailableToSpend = bs.Liquid
	d.TotalAssets, d.TotalLiabilities = bs.Assets, bs.Liabilities
	d.NetWorth = bs.Assets - bs.Liabilities
	return tx.Commit(ctx)
}

// Service builds the dashboard.
type Service struct {
	repo   *Repo
	recent RecentLister
	now    func() time.Time
}

// NewService returns a Service.
func NewService(repo *Repo, recent RecentLister) *Service {
	return &Service{repo: repo, recent: recent, now: time.Now}
}

// Get returns the dashboard for month ("YYYY-MM", or "" for the current month).
func (s *Service) Get(ctx context.Context, userID uuid.UUID, month string) (Dashboard, error) {
	var start time.Time
	if month == "" {
		m, err := s.repo.CurrentMonth(ctx, userID, s.now())
		if err != nil {
			return Dashboard{}, err
		}
		start = m
	} else {
		m, err := time.ParseInLocation("2006-01", month, time.UTC)
		if err != nil || len(month) != 7 {
			return Dashboard{}, httpx.NewError(http.StatusBadRequest, "invalid_parameter", "month must be YYYY-MM.")
		}
		start = m
	}
	d := Dashboard{Month: start.Format("2006-01"), Currency: ledger.Currency}
	if err := s.repo.Figures(ctx, userID, start, &d); err != nil {
		return Dashboard{}, err
	}
	recent, err := s.recent.Recent(ctx, userID, 10)
	if err != nil {
		return Dashboard{}, err
	}
	d.RecentTransactions = recent
	return d, nil
}

// Handler serves GET /api/v1/dashboard. It implements server.Module.
type Handler struct {
	svc         *Service
	requireAuth func(http.Handler) http.Handler
	logf        func(*http.Request, error)
}

// NewHandler returns a Handler.
func NewHandler(svc *Service, requireAuth func(http.Handler) http.Handler, logger *slog.Logger) *Handler {
	return &Handler{svc: svc, requireAuth: requireAuth, logf: ledger.ErrorLogger(logger)}
}

// New wires the module from a pool and the transactions service.
func New(pool *pgxpool.Pool, recent RecentLister, requireAuth func(http.Handler) http.Handler, logger *slog.Logger) *Handler {
	return NewHandler(NewService(NewRepo(pool), recent), requireAuth, logger)
}

// RegisterRoutes implements server.Module.
func (h *Handler) RegisterRoutes(mux *http.ServeMux) {
	mux.Handle("GET /api/v1/dashboard", h.requireAuth(http.HandlerFunc(h.get)))
}

func (h *Handler) get(w http.ResponseWriter, r *http.Request) {
	userID, ok := ledger.UserID(w, r)
	if !ok {
		return
	}
	d, err := h.svc.Get(r.Context(), userID, r.URL.Query().Get("month"))
	if err != nil {
		httpx.WriteErr(w, r, err, h.logf)
		return
	}
	httpx.WriteJSON(w, http.StatusOK, d)
}
