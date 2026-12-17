# Developer entry points. Run `make help` for a list.

# Load local environment (backend/.env) if present and export it to commands.
-include .env
export

COMPOSE := docker compose -f deployments/compose.dev.yaml

.DEFAULT_GOAL := help

.PHONY: help
help: ## Show available targets
	@grep -E '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-18s\033[0m %s\n", $$1, $$2}'

.PHONY: env
env: ## Create backend/.env from the example (won't overwrite)
	@test -f .env && echo ".env already exists" || (cp configs/.env.example .env && echo "created .env")

## ---- Database ----

.PHONY: db-up
db-up: ## Start local PostgreSQL and wait until healthy
	$(COMPOSE) up -d --wait postgres

.PHONY: db-down
db-down: ## Stop local PostgreSQL (data is kept)
	$(COMPOSE) down

.PHONY: db-reset
db-reset: ## Destroy local PostgreSQL data and start fresh
	$(COMPOSE) down -v
	$(COMPOSE) up -d --wait postgres

.PHONY: db-psql
db-psql: ## Open psql against the dev database
	$(COMPOSE) exec postgres psql -U finance -d finance

.PHONY: migrate-up
migrate-up: ## Apply all pending migrations
	go run ./cmd/migrate up

.PHONY: migrate-down
migrate-down: ## Roll back the most recent migration
	go run ./cmd/migrate down 1

.PHONY: migrate-version
migrate-version: ## Show current schema version
	go run ./cmd/migrate version

.PHONY: migrate-new
migrate-new: ## Create a new migration pair: make migrate-new NAME=create_accounts
	@test -n "$(NAME)" || (echo "usage: make migrate-new NAME=description" && exit 1)
	@last=$$(ls db/migrations/*.up.sql 2>/dev/null | sed -E 's|.*/0*([0-9]+)_.*|\1|' | sort -n | tail -1); \
	next=$$(printf "%06d" $$(( $${last:-0} + 1 ))); \
	touch db/migrations/$${next}_$(NAME).up.sql db/migrations/$${next}_$(NAME).down.sql; \
	echo "created db/migrations/$${next}_$(NAME).{up,down}.sql"

## ---- Build & run ----

.PHONY: run
run: ## Run the API locally
	go run ./cmd/api

.PHONY: build
build: ## Build binaries into bin/
	go build -o bin/api ./cmd/api
	go build -o bin/migrate ./cmd/migrate

## ---- Quality ----

.PHONY: test
test: ## Run unit tests (no database required)
	env -u TEST_DATABASE_URL go test ./...

.PHONY: test-integration
test-integration: ## Run all tests including integration tests against local PostgreSQL
	@test -n "$(TEST_DATABASE_URL)" || (echo "TEST_DATABASE_URL not set; run 'make env'" && exit 1)
	go test -p 1 -count=1 ./...

.PHONY: lint
lint: ## Check formatting and run go vet
	@out=$$(gofmt -l .); test -z "$$out" || (echo "gofmt needed:"; echo "$$out"; exit 1)
	go vet ./...

.PHONY: tidy
tidy: ## Tidy go.mod/go.sum
	go mod tidy

.PHONY: sqlc
sqlc: ## Generate type-safe Go from db/queries (via Docker; no local install needed)
	docker run --rm -v "$(CURDIR)":/src -w /src sqlc/sqlc:1.30.0 generate
