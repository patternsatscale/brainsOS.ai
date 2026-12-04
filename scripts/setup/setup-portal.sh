#!/usr/bin/env bash
# ==============================================================================
# brainsOS: Portal & Authentik SSO Setup Script (Epic #247)
# Builds the bespoke Thin-Spine React SPA (packages/brainsOS-portal)
# and bootstraps the Authentik SSO theme & directory structures.
# Rule 1: Zero portal build artifacts in /memories.
# Rule 8: Idempotent and script-driven.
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
  # Inline fallback: test_rc7_coldboot_regressions.py copies setup-portal.sh alone into tmp_path.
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

# Precondition: Rule 13
if [ ! -f .env ]; then
  fail_check "Execution precondition failed: No .env file present in repository root."
fi

# set -a exports sourced variables so child commands (npm, docker exec) inherit them.
set -a
. ./.env
set +a

DATA_DIR="${BRAINSOS_DATA_DIR:-./data}"
if [[ "$DATA_DIR" != /* ]]; then
  DATA_DIR="${REPO_ROOT}/${DATA_DIR#./}"
fi

log_info "======================================================================"
log_info "Setting up brainsOS Unified Portal & Authentik SSO (Epic #247)"
log_info "======================================================================"

# ------------------------------------------------------------------------------
# 1. Directory Scaffolding for Authentik Data Plane
# ------------------------------------------------------------------------------
log_info "Step 1: Scaffolding Authentik database and media directories..."
mkdir -p "${DATA_DIR}/control_plane/authentik_db"
mkdir -p "${DATA_DIR}/control_plane/authentik_media"
if [ "$(id -u)" -eq 0 ]; then
  chown -R "${PUID:-1000}:${PGID:-1000}" "${DATA_DIR}/control_plane/authentik_media" 2>/dev/null || true
fi

# Ensure authentik database exists if auth-db container is active
AUTH_DB_C="$(docker ps --format '{{.Names}}' 2>/dev/null | grep -E '^brainsos-(app-)?auth-db$' | head -n 1 || true)"
if [ -n "${AUTH_DB_C}" ]; then
  if ! docker exec -i "${AUTH_DB_C}" psql -U "${AUTHENTIK_POSTGRESQL__USER:-authentik}" -d postgres -tA \
    -v db_name="${AUTHENTIK_POSTGRESQL__NAME:-authentik}" <<'EOSQL' 2>/dev/null | grep -qx '1'; then
SELECT 1 FROM pg_database WHERE datname = :'db_name';
EOSQL
    docker exec "${AUTH_DB_C}" createdb -U "${AUTHENTIK_POSTGRESQL__USER:-authentik}" "${AUTHENTIK_POSTGRESQL__NAME:-authentik}" 2>/dev/null || true
  fi
fi
log_success "Authentik control plane directories initialized."

# ------------------------------------------------------------------------------
# 2. Build React Thin-Spine Portal SPA
# ------------------------------------------------------------------------------
PORTAL_DIR="${REPO_ROOT}/packages/brainsOS-portal"
log_info "Step 2: Building brainsOS Thin-Spine Portal SPA in ${PORTAL_DIR}..."

if [ ! -d "${PORTAL_DIR}" ]; then
  fail_check "Portal package directory not found: ${PORTAL_DIR}"
fi

cd "${PORTAL_DIR}"

if [ "${BRAINSOS_APPLIANCE:-false}" = "true" ] && [ -f "dist/index.html" ] && [ ! -d "node_modules" ]; then
  log_info "Pre-built portal bundle present at dist/index.html (build-only node_modules pruned for AMI security); skipping npm rebuild."
else
  if [ ! -d "node_modules" ]; then
    log_info "Installing portal npm dependencies..."
    if [ -f package-lock.json ]; then
      npm ci --silent
    else
      npm install --silent
    fi
  fi

  EFFECTIVE_PORTAL_HOST="${BRAINSOS_HOST_NAME:-${BRAINSOS_DOMAIN:-}}"
  if [ "${EFFECTIVE_PORTAL_HOST}" = "localhost" ] || [ "${EFFECTIVE_PORTAL_HOST}" = "127.0.0.1" ]; then
    # Never bake 'localhost' into Golden AMI dist/ so runtime window.location.hostname always wins (#382)
    EFFECTIVE_PORTAL_HOST=""
  fi
  log_info "Compiling production static bundle via Vite (Host: ${EFFECTIVE_PORTAL_HOST:-<dynamic runtime host>}, Version: ${BRAINSOS_VERSION:-v0.5.2-arm64})..."
  VITE_APPLIANCE_HOST="${EFFECTIVE_PORTAL_HOST}" \
  VITE_BRAINSOS_VERSION="${BRAINSOS_VERSION:-v0.5.2-arm64}" \
  npm run build
fi

if [ ! -f "dist/index.html" ]; then
  fail_check "Portal build failed: dist/index.html missing."
fi

cd "${REPO_ROOT}"
log_success "Portal static bundle successfully compiled to packages/brainsOS-portal/dist/."

# ------------------------------------------------------------------------------
# 3. Validate Authentik Theme Assets
# ------------------------------------------------------------------------------
log_info "Step 3: Validating bespoke Authentik theme assets..."
THEME_DIR="${REPO_ROOT}/config/authentik/themes/brainsos"
if [ ! -f "${THEME_DIR}/login.html" ]; then
  fail_check "Missing Authentik theme login template: ${THEME_DIR}/login.html"
fi
if [ ! -f "${THEME_DIR}/theme.css" ]; then
  fail_check "Missing Authentik theme stylesheet: ${THEME_DIR}/theme.css"
fi
log_success "Authentik bespoke theme assets validated."

BLUEPRINT_FILE="${REPO_ROOT}/config/authentik/blueprints/brainsos-portal.yaml"
if [ ! -f "${BLUEPRINT_FILE}" ]; then
  fail_check "Missing Authentik blueprint: ${BLUEPRINT_FILE}"
fi
log_success "Authentik blueprint validated."

# ------------------------------------------------------------------------------
# 4. Bootstrap Authentik Blueprint & Operator Account (if server is running)
# ------------------------------------------------------------------------------
AUTH_SERVER_C="$(docker ps --format '{{.Names}}' 2>/dev/null | grep -E '^brainsos-(app-)?auth-server$' | head -n 1 || true)"
if [ -n "${AUTH_SERVER_C}" ]; then
  log_info "Step 4: Applying Authentik blueprint in running auth-server..."
  docker exec -i "${AUTH_SERVER_C}" ak apply_blueprint /blueprints/zzz-brainsos/brainsos-portal.yaml || \
  docker exec -i "${AUTH_SERVER_C}" ak apply_blueprint /blueprints/brainsos/brainsos-portal.yaml || log_warn "Blueprint apply will complete on container initialization."
  EFFECTIVE_DOMAIN="${BRAINSOS_DOMAIN:-local.brainsos.ai}"
  docker exec -i \
    -e AK_EFFECTIVE_DOMAIN="${EFFECTIVE_DOMAIN}" \
    -e AK_OPERATOR_PASSWORD="${AUTHENTIK_OPERATOR_PASSWORD:-}" \
    -e AK_LITELLM_CLIENT_SECRET="${AUTH_LITELLM_CLIENT_SECRET:-}" \
    -e AK_LANGFUSE_CLIENT_SECRET="${AUTH_LANGFUSE_CLIENT_SECRET:-}" \
    -e AK_OPENBAO_CLIENT_SECRET="${AUTH_OPENBAO_CLIENT_SECRET:-}" \
    "${AUTH_SERVER_C}" ak shell -c '
import os
import re
from authentik.outposts.models import Outpost
from authentik.providers.proxy.models import ProxyProvider
from authentik.core.models import Application, User
from authentik.providers.oauth2.models import OAuth2Provider

op_pass = os.environ.get("AK_OPERATOR_PASSWORD", "")
if op_pass:
    op = User.objects.filter(username="operator").first()
    if op:
        op.set_password(op_pass)
        op.save()

domain = os.environ.get("AK_EFFECTIVE_DOMAIN", "local.brainsos.ai").strip() or "local.brainsos.ai"
cookie_dom = "local.brainsos.ai" if domain.endswith("local.brainsos.ai") else ""
litellm_secret = os.environ.get("AK_LITELLM_CLIENT_SECRET", "")
langfuse_secret = os.environ.get("AK_LANGFUSE_CLIENT_SECRET", "")
openbao_secret = os.environ.get("AK_OPENBAO_CLIENT_SECRET", "")

for o in Outpost.objects.all():
    o._config["authentik_host"] = f"https://{domain}"
    o._config["authentik_host_browser"] = f"https://{domain}"
    o.save()

for p in ProxyProvider.objects.all():
    p.external_host = f"https://{domain}"
    p.cookie_domain = cookie_dom
    # Authentik matches proxy redirect URIs as regex: escape them (same as reload-env.sh),
    # otherwise the literal "?" never matches and the Portal login fails with "Redirect URI Error".
    p.redirect_uris = "\n".join(re.escape(u) for u in [
        f"https://{domain}/outpost.goauthentik.io/callback?X-authentik-auth-callback=true",
        f"https://{domain}?X-authentik-auth-callback=true",
        "https://local.brainsos.ai/outpost.goauthentik.io/callback?X-authentik-auth-callback=true",
        "https://local.brainsos.ai?X-authentik-auth-callback=true",
    ])
    p.save()

for a in Application.objects.all():
    if a.slug == "brainsos-portal":
        a.meta_launch_url = f"https://{domain}/"
        a.save()
    elif a.slug == "litellm":
        a.meta_launch_url = f"https://{domain}/proxy/ui/"
        a.save()
    elif a.slug == "langfuse":
        a.meta_launch_url = f"https://{domain}/project/brainsos/sessions"
        a.save()
    elif a.slug == "openbao-vault":
        a.meta_launch_url = f"https://{domain}/ui/vault/"
        a.save()

for oa in OAuth2Provider.objects.all():
    if oa.client_id == "litellm-proxy":
        if litellm_secret:
            oa.client_secret = litellm_secret
        oa.redirect_uris = "\n".join([
            f"https://{domain}/sso/callback",
            f"https://{domain}/proxy/ui/sso/callback",
            f"https://proxy.{domain}/sso/callback",
            "https://local.brainsos.ai/sso/callback",
            "https://local.brainsos.ai/proxy/ui/sso/callback",
            "http://localhost:4000/sso/callback",
        ])
        oa.save()
    elif oa.client_id == "langfuse-trace":
        if langfuse_secret:
            oa.client_secret = langfuse_secret
        oa.redirect_uris = "\n".join([
            f"https://{domain}/api/auth/callback/custom",
            f"https://langfuse.{domain}/api/auth/callback/custom",
            "https://local.brainsos.ai/api/auth/callback/custom",
            "http://localhost:3001/api/auth/callback/custom",
        ])
        oa.save()
    elif oa.client_id == "openbao-vault":
        if openbao_secret:
            oa.client_secret = openbao_secret
        oa.redirect_uris = "\n".join([
            f"https://{domain}/ui/vault/auth/oidc/oidc/callback",
            f"https://secrets.{domain}/ui/vault/auth/oidc/oidc/callback",
            "https://local.brainsos.ai/ui/vault/auth/oidc/oidc/callback",
            "http://localhost:8200/ui/vault/auth/oidc/oidc/callback",
            "http://localhost:8250/oidc/callback",
        ])
        oa.save()
'
  log_success "Authentik blueprint applied and domain synchronized with '${EFFECTIVE_DOMAIN}'."
  if [ -x "${REPO_ROOT}/scripts/setup/setup-secrets.sh" ]; then
    "${REPO_ROOT}/scripts/setup/setup-secrets.sh" --sync-oidc || true
  fi
fi

# ------------------------------------------------------------------------------
# 5. Memory Plane Purity Assertion (Rule 1)
# ------------------------------------------------------------------------------
log_info "Step 5: Asserting Rule 1 (Memory Plane Purity) for portal assets..."
MEMORIES_DIR="${BRAINSOS_AGENT_MEMORIES_DIR:-${BRAINSOS_DATA_DIR:-./data}/agent_memories}"
if [[ "$MEMORIES_DIR" != /* ]]; then
  MEMORIES_DIR="${REPO_ROOT}/${MEMORIES_DIR#./}"
fi

if [ -d "${MEMORIES_DIR}" ]; then
  LEAKED_ASSETS=$(find "${MEMORIES_DIR}" -type f \( -name "*.html" -o -name "*.js" -o -name "*.css" -o -name "package.json" \) 2>/dev/null || true)
  if [ -n "${LEAKED_ASSETS}" ]; then
    fail_check "Rule 1 Violation: Portal assets leaked into /memories:\n${LEAKED_ASSETS}"
  fi
fi
log_success "Rule 1 verified: Zero portal artifacts in /memories."

echo -e "\n${BOLD}${GREEN}====================================================================${NC}"
echo -e "${BOLD}${GREEN}  brainsOS Portal & Authentik SSO Setup Completed Successfully!     ${NC}"
echo -e "${BOLD}${GREEN}====================================================================${NC}"
