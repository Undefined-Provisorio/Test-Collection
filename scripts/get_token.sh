#!/usr/bin/env bash
# get_token.sh — Login and print access + refresh tokens.
#
# Usage:
#   ./scripts/get_token.sh                                          # admin defaults
#   ./scripts/get_token.sh user01@shootingclub.pt User01Pass! club_admin
#   ./scripts/get_token.sh --export                                 # prints export statements (source-able)
#   ./scripts/get_token.sh --raw                                    # prints full JSON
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

# Write JSON to a temp file to avoid shell escaping issues with special chars (e.g. !)
BODY_FILE=$(mktemp /tmp/login_body.XXXXXX.json)
trap 'rm -f "$BODY_FILE"' EXIT

python3 -c "
import json, sys
print(json.dumps({'email': sys.argv[1], 'password': sys.argv[2], 'clubId': sys.argv[3]}))
" "$EMAIL" "$PASSWORD" "$CLUB_ID" > "$BODY_FILE"

RESPONSE=$(curl -s -k -X POST "$IDENTITY_URL/api/v1/auth/login" \
  -H "Content-Type: application/json" \
  -d @"$BODY_FILE")

# Check for error
ERROR=$(echo "$RESPONSE" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('error',{}).get('message',''))" 2>/dev/null)
if [[ -n "$ERROR" ]]; then
  echo "ERROR: $ERROR" >&2
  echo "Full response: $RESPONSE" >&2
  exit 1
fi

ACCESS_TOKEN=$(echo "$RESPONSE" | python3 -c "import sys,json; print(json.load(sys.stdin)['data']['accessToken'])")
REFRESH_TOKEN=$(echo "$RESPONSE" | python3 -c "import sys,json; print(json.load(sys.stdin)['data'].get('refreshToken',''))")
EXPIRES_IN=$(echo "$RESPONSE" | python3 -c "import sys,json; print(json.load(sys.stdin)['data'].get('expiresIn',''))")

case "$MODE" in
  --export)
    echo "export ACCESS_TOKEN='$ACCESS_TOKEN'"
    echo "export REFRESH_TOKEN='$REFRESH_TOKEN'"
    ;;
  --raw)
    echo "$RESPONSE" | python3 -m json.tool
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
