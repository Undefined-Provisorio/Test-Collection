#!/usr/bin/env bash
# decode_token.sh — Decode a JWT and pretty-print header + payload (no signature verification).
#
# Usage:
#   ./scripts/decode_token.sh <jwt>
#   ./scripts/decode_token.sh    # reads from stdin
#   echo $ACCESS_TOKEN | ./scripts/decode_token.sh
#
# Useful for checking: sub, club_id, role, permissions, exp, type (user vs service).

set -euo pipefail

if [[ $# -gt 0 ]]; then
  TOKEN="$1"
else
  TOKEN=$(cat)
fi

python3 - "$TOKEN" <<'PYEOF'
import sys, json, base64
from datetime import datetime, timezone

token = sys.argv[1].strip()
parts = token.split('.')
if len(parts) != 3:
    print("ERROR: not a valid JWT (expected 3 parts)", file=sys.stderr)
    sys.exit(1)

def decode_part(part):
    part += '=' * (4 - len(part) % 4)
    return json.loads(base64.urlsafe_b64decode(part))

header  = decode_part(parts[0])
payload = decode_part(parts[1])

# Annotate timestamps
for field in ('exp', 'iat', 'nbf'):
    if field in payload:
        ts = payload[field]
        dt = datetime.fromtimestamp(ts, tz=timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
        payload[f'_{field}_human'] = dt

print("=== HEADER ===")
print(json.dumps(header, indent=2))
print()
print("=== PAYLOAD ===")
print(json.dumps(payload, indent=2))

# Expiry warning
import time
now = time.time()
if 'exp' in payload:
    remaining = payload['exp'] - now
    if remaining < 0:
        print(f"\n⚠  TOKEN EXPIRED {abs(remaining):.0f}s ago")
    else:
        print(f"\n✓  Token valid for {remaining:.0f}s")
PYEOF
