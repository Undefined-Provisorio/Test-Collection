#!/usr/bin/env bash
# add_members_to_club.sh — Create users and add them to an existing club.
#
# Demonstrates the new direct-creation + smart-invitation flow:
#   1. Admin logs in (two-step JWT)
#   2. Admin creates users via POST /api/v1/users (no invitation/email needed)
#   3. Admin activates users via PATCH /api/v1/users/{id}/status
#   4. Admin invites users to club via POST /api/v1/invitations
#      (auto-resolves to existing user by email — no token exchange)
#   5. Admin activates memberships via POST /api/v1/invitations/{id}/activate
#   6. New users log in and select the club to verify
#
# Usage:
#   ./scripts/add_members_to_club.sh
#   ./scripts/add_members_to_club.sh --club club_admin --role role_member
#
# Prerequisites: services reachable at https://*.local (self-signed cert — uses -k)

set -euo pipefail

IDENTITY_URL="${IDENTITY_URL:-https://identity.local}"
ADMIN_EMAIL="${ADMIN_EMAIL:-admin@shootingclub.pt}"
ADMIN_PASSWORD="${ADMIN_PASSWORD:-Admin1234!}"
ADMIN_CLUB="${ADMIN_CLUB:-club_admin}"
TARGET_CLUB="${TARGET_CLUB:-club_admin}"
TARGET_CLUB_NAME="${TARGET_CLUB_NAME:-Administração}"
TARGET_ROLE="${TARGET_ROLE:-role_member}"

# Parse optional flags
while [[ $# -gt 0 ]]; do
  case "$1" in
    --club)  TARGET_CLUB="$2";  shift 2 ;;
    --club-name) TARGET_CLUB_NAME="$2"; shift 2 ;;
    --role)  TARGET_ROLE="$2";  shift 2 ;;
    --admin-club) ADMIN_CLUB="$2"; shift 2 ;;
    *) echo "Unknown arg: $1"; exit 1 ;;
  esac
done

# Two test members to create
MEMBER1_EMAIL="joao.silva@test.local"
MEMBER1_PASSWORD="Joao1234!"
MEMBER1_NIF="123456789"

MEMBER2_EMAIL="maria.santos@test.local"
MEMBER2_PASSWORD="Maria1234!"
MEMBER2_NIF="987654321"

log()  { echo ""; echo "==> $*"; }
ok()   { echo "    [OK] $*"; }
fail() { echo "    [FAIL] $*" >&2; exit 1; }

BODY=$(mktemp -t scm_body)
trap 'rm -f "$BODY"' EXIT

curl_post() {
  local url="$1"
  local token="$2"
  local json="$3"
  printf '%s' "$json" > "$BODY"
  if [[ -n "$token" ]]; then
    curl -s -k -X POST "$url" \
      -H "Content-Type: application/json" \
      -H "Authorization: Bearer $token" \
      -d @"$BODY"
  else
    curl -s -k -X POST "$url" \
      -H "Content-Type: application/json" \
      -d @"$BODY"
  fi
}

curl_patch() {
  local url="$1"
  local token="$2"
  local json="$3"
  printf '%s' "$json" > "$BODY"
  curl -s -k -X PATCH "$url" \
    -H "Content-Type: application/json" \
    -H "Authorization: Bearer $token" \
    -d @"$BODY"
}

extract() {
  # extract <json> <field>
  python3 -c "
import sys, json
d = json.loads(sys.argv[1])
if 'error' in d:
    print('API_ERROR ['+sys.argv[2]+']: ' + str(d['error']), file=sys.stderr)
    sys.exit(1)
print(d['data'][sys.argv[2]])
" "$1" "$2"
}

# ─────────────────────────────────────────────
# 1. Admin login
# ─────────────────────────────────────────────
log "Step 1 — Admin login ($ADMIN_EMAIL → $ADMIN_CLUB)"

STEP1=$(curl_post "$IDENTITY_URL/api/v1/auth/login" "" \
  "$(python3 -c "import json,sys; print(json.dumps({'email':sys.argv[1],'password':sys.argv[2]}))" \
  "$ADMIN_EMAIL" "$ADMIN_PASSWORD")")

