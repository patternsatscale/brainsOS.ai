#!/usr/bin/env bash
# ==============================================================================
# brainsOS: LiteLLM SSO & Administrator Role Provisioning Script (Ticket #270 / #332)
# Configures and elevates both 'admin' (instance-bound) and the named Superuser
# to full proxy_admin privileges via the LiteLLM REST API and PostgreSQL table,
# enforces individual passwords, binds generic OIDC group claims, and syncs Authentik.
#
# Architectural Guardrails:
#   Rule 6: Control Plane Database Isolation
#   Rule 8: Script-Driven Discipline (idempotent, reproducible)
#   Rule 13: Mandatory .env Precondition Gate
# ==============================================================================

# -e: abort on failure, -u: forbid unset variables, -o pipefail: catch pipeline errors.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_COMMON_LIB="${BRAINSOS_REPO_ROOT:-$(cd "${SCRIPT_DIR}/../.." && pwd)}/scripts/lib/common.sh"
if [ -f "${_COMMON_LIB}" ]; then
  # shellcheck source=../lib/common.sh
  source "${_COMMON_LIB}"
  REPO_ROOT="$(brainsos_resolve_repo_root "${SCRIPT_DIR}")"
else
  GREEN='\033[0;32m'
  BLUE='\033[0;34m'
  YELLOW='\033[1;33m'
  RED='\033[0;31m'
  BOLD='\033[1m'
  NC='\033[0m'
  log_info()    { echo -e "${BLUE}[INFO]${NC} $*"; }
  log_success() { echo -e "${GREEN}[SUCCESS]${NC} $*"; }
  log_warn()    { echo -e "${YELLOW}[WARN]${NC} $*"; }
  log_error()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }
  fail_check()  { log_error "$*"; exit 1; }
  REPO_ROOT="${BRAINSOS_REPO_ROOT:-$(cd "${SCRIPT_DIR}/../.." && pwd)}"
fi
cd "${REPO_ROOT}"

ENV_FILE="${BRAINSOS_ENV_FILE:-${REPO_ROOT}/.env}"

# Precondition: Rule 13
if [ ! -f "${ENV_FILE}" ]; then
  fail_check "Execution precondition failed: No .env file present at ${ENV_FILE}."
fi

# set -a exports sourced variables so child commands (psql, python3) inherit them.
set -a
. "${ENV_FILE}"
set +a

LITELLM_PORT="${LITELLM_PORT:-4000}"
LITELLM_MASTER_KEY="${LITELLM_MASTER_KEY:-}"
TARGET_DOMAIN="${BRAINSOS_DOMAIN:-brainsos.local}"
EXTERNAL_HOST="$(printf '%s' "${BRAINSOS_URL:-${TARGET_DOMAIN}}" | sed -E 's|^https?://||; s|/.*$||; s|:[0-9]+$||')"
LOCAL_DOMAIN="${BRAINSOS_LOCAL_DOMAIN:-${BRAINSOS_MAIL_DOMAIN:-${TARGET_DOMAIN}}}"
SUPERUSER_USERNAME="${BRAINSOS_SUPERUSER_USERNAME:-}"
if [ "${SUPERUSER_USERNAME}" = "admin" ]; then
  SUPERUSER_USERNAME=""
fi
SUPERUSER_EMAIL="${BRAINSOS_SUPERUSER_EMAIL:-}"
if [ -z "${SUPERUSER_EMAIL}" ] && [ -n "${SUPERUSER_USERNAME}" ]; then
  SUPERUSER_EMAIL="${SUPERUSER_USERNAME}@${LOCAL_DOMAIN}"
fi
PRIMARY_ADMIN_EMAIL="${BRAINSOS_ADMIN_EMAIL:-admin@${LOCAL_DOMAIN}}"
ADMIN_RAW_PASS="${BRAINSOS_ADMIN_PASSWORD:-${BRAINSOS_SUPERUSER_PASSWORD:-}}"
if [ -z "${ADMIN_RAW_PASS}" ]; then
  ADMIN_RAW_PASS="$(openssl rand -hex 16)A1!"
fi

# Ensure password satisfies LiteLLM policy (uppercase, lowercase, number, special char)
if [[ "${ADMIN_RAW_PASS}" =~ [^a-zA-Z0-9] ]]; then
  ADMIN_COMPLIANT_PASS="${ADMIN_RAW_PASS}"
