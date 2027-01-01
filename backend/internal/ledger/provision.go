package ledger

import (
	"context"
	"encoding/json"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/l-tting/moneta/backend/internal/auth"
	"github.com/l-tting/moneta/backend/internal/store"
)

// DefaultCategory is a category created for every new user (ERD §5.6.1).
type DefaultCategory struct {
	Kind  string
	Name  string
	Icon  string // SF Symbol
	Color string
}

// FeeCategoryName is the default expense category transfer fees go to.
const FeeCategoryName = "Fees and charges"

// DefaultCategories lists the categories provisioned at registration.
var DefaultCategories = []DefaultCategory{
	{"income", "Salary", "briefcase.fill", "#2E7D32"},
	{"income", "Freelance", "laptopcomputer", "#00897B"},
	{"income", "Business", "storefront.fill", "#1565C0"},
	{"income", "Gifts", "gift.fill", "#AD1457"},
	{"income", "Allowances", "banknote.fill", "#6A1B9A"},
	{"income", "Interest", "percent", "#F9A825"},
	{"income", "Investment income", "chart.line.uptrend.xyaxis", "#283593"},
	{"income", "Other income", "plus.circle.fill", "#546E7A"},
	{"expense", "Food", "fork.knife", "#E65100"},
	{"expense", "Transport", "car.fill", "#0277BD"},
	{"expense", "Housing", "house.fill", "#4E342E"},
	{"expense", "Bills and utilities", "bolt.fill", "#F9A825"},
	{"expense", "Subscriptions", "repeat", "#7B1FA2"},
	{"expense", "Entertainment", "film.fill", "#C2185B"},
	{"expense", "Shopping", "bag.fill", "#D84315"},
	{"expense", "Healthcare", "cross.case.fill", "#C62828"},
	{"expense", FeeCategoryName, "creditcard.fill", "#455A64"},
	{"expense", "Other", "ellipsis.circle.fill", "#757575"},
}

// CategoryInput describes a category to create.
type CategoryInput struct {
	UserID    uuid.UUID
	Kind      string
	Name      string
	Icon      *string
	Color     *string
	IsDefault bool
	SortOrder int32
}

// CreateCategory creates a category and its own income/expense ledger
// account (D23). Runs inside the caller's DB transaction.
func CreateCategory(ctx context.Context, q *store.Queries, in CategoryInput) (uuid.UUID, error) {
	acctID, err := q.LedgerInsertAccount(ctx, store.LedgerInsertAccountParams{
		UserID: in.UserID,
		Name:   in.Name,
		Type:   store.AccountType(in.Kind),
	})
	if err != nil {
		return uuid.Nil, err
	}
	return q.CatInsert(ctx, store.CatInsertParams{
		UserID:          in.UserID,
		Kind:            store.AccountType(in.Kind),
		Name:            in.Name,
		LedgerAccountID: acctID,
		Icon:            in.Icon,
		Color:           in.Color,
		IsDefault:       in.IsDefault,
		SortOrder:       in.SortOrder,
	})
}

// Provisioner creates a new user's financial setup. It satisfies
// auth.UserProvisioner and runs inside the registration DB transaction, so a
// user never exists without it.
type Provisioner struct{}

// NewProvisioner returns a Provisioner.
func NewProvisioner() *Provisioner { return &Provisioner{} }

// ProvisionUser creates the system accounts (opening-balance equity and
// investment gains/losses) and the default categories (each with its ledger
// account).
func (p *Provisioner) ProvisionUser(ctx context.Context, tx pgx.Tx, userID uuid.UUID) error {
	q := store.New(tx)
	role := RoleOpeningBalanceEquity
	if _, err := q.LedgerInsertAccount(ctx, store.LedgerInsertAccountParams{
		UserID:     userID,
		Name:       "Opening balance equity",
		Type:       store.AccountTypeEquity,
		SystemRole: &role,
	}); err != nil {
		return err
	}
	gains := RoleValuationGainLoss
	if _, err := q.LedgerInsertAccount(ctx, store.LedgerInsertAccountParams{
		UserID:     userID,
		Name:       "Investment gains and losses",
		Type:       store.AccountTypeIncome,
		SystemRole: &gains,
	}); err != nil {
		return err
	}
	for i, c := range DefaultCategories {
		icon, color := c.Icon, c.Color
		if _, err := CreateCategory(ctx, q, CategoryInput{
			UserID: userID, Kind: c.Kind, Name: c.Name, Icon: &icon, Color: &color,
			IsDefault: true, SortOrder: int32(i),
		}); err != nil {
			return err
		}
	}
	return nil
}

// Audit records an audit event in the caller's DB transaction.
func Audit(ctx context.Context, q *store.Queries, userID uuid.UUID, action, entityType string, entityID uuid.UUID, requestID string, changes any) error {
	var raw []byte
	if changes != nil {
		b, err := json.Marshal(changes)
		if err != nil {
			return err
		}
		raw = b
	}
	return q.InsertAuditEvent(ctx, store.InsertAuditEventParams{
		UserID:     &userID,
		Actor:      "user",
		Action:     action,
		EntityType: entityType,
		EntityID:   &entityID,
		RequestID:  optional(requestID),
		Changes:    raw,
	})
}

// Compile-time check that Provisioner satisfies the auth module's contract.
var _ auth.UserProvisioner = (*Provisioner)(nil)
