#!/usr/bin/env bash
# create_user.sh — Create a new platform user via the invitation flow.
#
# The platform has no self-registration. New users are created by:
#   1. Admin creates an invitation → Identity Service generates a random token
#   2. Token is emailed to the user (stub provider logs it instead of sending)
#   3. User accepts the invitation with the token + chosen password
#
# This script automates steps 1–3 for local dev/test.
#
# Usage:
#   ./scripts/create_user.sh user02@shootingclub.pt User02Pass! club_admin role_member
#   ./scripts/create_user.sh <email> <password> [club_id] [role_id]
#
# Roles: role_member, role_club_admin, role_global_admin (or a custom role id)

set -euo pipefail

IDENTITY_URL="${IDENTITY_URL:-https://identity.local}"
ADMIN_EMAIL="${ADMIN_EMAIL:-admin@shootingclub.pt}"
ADMIN_PASSWORD="${ADMIN_PASSWORD:-Admin1234!}"
ADMIN_CLUB="${ADMIN_CLUB:-club_admin}"

NEW_EMAIL="${1:?Usage: $0 <email> <password> [club_id] [role_id]}"
NEW_PASSWORD="${2:?Usage: $0 <email> <password> [club_id] [role_id]}"
CLUB_ID="${3:-club_admin}"
ROLE_ID="${4:-role_member}"

log() { echo "==> $*"; }

# Write JSON to temp files (avoids shell escaping issues with ! in passwords)
tmpfile() { mktemp /tmp/scp_body.XXXXXX.json; }
ADMIN_LOGIN=$(tmpfile)
INVITE_BODY=$(tmpfile)
ACCEPT_BODY=$(tmpfile)
trap 'rm -f "$ADMIN_LOGIN" "$INVITE_BODY" "$ACCEPT_BODY"' EXIT

# --- 1. Login as admin ---
log "Logging in as admin ($ADMIN_EMAIL)..."
python3 -c "
import json, sys
print(json.dumps({'email': sys.argv[1], 'password': sys.argv[2], 'clubId': sys.argv[3]}))
" "$ADMIN_EMAIL" "$ADMIN_PASSWORD" "$ADMIN_CLUB" > "$ADMIN_LOGIN"

LOGIN_RESP=$(curl -s -k -X POST "$IDENTITY_URL/api/v1/auth/login" \
  -H "Content-Type: application/json" -d @"$ADMIN_LOGIN")

ADMIN_TOKEN=$(echo "$LOGIN_RESP" | python3 -c "
import sys, json
d = json.load(sys.stdin)
if 'error' in d:
    print('LOGIN_ERROR: ' + d['error']['message'], file=sys.stderr)
    sys.exit(1)
print(d['data']['accessToken'])
")

log "Admin token obtained."

# --- 2. Create invitation ---
log "Creating invitation for $NEW_EMAIL (club=$CLUB_ID, role=$ROLE_ID)..."
python3 -c "
import json, sys
print(json.dumps({'email': sys.argv[1], 'clubId': sys.argv[2], 'roleId': sys.argv[3]}))
" "$NEW_EMAIL" "$CLUB_ID" "$ROLE_ID" > "$INVITE_BODY"

INVITE_RESP=$(curl -s -k -X POST "$IDENTITY_URL/api/v1/invitations" \
  -H "Authorization: Bearer $ADMIN_TOKEN" \
  -H "Content-Type: application/json" \
  -d @"$INVITE_BODY")

INVITE_ID=$(echo "$INVITE_RESP" | python3 -c "
import sys, json
d = json.load(sys.stdin)
if 'error' in d:
    print('INVITE_ERROR: ' + d['error']['message'], file=sys.stderr)
    sys.exit(1)
print(d['data']['id'])
")

log "Invitation created: $INVITE_ID"

# --- 3. Find the raw token in identity-service logs ---
# StubEmailService logs: [STUB EMAIL] Invite to <email> for club '<club>' — token: <raw_token>
log "Reading invitation token from identity-service pod logs..."
sleep 1  # brief wait for log to flush

RAW_TOKEN=$(kubectl logs -n shooting-club deployment/identity-service --tail=200 2>/dev/null \
  | grep "STUB EMAIL.*$NEW_EMAIL" \
  | tail -1 \
  | sed 's/.*token: //')

if [[ -z "$RAW_TOKEN" ]]; then
  echo ""
  echo "ERROR: Could not find invitation token in logs." >&2
  echo "Check manually: kubectl logs -n shooting-club deployment/identity-service | grep 'STUB EMAIL'" >&2
  echo "Then call: POST $IDENTITY_URL/api/v1/invitations/$INVITE_ID/accept" >&2
  echo '         body: {"token":"<raw_token>","email":"'"$NEW_EMAIL"'","password":"<password>"}' >&2
  exit 1
fi

log "Token found: ${RAW_TOKEN:0:20}..."

# --- 4. Accept invitation ---
log "Accepting invitation to create user account..."
python3 -c "
import json, sys
print(json.dumps({'token': sys.argv[1], 'email': sys.argv[2], 'password': sys.argv[3]}))
" "$RAW_TOKEN" "$NEW_EMAIL" "$NEW_PASSWORD" > "$ACCEPT_BODY"

ACCEPT_RESP=$(curl -s -k -X POST "$IDENTITY_URL/api/v1/invitations/$INVITE_ID/accept" \
  -H "Content-Type: application/json" \
  -d @"$ACCEPT_BODY")

echo "$ACCEPT_RESP" | python3 -c "
import sys, json
d = json.load(sys.stdin)
if 'error' in d:
    print('ACCEPT_ERROR: ' + d['error']['message'], file=sys.stderr)
    sys.exit(1)
print('Invitation accepted. Status:', d['data']['status'])
"

# --- 5. Verify login ---
log "Verifying login for new user..."
python3 -c "
import json, sys
print(json.dumps({'email': sys.argv[1], 'password': sys.argv[2], 'clubId': sys.argv[3]}))
" "$NEW_EMAIL" "$NEW_PASSWORD" "$CLUB_ID" > "$ADMIN_LOGIN"

LOGIN_CHECK=$(curl -s -k -X POST "$IDENTITY_URL/api/v1/auth/login" \
  -H "Content-Type: application/json" -d @"$ADMIN_LOGIN")

echo "$LOGIN_CHECK" | python3 -c "
import sys, json, base64
d = json.load(sys.stdin)
if 'error' in d:
    print('LOGIN_ERROR: ' + d['error']['message'], file=sys.stderr)
    sys.exit(1)
token = d['data']['accessToken']
payload = token.split('.')[1]
payload += '=' * (4 - len(payload) % 4)
claims = json.loads(base64.urlsafe_b64decode(payload))
print()
print('User created successfully!')
print('  Email:       ' + '$NEW_EMAIL')
print('  Password:    ' + '$NEW_PASSWORD')
print('  Club:        ' + '$CLUB_ID')
print('  User ID:     ' + claims.get('sub', ''))
print('  Role:        ' + claims.get('role', ''))
print('  Permissions: ' + str(claims.get('permissions', [])))
"