# Single-club accounts get an accessToken directly; multi-club accounts get a
# preAuthToken and must call select-club.
if python3 -c "import json,sys; d=json.loads(sys.argv[1]); sys.exit(0 if d.get('data',{}).get('accessToken') else 1)" "$STEP1"; then
  ADMIN_TOKEN=$(extract "$STEP1" "accessToken")
  ok "Admin access token obtained (single-club login)"
else
  PRE_AUTH=$(extract "$STEP1" "preAuthToken")
  ok "Pre-auth token obtained"

  STEP2=$(curl_post "$IDENTITY_URL/api/v1/auth/select-club" "$PRE_AUTH" \
    "$(python3 -c "import json,sys; print(json.dumps({'clubId':sys.argv[1]}))" "$ADMIN_CLUB")")

  ADMIN_TOKEN=$(extract "$STEP2" "accessToken")
  ok "Admin access token obtained"
fi

# ─────────────────────────────────────────────
# 2. Create user 1 (with NIF, no password — offline walk-in)
# ─────────────────────────────────────────────
log "Step 2 — Create user 1: $MEMBER1_EMAIL (NIF $MEMBER1_NIF)"

CREATE1=$(curl_post "$IDENTITY_URL/api/v1/users" "$ADMIN_TOKEN" \
  "$(python3 -c "
import json, sys
print(json.dumps({
  'email': sys.argv[1],
  'identificationNumber': sys.argv[2]
}))
" "$MEMBER1_EMAIL" "$MEMBER1_NIF")")

USER1_ID=$(extract "$CREATE1" "id")
ok "User 1 created: $USER1_ID (status=pending)"

# ─────────────────────────────────────────────
# 3. Create user 2 (with email + password — pre-sets their password)
# ─────────────────────────────────────────────
log "Step 3 — Create user 2: $MEMBER2_EMAIL (NIF $MEMBER2_NIF, with password)"

CREATE2=$(curl_post "$IDENTITY_URL/api/v1/users" "$ADMIN_TOKEN" \
  "$(python3 -c "
import json, sys
print(json.dumps({
  'email': sys.argv[1],
  'identificationNumber': sys.argv[2],
  'password': sys.argv[3]
}))
" "$MEMBER2_EMAIL" "$MEMBER2_NIF" "$MEMBER2_PASSWORD")")

USER2_ID=$(extract "$CREATE2" "id")
ok "User 2 created: $USER2_ID (status=pending)"

# ─────────────────────────────────────────────
# 4. Activate both users
# ─────────────────────────────────────────────
log "Step 4 — Activate users"

ACT1=$(curl_patch "$IDENTITY_URL/api/v1/users/$USER1_ID/status" "$ADMIN_TOKEN" \
  '{"status":"active"}')
STATUS1=$(extract "$ACT1" "status")
ok "User 1 status: $STATUS1"

ACT2=$(curl_patch "$IDENTITY_URL/api/v1/users/$USER2_ID/status" "$ADMIN_TOKEN" \
  '{"status":"active"}')
STATUS2=$(extract "$ACT2" "status")
ok "User 2 status: $STATUS2"

# ─────────────────────────────────────────────
# 5. Set password for user 1 (admin sets it since none was given)
# ─────────────────────────────────────────────
log "Step 5 — Set password for user 1 (admin flow)"
# Use the invitation flow to let user 1 set their password:
# Create an invitation for user 1 — auto-resolves to existing user by email.
# Then accept it with a new password.

INV1=$(curl_post "$IDENTITY_URL/api/v1/invitations" "$ADMIN_TOKEN" \
  "$(python3 -c "
import json, sys
print(json.dumps({
  'email': sys.argv[1],
  'clubId': sys.argv[2],
  'roleId': sys.argv[3],
  'clubName': sys.argv[4]
}))
" "$MEMBER1_EMAIL" "$TARGET_CLUB" "$TARGET_ROLE" "$TARGET_CLUB_NAME")")

INV1_ID=$(extract "$INV1" "id")
INV1_STATUS=$(extract "$INV1" "status")
ok "Invitation 1 created: $INV1_ID (status=$INV1_STATUS)"

# ─────────────────────────────────────────────
# 6. Invite user 2 by email — auto-resolves to existing user
# ─────────────────────────────────────────────
log "Step 6 — Invite user 2 to club $TARGET_CLUB (auto-resolve by email)"

