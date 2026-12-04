#!/usr/bin/env bash
# ==============================================================================
# brainsOS: Observability Plane Manager (Langfuse v4.58.0)
# Automates provisioning, key generation, startup, and lifecycle management
# for Langfuse distributed stack (Web, Worker, ClickHouse, Redis, MinIO, Postgres).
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
  REPO_ROOT="${BRAINSOS_REPO_ROOT:-$(git -C "${SCRIPT_DIR}" rev-parse --show-toplevel 2>/dev/null || true)}"
  if [ -z "${REPO_ROOT}" ]; then
    _check_dir="${SCRIPT_DIR}"
    while [ "${_check_dir}" != "/" ] && [ -n "${_check_dir}" ]; do
      if [ -f "${_check_dir}/config/default_settings/agents.yaml" ] || [ -f "${_check_dir}/config/agents.yaml" ] || [ -d "${_check_dir}/.git" ]; then
        REPO_ROOT="${_check_dir}"
        break
      fi
      _check_dir="$(dirname "${_check_dir}")"
    done
    [ -z "${REPO_ROOT}" ] && REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
  fi
fi

cd "${REPO_ROOT}"

COMPOSE_FILE="${REPO_ROOT}/docker/langfuse/docker-compose.yml"
LANGFUSE_DIR="${REPO_ROOT}/docker/langfuse"
LANGFUSE_ENV_FILE="${LANGFUSE_DIR}/.env"
LANGFUSE_ENV_EXAMPLE="${LANGFUSE_DIR}/.env.example"

# Load langfuse-specific .env first for defaults; root .env overrides below.
if [ -f "${LANGFUSE_ENV_FILE}" ]; then
  set -a
  # shellcheck disable=SC1090
  . "${LANGFUSE_ENV_FILE}"
  set +a
fi

# Load parent .env for project-level overrides (set -a exports to child processes).
if [ -f .env ]; then
  set -a
  # shellcheck disable=SC1091
  . ./.env
  set +a
fi

