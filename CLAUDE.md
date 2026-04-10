# Test Collection — Developer Guide

Manual testing resources, scripts, and tribal knowledge for the Shooting Club Platform.

---

## What's in this folder

```
Test-Collection/
├── CLAUDE.md                                   ← this file
├── shooting-club-platform.postman_collection.json  ← 59-request Postman collection
└── scripts/
    ├── bootstrap.sh            ← first-time cluster setup (idempotent)
    ├── get_token.sh            ← login + print/export tokens
    ├── create_user.sh          ← invitation → token → accept flow (email required)
    ├── add_members_to_club.sh  ← direct user creation + manual activation (no email)
    ├── decode_token.sh         ← JWT decoder (no signature check)
    ├── smoke_test.sh           ← quick health check of all endpoints
    └── db.sh                   ← psql shorthand against cluster DBs
```

---

## Service URLs

| Service | External URL (ingress) | Internal (k8s) | Port |
|---|---|---|---|
| Identity Service | `https://identity.local` | `identity-service.shooting-club.svc.cluster.local` | 8081 |
| Platform Service | `https://platform.local` | `platform-service.shooting-club.svc.cluster.local` | 8082 |
| Member Service | `https://member.local` | `member-service.shooting-club.svc.cluster.local` | 8082 |
| Kong Admin API | — | `kong-kong-admin.kong.svc.cluster.local` | 8001 |
| PostgreSQL | — | `app-postgresql.postgres.svc.cluster.local` | 5432 |
| Redis | — | `redis-master.redis.svc.cluster.local` | 6379 |
| RabbitMQ | — | `rabbitmq.rabbitmq.svc.cluster.local` | 5672 |
| MinIO | — | `minio.shooting-club-minio.svc.cluster.local` | 9000 |

Swagger UI for each service: `https://<service>.local/swagger-ui/index.html#/`
OpenAPI spec: `https://<service>.local/v3/api-docs`

---

## Quick start

### 1. Bootstrap a fresh cluster (first time only)

```bash
cd repos/Test-Collection
chmod +x scripts/*.sh
./scripts/bootstrap.sh
```

This creates the admin club, admin user, extends permissions, and registers service credentials. **Idempotent** — safe to run on an already-bootstrapped cluster.

Default admin: `admin@shootingclub.pt` / `Admin1234!`

### 2. Get a token

```bash
./scripts/get_token.sh                        # admin, prints tokens
./scripts/get_token.sh --export | source /dev/stdin  # exports to shell
./scripts/get_token.sh email pass club --jwt  # also decode payload
```

### 3. Create a user (invitation flow — email required)

```bash
./scripts/create_user.sh user02@shootingclub.pt User02Pass! club_admin role_member
```

### 3b. Create users and add to club (direct flow — no email needed)

Uses `POST /api/v1/users` + manual activation. Good for walk-in members at the front desk.

```bash
./scripts/add_members_to_club.sh                          # defaults: club_admin, role_member
./scripts/add_members_to_club.sh --club my_club_id        # specific club
./scripts/add_members_to_club.sh --club my_club --role role_club_admin
```

Flow: create users (status=pending) → activate → invite (auto-resolved by email, no token exchange) → admin activates membership → verify login.

### 4. Smoke test everything

```bash
./scripts/smoke_test.sh
```

### 5. Query the DB

```bash
./scripts/db.sh identity "SELECT id, email, status FROM users;"
./scripts/db.sh platform "SELECT id, name, status FROM clubs;"
./scripts/db.sh member   "SELECT id, user_id, club_id FROM member_profiles;"
```

---

## Postman collection

**File:** `shooting-club-platform.postman_collection.json`
**Import into Postman:** File → Import → select the file.

### Collection variables (set before running)

| Variable | Default | Description |
|---|---|---|
| `identity_url` | `https://identity.local` | Identity Service base URL |
| `platform_url` | `https://platform.local` | Platform Service base URL |
| `member_url` | `https://member.local` | Member Service base URL |
| `club_id` | `club_admin` | Club used for most requests |
| `user_id` | `usr_admin` | Admin user ID |
| `access_token` | _(auto-set by Login)_ | Bearer token |
| `refresh_token` | _(auto-set by Login)_ | Refresh token |
| `service_token` | _(auto-set by Service Token)_ | Service-to-service token |
| `member_id` | _(auto-set by Create Member)_ | Member profile ID |
| `licence_id` | _(auto-set by Add Licence)_ | Licence ID |
| `document_id` | _(auto-set by Upload Document)_ | Document metadata ID |
| `invitation_id` | _(auto-set by Create Invitation)_ | Invitation ID |
| `role_id` | _(auto-set by Create Role)_ | Custom role ID |
| `key_id` | _(auto-set by Generate Key)_ | Encryption key ID |
| `new_club_id` | _(auto-set by Create Club)_ | New club ID |

