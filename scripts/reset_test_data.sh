#!/usr/bin/env bash
# reset_test_data.sh — Wipe every service database and rebuild a clean test fixture.
#
# Result: 1 global admin + 2 clubs × 3 users (1 club admin + 2 members each),
# all active, with profiles filled in and member records mirrored. Credentials
# are written to users.txt.
#
# DESTRUCTIVE: every row of business data in identity_service, platform_service,
# member_service, operations_service and finance_service is deleted. Liquibase
# seed data (roles, permissions, global themes, system finance categories) and
# the changelog tables are preserved, so no migration re-run is needed.
#
# Usage:
#   ./scripts/reset_test_data.sh              # prompts before wiping
#   ./scripts/reset_test_data.sh --yes        # no prompt
#   ./scripts/reset_test_data.sh --no-wipe    # only (re)create clubs + users
#
# Prerequisites: kubectl context on the k3d cluster, all services running,
# https://identity.local and https://platform.local reachable.

set -euo pipefail

IDENTITY_URL="${IDENTITY_URL:-https://identity.local}"
PLATFORM_URL="${PLATFORM_URL:-https://platform.local}"
MEMBER_URL="${MEMBER_URL:-https://member.local}"
# The per-service hosts only expose admin/auth paths. Self-service /api/v1/me/**
# is reachable through the gateway host only, same as the Flutter app uses.
GATEWAY_URL="${GATEWAY_URL:-https://api.local}"
ADMIN_EMAIL="${ADMIN_EMAIL:-admin@shootingclub.pt}"
ADMIN_PASSWORD="${ADMIN_PASSWORD:-Admin1234!}"
ADMIN_CLUB="club_admin"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
USERS_FILE="$ROOT_DIR/users.txt"

ASSUME_YES=false
DO_WIPE=true
while [[ $# -gt 0 ]]; do
  case "$1" in
    --yes|-y)  ASSUME_YES=true; shift ;;
    --no-wipe) DO_WIPE=false;   shift ;;
    *) echo "Unknown arg: $1" >&2; exit 1 ;;
  esac
done

log()  { echo ""; echo "==> $*"; }
ok()   { echo "    [OK] $*"; }
fail() { echo "    [FAIL] $*" >&2; exit 1; }

BODY=$(mktemp -t rtd_body)
trap 'rm -f "$BODY"' EXIT

pg() {
  kubectl exec -n postgres app-postgresql-0 -- \
    env PGPASSWORD=app-postgres-admin psql -U postgres -q -d "$1" -c "$2" >/dev/null
}

redis_cli() {
  kubectl exec -n redis redis-master-0 -- \
    redis-cli -a redis-password --no-auth-warning "$@" 2>/dev/null
}

json() { python3 -c "import json,sys; print(json.dumps(json.loads(sys.argv[1])))" "$1"; }

post() {  # post <url> <token|""> <json>
  printf '%s' "$3" > "$BODY"
  if [[ -n "$2" ]]; then
    curl -sk -X POST "$1" -H 'Content-Type: application/json' -H "Authorization: Bearer $2" -d @"$BODY"
  else
    curl -sk -X POST "$1" -H 'Content-Type: application/json' -d @"$BODY"
  fi
}

put() {   # put <url> <token> <json>
  printf '%s' "$3" > "$BODY"
  curl -sk -X PUT "$1" -H 'Content-Type: application/json' -H "Authorization: Bearer $2" -d @"$BODY"
}

patch() { # patch <url> <token> <json>
  printf '%s' "$3" > "$BODY"
  curl -sk -X PATCH "$1" -H 'Content-Type: application/json' -H "Authorization: Bearer $2" -d @"$BODY"
}

field() { # field <json> <dotted.path>
  python3 -c "
import sys, json
d = json.loads(sys.argv[1])
if 'error' in d and d['error']:
    print('API_ERROR: ' + json.dumps(d['error']), file=sys.stderr); sys.exit(1)
cur = d.get('data', d)
for part in sys.argv[2].split('.'):
    cur = cur[part]
print(cur)
" "$1" "$2"
}