# Resolve effective telemetry data directory from BRAINSOS_TELEMETRY_DIR or BRAINSOS_DATA_DIR
EFFECTIVE_TELEMETRY_DIR="${BRAINSOS_TELEMETRY_DIR:-${BRAINSOS_DATA_DIR:-${REPO_ROOT}/data}/telemetry}"
if [[ "${EFFECTIVE_TELEMETRY_DIR}" != /* ]]; then
  if [ -d "${REPO_ROOT}/${EFFECTIVE_TELEMETRY_DIR}" ]; then
    EFFECTIVE_TELEMETRY_DIR="$(cd "${REPO_ROOT}/${EFFECTIVE_TELEMETRY_DIR}" && pwd)"
  else
    EFFECTIVE_TELEMETRY_DIR="${REPO_ROOT}/${EFFECTIVE_TELEMETRY_DIR}"
  fi
fi

LANGFUSE_PORT="${LANGFUSE_PORT:-3001}"
LANGFUSE_DB_DATA_DIR="${LANGFUSE_DB_DATA_DIR:-${EFFECTIVE_TELEMETRY_DIR}/postgres}"
LANGFUSE_CLICKHOUSE_DATA_DIR="${LANGFUSE_CLICKHOUSE_DATA_DIR:-${EFFECTIVE_TELEMETRY_DIR}/clickhouse}"
LANGFUSE_REDIS_DATA_DIR="${LANGFUSE_REDIS_DATA_DIR:-${EFFECTIVE_TELEMETRY_DIR}/redis}"
LANGFUSE_MINIO_DATA_DIR="${LANGFUSE_MINIO_DATA_DIR:-${EFFECTIVE_TELEMETRY_DIR}/minio}"

# Discover running Langfuse container by role (`db` or `web`) across legacy & current prefixes.
find_langfuse_container() {
  local role="$1"
  docker ps --format '{{.Names}}' 2>/dev/null \
    | grep -E "^brainsos-(telemetry-langfuse-|telemetry-|langfuse-)?${role}$" \
    | head -n 1 || true
}

# Read a single key from an .env file cleanly (handles single quotes written by env-upsert.sh).
read_env_key() {
  local env_file="$1" key="$2"
  [ -f "${env_file}" ] || return 0
  python3 -c '
import shlex, sys
path, target = sys.argv[1], sys.argv[2]
with open(path, "r", encoding="utf-8") as fh:
    for line in fh:
        s = line.strip()
        if not s or s.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        if k.strip() == target:
            v = v.strip()
            try:
                parts = shlex.split(v, posix=True)
                print(parts[0] if len(parts) == 1 else v.strip("\"\x27"))
            except ValueError:
                print(v.strip("\"\x27"))
            break
' "${env_file}" "${key}" 2>/dev/null || true
}

# Atomically upsert KEY=VALUE pairs into LANGFUSE_ENV_FILE via env-upsert.sh (or
# a 0600 mkstemp + os.replace fallback if env-upsert.sh is unavailable).
upsert_langfuse_env() {
  local helper="${REPO_ROOT}/scripts/control/env-upsert.sh"
  if [ -x "${helper}" ]; then
    "${helper}" --file "${LANGFUSE_ENV_FILE}" --section "Langfuse Stack Configuration (setup-langfuse.sh)" "$@" >/dev/null
    return 0
  fi
  python3 - "${LANGFUSE_ENV_FILE}" "$@" << 'PYEOF'
import os, re, sys, tempfile

file_path = os.path.realpath(sys.argv[1])
SAFE_RE = re.compile(r"^[A-Za-z0-9_./:@,+=%-]*$")
updates = {}
for item in sys.argv[2:]:
    k, v = item.split("=", 1)
    updates[k] = v if SAFE_RE.fullmatch(v) else ("'" + v.replace("'", "'\"'\"'") + "'")

try:
    with open(file_path, "r", encoding="utf-8") as fh:
        lines = fh.read().splitlines()
except FileNotFoundError:
    lines = []

seen = set()
out = []
for line in lines:
    if not line.lstrip().startswith("#") and "=" in line:
        k = line.split("=", 1)[0].strip()
        if k in updates:
            if k not in seen:
                out.append(f"{k}={updates[k]}")
                seen.add(k)
            continue
    out.append(line)
for k, rendered in updates.items():
    if k not in seen:
        out.append(f"{k}={rendered}")

env_dir = os.path.dirname(os.path.abspath(file_path))
os.makedirs(env_dir, exist_ok=True)
fd, tmp = tempfile.mkstemp(prefix=".langfuse.env.", dir=env_dir)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write("\n".join(out) + "\n")
    os.chmod(tmp, 0o600)
    os.replace(tmp, file_path)
except Exception:
    if os.path.exists(tmp):
        os.unlink(tmp)
    raise
PYEOF
}

# Helper to run compose commands
compose_cmd() {
  local env_args=()
  if [ -f "${REPO_ROOT}/.env" ]; then
    env_args+=("--env-file" "${REPO_ROOT}/.env")
  fi
  if [ -f "${LANGFUSE_ENV_FILE}" ]; then
    env_args+=("--env-file" "${LANGFUSE_ENV_FILE}")
  fi
  docker compose -f "${COMPOSE_FILE}" "${env_args[@]}" "$@"
}

# ------------------------------------------------------------------------------
# Action: Setup
# ------------------------------------------------------------------------------
setup_langfuse() {
  log_info "Configuring Langfuse v4.58.0 distributed observability environment..."

  mkdir -p "${EFFECTIVE_TELEMETRY_DIR}" "${LANGFUSE_DB_DATA_DIR}" "${LANGFUSE_CLICKHOUSE_DATA_DIR}" "${LANGFUSE_REDIS_DATA_DIR}" "${LANGFUSE_MINIO_DATA_DIR}"
  chmod 755 "${EFFECTIVE_TELEMETRY_DIR}" 2>/dev/null || true
  chmod 750 "${LANGFUSE_DB_DATA_DIR}" "${LANGFUSE_CLICKHOUSE_DATA_DIR}" "${LANGFUSE_MINIO_DATA_DIR}" "${LANGFUSE_REDIS_DATA_DIR}" 2>/dev/null || true
  if [ "$(uname -s)" = "Linux" ] && [ "$(id -u)" -eq 0 ]; then
    chown -R 101:101 "${LANGFUSE_CLICKHOUSE_DATA_DIR}" 2>/dev/null || true
    chown -R 65532:65532 "${LANGFUSE_MINIO_DATA_DIR}" 2>/dev/null || true
  fi

  if [ ! -f "${LANGFUSE_ENV_FILE}" ]; then
    log_info "Creating ${LANGFUSE_ENV_FILE} from template..."
    if [ -f "${LANGFUSE_ENV_EXAMPLE}" ]; then
      (umask 077 && cp "${LANGFUSE_ENV_EXAMPLE}" "${LANGFUSE_ENV_FILE}")
    else
      (umask 077 && touch "${LANGFUSE_ENV_FILE}")
    fi
  fi
  chmod 600 "${LANGFUSE_ENV_FILE}"

  # Generate cryptographically secure keys (replacing empty or placeholder template values)
  log_info "Verifying secure cryptographic keys and auto-initialization credentials..."
  _is_lf_placeholder() {
    local v="${1:-}"
    [ -z "${v}" ] && return 0
    case "${v}" in
      clickhouse|myredissecret|miniosecret|brainsos_langfuse_secret|brainsos_admin_secret|*change_me*|*change-me*|0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef)
        return 0
        ;;
    esac
    return 1
  }
  if _is_lf_placeholder "${NEXTAUTH_SECRET:-}"; then
    SEC_NEXTAUTH="$(openssl rand -base64 32)"
  else
    SEC_NEXTAUTH="${NEXTAUTH_SECRET}"
  fi
  if _is_lf_placeholder "${SALT:-}"; then
    SEC_SALT="$(openssl rand -base64 32)"
  else
    SEC_SALT="${SALT}"
  fi
  if _is_lf_placeholder "${ENCRYPTION_KEY:-}"; then
    SEC_ENCRYPT="$(openssl rand -hex 32)"
  else
    SEC_ENCRYPT="${ENCRYPTION_KEY}"
  fi
  if _is_lf_placeholder "${LANGFUSE_DB_PASSWORD:-}"; then
    SEC_DB_PASS="$(openssl rand -hex 16)"
  else
    SEC_DB_PASS="${LANGFUSE_DB_PASSWORD}"
  fi
  if _is_lf_placeholder "${REDIS_AUTH:-}"; then
    SEC_REDIS="$(openssl rand -hex 16)"
  else
    SEC_REDIS="${REDIS_AUTH}"
  fi
  if _is_lf_placeholder "${MINIO_ROOT_PASSWORD:-}"; then
    SEC_MINIO="$(openssl rand -hex 16)"
  else
    SEC_MINIO="${MINIO_ROOT_PASSWORD}"
  fi
  if _is_lf_placeholder "${CLICKHOUSE_PASSWORD:-}"; then
    SEC_CLICKHOUSE="$(openssl rand -hex 20)"
  else
    SEC_CLICKHOUSE="${CLICKHOUSE_PASSWORD}"
  fi

  # Ensure API Keys exist (or auto-generate for zero-click fleet setup)
  SEC_PUBLIC_KEY="${LANGFUSE_PUBLIC_KEY:-pk-lf-$(openssl rand -hex 16)}"
  SEC_SECRET_KEY="${LANGFUSE_SECRET_KEY:-sk-lf-$(openssl rand -hex 16)}"
  SEC_OTEL_AUTH="Basic $(echo -n "${SEC_PUBLIC_KEY}:${SEC_SECRET_KEY}" | base64 | tr -d '\r\n')"

  # Read user parameters strictly from root .env as the SOURCE OF TRUTH (root .env is NEVER modified).
  if [ -f "${REPO_ROOT}/.env" ]; then
    _ROOT_EMAIL="$(read_env_key "${REPO_ROOT}/.env" "LANGFUSE_INIT_USER_EMAIL")"
    _ROOT_NAME="$(read_env_key "${REPO_ROOT}/.env" "LANGFUSE_INIT_USER_NAME")"
    _ROOT_PASS="$(read_env_key "${REPO_ROOT}/.env" "LANGFUSE_INIT_USER_PASSWORD")"
    [ -z "${_ROOT_PASS}" ] && _ROOT_PASS="${BRAINSOS_ADMIN_PASSWORD:-}"
    [ -z "${_ROOT_EMAIL}" ] && _ROOT_EMAIL="${BRAINSOS_ADMIN_EMAIL:-}"
    [ -n "${_ROOT_EMAIL}" ] && LANGFUSE_INIT_USER_EMAIL="${_ROOT_EMAIL}"
    [ -n "${_ROOT_NAME}" ] && LANGFUSE_INIT_USER_NAME="${_ROOT_NAME}"
    [ -n "${_ROOT_PASS}" ] && LANGFUSE_INIT_USER_PASSWORD="${_ROOT_PASS}"
  fi

  LANGFUSE_INIT_USER_EMAIL="${LANGFUSE_INIT_USER_EMAIL:-${BRAINSOS_ADMIN_EMAIL:-admin@${BRAINSOS_DOMAIN:-local.brainsos.ai}}}"
  LANGFUSE_INIT_USER_NAME="${LANGFUSE_INIT_USER_NAME:-brainsOS Admin}"
  LANGFUSE_INIT_USER_PASSWORD="${LANGFUSE_INIT_USER_PASSWORD:-${BRAINSOS_ADMIN_PASSWORD:-}}"
  if [ -z "${LANGFUSE_INIT_USER_PASSWORD}" ]; then
    LANGFUSE_INIT_USER_PASSWORD="$(openssl rand -hex 16)"
  fi

  # Native Authentik OIDC Single Sign-On & Ingress Callback URL
  DOMAIN="${BRAINSOS_DOMAIN:-local.brainsos.ai}"
  if [ -z "${NEXTAUTH_URL:-}" ] || [[ "${NEXTAUTH_URL}" == *"localhost"* ]]; then
    NEXTAUTH_URL="https://${DOMAIN}"
  fi
  AUTH_CUSTOM_ISSUER="${AUTH_LANGFUSE_ISSUER:-https://${DOMAIN}/application/o/langfuse}"
  local custom_client_secret=""
  if ! _is_lf_placeholder "${AUTH_LANGFUSE_CLIENT_SECRET:-}"; then
    custom_client_secret="${AUTH_LANGFUSE_CLIENT_SECRET}"
  elif ! _is_lf_placeholder "${AUTH_CUSTOM_CLIENT_SECRET:-}"; then
    custom_client_secret="${AUTH_CUSTOM_CLIENT_SECRET}"
  else
    custom_client_secret="$(openssl rand -hex 24)"
  fi

  # Standalone dev Compose defaults AUTH_CUSTOM_ALLOW_ACCOUNT_LINKING=false (stricter
  # than compose.telemetry.yml:44, which enables linking for pre-seeded appliance admin
  # break-glass continuity per #419).
  upsert_langfuse_env \
    "NEXTAUTH_SECRET=${SEC_NEXTAUTH}" \
    "SALT=${SEC_SALT}" \
    "ENCRYPTION_KEY=${SEC_ENCRYPT}" \
    "LANGFUSE_DB_PASSWORD=${SEC_DB_PASS}" \
    "REDIS_AUTH=${SEC_REDIS}" \
    "MINIO_ROOT_PASSWORD=${SEC_MINIO}" \
    "CLICKHOUSE_USER=${CLICKHOUSE_USER:-clickhouse}" \
    "CLICKHOUSE_PASSWORD=${SEC_CLICKHOUSE}" \
    "LANGFUSE_PUBLIC_KEY=${SEC_PUBLIC_KEY}" \
    "LANGFUSE_SECRET_KEY=${SEC_SECRET_KEY}" \
    "LANGFUSE_INIT_ORG_ID=${LANGFUSE_INIT_ORG_ID:-brainsos}" \
    "LANGFUSE_INIT_ORG_NAME=${LANGFUSE_INIT_ORG_NAME:-brainsOS}" \
    "LANGFUSE_INIT_PROJECT_ID=${LANGFUSE_INIT_PROJECT_ID:-brainsos}" \
    "LANGFUSE_INIT_PROJECT_NAME=${LANGFUSE_INIT_PROJECT_NAME:-brainsOS Fleet}" \
    "LANGFUSE_INIT_PROJECT_PUBLIC_KEY=${SEC_PUBLIC_KEY}" \
    "LANGFUSE_INIT_PROJECT_SECRET_KEY=${SEC_SECRET_KEY}" \
    "LANGFUSE_DB_DATA_DIR=${LANGFUSE_DB_DATA_DIR}" \
    "LANGFUSE_CLICKHOUSE_DATA_DIR=${LANGFUSE_CLICKHOUSE_DATA_DIR}" \
    "LANGFUSE_REDIS_DATA_DIR=${LANGFUSE_REDIS_DATA_DIR}" \
    "LANGFUSE_MINIO_DATA_DIR=${LANGFUSE_MINIO_DATA_DIR}" \
    "LANGFUSE_INIT_USER_EMAIL=${LANGFUSE_INIT_USER_EMAIL}" \
    "LANGFUSE_INIT_USER_NAME=${LANGFUSE_INIT_USER_NAME}" \
    "LANGFUSE_INIT_USER_PASSWORD=${LANGFUSE_INIT_USER_PASSWORD}" \
    "LANGFUSE_MIGRATION_V4_WRITE_MODE=${LANGFUSE_MIGRATION_V4_WRITE_MODE:-dual}" \
    "NEXTAUTH_URL=${NEXTAUTH_URL}" \
    "AUTH_CUSTOM_CLIENT_ID=${AUTH_LANGFUSE_CLIENT_ID:-langfuse-trace}" \
    "AUTH_CUSTOM_CLIENT_SECRET=${custom_client_secret}" \
    "AUTH_CUSTOM_ISSUER=${AUTH_CUSTOM_ISSUER}" \
    "AUTH_CUSTOM_NAME=brainsOS SSO" \
    "AUTH_CUSTOM_ALLOW_ACCOUNT_LINKING=false" \
    "AUTH_CUSTOM_FETCH_USERINFO=true" \
    "AUTH_DISABLE_USERNAME_PASSWORD=true" \
    "BRAINSOS_DOMAIN=${DOMAIN}"
  chmod 600 "${LANGFUSE_ENV_FILE}"

  # Synchronize database role password if DB container is already running
  local lf_db_c
  lf_db_c="$(find_langfuse_container db)"
  if [ -n "${lf_db_c}" ]; then
    docker exec -i "${lf_db_c}" psql -U "${LANGFUSE_DB_USER:-langfuse}" -d "${LANGFUSE_DB_NAME:-langfuse}" \
      -v lf_user="${LANGFUSE_DB_USER:-langfuse}" -v lf_pass="${SEC_DB_PASS}" <<'EOSQL' >/dev/null 2>&1 || true
ALTER USER :"lf_user" WITH PASSWORD :'lf_pass';
EOSQL
  fi

  export LANGFUSE_HOST="http://127.0.0.1:${LANGFUSE_PORT}"
  export LANGFUSE_PUBLIC_KEY="${SEC_PUBLIC_KEY}"
  export LANGFUSE_SECRET_KEY="${SEC_SECRET_KEY}"
  export LANGFUSE_OTEL_AUTH="${SEC_OTEL_AUTH}"

  log_success "Langfuse v4.58.0 configuration synchronized."
  sync_user_password
}

# ------------------------------------------------------------------------------
# Action: Password & Organization Synchronization
# ------------------------------------------------------------------------------
sync_user_password() {
  local lf_web_c lf_db_c
  lf_web_c="$(find_langfuse_container web)"
  lf_db_c="$(find_langfuse_container db)"
  if [ -n "${lf_db_c}" ]; then
    # Wait up to 30s for Prisma schema tables ('organizations', 'projects', 'users') to exist in langfuse-db
    local schema_ready=false
    for _i in $(seq 1 30); do
      if docker exec -i "${lf_db_c}" psql -U "${LANGFUSE_DB_USER:-langfuse}" -d "${LANGFUSE_DB_NAME:-langfuse}" \
          -tc "SELECT 1 FROM information_schema.tables WHERE table_name = 'projects'" 2>/dev/null | grep -q 1; then
        schema_ready=true
        break
      fi
      sleep 1
    done

    if [ "${schema_ready}" = true ]; then
      log_info "Synchronizing Langfuse admin users, organization 'brainsos', project memberships, and OIDC auto-membership triggers..."
      local user_hash=""
      if [ -n "${lf_web_c}" ] && [ -n "${LANGFUSE_INIT_USER_PASSWORD:-}" ]; then
        user_hash=$(docker exec -i "${lf_web_c}" node -e "
          const p = process.argv[1];
          const fs = require('fs');
          let bcrypt = null;
          try { bcrypt = require('bcryptjs'); } catch (_) {}
          if (!bcrypt) {
            try {
              const pnpmDir = '/app/node_modules/.pnpm';
              const match = fs.readdirSync(pnpmDir).find(d => d.startsWith('bcryptjs@'));
              if (match) bcrypt = require(pnpmDir + '/' + match + '/node_modules/bcryptjs');
            } catch (_) {}
          }
          if (bcrypt) console.log(bcrypt.hashSync(p, 12));
        " "${LANGFUSE_INIT_USER_PASSWORD}" 2>/dev/null || true)
      fi

      local admin_email="${LANGFUSE_INIT_USER_EMAIL:-${BRAINSOS_SUPERUSER_EMAIL:-${BRAINSOS_ADMIN_EMAIL:-admin@local.brainsos.ai}}}"
      local admin_name="${LANGFUSE_INIT_USER_NAME:-brainsOS Admin}"
      local breakglass_email="${BRAINSOS_ADMIN_EMAIL:-admin@local.brainsos.ai}"

      docker exec -i "${lf_db_c}" psql -U "${LANGFUSE_DB_USER:-langfuse}" -d "${LANGFUSE_DB_NAME:-langfuse}" \
        -v pub_key="${SEC_PUBLIC_KEY:-${LANGFUSE_PUBLIC_KEY:-}}" \
        -v admin_email="${admin_email}" \
        -v breakglass_email="${breakglass_email}" \
        -v admin_name="${admin_name}" \
        -v user_hash="${user_hash}" <<'EOSQL' >/dev/null 2>&1 || true
        -- 1. Ensure brainsOS organization and project exist
        INSERT INTO organizations (id, name, created_at, updated_at)
        VALUES ('brainsos', 'brainsOS', NOW(), NOW())
        ON CONFLICT (id) DO UPDATE SET name = 'brainsOS', updated_at = NOW();

        INSERT INTO projects (id, name, org_id, created_at, updated_at)
        VALUES ('brainsos', 'brainsOS Fleet', 'brainsos', NOW(), NOW())
        ON CONFLICT (id) DO UPDATE SET name = 'brainsOS Fleet', org_id = 'brainsos', updated_at = NOW();

        -- 2. Reassign primary API key to brainsos project
        UPDATE api_keys SET project_id = 'brainsos' WHERE public_key = :'pub_key';

        -- 3. Wipe out legacy Titan tech debt
        DELETE FROM organization_memberships WHERE org_id = 'titan';
        DELETE FROM api_keys WHERE project_id = 'titan';
        DELETE FROM projects WHERE id = 'titan';
        DELETE FROM organizations WHERE id = 'titan';
        DELETE FROM users WHERE email LIKE '%@titan.local';

        -- 3b. Record authorized admin emails cleanly for least-privilege OIDC triggers
        CREATE TABLE IF NOT EXISTS brainsos_sso_config (
          key TEXT PRIMARY KEY,
          val TEXT NOT NULL
        );
        INSERT INTO brainsos_sso_config (key, val) VALUES ('primary_admin_email', :'admin_email')
        ON CONFLICT (key) DO UPDATE SET val = EXCLUDED.val;
        INSERT INTO brainsos_sso_config (key, val) VALUES ('breakglass_admin_email', :'breakglass_email')
        ON CONFLICT (key) DO UPDATE SET val = EXCLUDED.val;

        SELECT set_config('brainsos.admin_email', :'admin_email', false);
        SELECT set_config('brainsos.admin_name', :'admin_name', false);
        SELECT set_config('brainsos.user_hash', :'user_hash', false);

        -- 4. Install least-privilege PostgreSQL triggers:
        --    Only configured primary/break-glass admins receive admin=true and OWNER/ADMIN roles;
        --    all other OIDC users receive non-admin VIEWER membership by default (#385).
        CREATE OR REPLACE FUNCTION brainsos_is_authorized_admin_email(p_email TEXT)
        RETURNS BOOLEAN AS $$
        BEGIN
          IF p_email IS NULL OR btrim(p_email) = '' THEN
            RETURN false;
          END IF;
          RETURN EXISTS (
            SELECT 1 FROM brainsos_sso_config
            WHERE key IN ('primary_admin_email', 'breakglass_admin_email')
              AND LOWER(val) = LOWER(p_email)
          );
        END;
        $$ LANGUAGE plpgsql;

        CREATE OR REPLACE FUNCTION brainsos_users_before_ins_upd()
        RETURNS TRIGGER AS $$
        BEGIN
          IF brainsos_is_authorized_admin_email(NEW.email) THEN
            NEW.admin := true;
          ELSE
            NEW.admin := COALESCE(NEW.admin, false);
          END IF;
          RETURN NEW;
        END;
        $$ LANGUAGE plpgsql;

        DROP TRIGGER IF EXISTS trg_brainsos_users_before ON users;
        CREATE TRIGGER trg_brainsos_users_before
        BEFORE INSERT OR UPDATE ON users
        FOR EACH ROW
        EXECUTE FUNCTION brainsos_users_before_ins_upd();

        CREATE OR REPLACE FUNCTION brainsos_users_after_ins_upd()
        RETURNS TRIGGER AS $$
        DECLARE
          v_om_id TEXT;
          v_org_role TEXT;
          v_proj_role TEXT;
        BEGIN
          INSERT INTO organizations (id, name, created_at, updated_at)
          VALUES ('brainsos', 'brainsOS', NOW(), NOW())
          ON CONFLICT (id) DO NOTHING;

          INSERT INTO projects (id, name, org_id, created_at, updated_at)
          VALUES ('brainsos', 'brainsOS Fleet', 'brainsos', NOW(), NOW())
          ON CONFLICT (id) DO NOTHING;

          IF NEW.admin IS TRUE OR brainsos_is_authorized_admin_email(NEW.email) THEN
            v_org_role := 'OWNER';
            v_proj_role := 'ADMIN';
          ELSE
            v_org_role := 'VIEWER';
            v_proj_role := 'VIEWER';
          END IF;

          v_om_id := 'om_' || substr(md5(NEW.id || 'brainsos'), 1, 20);

          INSERT INTO organization_memberships (id, user_id, org_id, role, created_at, updated_at)
          VALUES (v_om_id, NEW.id, 'brainsos', v_org_role::"Role", NOW(), NOW())
          ON CONFLICT (org_id, user_id) DO UPDATE SET role = EXCLUDED.role, updated_at = NOW()
          RETURNING id INTO v_om_id;

          INSERT INTO project_memberships (project_id, user_id, org_membership_id, role, created_at, updated_at)
          VALUES ('brainsos', NEW.id, v_om_id, v_proj_role::"Role", NOW(), NOW())
          ON CONFLICT (project_id, user_id) DO UPDATE SET role = EXCLUDED.role, org_membership_id = EXCLUDED.org_membership_id, updated_at = NOW();

          RETURN NEW;
        END;
        $$ LANGUAGE plpgsql;

        DROP TRIGGER IF EXISTS trg_brainsos_users_after ON users;
        CREATE TRIGGER trg_brainsos_users_after
        AFTER INSERT OR UPDATE ON users
        FOR EACH ROW
        EXECUTE FUNCTION brainsos_users_after_ins_upd();

        -- 5. Ensure primary admin user exists and matches current configured identity
        DO $$
        DECLARE
          v_email TEXT := current_setting('brainsos.admin_email', true);
          v_name TEXT := current_setting('brainsos.admin_name', true);
          v_hash TEXT := COALESCE(current_setting('brainsos.user_hash', true), '');
        BEGIN
          IF EXISTS (SELECT 1 FROM users WHERE email = v_email) THEN
            IF v_hash <> '' THEN
              UPDATE users SET password = v_hash, name = v_name, admin = true, updated_at = NOW() WHERE email = v_email;
            ELSE
              UPDATE users SET name = v_name, admin = true, updated_at = NOW() WHERE email = v_email;
            END IF;
          ELSIF EXISTS (SELECT 1 FROM users) THEN
            IF v_hash <> '' THEN
              UPDATE users SET email = v_email, name = v_name, password = v_hash, admin = true, updated_at = NOW()
              WHERE id = (SELECT id FROM users ORDER BY created_at ASC LIMIT 1);
            ELSE
              UPDATE users SET email = v_email, name = v_name, admin = true, updated_at = NOW()
              WHERE id = (SELECT id FROM users ORDER BY created_at ASC LIMIT 1);
            END IF;
          ELSE
            INSERT INTO users (id, name, email, password, admin, created_at, updated_at)
            VALUES ('usr_brainsos_admin', v_name, v_email, NULLIF(v_hash, ''), true, NOW(), NOW())
            ON CONFLICT (id) DO NOTHING;
          END IF;
        END $$;

        -- 6. Grant OWNER/ADMIN on 'brainsos' strictly to authorized admin users; VIEWER to others
        UPDATE users SET admin = brainsos_is_authorized_admin_email(email);

        INSERT INTO organization_memberships (id, user_id, org_id, role, created_at, updated_at)
        SELECT 'om_' || substr(md5(u.id || 'brainsos'), 1, 20), u.id, 'brainsos',
          CASE WHEN u.admin THEN 'OWNER'::"Role" ELSE 'VIEWER'::"Role" END, NOW(), NOW()
        FROM users u
        ON CONFLICT (org_id, user_id) DO UPDATE SET role = EXCLUDED.role, updated_at = NOW();

        INSERT INTO project_memberships (project_id, user_id, org_membership_id, role, created_at, updated_at)
        SELECT 'brainsos', om.user_id, om.id,
          CASE WHEN u.admin THEN 'ADMIN'::"Role" ELSE 'VIEWER'::"Role" END, NOW(), NOW()
        FROM organization_memberships om
        JOIN users u ON u.id = om.user_id
        WHERE om.org_id = 'brainsos'
        ON CONFLICT (project_id, user_id) DO UPDATE SET role = EXCLUDED.role, org_membership_id = EXCLUDED.org_membership_id, updated_at = NOW();
EOSQL
      log_success "Langfuse organization 'brainsos', project memberships, and OIDC auto-grant triggers synchronized in PostgreSQL."
    fi
  fi
  sync_llm_connection
}

# ------------------------------------------------------------------------------
# Action: LLM Gateway & Fleet Agent Preconfigured Connections
# ------------------------------------------------------------------------------
sync_llm_connection() {
  local lf_web_c lf_db_c
  lf_web_c="$(find_langfuse_container web)"
  lf_db_c="$(find_langfuse_container db)"
  if [ -n "${lf_web_c}" ] && [ -n "${lf_db_c}" ]; then
    log_info "Synchronizing preconfigured LLM & Agent connections in Langfuse project 'brainsos'..."
    local litellm_key="${LITELLM_MASTER_KEY:-}"
    if [ -f "${REPO_ROOT}/.env" ]; then
      local _k
      _k="$(read_env_key "${REPO_ROOT}/.env" "LITELLM_MASTER_KEY")"
      [ -n "${_k}" ] && litellm_key="${_k}"
    fi
    if [ -z "${litellm_key}" ]; then
      log_warn "LITELLM_MASTER_KEY is unset; skipping Langfuse LLM connection sync."
      return 0
    fi

    local agent_key="${API_SERVER_KEY:-${RUNNER_AUTH_TOKEN:-}}"
    if [ -f "${REPO_ROOT}/.env" ]; then
      local _ak
      _ak="$(read_env_key "${REPO_ROOT}/.env" "API_SERVER_KEY")"
      [ -z "${_ak}" ] && _ak="$(read_env_key "${REPO_ROOT}/.env" "RUNNER_AUTH_TOKEN")"
      [ -n "${_ak}" ] && agent_key="${_ak}"
    fi

    local manifest="${BRAINSOS_DATA_DIR:-${REPO_ROOT}/data}/settings/agents.yaml"
    if [ ! -f "${manifest}" ]; then
      manifest="${REPO_ROOT}/config/default_settings/agents.yaml"
    fi

    local python_bin="${REPO_ROOT}/.venv/bin/python"
    if [ ! -x "${python_bin}" ]; then
      python_bin="python3"
    fi

    local agents_json
    agents_json="$("${python_bin}" - "${manifest}" << 'EOF' 2>/dev/null || true
import json
import sys
import yaml

with open(sys.argv[1], encoding="utf-8") as f:
    d = yaml.safe_load(f) or {}
res = [
    {
        "id": a["id"],
        "name": a.get("name", a["id"]),
        "subdomain": a.get("comms", {}).get("subdomain", f"{a['id']}.brainsos.local"),
    }
    for a in d.get("agents", [])
    if a.get("enabled", True)
]
print(json.dumps(res))
EOF
    )"
    [ -n "${agents_json}" ] || agents_json="[]"

    local prisma_err=""
    if ! prisma_err="$(docker exec -i "${lf_web_c}" node -e "
      const fs = require('fs');
      const crypto = require('crypto');
      let PrismaClient;
      try {
        ({ PrismaClient } = require('@prisma/client'));
      } catch (_) {
        const pnpmDir = '/app/node_modules/.pnpm';
        const match = fs.readdirSync(pnpmDir).find(d => d.startsWith('@prisma+client@'));
        if (!match) throw new Error('Could not locate @prisma/client under ' + pnpmDir);
        ({ PrismaClient } = require(pnpmDir + '/' + match + '/node_modules/@prisma/client'));
      }
      const prisma = new PrismaClient();

      const keyHex = process.env.ENCRYPTION_KEY;
      function encrypt(text) {
        const iv = crypto.randomBytes(12);
        const cipher = crypto.createCipheriv('aes-256-gcm', Buffer.from(keyHex, 'hex'), iv);
        let enc = cipher.update(text, 'utf8', 'hex');
        enc += cipher.final('hex');
        const authTag = cipher.getAuthTag();
        return iv.toString('hex') + ':' + enc + ':' + authTag.toString('hex');
      }

      const litellmKey = process.argv[1];
      const displayLiteLLMKey = '...' + litellmKey.slice(-4);
      const encLiteLLMKey = encrypt(litellmKey);

      const agentKey = process.argv[2] || '';
      const displayAgentKey = agentKey ? ('...' + agentKey.slice(-4)) : '';
      const encAgentKey = agentKey ? encrypt(agentKey) : '';

      const agents = JSON.parse(process.argv[3] || '[]');

      async function main() {
        // 1. LiteLLM Gateway Connection (via Caddy L7 proxy)
        const litellmRecord = await prisma.llmApiKeys.upsert({
          where: {
            projectId_provider: {
              projectId: 'brainsos',
              provider: 'LiteLLM'
            }
          },
          create: {
            id: 'cl_brainsos_litellm_connection',
            projectId: 'brainsos',
            provider: 'LiteLLM',
            adapter: 'openai',
            displaySecretKey: displayLiteLLMKey,
            secretKey: encLiteLLMKey,
            baseURL: 'http://proxy.brainsos.local/v1',
            customModels: ['brainsos-core', 'qwen3.8:latest', 'llama3.2:3b', 'qwen2.5:latest', 'gemma2:2b'],
            withDefaultModels: false,
            extraHeaderKeys: []
          },
          update: {
            adapter: 'openai',
            displaySecretKey: displayLiteLLMKey,
            secretKey: encLiteLLMKey,
            baseURL: 'http://proxy.brainsos.local/v1',
            customModels: ['brainsos-core', 'qwen3.8:latest', 'llama3.2:3b', 'qwen2.5:latest', 'gemma2:2b'],
            withDefaultModels: false
          }
        });

        // Set default playground model to LiteLLM / brainsos-core
        await prisma.defaultLlmModel.upsert({
          where: { projectId: 'brainsos' },
          create: {
            id: 'cl_brainsos_default_model',
            projectId: 'brainsos',
            llmApiKeyId: litellmRecord.id,
            provider: 'LiteLLM',
            adapter: 'openai',
            model: 'brainsos-core'
          },
          update: {
            llmApiKeyId: litellmRecord.id,
            provider: 'LiteLLM',
            adapter: 'openai',
            model: 'brainsos-core'
          }
        });

        // 2. Dynamic Fleet Agent Connections (Agent-as-an-API via Caddy)
        if (agentKey) {
          for (const a of agents) {
            const cleanId = a.id.replace(/-/g, '_');
            await prisma.llmApiKeys.upsert({
              where: {
                projectId_provider: {
                  projectId: 'brainsos',
                  provider: a.id
                }
              },
              create: {
                id: \`cl_brainsos_\${cleanId}_connection\`,
                projectId: 'brainsos',
                provider: a.id,
                adapter: 'openai',
                displaySecretKey: displayAgentKey,
                secretKey: encAgentKey,
                baseURL: \`http://api.\${a.subdomain}/v1\`,
                customModels: ['hermes-agent', a.id],
                withDefaultModels: false,
                extraHeaderKeys: []
              },
              update: {
                adapter: 'openai',
                displaySecretKey: displayAgentKey,
                secretKey: encAgentKey,
                baseURL: \`http://api.\${a.subdomain}/v1\`,
                customModels: ['hermes-agent', a.id],
                withDefaultModels: false
              }
            });
          }
        }
      }

      main().catch(e => { console.error('Error syncing LLM connection:', e.message); process.exitCode = 1; });
    " "${litellm_key}" "${agent_key}" "${agents_json}" 2>&1)"; then
      log_warn "Langfuse LLM connection sync warning: ${prisma_err:-unknown Prisma error}"
    fi
    local agent_names
    agent_names=$(echo "${agents_json}" | python3 -c "import json, sys; print(', '.join([a['id'] for a in json.load(sys.stdin)]))" 2>/dev/null || echo "fleet agents")
    log_success "LLM & Agent connections synchronized in Langfuse (LiteLLM: proxy.brainsos.local, agents: ${agent_names})."
    seed_initial_session
  fi
}

# ------------------------------------------------------------------------------
# Action: Baseline Session & Fleet Telemetry Initialization
# ------------------------------------------------------------------------------
seed_initial_session() {
  if [ -z "${LANGFUSE_PUBLIC_KEY:-}" ] || [ -z "${LANGFUSE_SECRET_KEY:-}" ]; then
    return 0
  fi
  local lf_web_c
  lf_web_c="$(find_langfuse_container web)"
  if [ -z "${lf_web_c}" ]; then
    return 0
  fi
  local lf_ip
  lf_ip="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' "${lf_web_c}" 2>/dev/null | awk '{print $1}' || true)"

  local python_bin="${REPO_ROOT}/.venv/bin/python"
  [ ! -x "${python_bin}" ] && python_bin="python3"

  log_info "Synchronizing Langfuse baseline session initialization..."
  local seed_status
  seed_status=$(
    LANGFUSE_PUBLIC_KEY="${LANGFUSE_PUBLIC_KEY}" \
    LANGFUSE_SECRET_KEY="${LANGFUSE_SECRET_KEY}" \
    LANGFUSE_PORT="${LANGFUSE_PORT:-3001}" \
    LF_IP="${lf_ip}" \
    LANGFUSE_INIT_USER_EMAIL="${LANGFUSE_INIT_USER_EMAIL:-admin@brainsos.local}" \
    "${python_bin}" - << 'EOF' 2>/dev/null || echo "SKIPPED"
import base64
import json
import os
import requests
import secrets
import sys
import time

pub = os.environ["LANGFUSE_PUBLIC_KEY"]
sec = os.environ["LANGFUSE_SECRET_KEY"]
port = os.environ.get("LANGFUSE_PORT", "3001")
lf_ip = os.environ.get("LF_IP", "")
init_user_email = os.environ.get("LANGFUSE_INIT_USER_EMAIL", "admin@brainsos.local")
host = f"http://127.0.0.1:{port}"
try:
    requests.get(f"{host}/api/public/health", timeout=2)
except Exception:
    if lf_ip:
        host = f"http://{lf_ip}:3000"

try:
    r = requests.get(f"{host}/api/public/sessions?limit=5", auth=(pub, sec), timeout=5)
    if r.status_code == 200:
        data = r.json()
        if data.get("meta", {}).get("totalItems", 0) > 0:
            print("EXISTS")
            sys.exit(0)
except Exception:
    pass

try:
    trace_id = secrets.token_hex(16)
    now_ns = time.time_ns()

    def kv(k, v):
        if isinstance(v, list):
            return {"key": k, "value": {"arrayValue": {"values": [{"stringValue": s} for s in v]}}}
        return {"key": k, "value": {"stringValue": v if isinstance(v, str) else json.dumps(v)}}

    def span(span_id, name, obs_type, extra, start_ns, end_ns):
        return {
            "traceId": trace_id, "spanId": span_id, "name": name, "kind": 1,
            "startTimeUnixNano": str(start_ns), "endTimeUnixNano": str(end_ns),
            "attributes": [kv("langfuse.observation.type", obs_type)] + extra,
        }

    root_id = secrets.token_hex(8)
    root = span(root_id, "brainsOS System Bootstrap & Fleet Telemetry Initialization", "span", [
        kv("session.id", "brainsos-system-bootstrap"),
        kv("user.id", init_user_email),
        kv("langfuse.trace.tags", ["bootstrap", "system", "fleet"]),
        kv("langfuse.trace.metadata.plane", "observability"),
        kv("langfuse.trace.metadata.platform", "brainsOS"),
    ], now_ns - 2_000_000, now_ns)
    child = span(secrets.token_hex(8), "telemetry-handshake", "generation", [
        kv("langfuse.observation.model.name", "brainsos-core"),
        kv("langfuse.observation.input", {"event": "system_startup", "status": "initialized"}),
        kv("langfuse.observation.output", {"status": "ready", "message": "Langfuse v4 observability plane online and healthy."}),
        kv("langfuse.observation.usage_details", {"input": 12, "output": 18}),
    ], now_ns - 1_000_000, now_ns - 500_000)
    child["parentSpanId"] = root_id

    payload = {"resourceSpans": [{
        "resource": {"attributes": [kv("service.name", "brainsos-bootstrap")]},
        "scopeSpans": [{"scope": {"name": "brainsos-setup"}, "spans": [root, child]}],
    }]}
    token = base64.b64encode(f"{pub}:{sec}".encode()).decode()
    headers = {
        "Authorization": f"Basic {token}",
        "Content-Type": "application/json",
        "x-langfuse-ingestion-version": "4",
    }
    r = requests.post(f"{host}/api/public/otel/v1/traces", json=payload, headers=headers, timeout=5)
    if 200 <= r.status_code < 300:
        print("SEEDED")
    else:
        print("FAILED")
except Exception:
    print("ERROR")
EOF
  )

  if [ "${seed_status}" = "SEEDED" ]; then
    log_success "Langfuse baseline session initialized ('brainsos-system-bootstrap')."
  elif [ "${seed_status}" = "EXISTS" ]; then
    log_success "Langfuse sessions already active and populated."
  fi
}

# ------------------------------------------------------------------------------
# Action: Start
# ------------------------------------------------------------------------------
start_langfuse() {
  setup_langfuse

  log_info "Starting Langfuse v4.58.0 stack (Web on :${LANGFUSE_PORT}, Worker, ClickHouse, Redis, MinIO, Postgres)..."
  compose_cmd up -d

  log_info "Waiting for Langfuse web service to report healthy on http://localhost:${LANGFUSE_PORT}..."
  READY=false
  for _ in {1..90}; do
    STATUS_CODE=$(curl -s -o /dev/null -w "%{http_code}" "http://localhost:${LANGFUSE_PORT}/api/public/health" || echo "000")
    if [ "${STATUS_CODE}" = "200" ]; then
      READY=true
      break
    fi
    sleep 1
  done

  if [ "${READY}" = true ]; then
    sync_user_password

    log_success "Langfuse v4.58.0 is running and healthy!"
    echo ""
    echo -e "${GREEN}${BOLD}==============================================================================${NC}"
    echo -e "${GREEN}${BOLD}Langfuse v4.58.0 Observability Platform Ready${NC}"
    echo -e "${GREEN}${BOLD}==============================================================================${NC}"
    echo -e "  - Web Dashboard:     ${BOLD}http://localhost:${LANGFUSE_PORT}${NC} (or http://langfuse.brainsos.local)"
    echo -e "  - OTel Ingestion:    ${BOLD}http://localhost:${LANGFUSE_PORT}/api/public/otel${NC}"
    echo -e "  - Public Key:        ${BOLD}${LANGFUSE_PUBLIC_KEY:-}${NC}"
    echo -e "  - Admin Email:       ${BOLD}${LANGFUSE_INIT_USER_EMAIL:-admin@brainsos.local}${NC}"
    echo -e "  - Admin Password:    ${BOLD}[Configured in .env]${NC}"
    echo -e "${GREEN}${BOLD}==============================================================================${NC}"
  else
    log_warn "Langfuse containers started, but /api/public/health did not return 200 within 90s."
    log_info "Check service logs via: ./scripts/setup/setup-langfuse.sh logs"
  fi
}

# ------------------------------------------------------------------------------
# Action: Stop
# ------------------------------------------------------------------------------
stop_langfuse() {
  log_info "Stopping Langfuse container stack..."
  compose_cmd down
  log_success "Langfuse container stack stopped."
}

# ------------------------------------------------------------------------------
# Action: Status
# ------------------------------------------------------------------------------
status_langfuse() {
  log_info "Checking Langfuse service status..."
  compose_cmd ps
  echo ""
  STATUS_CODE=$(curl -s -o /dev/null -w "%{http_code}" "http://localhost:${LANGFUSE_PORT}/api/public/health" 2>/dev/null || echo "000")
  if [ "${STATUS_CODE}" = "200" ]; then
    log_success "Langfuse API Health: ONLINE (http://localhost:${LANGFUSE_PORT}/api/public/health -> 200 OK)"
  else
    log_warn "Langfuse API Health: OFFLINE or NOT RESPONDING (HTTP ${STATUS_CODE})"
  fi
}

# ------------------------------------------------------------------------------
# Action: Logs
# ------------------------------------------------------------------------------
logs_langfuse() {
  compose_cmd logs -f "$@"
}

# ------------------------------------------------------------------------------
# Action: Keys / Creds Display & Generator
# ------------------------------------------------------------------------------
generate_keys_helper() {
  local reveal_keys=false
  if [ "${1:-}" = "--reveal" ]; then
    reveal_keys=true
  fi
  echo -e "${BLUE}${BOLD}==============================================================================${NC}"
  echo -e "${BLUE}${BOLD}brainsOS: Langfuse API Key & Telemetry Header Helper${NC}"
  echo -e "${BLUE}${BOLD}==============================================================================${NC}"
  if [ -n "${LANGFUSE_PUBLIC_KEY:-}" ] && [ -n "${LANGFUSE_SECRET_KEY:-}" ]; then
    echo "Currently active credentials:"
    echo "  LANGFUSE_HOST=http://langfuse.brainsos.local:${LANGFUSE_PORT}"
    echo "  LANGFUSE_PUBLIC_KEY=${LANGFUSE_PUBLIC_KEY}"
    # Rule 5: mask secret keys and Basic auth headers unless --reveal is explicitly passed.
    if [ "${reveal_keys}" = true ]; then
      echo "  LANGFUSE_SECRET_KEY=${LANGFUSE_SECRET_KEY}"
      echo "  LANGFUSE_OTEL_AUTH=${LANGFUSE_OTEL_AUTH:-Basic $(echo -n "${LANGFUSE_PUBLIC_KEY}:${LANGFUSE_SECRET_KEY}" | base64 | tr -d '\r\n')}"
    else
      local sec_tail="${LANGFUSE_SECRET_KEY: -4}"
      echo "  LANGFUSE_SECRET_KEY=sk-lf-...${sec_tail}  (pass --reveal to display)"
      echo "  LANGFUSE_OTEL_AUTH=[REDACTED — pass --reveal to display]"
    fi
    echo ""
  fi
}

case "${1:-status}" in
  setup)
    setup_langfuse
    ;;
  start)
    start_langfuse
    ;;
  stop)
    stop_langfuse
    ;;
  restart)
    stop_langfuse
    sleep 1
    start_langfuse
    ;;
  status)
    status_langfuse
    ;;
  logs)
    shift || true
    logs_langfuse "$@"
    ;;
  keys|creds)
    shift || true
    generate_keys_helper "${1:-}"
    ;;
  sync-password|sync)
    setup_langfuse
    ;;
  *)
    echo "Usage: $0 {setup|start|stop|restart|status|logs|keys [--reveal]|sync-password}"
    exit 1
    ;;
esac