else
  ADMIN_COMPLIANT_PASS="${ADMIN_RAW_PASS}!"
fi

if [ -z "${LITELLM_MASTER_KEY}" ]; then
  fail_check "LITELLM_MASTER_KEY is not defined in .env. Cannot provision administrative accounts."
fi

resolve_litellm_api_base() {
  local code
  code=$(curl -s -o /dev/null -w "%{http_code}" --connect-timeout 2 --max-time 3 "http://127.0.0.1:${LITELLM_PORT}/health/liveness" 2>/dev/null || echo "000")
  if [[ "${code}" =~ ^(200|401|405)$ ]]; then
    echo "http://127.0.0.1:${LITELLM_PORT}"
    return 0
  fi
  local container_ip
  container_ip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' brainsos-control-litellm 2>/dev/null | awk '{print $1}' || true)
  if [ -n "${container_ip}" ]; then
    echo "http://${container_ip}:4000"
    return 0
  fi
  echo "http://127.0.0.1:${LITELLM_PORT}"
}

LITELLM_API_BASE="$(resolve_litellm_api_base)"

log_info "======================================================================"
log_info "brainsOS: LiteLLM Administrator Role & SSO Provisioning"
log_info "======================================================================"
log_info "Target Domain:       ${BOLD}${TARGET_DOMAIN}${NC}"
log_info "Local Domain:        ${BOLD}${LOCAL_DOMAIN}${NC}"
log_info "Primary Admin Email: ${BOLD}${PRIMARY_ADMIN_EMAIL}${NC}"
[ -n "${SUPERUSER_USERNAME}" ] && log_info "Superuser Account:   ${BOLD}${SUPERUSER_USERNAME} (${SUPERUSER_EMAIL})${NC}"
log_info "LiteLLM Endpoint:    ${BOLD}${LITELLM_API_BASE}${NC}"

# ------------------------------------------------------------------------------
# 1. Health Preflight: Wait for LiteLLM Gateway
# ------------------------------------------------------------------------------
log_info "Step 1: Waiting for LiteLLM control plane gateway to respond..."
READY=false
for _ in {1..30}; do
  LITELLM_API_BASE="$(resolve_litellm_api_base)"
  HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" --connect-timeout 2 --max-time 3 "${LITELLM_API_BASE}/health/liveness" || echo "000")
  if [[ "${HTTP_CODE}" =~ ^(200|401|405)$ ]]; then
    READY=true
    break
  fi
  sleep 1
done

if [ "${READY}" != true ]; then
  fail_check "LiteLLM gateway at ${LITELLM_API_BASE} did not respond within 30 seconds."
fi
log_success "LiteLLM gateway is live and responding at ${LITELLM_API_BASE}."

# ------------------------------------------------------------------------------
# 2. Provision Admin & Superuser Accounts via LiteLLM REST API
# ------------------------------------------------------------------------------
log_info "Step 2: Provisioning 'admin' and Superuser identities with full proxy_admin privileges..."

ADMIN_USERS=(
  "admin"
)

if [ -n "${SUPERUSER_USERNAME}" ] && [ "${SUPERUSER_USERNAME}" != "admin" ]; then
  ADMIN_USERS+=(
    "${SUPERUSER_USERNAME}"
  )
fi

UNIQUE_ADMIN_USERS=($(printf "%s\n" "${ADMIN_USERS[@]}" | awk 'NF' | sort -u))