INV2=$(curl_post "$IDENTITY_URL/api/v1/invitations" "$ADMIN_TOKEN" \
  "$(python3 -c "
import json, sys
print(json.dumps({
  'email': sys.argv[1],
  'clubId': sys.argv[2],
  'roleId': sys.argv[3],
  'clubName': sys.argv[4]
}))
" "$MEMBER2_EMAIL" "$TARGET_CLUB" "$TARGET_ROLE" "$TARGET_CLUB_NAME")")

INV2_ID=$(extract "$INV2" "id")
INV2_STATUS=$(extract "$INV2" "status")
ok "Invitation 2 created: $INV2_ID (status=$INV2_STATUS)"

# ─────────────────────────────────────────────
# 7. Admin manually activates both invitations
#    (both have targetUserId set — no token exchange needed)
# ─────────────────────────────────────────────
log "Step 7 — Admin manually activates memberships"

ACT_INV1=$(curl_post "$IDENTITY_URL/api/v1/invitations/$INV1_ID/activate" "$ADMIN_TOKEN" "")
ACT_INV1_STATUS=$(extract "$ACT_INV1" "status")
ok "Invitation 1 activated: $ACT_INV1_STATUS"

ACT_INV2=$(curl_post "$IDENTITY_URL/api/v1/invitations/$INV2_ID/activate" "$ADMIN_TOKEN" "")
ACT_INV2_STATUS=$(extract "$ACT_INV2" "status")
ok "Invitation 2 activated: $ACT_INV2_STATUS"

# ─────────────────────────────────────────────
# 8. Verify: user 2 logs in and selects club
#    (user 2 has a password set — can verify immediately)
# ─────────────────────────────────────────────
log "Step 8 — Verify user 2 can log in and see club membership"

VER1=$(curl_post "$IDENTITY_URL/api/v1/auth/login" "" \
  "$(python3 -c "import json,sys; print(json.dumps({'email':sys.argv[1],'password':sys.argv[2]}))" \
  "$MEMBER2_EMAIL" "$MEMBER2_PASSWORD")")

VER_PRE=$(extract "$VER1" "preAuthToken")

python3 -c "
import sys, json
d = json.loads(sys.argv[1])
clubs = d['data']['clubs']
print('    Clubs visible after login:')
for c in clubs:
    print('      - ' + c['id'] + ' (role=' + c['role'] + ', status=' + c.get('membershipStatus','?') + ')')
" "$VER1"

VER2=$(curl_post "$IDENTITY_URL/api/v1/auth/select-club" "$VER_PRE" \
  "$(python3 -c "import json,sys; print(json.dumps({'clubId':sys.argv[1]}))" "$TARGET_CLUB")")

python3 -c "
import sys, json, base64
d = json.loads(sys.argv[1])
if 'error' in d:
    print('    [FAIL] select-club: ' + str(d['error']), file=sys.stderr)
    sys.exit(1)
token = d['data']['accessToken']
payload = token.split('.')[1]
payload += '=' * (4 - len(payload) % 4)
claims = json.loads(base64.urlsafe_b64decode(payload))
print('    [OK] User 2 access token claims:')
print('         sub:         ' + claims.get('sub', ''))
print('         club_id:     ' + claims.get('club_id', ''))
print('         role:        ' + claims.get('role', ''))
print('         member_id:   ' + str(claims.get('member_id', '(not yet — async event pending)')))
print('         permissions: ' + str(claims.get('permissions', [])))
" "$VER2"

# ─────────────────────────────────────────────
# Summary
# ─────────────────────────────────────────────
echo ""
echo "────────────────────────────────────────────"
echo "  Done!"
echo ""
echo "  User 1  $MEMBER1_EMAIL"
echo "    ID:       $USER1_ID"
echo "    Password: (not set — use invitation accept flow)"
echo "    NIF:      $MEMBER1_NIF"
echo ""
echo "  User 2  $MEMBER2_EMAIL"
echo "    ID:       $USER2_ID"
echo "    Password: $MEMBER2_PASSWORD"
echo "    NIF:      $MEMBER2_NIF"
echo ""
echo "  Both are now active members of club: $TARGET_CLUB (role: $TARGET_ROLE)"
echo "────────────────────────────────────────────"
echo ""
echo "  Note: member_id claim in JWT will appear after the Member Service"
echo "  processes the membership.created event (usually within seconds)."
echo "  Re-login or refresh the token to pick it up."
echo ""