**Recommended run order:** Login → then any request (all depend on `access_token`).

---

## Auth flows

### User login (RS256 JWT, 15-min TTL)

```bash
# Use a temp file — avoids shell escaping issues with ! in passwords (see Gotchas)
printf '{"email":"admin@shootingclub.pt","password":"Admin1234!","clubId":"club_admin"}' > /tmp/body.json
curl -sk -X POST https://identity.local/api/v1/auth/login \
  -H "Content-Type: application/json" -d @/tmp/body.json
```

Response:
```json
{ "data": { "accessToken": "eyJ...", "refreshToken": "...", "expiresIn": 900 } }
```

### Refresh token (3-day TTL, rotates on use)

```bash
# clubId is required — use same club or different one to switch context
printf '{"refreshToken":"<token>","clubId":"club_admin"}' > /tmp/body.json
curl -sk -X POST https://identity.local/api/v1/auth/refresh \
  -H "Content-Type: application/json" -d @/tmp/body.json
```

`clubId` is **required**. Pass a different club ID to switch club context in the new token.

### Service token (1-hour TTL, no refresh)

Service credentials must first be registered in the `service_credentials` table (done by `bootstrap.sh`).

```bash
printf '{"clientId":"svc_platform_service","clientSecret":"platform-svc-secret-change-me"}' > /tmp/body.json
curl -sk -X POST https://identity.local/api/v1/auth/service-token \
  -H "Content-Type: application/json" -d @/tmp/body.json
```

Service tokens have `"type": "service"` and `"service": "<name>"` claims instead of user claims.
They bypass permission checks on endpoints marked `Service token only`.

### Invitation → user creation flow

The platform has **no self-registration**. New users are always created via invitation:

1. Admin calls `POST /api/v1/invitations` with `{email, clubId, roleId}`
2. Identity Service generates a 32-byte random token, stores its SHA-256 hash, and "emails" the raw token
3. Since `email.provider=stub`, the token is only logged:
   ```bash
   kubectl logs -n shooting-club deployment/identity-service | grep "STUB EMAIL"
   # Output: [STUB EMAIL] Invite to user@x.pt for club 'club_admin' — token: <raw_token>
   ```
4. Accept with: `POST /api/v1/invitations/{id}/accept` `{token, email, password}`

**The raw token is never stored** (only the SHA-256 hash). If you lose it, delete the invitation and create a new one.

Automate the full flow: `./scripts/create_user.sh <email> <password> [club_id] [role_id]`

---

## JWT structure

### User token claims

```json
{
  "sub":         "usr_...",
  "club_id":     "club_admin",
  "role":        "role_global_admin",
  "permissions": ["club:read", "club:create", "member:read", ...],
  "jti":         "tok_...",
  "type":        "user",
  "iss":         "identity.shooting-club.internal",
  "aud":         "shooting-club-platform",
  "exp":         1234567890,
  "iat":         1234567890
}
```

### Service token claims

```json
{
  "sub":     "svc_platform_service",
  "service": "platform-service",
  "type":    "service",
  "iss":     "identity.shooting-club.internal",
  "aud":     "shooting-club-platform",
  "exp":     ..., "iat": ...
}
```

Decode any token: `./scripts/decode_token.sh <jwt>` or:
```bash
echo $TOKEN | cut -d. -f2 | base64 -d 2>/dev/null | python3 -m json.tool
```

---

## System roles and permissions

### Built-in roles (cannot be modified or deleted via API)

| Role ID | Name | Typical use |
|---|---|---|
| `role_global_admin` | global_admin | Platform operators — club lifecycle, billing, subscriptions |
| `role_club_admin` | club_admin | Club managers — members, firearms, range, competitions |
| `role_member` | member | Regular club members |

### role_global_admin permissions (after bootstrap)