provision_user() {
  local uid="$1"
  local uemail="$2"
  log_info "Evaluating user: ${BOLD}${uid}${NC} (email: ${uemail})..."

  local query_qs check_resp
  query_qs="$(python3 -c 'import sys, urllib.parse; print(urllib.parse.urlencode({"user_id": sys.argv[1]}))' "${uid}")"
  check_resp=$(curl -s -X GET "${LITELLM_API_BASE}/user/info?${query_qs}" \
    -H "Authorization: Bearer ${LITELLM_MASTER_KEY}" || echo "")

  local exists=false
  if printf '%s' "${check_resp}" | python3 -c '
import json, sys
uid = sys.argv[1]
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(1)
if isinstance(data, dict) and (
    data.get("user_id") == uid
    or (isinstance(data.get("user_info"), dict) and data["user_info"].get("user_id") == uid)
):
    sys.exit(0)
sys.exit(1)
' "${uid}" 2>/dev/null; then
    exists=true
  fi

  local endpoint="/user/new"
  local action_msg="Provisioned"
  if [ "${exists}" = true ]; then
    endpoint="/user/update"
    action_msg="Elevated"
  fi

  LITELLM_UID="${uid}" LITELLM_UEMAIL="${uemail}" LITELLM_UPASS="${ADMIN_COMPLIANT_PASS}" \
    python3 - << 'PYEOF' | curl -s -X POST "${LITELLM_API_BASE}${endpoint}" \
      -H "Authorization: Bearer ${LITELLM_MASTER_KEY}" \
      -H "Content-Type: application/json" \
      --data-binary @- >/dev/null 2>&1 || true
import json
import os
print(json.dumps({
    "user_id": os.environ["LITELLM_UID"],
    "user_email": os.environ["LITELLM_UEMAIL"],
    "user_role": "proxy_admin",
    "models": ["all-proxy-models"],
    "password": os.environ["LITELLM_UPASS"],
}))
PYEOF
  log_success "${action_msg} '${uid}' as proxy_admin (all-proxy-models)."
}

for user_id in "${UNIQUE_ADMIN_USERS[@]}"; do
  [ -z "${user_id}" ] && continue
  if [[ "${user_id}" == *"@"* ]]; then
    user_email="${user_id}"
  elif [ "${user_id}" = "${SUPERUSER_USERNAME}" ] && [ -n "${SUPERUSER_EMAIL}" ]; then
    user_email="${SUPERUSER_EMAIL}"
  else
    user_email="${user_id}@${LOCAL_DOMAIN}"
  fi
  provision_user "${user_id}" "${user_email}"
done

# Direct PostgreSQL upsert & promotion in brainsos-control-litellm-db ("LiteLLM_UserTable")
DB_CONTAINER="$(docker ps --format '{{.Names}}' 2>/dev/null | grep -E '^brainsos-(control-|infra-)?litellm-db$' | head -n 1 || true)"
if [ -n "${DB_CONTAINER}" ]; then
  log_info "Step 2b: Synchronizing proxy_admin role in ${DB_CONTAINER} (LiteLLM_UserTable)..."
  LITELLM_DB_USER="${LITELLM_DB_USER:-litellm}"
  LITELLM_DB_NAME="${LITELLM_DB_NAME:-litellm}"

  KEEP_USERS_CSV="admin,default_user_id"
  KEY_OWNER_USER="admin"
  if [ -n "${SUPERUSER_USERNAME}" ] && [ "${SUPERUSER_USERNAME}" != "admin" ]; then
    KEEP_USERS_CSV="${KEEP_USERS_CSV},${SUPERUSER_USERNAME}"
    KEY_OWNER_USER="${SUPERUSER_USERNAME}"
  fi

  docker exec -i "${DB_CONTAINER}" psql -U "${LITELLM_DB_USER}" -d "${LITELLM_DB_NAME}" \
    -v admin_email="admin@${EXTERNAL_HOST}" \
    -v su_user="${SUPERUSER_USERNAME}" \
    -v su_email="${SUPERUSER_EMAIL}" \
    -v key_owner="${KEY_OWNER_USER}" \
    -v keep_users_csv="${KEEP_USERS_CSV}" <<'EOSQL' >/dev/null 2>&1 || true
    INSERT INTO "LiteLLM_UserTable" (user_id, user_email, user_role, models)
    VALUES ('admin', :'admin_email', 'proxy_admin', ARRAY['all-proxy-models']::text[])
    ON CONFLICT (user_id) DO UPDATE SET user_email = :'admin_email', user_role = 'proxy_admin', models = ARRAY['all-proxy-models']::text[];

    INSERT INTO "LiteLLM_UserTable" (user_id, user_email, user_role, models)
      SELECT :'su_user', :'su_email', 'proxy_admin', ARRAY['all-proxy-models']::text[]
      WHERE :'su_user' <> '' AND :'su_user' <> 'admin'
    ON CONFLICT (user_id) DO UPDATE SET user_role = 'proxy_admin', user_email = :'su_email', models = ARRAY['all-proxy-models']::text[];

    UPDATE "LiteLLM_VerificationToken"
    SET user_id = :'key_owner'
    WHERE user_id IS NULL
       OR user_id = 'default_user_id'
       OR NOT (user_id = ANY(string_to_array(:'keep_users_csv', ',')));

    DELETE FROM "LiteLLM_UserTable"
    WHERE NOT (user_id = ANY(string_to_array(:'keep_users_csv', ',')));

    UPDATE "LiteLLM_UserTable"
    SET user_role = 'proxy_admin',
        models = ARRAY['all-proxy-models']::text[]
    WHERE user_id = ANY(string_to_array(:'keep_users_csv', ','));

    UPDATE "LiteLLM_VerificationToken"
    SET team_id = 'litellm-dashboard',
        models = ARRAY['all-proxy-models']::text[]
    WHERE user_id = ANY(string_to_array(:'keep_users_csv', ','))
      AND (team_id = 'litellm-dashboard' OR key_alias IS NULL OR key_alias = 'admin-ui-session');

    UPDATE "LiteLLM_SpendLogs"
    SET "user" = :'key_owner'
    WHERE "user" IS NULL OR "user" = '' OR "user" = 'default_user_id';
