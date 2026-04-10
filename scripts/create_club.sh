#!/usr/bin/env bash
# create_club.sh — Create a club via Platform Service and optionally activate it.
#
# Usage:
#   ./scripts/create_club.sh "Clube de Tiro do Porto"
#   ./scripts/create_club.sh "Clube de Tiro do Porto" --activate
#   ./scripts/create_club.sh "Clube de Tiro do Porto" PT admin@ctporto.pt --activate
#
# Arguments (positional):
#   $1  Club name (required)
#   $2  Country code ISO 3166-1 alpha-2 (default: PT)
#   $3  Contact email (default: derived from name slug)
#
# Flags:
#   --activate   Transition club from pending → active after creation
#
# Environment variables:
#   IDENTITY_URL   (default: https://identity.local)
#   PLATFORM_URL   (default: https://platform.local)
#   ADMIN_EMAIL    (default: admin@shootingclub.pt)
#   ADMIN_PASSWORD (default: Admin1234!)
#   ADMIN_CLUB     (default: club_admin)

set -euo pipefail

IDENTITY_URL="${IDENTITY_URL:-https://identity.local}"
PLATFORM_URL="${PLATFORM_URL:-https://platform.local}"
ADMIN_EMAIL="${ADMIN_EMAIL:-admin@shootingclub.pt}"
ADMIN_PASSWORD="${ADMIN_PASSWORD:-Admin1234!}"
ADMIN_CLUB="${ADMIN_CLUB:-club_admin}"
ACTIVATE=false

POSITIONAL=()
for arg in "$@"; do
  case "$arg" in
    --activate) ACTIVATE=true ;;
    *) POSITIONAL+=("$arg") ;;
  esac
done

if [[ ${#POSITIONAL[@]} -lt 1 ]]; then
  echo "Usage: $0 <club-name> [country-code] [contact-email] [--activate]" >&2
  exit 1
fi

CLUB_NAME="${POSITIONAL[0]}"
COUNTRY_CODE="${POSITIONAL[1]:-PT}"
CONTACT_EMAIL="${POSITIONAL[2]:-}"

BODY_FILE=$(mktemp -t club_body)
trap 'rm -f "$BODY_FILE"' EXIT

# --- Get admin token (two-step) ---

python3 -c "
import json, sys
print(json.dumps({'email': sys.argv[1], 'password': sys.argv[2]}))
" "$ADMIN_EMAIL" "$ADMIN_PASSWORD" > "$BODY_FILE"

STEP1=$(curl -s -k -X POST "$IDENTITY_URL/api/v1/auth/login" \
  -H "Content-Type: application/json" \
  -d @"$BODY_FILE")

ERROR=$(echo "$STEP1" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('error',{}).get('message',''))" 2>/dev/null)
if [[ -n "$ERROR" ]]; then
  echo "ERROR (login): $ERROR" >&2; exit 1
fi

PRE_AUTH=$(echo "$STEP1" | python3 -c "import sys,json; print(json.load(sys.stdin)['data']['preAuthToken'])")

python3 -c "import json,sys; print(json.dumps({'clubId':sys.argv[1]}))" "$ADMIN_CLUB" > "$BODY_FILE"

STEP2=$(curl -s -k -X POST "$IDENTITY_URL/api/v1/auth/select-club" \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer $PRE_AUTH" \
  -d @"$BODY_FILE")

ERROR=$(echo "$STEP2" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('error',{}).get('message',''))" 2>/dev/null)
if [[ -n "$ERROR" ]]; then
  echo "ERROR (select-club): $ERROR" >&2; exit 1
fi

ACCESS_TOKEN=$(echo "$STEP2" | python3 -c "import sys,json; print(json.load(sys.stdin)['data']['accessToken'])")

# --- Create club ---

python3 -c "
import json, sys, re

name        = sys.argv[1]
country     = sys.argv[2]
email       = sys.argv[3]

payload = {'name': name, 'countryCode': country}
if email:
    payload['contactEmail'] = email

print(json.dumps(payload))
" "$CLUB_NAME" "$COUNTRY_CODE" "$CONTACT_EMAIL" > "$BODY_FILE"

CREATE_RESPONSE=$(curl -s -k -X POST "$PLATFORM_URL/api/v1/clubs" \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer $ACCESS_TOKEN" \
  -d @"$BODY_FILE")

ERROR=$(echo "$CREATE_RESPONSE" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('error',{}).get('message',''))" 2>/dev/null)
if [[ -n "$ERROR" ]]; then
  echo "ERROR (create club): $ERROR" >&2
  echo "Full response: $CREATE_RESPONSE" >&2
  exit 1
fi

CLUB_ID=$(echo "$CREATE_RESPONSE" | python3 -c "import sys,json; print(json.load(sys.stdin)['data']['id'])")
CLUB_STATUS=$(echo "$CREATE_RESPONSE" | python3 -c "import sys,json; print(json.load(sys.stdin)['data']['status'])")
CLUB_SLUG=$(echo "$CREATE_RESPONSE" | python3 -c "import sys,json; print(json.load(sys.stdin)['data']['slug'])")

echo "club_id:  $CLUB_ID"
echo "name:     $CLUB_NAME"
echo "slug:     $CLUB_SLUG"
echo "status:   $CLUB_STATUS"

# --- Activate if requested ---

if [[ "$ACTIVATE" == true ]]; then
  python3 -c "import json; print(json.dumps({'status':'active'}))" > "$BODY_FILE"

  ACTIVATE_RESPONSE=$(curl -s -k -X PATCH "$PLATFORM_URL/api/v1/clubs/$CLUB_ID/status" \
    -H "Content-Type: application/json" \
    -H "Authorization: Bearer $ACCESS_TOKEN" \
    -d @"$BODY_FILE")

  ERROR=$(echo "$ACTIVATE_RESPONSE" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('error',{}).get('message',''))" 2>/dev/null)
  if [[ -n "$ERROR" ]]; then
    echo "ERROR (activate): $ERROR" >&2
    echo "Full response: $ACTIVATE_RESPONSE" >&2
    exit 1
  fi

  NEW_STATUS=$(echo "$ACTIVATE_RESPONSE" | python3 -c "import sys,json; print(json.load(sys.stdin)['data']['status'])")
  echo "status:   $NEW_STATUS  (activated)"
fi