The seed data ships with only 6 permissions on `role_global_admin`. `bootstrap.sh` adds the missing ones:

| Permission | Endpoint(s) |
|---|---|
| `club:create` | POST /api/v1/clubs |
| `club:read` | GET /api/v1/clubs, GET /api/v1/clubs/{id} |
| `club:write` | PATCH /api/v1/clubs/{id}, PATCH .../status, DELETE ... |
| `club:delete` | DELETE /api/v1/clubs/{id} |
| `club:suspend` | PATCH /api/v1/clubs/{id}/status (→ suspended) |
| `subscription:manage` | PUT /api/v1/clubs/{id}/subscription |
| `subscription:read` | GET /api/v1/clubs/{id}/subscription |
| `usage:read` | GET /api/v1/usage/clubs/{id} |
| `encryption:manage` | POST/GET /api/v1/clubs/{id}/encryption-keys |
| `routing:manage` | PUT /api/v1/routing/{id} |
| `member:read` | GET /api/v1/clubs/{id}/members, GET users |
| `member:write` | POST/PATCH/DELETE members, invitations |

Missing `club:read`, `club:write`, `encryption:manage`, `routing:manage`, `member:read`, `member:write` on a fresh cluster means most Platform and Member endpoints return **403** even with a valid admin token. Fix: run `bootstrap.sh`.

---

## Database access

### Pattern

```bash
# Full form
kubectl exec -n postgres app-postgresql-0 -- \
  env PGPASSWORD=app-postgres-admin psql -U postgres -d <db> -c "<sql>"

# Using db.sh shorthand
./scripts/db.sh identity "<sql>"
./scripts/db.sh platform "<sql>"
./scripts/db.sh member   "<sql>"
```

### Databases and owners

| Database | Owner / app user | Password |
|---|---|---|
| `identity_service` | `identity_service` | `identity-service-password` |
| `platform_service` | `platform_service` | `platform-service-password` |
| `member_service` | `member_service` | `member-service-password` |
| superuser | `postgres` | `app-postgres-admin` |

### Useful queries

```sql
-- Identity: current users and memberships
SELECT u.id, u.email, u.status, cm.club_id, cm.role_id, cm.status AS mem_status
FROM users u JOIN club_memberships cm ON cm.user_id = u.id;

-- Identity: permissions for a role
SELECT p.code FROM role_permissions rp
JOIN permissions p ON p.id = rp.permission_id
WHERE rp.role_id = 'role_global_admin' ORDER BY p.code;

-- Identity: all permissions available
SELECT id, code, description FROM permissions ORDER BY code;

-- Identity: pending invitations
SELECT id, email, club_id, role_id, status, expires_at FROM invitations WHERE status = 'pending';

-- Identity: active refresh tokens (Redis-backed, check if expired)
SELECT id, user_id, club_id, expires_at FROM refresh_tokens WHERE expires_at > now();

-- Platform: clubs and subscriptions
SELECT c.id, c.name, c.status, s.tier, s.rate_limit
FROM clubs c LEFT JOIN subscriptions s ON s.club_id = c.id
WHERE c.deleted_at IS NULL ORDER BY c.created_at;

-- Platform: active encryption keys
SELECT club_id, id, created_at FROM encryption_keys WHERE revoked_at IS NULL;

-- Member: profiles
SELECT id, user_id, club_id, first_name, last_name, membership_status
FROM member_profiles WHERE deleted_at IS NULL;
```

---

## Known gotchas and fixes

### 1. `!` in passwords breaks curl `--data-raw` / `-d` in zsh

**Symptom:** `INTERNAL_ERROR` from the service, `Unrecognized character escape '!'` in pod logs.

**Root cause:** zsh treats `!` in double-quoted strings as a history expansion trigger.
`--data-raw '...'` uses single quotes and *should* be fine, but some terminals/shells still expand it.

**Fix — always use one of these approaches:**
```bash
# Option A: write to a temp file first (most reliable)
printf '{"password":"Admin1234!"}' > /tmp/body.json
curl -sk -d @/tmp/body.json ...

# Option B: heredoc
curl -sk -d @- <<'EOF'
{"password":"Admin1234!"}
EOF

# Option C: Python to generate the JSON
python3 -c "import json,sys; print(json.dumps({'password':sys.argv[1]}))" "Admin1234!" > /tmp/body.json
curl -sk -d @/tmp/body.json ...
```