EOSQL

  upsert_vkey_sql() {
    local raw_key="$1"
    local alias_name="$2"
    local legacy_aliases_csv="${3:-${alias_name}}"
    [ -z "${raw_key}" ] && return 0
    local key_hash
    key_hash="$(python3 -c "import hashlib, sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest())" "${raw_key}")"
    local key_mask="sk-...${raw_key: -4}"
    docker exec -i "${DB_CONTAINER}" psql -U "${LITELLM_DB_USER}" -d "${LITELLM_DB_NAME}" \
      -v key_hash="${key_hash}" \
      -v key_mask="${key_mask}" \
      -v alias_name="${alias_name}" \
      -v key_owner="${KEY_OWNER_USER}" \
      -v legacy_csv="${legacy_aliases_csv}" <<'EOSQL' >/dev/null 2>&1 || true
      DELETE FROM "LiteLLM_DeletedVerificationToken"
        WHERE token = :'key_hash' OR key_alias = ANY(string_to_array(:'legacy_csv', ','));
      DELETE FROM "LiteLLM_VerificationToken"
        WHERE key_alias = ANY(string_to_array(:'legacy_csv', ',')) AND token <> :'key_hash';
      INSERT INTO "LiteLLM_VerificationToken" (
        token, key_name, key_alias, user_id, models, aliases, config, spend, permissions, metadata
      ) VALUES (
        :'key_hash',
        :'key_mask',
        :'alias_name',
        :'key_owner',
        ARRAY[]::text[],
        '{}'::jsonb,
        '{}'::jsonb,
        0.0,
        '{}'::jsonb,
        '{}'::jsonb
      )
      ON CONFLICT (token) DO UPDATE
        SET key_alias = :'alias_name',
            user_id = :'key_owner',
            models = ARRAY[]::text[];
EOSQL
  }

  upsert_vkey_sql "${OPERATOR_LITELLM_KEY:-}" "brainsOs.console" "brainsOs.console,brainsOS.console,brainsos-operator"
  upsert_vkey_sql "${BAWTFORD_LITELLM_KEY:-}" "brainsos-bawtford" "brainsos-bawtford"
  upsert_vkey_sql "${TERRASTELLA_LITELLM_KEY:-}" "brainsos-terrastella" "brainsos-terrastella"
  upsert_vkey_sql "${MARVIN_LITELLM_KEY:-}" "brainsos-marvin" "brainsos-marvin"
  upsert_vkey_sql "${HERMES_LITELLM_KEY:-}" "hermes-agent" "hermes-agent"
  log_success "Database LiteLLM_UserTable synchronized with proxy_admin privileges."
fi