# Logs in and prints an access token for the given club. Handles both the
# single-club shortcut (accessToken straight from /login) and the two-step flow.
token_for() { # token_for <email> <password> <club_id>
  local resp
  resp=$(post "$IDENTITY_URL/api/v1/auth/login" "" \
    "$(python3 -c "import json,sys;print(json.dumps({'email':sys.argv[1],'password':sys.argv[2]}))" "$1" "$2")")
  if python3 -c "import json,sys;sys.exit(0 if json.loads(sys.argv[1]).get('data',{}).get('accessToken') else 1)" "$resp"; then
    field "$resp" accessToken
    return
  fi
  local pre
  pre=$(field "$resp" preAuthToken)
  post "$IDENTITY_URL/api/v1/auth/select-club" "$pre" \
    "$(python3 -c "import json,sys;print(json.dumps({'clubId':sys.argv[1]}))" "$3")" | python3 -c "
import sys, json
d = json.load(sys.stdin)
if 'error' in d and d['error']:
    print('SELECT_CLUB_ERROR: ' + json.dumps(d['error']), file=sys.stderr); sys.exit(1)
print(d['data']['accessToken'])
"
}

# ─────────────────────────────────────────────
# Fixture definition — edit here to change the data set.
# Format: email|password|role|first|last|nif|phone
# ─────────────────────────────────────────────
CLUB1_NAME="Clube de Tiro de Gaia"
CLUB1_EMAIL="geral@ctgaia.pt"
CLUB1_USERS=(
  "admin@ctgaia.pt|Gaia1234!|role_club_admin|Rui|Almeida|100000001|+351910000001"
  "joao.silva@ctgaia.pt|Joao1234!|role_member|João|Silva|100000002|+351910000002"
  "maria.santos@ctgaia.pt|Maria1234!|role_member|Maria|Santos|100000003|+351910000003"
)

CLUB2_NAME="Clube de Tiro de Braga"
CLUB2_EMAIL="geral@ctbraga.pt"
CLUB2_USERS=(
  "admin@ctbraga.pt|Braga1234!|role_club_admin|Sofia|Marques|200000001|+351920000001"
  "pedro.costa@ctbraga.pt|Pedro1234!|role_member|Pedro|Costa|200000002|+351920000002"
  "ana.ferreira@ctbraga.pt|Ana1234!|role_member|Ana|Ferreira|200000003|+351920000003"
)

# ─────────────────────────────────────────────
# 1. Wipe
# ─────────────────────────────────────────────
if [[ "$DO_WIPE" == true ]]; then
  if [[ "$ASSUME_YES" != true ]]; then
    echo "This DELETES all data in identity_service, platform_service, member_service,"
    echo "operations_service and finance_service on the current kubectl context:"
    echo "  $(kubectl config current-context)"
    read -r -p "Type 'wipe' to continue: " confirm
    [[ "$confirm" == "wipe" ]] || fail "Aborted."
  fi

  log "Step 1 — Wiping databases"

  # Reference data seeded by Liquibase is kept: roles, permissions,
  # role_permissions, global_themes and the system finance categories.
  pg identity_service "TRUNCATE consent_records, invitations, user_documents, user_licences,
      user_profiles, club_memberships, service_credentials, users CASCADE;"
  ok "identity_service"

  pg platform_service "TRUNCATE club_themes, data_source_routes, firearms_licences, kong_consumers,
      member_documents, member_profiles, public_endpoint_hits, subscriptions, usage_events, clubs CASCADE;"
  ok "platform_service"

  pg member_service "TRUNCATE firearms_licences, member_documents, member_profiles CASCADE;"
  ok "member_service"

  pg operations_service "TRUNCATE scores, session_target_usage, competition_entries, competitions,
      bookings, range_sessions, lane_target_types, lanes, range_types, range_settings,
      maintenance_logs, firearm_loans, firearm_requests, firearms, equipment, member_status CASCADE;"
  ok "operations_service"

  pg finance_service "TRUNCATE ledger_entries, ledger_transactions, payments, invoice_line_items,
      invoices, member_fee_settings, fee_discounts, fee_config, published_reports, integration_jobs,
      club_account_counters, accounts CASCADE;
      DELETE FROM finance_categories WHERE is_system = false;"
  ok "finance_service (system categories kept)"

  log "Step 2 — Flushing Redis (sessions and caches)"
  # FLUSHALL is disabled on this deployment, so delete by scan instead.
  REDIS_BEFORE=$(redis_cli --scan --pattern '*' | wc -l | tr -d '[:space:]')
  redis_cli --scan --pattern '*' | while read -r key; do
    [[ -n "$key" ]] && redis_cli DEL "$key" >/dev/null
  done
  REDIS_AFTER=$(redis_cli --scan --pattern '*' | wc -l | tr -d '[:space:]')
  ok "Redis keys: ${REDIS_BEFORE:-?} → ${REDIS_AFTER:-?}"

  log "Step 3 — Bootstrapping global admin + service credentials"
  "$SCRIPT_DIR/bootstrap.sh" >/dev/null
  ok "$ADMIN_EMAIL / $ADMIN_PASSWORD (club_admin)"
