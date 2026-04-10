#!/usr/bin/env bash
# get_token.sh — Two-step login and print access + refresh tokens.
#
# Step 1: POST /api/v1/auth/login  {email, password}  → pre-auth token + clubs
# Step 2: POST /api/v1/auth/select-club  {clubId}     → access + refresh tokens
#
# Usage:
#   ./scripts/get_token.sh                                          # admin defaults
#   ./scripts/get_token.sh user01@shootingclub.pt User01Pass! club_admin
#   ./scripts/get_token.sh --export                                 # prints export statements (source-able)
#   ./scripts/get_token.sh --raw                                    # prints full JSON from select-club
#   ./scripts/get_token.sh --jwt                                    # also decode JWT payload
#   ./scripts/get_token.sh user01@x.pt Pass1! club_admin --jwt

set -euo pipefail

IDENTITY_URL="${IDENTITY_URL:-https://identity.local}"
EMAIL="${ADMIN_EMAIL:-admin@shootingclub.pt}"
PASSWORD="${ADMIN_PASSWORD:-Admin1234!}"
CLUB_ID="${ADMIN_CLUB:-club_admin}"
MODE=""

# Parse positional + flag args
POSITIONAL=()
for arg in "$@"; do
  case "$arg" in
    --export|--raw|--jwt) MODE="$arg" ;;
    *) POSITIONAL+=("$arg") ;;
  esac
done

[[ ${#POSITIONAL[@]} -ge 1 ]] && EMAIL="${POSITIONAL[0]}"
[[ ${#POSITIONAL[@]} -ge 2 ]] && PASSWORD="${POSITIONAL[1]}"
[[ ${#POSITIONAL[@]} -ge 3 ]] && CLUB_ID="${POSITIONAL[2]}"

BODY_FILE=$(mktemp -t login_body)
trap 'rm -f "$BODY_FILE"' EXIT

# --- Step 1: credentials → pre-auth token ---

python3 -c "
import json, sys
print(json.dumps({'email': sys.argv[1], 'password': sys.argv[2]}))
" "$EMAIL" "$PASSWORD" > "$BODY_FILE"

STEP1=$(curl -s -k -X POST "$IDENTITY_URL/api/v1/auth/login" \
  -H "Content-Type: application/json" \
  -d @"$BODY_FILE")

ERROR=$(echo "$STEP1" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('error',{}).get('message',''))" 2>/dev/null)
if [[ -n "$ERROR" ]]; then
  echo "ERROR (login): $ERROR" >&2
  echo "Full response: $STEP1" >&2
  exit 1
fi

PRE_AUTH_TOKEN=$(echo "$STEP1" | python3 -c "import sys,json; print(json.load(sys.stdin)['data']['preAuthToken'])")

# --- Step 2: pre-auth token + club → full tokens ---

python3 -c "
import json, sys
print(json.dumps({'clubId': sys.argv[1]}))
" "$CLUB_ID" > "$BODY_FILE"

STEP2=$(curl -s -k -X POST "$IDENTITY_URL/api/v1/auth/select-club" \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer $PRE_AUTH_TOKEN" \
  -d @"$BODY_FILE")

ERROR=$(echo "$STEP2" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('error',{}).get('message',''))" 2>/dev/null)
if [[ -n "$ERROR" ]]; then
  echo "ERROR (select-club): $ERROR" >&2
  echo "Full response: $STEP2" >&2
  exit 1
fi

ACCESS_TOKEN=$(echo "$STEP2" | python3 -c "import sys,json; print(json.load(sys.stdin)['data']['accessToken'])")
REFRESH_TOKEN=$(echo "$STEP2" | python3 -c "import sys,json; print(json.load(sys.stdin)['data'].get('refreshToken',''))")
EXPIRES_IN=$(echo "$STEP2" | python3 -c "import sys,json; print(json.load(sys.stdin)['data'].get('expiresIn',''))")

case "$MODE" in
  --export)
    echo "export ACCESS_TOKEN='$ACCESS_TOKEN'"
    echo "export REFRESH_TOKEN='$REFRESH_TOKEN'"
    ;;
  --raw)
    echo "$STEP2" | python3 -m json.tool
    ;;
  --jwt)
    echo "access_token:  $ACCESS_TOKEN"
    echo "refresh_token: $REFRESH_TOKEN"
    echo "expires_in:    ${EXPIRES_IN}s"
    echo ""
    echo "JWT payload:"
    echo "$ACCESS_TOKEN" | python3 -c "
import sys, json, base64
token = sys.stdin.read().strip()
payload = token.split('.')[1]
payload += '=' * (4 - len(payload) % 4)
decoded = base64.urlsafe_b64decode(payload)
print(json.dumps(json.loads(decoded), indent=2))
"
    ;;
  *)
    echo "access_token:  $ACCESS_TOKEN"
    echo "refresh_token: $REFRESH_TOKEN"
    echo "expires_in:    ${EXPIRES_IN}s"
    ;;
esac
