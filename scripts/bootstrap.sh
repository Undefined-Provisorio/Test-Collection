#!/usr/bin/env bash
# bootstrap.sh — Idempotent first-time setup for a fresh k3d cluster.
#
# What this does:
#   1. Creates the global admin club in Platform Service DB
#   2. Creates the global admin user + membership in Identity Service DB
#   3. Extends role_global_admin with all missing permissions
#   4. Registers service credentials for inter-service auth (platform, member)
#
# Usage:
#   ./scripts/bootstrap.sh
#   ./scripts/bootstrap.sh --password MySecret99   # override default password
#
# Prerequisites: kubectl configured, cluster running, postgres pod up.
# Idempotent: safe to run multiple times (uses ON CONFLICT DO NOTHING).

set -euo pipefail

ADMIN_EMAIL="admin@shootingclub.pt"
ADMIN_PASSWORD="Admin1234!"
VENV_DIR="/tmp/argon2-bootstrap-venv"

# --- Parse args ---
while [[ $# -gt 0 ]]; do
  case "$1" in
    --password) ADMIN_PASSWORD="$2"; shift 2 ;;
    *) echo "Unknown arg: $1"; exit 1 ;;
  esac
done

# --- Helpers ---
pg() {
  local db="$1"; shift
  kubectl exec -n postgres app-postgresql-0 -- \
    env PGPASSWORD=app-postgres-admin psql -U postgres -d "$db" -c "$@"
}

log() { echo "==> $*"; }

# --- 1. Generate password hash ---
log "Setting up Python venv for Argon2id..."
if [[ ! -d "$VENV_DIR" ]]; then
  python3 -m venv "$VENV_DIR"
fi
"$VENV_DIR/bin/pip" install argon2-cffi -q

HASH=$("$VENV_DIR/bin/python3" -c "
from argon2 import PasswordHasher
ph = PasswordHasher(memory_cost=65536, time_cost=3, parallelism=1, hash_len=32, salt_len=16)
import sys
print(ph.hash(sys.argv[1]))
" "$ADMIN_PASSWORD")

log "Password hash generated."

# --- 2. Platform DB: create admin club ---
log "Creating admin club in platform_service..."
pg platform_service "
INSERT INTO clubs (id, name, slug, status, contact_email, country_code)
VALUES ('club_admin', 'Administração', 'admin', 'active', '$ADMIN_EMAIL', 'PT')
ON CONFLICT (id) DO NOTHING;
"

# --- 3. Identity DB: create admin user + membership ---
log "Creating admin user in identity_service..."
pg identity_service "
INSERT INTO users (id, email, password_hash, status, force_password_change)
VALUES ('usr_admin', '$ADMIN_EMAIL', '$HASH', 'active', false)
ON CONFLICT (id) DO UPDATE SET password_hash = EXCLUDED.password_hash;

INSERT INTO club_memberships (id, user_id, club_id, role_id, status)
VALUES ('mem_admin', 'usr_admin', 'club_admin', 'role_global_admin', 'active')
ON CONFLICT (id) DO NOTHING;
"

# --- 4. Identity DB: extend role_global_admin permissions ---
# The seed data only includes billing/lifecycle perms. These are missing:
# club:read, club:write  — needed by Platform Service GET/PATCH/DELETE endpoints
# encryption:manage      — needed by Platform Service encryption-keys endpoints
# routing:manage         — needed by Platform Service routing endpoints
# member:read/write      — needed by Member Service endpoints
log "Extending role_global_admin permissions..."
pg identity_service "
INSERT INTO permissions (id, code, description) VALUES
  ('perm_club_read',         'club:read',         'Read club details'),
  ('perm_club_write',        'club:write',         'Update club details and status'),
  ('perm_encryption_manage', 'encryption:manage',  'Manage club encryption keys'),
  ('perm_routing_manage',    'routing:manage',     'Manage data source routing')
ON CONFLICT (code) DO NOTHING;

INSERT INTO role_permissions (role_id, permission_id) VALUES
  ('role_global_admin', 'perm_club_read'),
  ('role_global_admin', 'perm_club_write'),
  ('role_global_admin', 'perm_encryption_manage'),
  ('role_global_admin', 'perm_routing_manage'),
  ('role_global_admin', 'perm_member_read'),
  ('role_global_admin', 'perm_member_write')
ON CONFLICT DO NOTHING;
"

# --- 5. Identity DB: register service credentials ---
# Services that call other services need a client_id + client_secret registered here.
# The secret is Argon2id-hashed (same parameters as user passwords).
# After registering, add SERVICE_CLIENT_ID + SERVICE_CLIENT_SECRET to the caller's k8s Secret.
log "Registering service credentials..."

register_service() {
  local svc_id="$1" client_id="$2" client_secret="$3" service_name="$4"
  local secret_hash
  secret_hash=$("$VENV_DIR/bin/python3" -c "
from argon2 import PasswordHasher
ph = PasswordHasher(memory_cost=65536, time_cost=3, parallelism=1, hash_len=32, salt_len=16)
import sys; print(ph.hash(sys.argv[1]))
" "$client_secret")

  pg identity_service "
INSERT INTO service_credentials (id, client_id, client_secret_hash, service_name, enabled)
VALUES ('$svc_id', '$client_id', '$secret_hash', '$service_name', true)
ON CONFLICT (client_id) DO NOTHING;
"
}

# Platform Service → calls identity (validates tokens only, no outbound service-token calls currently)
# Member Service → calls identity (validates tokens only)
# Add entries for any service that needs to call POST /api/v1/auth/service-token:
register_service "svc_cred_platform" "svc_platform_service" "platform-svc-secret-change-me" "platform-service"
register_service "svc_cred_member"   "svc_member_service"   "member-svc-secret-change-me"   "member-service"

log ""
log "Bootstrap complete!"
log ""
log "Admin credentials:"
log "  Email:    $ADMIN_EMAIL"
log "  Password: $ADMIN_PASSWORD"
log "  Club ID:  club_admin"
log ""
log "Service credentials (update k8s Secrets with these):"
log "  platform-service: client_id=svc_platform_service  secret=platform-svc-secret-change-me"
log "  member-service:   client_id=svc_member_service    secret=member-svc-secret-change-me"
log ""
log "Test login:"
log "  ./scripts/get_token.sh"