fi

# ─────────────────────────────────────────────
# 2. Admin token
# ─────────────────────────────────────────────
log "Step 4 — Global admin login"
ADMIN_TOKEN=$(token_for "$ADMIN_EMAIL" "$ADMIN_PASSWORD" "$ADMIN_CLUB")
[[ -n "$ADMIN_TOKEN" ]] || fail "Could not obtain admin token"
ok "token acquired"

# ─────────────────────────────────────────────
# 3. Clubs
# ─────────────────────────────────────────────
create_club() { # create_club <name> <contact-email> → prints club id
  local resp club_id
  resp=$(post "$PLATFORM_URL/api/v1/clubs" "$ADMIN_TOKEN" \
    "$(python3 -c "
import json, sys
print(json.dumps({'name': sys.argv[1], 'countryCode': 'PT', 'contactEmail': sys.argv[2]}))
" "$1" "$2")")
  club_id=$(field "$resp" id)
  patch "$PLATFORM_URL/api/v1/clubs/$club_id/status" "$ADMIN_TOKEN" '{"status":"active"}' >/dev/null
  echo "$club_id"
}

log "Step 5 — Creating clubs"
CLUB1_ID=$(create_club "$CLUB1_NAME" "$CLUB1_EMAIL"); ok "$CLUB1_NAME → $CLUB1_ID"
CLUB2_ID=$(create_club "$CLUB2_NAME" "$CLUB2_EMAIL"); ok "$CLUB2_NAME → $CLUB2_ID"

# ─────────────────────────────────────────────
# 4. Users
# ─────────────────────────────────────────────
# Direct creation (no invitation email round-trip): create → activate →
# invite to club (auto-resolves by email) → activate membership.
create_user() { # create_user <club_id> <club_name> <spec> → prints user id
  local club_id="$1" club_name="$2" spec="$3"
  IFS='|' read -r email password role first last nif phone <<< "$spec"

  local resp user_id inv_id
  resp=$(post "$IDENTITY_URL/api/v1/users" "$ADMIN_TOKEN" \
    "$(python3 -c "
import json, sys
print(json.dumps({'email': sys.argv[1], 'identificationNumber': sys.argv[2], 'password': sys.argv[3]}))
" "$email" "$nif" "$password")")
  user_id=$(field "$resp" id)

  patch "$IDENTITY_URL/api/v1/users/$user_id/status" "$ADMIN_TOKEN" '{"status":"active"}' >/dev/null

  resp=$(post "$IDENTITY_URL/api/v1/invitations" "$ADMIN_TOKEN" \
    "$(python3 -c "
import json, sys
print(json.dumps({'email': sys.argv[1], 'clubId': sys.argv[2], 'roleId': sys.argv[3], 'clubName': sys.argv[4]}))
" "$email" "$club_id" "$role" "$club_name")")
  inv_id=$(field "$resp" id)

  post "$IDENTITY_URL/api/v1/invitations/$inv_id/activate" "$ADMIN_TOKEN" "" >/dev/null

  # The user fills their own profile — this publishes identity.user.profile_updated,
  # which Member Service mirrors onto the member record.
  local user_token
  user_token=$(token_for "$email" "$password" "$club_id")
  put "$GATEWAY_URL/api/v1/me/profile" "$user_token" \
    "$(python3 -c "
import json, sys
print(json.dumps({
  'firstName': sys.argv[1], 'lastName': sys.argv[2], 'identificationNumber': sys.argv[3],
  'taxNumber': sys.argv[3], 'phoneNumber': sys.argv[4], 'nationality': 'Portuguesa',
  'country': 'Portugal', 'city': 'Porto', 'postalCode': '4000-001',
  'addressLine1': 'Rua de Teste, 1',
  'emergencyContactName': 'Contacto ' + sys.argv[2], 'emergencyContactPhone': sys.argv[4],
}))
" "$first" "$last" "$nif" "$phone")" >/dev/null

  echo "$user_id"
}