All `scripts/*.sh` use Option C (python3 json.dumps) internally.

### 2. role_global_admin missing permissions on a fresh cluster

**Symptom:** Admin login works, but most Platform/Member endpoints return 403.

**Root cause:** Seed data only includes billing/lifecycle permissions. `club:read`, `club:write`, `encryption:manage`, `routing:manage`, `member:read`, `member:write` are not in the seed.

**Fix:** `./scripts/bootstrap.sh` (idempotent, safe to re-run).

### 3. Invitation token is only available once

**Symptom:** Can't accept an invitation because you missed the token in the logs.

**Root cause:** Identity Service stores the SHA-256 hash of the token, never the raw token. The raw token is sent via email (or logged by the stub provider). If you miss it, it's gone.

**Fix:** Delete the invitation from the DB and create a new one:
```bash
./scripts/db.sh identity "DELETE FROM invitations WHERE email = 'user@example.com';"
# Then re-invite via API or create_user.sh
```

### 4. Password hash doesn't match — `AUTH_ERROR: Invalid credentials`

**Symptom:** Login fails even though the user exists.

**Root cause:** The Argon2id hash in the DB was generated with a different password, or corrupted during a copy-paste (e.g. `$` signs in the hash being interpreted by the shell).

**Fix:** Regenerate and update:
```bash
HASH=$(python3 -c "
from argon2 import PasswordHasher
import sys
ph = PasswordHasher(memory_cost=65536, time_cost=3, parallelism=1, hash_len=32, salt_len=16)
print(ph.hash(sys.argv[1]))
" "NewPassword1!")
./scripts/db.sh identity "UPDATE users SET password_hash = '$HASH' WHERE email = 'admin@shootingclub.pt';"
```

**Never use shell interpolation with `$` signs in the hash.** Use a Python script or write to a file first.

### 5. Swagger UI — which URL works

| URL | Result |
|---|---|
| `https://identity.local/swagger-ui` | 302 → `/swagger-ui/index.html` ✓ |
| `https://identity.local/swagger-ui/` | 302 → `/swagger-ui/index.html` ✓ (requires `forward-headers-strategy: NATIVE` in ConfigMap) |
| `https://identity.local/swagger-ui/index.html#/` | 200 direct ✓ |
| `https://identity.local/v3/api-docs` | 200 raw OpenAPI JSON ✓ |

`forward-headers-strategy: NATIVE` in the ConfigMap is required for the trailing-slash redirect to use `https://identity.local` instead of the internal Kubernetes service address.

### 6. Service startup probe failures after deploy

**Symptom:** Pod restarts; events show `Container <name> failed startup probe, will be restarted`.

**Root cause:** JVM + Spring Boot startup takes ~55s. The startup probe window must exceed this.

**Current config** (safe): `initialDelaySeconds: 30, periodSeconds: 10, failureThreshold: 15` → max window = 180s.

**Check startup time:** `kubectl logs -n shooting-club deployment/<service> | grep "Started.*in"`

If OTel agent is enabled (`OTEL_JAVAAGENT_ENABLED=true`), startup adds ~15s. Adjust `failureThreshold` accordingly.

### 7. Spring Security returns 403 (not 401) for unauthenticated requests

This is intentional. No `AuthenticationEntryPoint` is configured. `401` is only returned by the login/refresh/service-token endpoints for bad credentials. For missing/invalid Bearer tokens, all services return `403`.

### 8. Service token endpoints require registered credentials

`POST /api/v1/auth/service-token` requires `client_id` + `client_secret` to exist in the `service_credentials` table in `identity_service`. `bootstrap.sh` registers credentials for `svc_platform_service` and `svc_member_service`.

To register a new service:
```bash
# 1. Generate a hash
HASH=$(python3 -c "
from argon2 import PasswordHasher
ph = PasswordHasher(memory_cost=65536, time_cost=3, parallelism=1, hash_len=32, salt_len=16)
print(ph.hash('my-service-secret'))
")
# 2. Insert
./scripts/db.sh identity "
INSERT INTO service_credentials (id, client_id, client_secret_hash, service_name, enabled)
VALUES ('svc_cred_myservice', 'svc_my_service', '$HASH', 'my-service', true);
"
```

---

## Rebuilding and redeploying a service

