#!/usr/bin/env bash
# End-to-end smoke test against a running Moneta API (default: local dev).
# Usage: bash scripts/smoke.sh [base_url]   (or API=http://host:8090)
# Needs: curl, python3, and uuidgen or /proc/sys/kernel/random/uuid.
# Creates a throwaway user; asserts balances, the dashboard, a reversal and logout.
set -euo pipefail

BASE="${1:-${API:-http://127.0.0.1:8090}}"
B="$BASE/api/v1"

uid() { if command -v uuidgen >/dev/null; then uuidgen; else cat /proc/sys/kernel/random/uuid; fi; }
j() { python3 -c "import sys,json;d=json.load(sys.stdin);print($1)"; }
fail() { echo "FAIL: $*" >&2; exit 1; }
eq() { [ "$1" = "$2" ] || fail "$3: got $1, want $2"; echo "ok   $3 = $1"; }

curl -sf "$BASE/readyz" >/dev/null || fail "API not ready at $BASE"

R=$(curl -sf -X POST "$B/auth/register" -H 'Content-Type: application/json' \
  -d "{\"email\":\"smoke-$(uid | tr 'A-Z' 'a-z' | cut -c1-12)@example.com\",\"password\":\"correct horse 1\",\"display_name\":\"Smoke\"}")
H="Authorization: Bearer $(echo "$R" | j 'd["access_token"]')"

mk() { curl -sf -X POST "$B/accounts" -H "$H" -H "Idempotency-Key: $(uid)" -H 'Content-Type: application/json' -d "$1" | j 'd["id"]'; }
MP=$(mk '{"name":"M-Pesa","kind":"mpesa","opening_balance":500000}')
BK=$(mk '{"name":"Equity","kind":"bank","opening_balance":1000000}')
CS=$(mk '{"name":"Wallet","kind":"cash"}')

cat_id() { curl -sf "$B/categories?kind=$1" -H "$H" | j "[c['id'] for c in d['categories'] if c['name']=='$2'][0]"; }
SAL=$(cat_id income Salary); FOOD=$(cat_id expense Food)

post() { curl -sf -X POST "$B/transactions" -H "$H" -H "Idempotency-Key: $(uid)" -H 'Content-Type: application/json' -d "$1"; }
post "{\"type\":\"income\",\"account_id\":\"$BK\",\"category_id\":\"$SAL\",\"amount\":8000000}" >/dev/null
EID=$(post "{\"type\":\"expense\",\"account_id\":\"$MP\",\"category_id\":\"$FOOD\",\"amount\":45000}" | j 'd["id"]')
post "{\"type\":\"transfer\",\"from_account_id\":\"$BK\",\"to_account_id\":\"$MP\",\"amount\":2000000,\"fee_amount\":3300}" >/dev/null
post "{\"type\":\"transfer\",\"from_account_id\":\"$MP\",\"to_account_id\":\"$CS\",\"amount\":100000}" >/dev/null

D=$(curl -sf "$B/dashboard" -H "$H")
eq "$(echo "$D" | j 'd["total_balance"]')" 9451700 total_balance
eq "$(echo "$D" | j 'd["monthly_income"]')" 8000000 "monthly_income (transfers/opening excluded)"
eq "$(echo "$D" | j 'd["monthly_expenses"]')" 48300 "monthly_expenses (food + fee)"
bal() { curl -sf "$B/accounts/$1" -H "$H" | j 'd["balance"]'; }
eq "$(bal "$MP")" 2355000 "M-Pesa balance"
eq "$(bal "$BK")" 6996700 "bank balance"
eq "$(bal "$CS")" 100000 "cash balance"

eq "$(curl -sf -X POST "$B/transactions/$EID/reverse" -H "$H" -H "Idempotency-Key: $(uid)" -H 'Content-Type: application/json' -d '{"version":1}' | j 'd["status"]')" reversed "reverse expense"
eq "$(bal "$MP")" 2400000 "M-Pesa after reversal"
eq "$(curl -sf "$B/dashboard" -H "$H" | j 'd["monthly_expenses"]')" 3300 "monthly_expenses after reversal"

eq "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$B/auth/logout" -H "$H")" 204 logout
eq "$(curl -s -o /dev/null -w '%{http_code}' "$B/me" -H "$H")" 401 "token after logout"
echo "SMOKE PASSED against $BASE"