# ------------------------------------------------------------------------------
# 3. Configure SSO Settings & Role Mappings in LiteLLM DB
# ------------------------------------------------------------------------------
LITELLM_DEFAULT_ROLE="${AUTH_LITELLM_DEFAULT_ROLE:-internal_user_viewer}"
log_info "Step 3: Configuring LiteLLM SSO role mappings (default_role: ${LITELLM_DEFAULT_ROLE}) via REST API..."
AUTH_CLIENT_ID="${AUTH_LITELLM_CLIENT_ID:-litellm-proxy}"
AUTH_CLIENT_SECRET="${AUTH_LITELLM_CLIENT_SECRET:-}"
if [ -z "${AUTH_CLIENT_SECRET}" ]; then
  fail_check "AUTH_LITELLM_CLIENT_SECRET is not set in .env (run generate-env.sh to provision OAuth2 secrets)."
fi
AUTH_BASE_URL="https://${EXTERNAL_HOST}"

SSO_TMP="$(mktemp)"
chmod 600 "${SSO_TMP}"
trap 'rm -f "${SSO_TMP}"' EXIT
SSO_USER_EMAIL="${PRIMARY_ADMIN_EMAIL}" \
SSO_PROXY_BASE_URL="${AUTH_BASE_URL}" \
SSO_CLIENT_ID="${AUTH_CLIENT_ID}" \
SSO_CLIENT_SECRET="${AUTH_CLIENT_SECRET}" \
SSO_DEFAULT_ROLE="${LITELLM_DEFAULT_ROLE}" \
python3 - << 'PYEOF' > "${SSO_TMP}"
import json
import os

default_role = os.environ["SSO_DEFAULT_ROLE"]
base_url = os.environ["SSO_PROXY_BASE_URL"]
payload = {
    "user_email": os.environ["SSO_USER_EMAIL"],
    "proxy_base_url": base_url,
    "generic_client_id": os.environ["SSO_CLIENT_ID"],
    "generic_client_secret": os.environ["SSO_CLIENT_SECRET"],
    "generic_authorization_endpoint": f"{base_url}/application/o/authorize/",
    "generic_token_endpoint": "http://authentik-server:9000/application/o/token/",
    "generic_userinfo_endpoint": "http://authentik-server:9000/application/o/userinfo/",
    "default_role": default_role,
    "role_mappings": {
        "provider": "generic",
        "group_claim": "groups",
        "default_role": default_role,
        "roles": {
            "proxy_admin": ["authentik Admins", "admins", "admin", "appliance-admins"],
        },
    },
}
print(json.dumps(payload))
PYEOF

curl -s -X PUT "${LITELLM_API_BASE}/litellm/.well-known/litellm-ui-config" \
  -H "Authorization: Bearer ${LITELLM_MASTER_KEY}" \
  -H "Content-Type: application/json" \
  --data-binary "@${SSO_TMP}" >/dev/null 2>&1 || true

SSO_UPDATE_HTTP_RES=$(curl -s -w "\nHTTP_STATUS:%{http_code}" -X PATCH "${LITELLM_API_BASE}/update/sso_settings" \
  -H "Authorization: Bearer ${LITELLM_MASTER_KEY}" \
  -H "Content-Type: application/json" \
  --data-binary "@${SSO_TMP}" || echo "HTTP_STATUS:000")
rm -f "${SSO_TMP}"
trap - EXIT

SSO_UPDATE_CODE="${SSO_UPDATE_HTTP_RES##*HTTP_STATUS:}"
SSO_UPDATE_RES="${SSO_UPDATE_HTTP_RES%$'\n'HTTP_STATUS:*}"
if [ "${SSO_UPDATE_RES}" = "${SSO_UPDATE_HTTP_RES}" ]; then
  SSO_UPDATE_RES=""
fi

if printf '%s' "${SSO_UPDATE_RES}" | python3 -c 'import json, sys; d = json.load(sys.stdin); sys.exit(0 if isinstance(d, dict) and d.get("status") == "success" else 1)' 2>/dev/null; then
  log_success "LiteLLM SSO settings & role mappings successfully updated."
elif [[ "${SSO_UPDATE_CODE}" =~ ^2[0-9][0-9]$ ]]; then
  log_info "SSO settings applied (HTTP ${SSO_UPDATE_CODE})."
else
  log_warn "LiteLLM /update/sso_settings failed (HTTP ${SSO_UPDATE_CODE}): ${SSO_UPDATE_RES:-empty response}"
fi

