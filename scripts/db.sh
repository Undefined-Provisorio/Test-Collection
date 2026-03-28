#!/usr/bin/env bash
# db.sh — Shorthand for running psql commands against cluster databases.
#
# Usage:
#   ./scripts/db.sh identity  "SELECT id, email FROM users;"
#   ./scripts/db.sh platform  "SELECT id, name, status FROM clubs;"
#   ./scripts/db.sh member    "SELECT id, user_id, club_id FROM member_profiles;"
#   ./scripts/db.sh identity  "\dt"      # list tables
#   ./scripts/db.sh identity  "\d users" # describe table
#
# Databases: identity_service | platform_service | member_service

set -euo pipefail

DB_ALIAS="${1:?Usage: $0 <identity|platform|member> \"<sql>\"}"
SQL="${2:?Usage: $0 <identity|platform|member> \"<sql>\"}"

case "$DB_ALIAS" in
  identity) DB="identity_service" ;;
  platform) DB="platform_service" ;;
  member)   DB="member_service"   ;;
  *)        DB="$DB_ALIAS"        ;;  # allow full DB name too
esac

kubectl exec -n postgres app-postgresql-0 -- \
  env PGPASSWORD=app-postgres-admin psql -U postgres -d "$DB" -c "$SQL"