```bash
# 1. Build the image and push to k3d registry
cd repos/<ServiceName>
docker build -t k3d-dev-registry:5000/<service-name>:v1.1 .
docker push k3d-dev-registry:5000/<service-name>:v1.1

# 2. Rollout restart (picks up new image + any ConfigMap changes)
kubectl rollout restart -n shooting-club deployment/<service-name>

# 3. Watch rollout
kubectl rollout status -n shooting-club deployment/<service-name>

# 4. Check logs
kubectl logs -n shooting-club deployment/<service-name> --follow
```

**ConfigMap-only changes** (no code change) — just rollout restart, no rebuild needed.

---

## Useful kubectl commands

```bash
# Pod status
kubectl get pods -n shooting-club
kubectl get pods -n postgres
kubectl get pods -n kong
kubectl get pods -n redis
kubectl get pods -n rabbitmq

# Logs
kubectl logs -n shooting-club deployment/identity-service --tail=100
kubectl logs -n shooting-club deployment/identity-service --follow
kubectl logs -n shooting-club deployment/identity-service --previous  # crashed container

# Events (useful for probe failures)
kubectl get events -n shooting-club --sort-by='.lastTimestamp' | tail -20

# ConfigMaps
kubectl get configmap -n shooting-club identity-service-config -o yaml
kubectl edit configmap -n shooting-club identity-service-config  # then rollout restart

# Secrets (base64-decoded)
kubectl get secret -n shooting-club identity-service-secrets -o json \
  | python3 -c "import sys,json,base64; [print(k,':',base64.b64decode(v).decode()) for k,v in json.load(sys.stdin)['data'].items()]"

# Port-forward for direct service access (bypasses Kong/ingress)
kubectl port-forward -n shooting-club svc/identity-service 8081:8081
kubectl port-forward -n postgres svc/app-postgresql 5432:5432
kubectl port-forward -n redis svc/redis-master 6379:6379
```

---

## Permission model reference

Services check `principal.hasPermission("perm:name")` on every protected endpoint.
Permissions are embedded in the JWT — there is **no runtime permission lookup**.
This means permission changes take effect only on the **next login** (new token).

### Platform Service permission requirements

| Endpoint | Required |
|---|---|
| POST /api/v1/clubs | `club:create` |
| GET /api/v1/clubs, GET /api/v1/clubs/{id} | `club:read` OR service token |
| PATCH /api/v1/clubs/{id}, DELETE | `club:write` |
| GET/PUT /subscription | `subscription:read`/`subscription:manage` |
| GET /usage | `usage:read` |
| POST/GET /encryption-keys | `encryption:manage` |
| GET /encryption-keys/active | service token OR `encryption:manage` |
| PUT /routing/{id} | `routing:manage` |
| GET /routing, GET /routing/{id} | service token only |
| POST /usage | service token only |

### Member Service permission requirements

| Endpoint | Required |
|---|---|
| POST /clubs/{id}/members | `member:write` |
| GET /clubs/{id}/members | `member:read` |
| GET /clubs/{id}/members/{id} | `member:read` OR self |
| PUT /clubs/{id}/members/{id} | `member:write` OR self |
| PATCH .../status | `member:write` |
| POST/PUT/DELETE licences | `member:write` OR self |
| GET licences | `member:read` OR self |
| POST/DELETE/GET/verify documents | `member:write`/`member:read` OR self |
| GET /internal/users/{id}/members | service token only |

"Self" = `principal.userId()` matches the member's `userId` field.

---

## Argon2id parameters

All password hashing (user passwords and service credential secrets) uses the same parameters:

| Parameter | Value |
|---|---|
| Memory cost | 65536 KB (64 MB) |
| Iterations | 3 |
| Parallelism | 1 |
| Hash length | 32 bytes |
| Salt length | 16 bytes |
| Algorithm | Argon2id |

Python script to generate a hash (install `argon2-cffi` in a venv):
```bash
python3 -m venv /tmp/argon_venv && /tmp/argon_venv/bin/pip install argon2-cffi -q
/tmp/argon_venv/bin/python3 -c "
from argon2 import PasswordHasher
ph = PasswordHasher(memory_cost=65536, time_cost=3, parallelism=1, hash_len=32, salt_len=16)
print(ph.hash('YourPasswordHere'))
"
```