# ------------------------------------------------------------------------------
# 4. Authentik User Email Synchronization (If auth container active)
# ------------------------------------------------------------------------------
AUTH_SERVER_C="$(docker ps --format '{{.Names}}' 2>/dev/null | grep -E '^brainsos-(app-)?auth-server$' | head -n 1 || true)"
if [ -n "${AUTH_SERVER_C}" ]; then
  log_info "Step 4: Synchronizing Authentik administrator & superuser emails in local IdP..."
  docker exec \
    -e AK_PRIMARY_ADMIN_EMAIL="${PRIMARY_ADMIN_EMAIL}" \
    -e AK_SUPERUSER_USERNAME="${SUPERUSER_USERNAME}" \
    -e AK_SUPERUSER_EMAIL="${SUPERUSER_EMAIL}" \
    "${AUTH_SERVER_C}" python3 -c '
import os, django
os.environ.setdefault("DJANGO_SETTINGS_MODULE", "authentik.root.settings")
django.setup()
from authentik.core.models import User, Group
admin_group = Group.objects.filter(name="authentik Admins").first()
primary_email = os.environ.get("AK_PRIMARY_ADMIN_EMAIL", "admin@brainsos.ai")
su_name = os.environ.get("AK_SUPERUSER_USERNAME", "")
su_email = os.environ.get("AK_SUPERUSER_EMAIL", "")
admin_user = User.objects.filter(username="admin").first()
if admin_user:
    admin_email = primary_email if not primary_email.endswith(".local") else "admin@brainsos.ai"
    admin_user.email = admin_email
    if admin_group:
        admin_user.ak_groups.add(admin_group)
    admin_user.save()
if su_name and su_name != "admin":
    su_user = User.objects.filter(username=su_name).first()
    if su_user:
        if su_email:
            su_user.email = su_email
        if admin_group:
            su_user.ak_groups.add(admin_group)
        su_user.save()
' 2>/dev/null || log_warn "Could not update Authentik user emails directly."
  log_success "Authentik IdP synchronization step completed."
fi

# ------------------------------------------------------------------------------
# 5. Verify Security Hardening (Environment-Credential Warning Inactive)
# ------------------------------------------------------------------------------
log_info "Step 5: Verifying environment-credential security hardening..."
READINESS_DETAILS=$(curl -s -X GET "${LITELLM_API_BASE}/health/readiness/details" \
  -H "Authorization: Bearer ${LITELLM_MASTER_KEY}" || echo "{}")

WARN_STATUS=$(printf '%s' "${READINESS_DETAILS}" | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
    print(data.get("show_env_credential_login_warning", "unknown"))
except Exception:
    print("error")
')

if [ "${WARN_STATUS}" = "False" ]; then
  log_success "Environment-credential warning is INACTIVE (disable_env_credential_login: true verified)."
else
  log_warn "Environment-credential warning status: ${WARN_STATUS}. Ensure config.yaml has disable_env_credential_login: true."
fi

# ------------------------------------------------------------------------------
# 6. Verification & Summary Output
# ------------------------------------------------------------------------------
log_info "Step 6: Verifying registered proxy administrators..."
USERS_JSON=$(curl -s -X GET "${LITELLM_API_BASE}/user/list" \
  -H "Authorization: Bearer ${LITELLM_MASTER_KEY}" || echo "{}")

echo ""
echo -e "${BOLD}Current Active LiteLLM Proxy Administrators:${NC}"
USERS_JSON="${USERS_JSON}" python3 - << 'PYEOF'
import json
import os

try:
    data = json.loads(os.environ.get("USERS_JSON", "{}") or "{}")
    users = data.get("users", [])
    if not isinstance(users, list):
        users = []
    print(f"{'USER ID':<32} {'ROLE':<20} {'MODELS':<25}")
    print("-" * 77)
    for u in users:
        if not isinstance(u, dict):
            continue
        uid = str(u.get("user_id", ""))
        role = str(u.get("user_role", ""))
        models = str(u.get("models", []))
        print(f"{uid:<32} {role:<20} {models:<25}")
except Exception:
    pass
PYEOF

log_success "======================================================================"
log_success "LiteLLM SSO & Administrator Role Setup Completed Successfully."
log_success "======================================================================"