declare -a ROWS=()

log "Step 6 — Creating users for $CLUB1_NAME"
for spec in "${CLUB1_USERS[@]}"; do
  IFS='|' read -r email password role first last nif phone <<< "$spec"
  uid=$(create_user "$CLUB1_ID" "$CLUB1_NAME" "$spec")
  ROWS+=("$CLUB1_ID|$CLUB1_NAME|$email|$password|$role|$first $last|$uid")
  ok "$email ($role) → $uid"
done

log "Step 7 — Creating users for $CLUB2_NAME"
for spec in "${CLUB2_USERS[@]}"; do
  IFS='|' read -r email password role first last nif phone <<< "$spec"
  uid=$(create_user "$CLUB2_ID" "$CLUB2_NAME" "$spec")
  ROWS+=("$CLUB2_ID|$CLUB2_NAME|$email|$password|$role|$first $last|$uid")
  ok "$email ($role) → $uid"
done

# ─────────────────────────────────────────────
# 5. Wait for the async member/finance projections
# ─────────────────────────────────────────────
log "Step 8 — Waiting for member + finance projections"
EXPECTED=${#ROWS[@]}
for _ in $(seq 1 20); do
  MEMBERS=$(kubectl exec -n postgres app-postgresql-0 -- \
    env PGPASSWORD=app-postgres-admin psql -U postgres -tAq -d member_service \
    -c "SELECT count(*) FROM member_profiles;" 2>/dev/null | tr -d '[:space:]')
  [[ "$MEMBERS" == "$EXPECTED" ]] && break
  sleep 2
done
ok "member_profiles: ${MEMBERS:-0}/$EXPECTED"

ACCOUNTS=$(kubectl exec -n postgres app-postgresql-0 -- \
  env PGPASSWORD=app-postgres-admin psql -U postgres -tAq -d finance_service \
  -c "SELECT count(*) FROM accounts WHERE type = 'MEMBER';" 2>/dev/null | tr -d '[:space:]')
ok "finance member accounts: ${ACCOUNTS:-0}"

# ─────────────────────────────────────────────
# 5b. Member numbers
# ─────────────────────────────────────────────
# Shell profiles created from membership.created carry no member number — the
# club assigns one by hand. Do the same here so invoices and lists have
# something human-readable to show.
log "Step 8b — Assigning member numbers"
assign_numbers() { # assign_numbers <club_id> <admin_email> <admin_password>
  local club_id="$1" admin_token n=0
  admin_token=$(token_for "$2" "$3" "$club_id")

  local ids
  ids=$(kubectl exec -n postgres app-postgresql-0 -- \
    env PGPASSWORD=app-postgres-admin psql -U postgres -tAq -d member_service \
    -c "SELECT id FROM member_profiles WHERE club_id = '$club_id' ORDER BY created_at;" 2>/dev/null | tr -d '\r')

  for mid in $ids; do
    [[ -z "$mid" ]] && continue
    n=$((n + 1))
    local number
    number=$(printf '2026-%03d' "$n")
    put "$MEMBER_URL/api/v1/clubs/$club_id/members/$mid" "$admin_token" \
      "$(python3 -c "
import json, sys
print(json.dumps({'memberNumber': sys.argv[1], 'membershipStartDate': '2026-01-01'}))
" "$number")" >/dev/null
    ok "$mid → $number"
  done
}

IFS='|' read -r c1_admin_email c1_admin_pass _ <<< "${CLUB1_USERS[0]}"
IFS='|' read -r c2_admin_email c2_admin_pass _ <<< "${CLUB2_USERS[0]}"
assign_numbers "$CLUB1_ID" "$c1_admin_email" "$c1_admin_pass"
assign_numbers "$CLUB2_ID" "$c2_admin_email" "$c2_admin_pass"

# ─────────────────────────────────────────────
# 6. users.txt
# ─────────────────────────────────────────────
log "Step 9 — Writing $USERS_FILE"

MEMBER_ROWS=$(kubectl exec -n postgres app-postgresql-0 -- \
  env PGPASSWORD=app-postgres-admin psql -U postgres -tAq -F'|' -d member_service \
  -c "SELECT user_id, member_number, id FROM member_profiles;" 2>/dev/null | tr -d '\r')

ACCOUNT_ROWS=$(kubectl exec -n postgres app-postgresql-0 -- \
  env PGPASSWORD=app-postgres-admin psql -U postgres -tAq -F'|' -d finance_service \
  -c "SELECT owner_id, account_number FROM accounts WHERE type = 'MEMBER';" 2>/dev/null | tr -d '\r')

python3 - "$USERS_FILE" "$ADMIN_EMAIL" "$ADMIN_PASSWORD" "$MEMBER_ROWS" "$ACCOUNT_ROWS" "${ROWS[@]}" <<'PY'
import sys, datetime

out_path, admin_email, admin_password, member_rows, account_rows, *rows = sys.argv[1:]

members = {}
for line in member_rows.splitlines():
    if line.strip():
        user_id, number, member_id = (line.split('|') + ['', ''])[:3]
        members[user_id] = (number or '—', member_id)

# Finance accounts are keyed by member id.
accounts = {}
for line in account_rows.splitlines():
    if line.strip():
        owner, number = (line.split('|') + [''])[:2]
        accounts[owner] = number

parsed = [r.split('|') for r in rows]

def table(headers, data):
    widths = [max(len(str(x)) for x in [h] + [d[i] for d in data]) for i, h in enumerate(headers)]
    def row(cells, l, m, r):
        return l + m.join(' ' + str(c).ljust(w) + ' ' for c, w in zip(cells, widths)) + r
    lines = [row(headers, '│', '│', '│'),
             '├' + '┼'.join('─' * (w + 2) for w in widths) + '┤']
    lines += [row(d, '│', '│', '│') for d in data]
    return '\n'.join(lines)

clubs = []
for club_id, club_name, *_ in parsed:
    if (club_id, club_name) not in clubs:
        clubs.append((club_id, club_name))

login_rows = [['Global admin', admin_email, admin_password, 'club_admin (Administração)']]
for club_id, club_name, email, password, role, full_name, user_id in parsed:
    label = 'Club admin' if role == 'role_club_admin' else 'Member'
    login_rows.append([label, email, password, club_name])

detail_rows = []
for club_id, club_name, email, password, role, full_name, user_id in parsed:
    number, member_id = members.get(user_id, ('—', ''))
    detail_rows.append([email, full_name, user_id, number, accounts.get(member_id, '—')])

body = f"""Regenerated {datetime.date.today().isoformat()} by scripts/reset_test_data.sh
2 clubs · 6 users (3 per club) · profiles, member records and finance accounts linked.

{table(['Role', 'Email', 'Password', 'Club'], login_rows)}

Clubs:
"""
for club_id, club_name in clubs:
    body += f"  {club_name:<24} {club_id}\n"

body += f"""
Members:
{table(['Email', 'Name', 'User ID', 'Member nº', 'Account'], detail_rows)}

Re-create this data set:
  ./scripts/reset_test_data.sh --yes
"""

with open(out_path, 'w') as fh:
    fh.write(body)
print(body)
PY

log "Done."
