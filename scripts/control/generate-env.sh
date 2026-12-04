#!/usr/bin/env bash
# ==============================================================================
# brainsOS: Interactive Environment & Credential Generator (generate-env.sh)
#
# Generates or updates .env with cryptographically secure random passwords,
# prompts for custom service URLs and domains (e.g. email / SOGo domain),
# and automatically rebuilds/reloads platform services.
# ==============================================================================

# -e: abort on error, -u: forbid unset variables, -o pipefail: catch pipeline errors.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_COMMON_LIB="${BRAINSOS_REPO_ROOT:-$(cd "${SCRIPT_DIR}/../.." && pwd)}/scripts/lib/common.sh"
if [ -f "${_COMMON_LIB}" ]; then
  # shellcheck source=../lib/common.sh
  source "${_COMMON_LIB}"
  REPO_ROOT="$(brainsos_resolve_repo_root "${SCRIPT_DIR}")"
else
  # Inline fallback: generate-env.sh is copied standalone by 12+ pytest suites.
  BOLD="\033[1m"
  GREEN="\033[0;32m"
  BLUE="\033[0;34m"
  YELLOW="\033[1;33m"
  RED="\033[0;31m"
  CYAN="\033[0;36m"
  NC="\033[0m"
  log_info()    { echo -e "${BLUE}[INFO]${NC} $*"; }
  log_success() { echo -e "${GREEN}[SUCCESS]${NC} $*"; }
  log_warn()    { echo -e "${YELLOW}[WARN]${NC} $*"; }
  log_error()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }
  REPO_ROOT="${BRAINSOS_REPO_ROOT:-$(git -C "${SCRIPT_DIR}" rev-parse --show-toplevel 2>/dev/null || true)}"
  if [ -z "${REPO_ROOT}" ]; then
    _check_dir="${SCRIPT_DIR}"
    while [ "${_check_dir}" != "/" ] && [ -n "${_check_dir}" ]; do
      if [ -f "${_check_dir}/config/agents.yaml" ] || [ -f "${_check_dir}/config/default_settings/agents.yaml" ] || [ -d "${_check_dir}/.git" ]; then
        REPO_ROOT="${_check_dir}"
        break
      fi
      _check_dir="$(dirname "${_check_dir}")"
    done
    [ -z "${REPO_ROOT}" ] && REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
  fi
fi

cd "${REPO_ROOT}"

ENV_FILE="${BRAINSOS_ENV_FILE:-${REPO_ROOT}/.env}"
# Resolve symlinks (e.g., /opt/brainsos/.env -> /mnt/.env) so the target is updated
# atomically in place without replacing the symlink itself.
if [ -L "${ENV_FILE}" ]; then
  REAL_ENV_FILE="$(python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "${ENV_FILE}")"
else
  REAL_ENV_FILE="${ENV_FILE}"
fi
EXAMPLE_FILE="${REPO_ROOT}/.env.example"

if [ ! -f "${EXAMPLE_FILE}" ]; then
  log_error "Template file .env.example not found at ${EXAMPLE_FILE}."
  exit 1
fi

# Options & defaults
NON_INTERACTIVE=false
REBUILD=true
EXPLICIT_NO_REBUILD=false
FORCE_PASSWORDS=false
CUSTOM_DOMAIN=""
CUSTOM_MAIL_DOMAIN=""
CUSTOM_DATA_DIR=""

show_help() {
  echo -e "${BOLD}brainsOS Environment & Credential Generator${NC}"
  echo ""
  echo "Usage:"
  echo "  $0 [options]"
  echo ""
  echo "Options:"
  echo "  -y, --yes, --non-interactive, --defaults"
  echo "                        Run in non-interactive mode with default answers"
  echo "  --domain <domain>     Set base platform domain (e.g. brainsos.local)"
  echo "  --mail-domain <domain>"
  echo "                        Set custom email / SOGo URL (e.g. dev.local.brainsos.ai)"
  echo "  --data-dir <path>     Set runtime data directory (default: ./data)"
  echo "  --force-passwords     Regenerate all passwords even if custom ones exist"
  echo "  --no-rebuild          Skip rebuilding/restarting Docker services"
  echo "  -h, --help            Show this help documentation"
  echo ""
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -y|--yes|--non-interactive|--defaults)
      NON_INTERACTIVE=true
      shift
      ;;
    --domain)
      CUSTOM_DOMAIN="${2:?--domain requires a value}"
      shift 2
      ;;
    --mail-domain)
      CUSTOM_MAIL_DOMAIN="${2:?--mail-domain requires a value}"
      shift 2
      ;;
    --data-dir)
      CUSTOM_DATA_DIR="${2:?--data-dir requires a path}"
      shift 2
      ;;
    --force-passwords)
      FORCE_PASSWORDS=true
      shift
      ;;
    --rebuild)
      REBUILD=true
      EXPLICIT_NO_REBUILD=false
      shift
      ;;
    --no-rebuild)
      REBUILD=false
      EXPLICIT_NO_REBUILD=true
      shift
      ;;
    -h|--help)
      show_help
      exit 0
      ;;
    *)
      log_error "Unknown option: $1"
      show_help
      exit 1
      ;;
  esac
done

# If not running in a terminal, default to non-interactive mode
if [ ! -t 0 ]; then
  NON_INTERACTIVE=true
fi

echo -e "${CYAN}${BOLD}╔══════════════════════════════════════════════════════════════════════════════╗${NC}"
echo -e "${CYAN}${BOLD}║               brainsOS Environment & Credential Generator                    ║${NC}"
echo -e "${CYAN}${BOLD}╚══════════════════════════════════════════════════════════════════════════════╝${NC}"
echo ""

# Read existing values if .env exists
EXISTING_DOMAIN="brainsos.local"
EXISTING_MAIL_DOMAIN=""
EXISTING_DATA_DIR="./data"
if [ -d "${REPO_ROOT}/../data" ]; then
  EXISTING_DATA_DIR="../data"
fi

LOOKUP_ENV="${REAL_ENV_FILE}"
if [ ! -f "${LOOKUP_ENV}" ] && [ -f "${REAL_ENV_FILE}.bak" ]; then
  LOOKUP_ENV="${REAL_ENV_FILE}.bak"
fi

# Strip both single quotes (written by env-upsert.sh) and double quotes cleanly.
read_existing_env_key() {
  local env_path="$1" key="$2" fallback="$3"
  python3 -c '
import shlex, sys
path, key, fallback = sys.argv[1], sys.argv[2], sys.argv[3]
val = fallback
with open(path, "r", encoding="utf-8") as fh:
    for line in fh:
        s = line.strip()
        if not s or s.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        if k.strip() == key:
            v = v.strip()
            try:
                parts = shlex.split(v, posix=True)
                val = parts[0] if len(parts) == 1 else v.strip("\"\x27")
            except ValueError:
                val = v.strip("\"\x27")
            break
print(val if val else fallback)
' "${env_path}" "${key}" "${fallback}" 2>/dev/null || printf '%s\n' "${fallback}"
}

if [ -f "${LOOKUP_ENV}" ]; then
  EXISTING_DOMAIN="$(read_existing_env_key "${LOOKUP_ENV}" "BRAINSOS_DOMAIN" "brainsos.local")"
  EXISTING_MAIL_DOMAIN="$(read_existing_env_key "${LOOKUP_ENV}" "BRAINSOS_MAIL_DOMAIN" "")"
  EXISTING_DATA_DIR="$(read_existing_env_key "${LOOKUP_ENV}" "BRAINSOS_DATA_DIR" "${EXISTING_DATA_DIR}")"
fi

TARGET_DOMAIN="${CUSTOM_DOMAIN:-${EXISTING_DOMAIN:-brainsos.local}}"
TARGET_MAIL_DOMAIN="${CUSTOM_MAIL_DOMAIN:-${EXISTING_MAIL_DOMAIN}}"
TARGET_DATA_DIR="${CUSTOM_DATA_DIR:-${EXISTING_DATA_DIR:-./data}}"
if [[ "${TARGET_DATA_DIR}" == ~* ]]; then
  TARGET_DATA_DIR="${TARGET_DATA_DIR/#\~/$HOME}"
fi

# ------------------------------------------------------------------------------
# Interactive Q&A
# ------------------------------------------------------------------------------
if [ "${NON_INTERACTIVE}" = false ]; then
  echo -e "${BOLD}Interactive Configuration Wizard:${NC}"
  echo ""

  # 1. Existing passwords prompt
  if [ -f "${ENV_FILE}" ] && [ "${FORCE_PASSWORDS}" = false ]; then
    echo -e "${YELLOW}An existing .env file was detected.${NC}"
    read -r -p "Regenerate ALL passwords with newly generated secure random keys? [y/N]: " regen_resp
    if [[ "${regen_resp}" =~ ^[Yy]$ ]]; then
      FORCE_PASSWORDS=true
    else
      log_info "Preserving existing non-placeholder passwords; generating secure keys for any unset/placeholder secrets."
    fi
    echo ""
  fi

  # 2. Base platform domain
  read -r -p "Enter base platform domain [${TARGET_DOMAIN}]: " input_domain
  if [ -n "${input_domain}" ]; then
    TARGET_DOMAIN="${input_domain}"
  fi

  # 3. Email / SOGo domain or URL
  default_mail_display="${TARGET_MAIL_DOMAIN:-mail.${TARGET_DOMAIN}}"
  echo -e "${BLUE}[INFO]${NC} You can customize the email / SOGo service URL (e.g. ${BOLD}dev.local.brainsos.ai${NC} or ${BOLD}mail.${TARGET_DOMAIN}${NC})."
  read -r -p "Enter email service URL / domain [${default_mail_display}]: " input_mail_domain
  if [ -n "${input_mail_domain}" ]; then
    TARGET_MAIL_DOMAIN="${input_mail_domain}"
  elif [ -z "${TARGET_MAIL_DOMAIN}" ]; then
    TARGET_MAIL_DOMAIN="mail.${TARGET_DOMAIN}"
  fi

  # 4. Runtime data directory
  read -r -p "Enter runtime data directory [${TARGET_DATA_DIR}]: " input_data_dir
  if [ -n "${input_data_dir}" ]; then
    TARGET_DATA_DIR="${input_data_dir}"
  fi

  # 5. Rebuild containers (skip if explicitly disabled via --no-rebuild)
  if [ "${EXPLICIT_NO_REBUILD}" = false ]; then
    read -r -p "Rebuild & reload platform containers with new configuration? [Y/n]: " input_rebuild
    if [[ "${input_rebuild}" =~ ^[Nn]$ ]]; then
      REBUILD=false
    fi
  fi
  echo ""
else
  if [ -z "${TARGET_MAIL_DOMAIN}" ]; then
    TARGET_MAIL_DOMAIN="mail.${TARGET_DOMAIN}"
  fi
fi

log_info "Configuration summary:"
echo -e "  - Base Domain:        ${BOLD}${TARGET_DOMAIN}${NC}"
echo -e "  - Email Service URL:  ${BOLD}${TARGET_MAIL_DOMAIN}${NC}"
echo -e "  - Data Directory:     ${BOLD}${TARGET_DATA_DIR}${NC}"
echo -e "  - Force New Secrets:  ${BOLD}${FORCE_PASSWORDS}${NC}"
echo -e "  - Rebuild Services:   ${BOLD}${REBUILD}${NC}"
echo ""

# ------------------------------------------------------------------------------
# Generate .env with Python Engine
# ------------------------------------------------------------------------------
log_info "Generating secure environment file (.env)..."

# Create safety backup of existing .env before atomic replacement
if [ -f "${REAL_ENV_FILE}" ]; then
  BACKUP_FILE="${REAL_ENV_FILE}.bak-$(date +%Y%m%d%H%M%S)"
  (
    umask 077
    cp "${REAL_ENV_FILE}" "${BACKUP_FILE}"
    cp "${REAL_ENV_FILE}" "${REAL_ENV_FILE}.bak"
  )
  chmod 600 "${BACKUP_FILE}" "${REAL_ENV_FILE}.bak"
  log_info "Safety backup created at ${BACKUP_FILE} (permissions 600)"
fi

ENV_FILE="${ENV_FILE}" \
EXAMPLE_FILE="${EXAMPLE_FILE}" \
TARGET_DOMAIN="${TARGET_DOMAIN}" \
TARGET_MAIL_DOMAIN="${TARGET_MAIL_DOMAIN}" \
TARGET_DATA_DIR="${TARGET_DATA_DIR}" \
REPO_ROOT="${REPO_ROOT}" \
FORCE_PASSWORDS="${FORCE_PASSWORDS}" \
python3 - << 'EOF'
import base64
import os
import re
import secrets
import shlex
import sys
import tempfile

env_file = os.environ["ENV_FILE"]
target_path = os.path.realpath(env_file) if os.path.islink(env_file) else os.path.abspath(env_file)
env_dir = os.path.dirname(os.path.abspath(target_path))
os.makedirs(env_dir, exist_ok=True)
example_file = os.environ["EXAMPLE_FILE"]

target_domain = os.environ["TARGET_DOMAIN"]
target_mail_domain = os.environ["TARGET_MAIL_DOMAIN"]
target_data_dir = os.environ["TARGET_DATA_DIR"]
if not os.path.isabs(target_data_dir):
    target_data_dir = os.path.abspath(os.path.join(os.environ["REPO_ROOT"], target_data_dir))
force_passwords = (os.environ.get("FORCE_PASSWORDS", "false").lower() == "true")

# Parse existing .env or .env.bak if present
current_vars = {}
lookup_file = target_path if os.path.exists(target_path) else (f"{target_path}.bak" if os.path.exists(f"{target_path}.bak") else None)
if lookup_file and os.path.exists(lookup_file):
    with open(lookup_file, "r", encoding="utf-8") as f:
        for line in f:
            line_s = line.strip()
            if not line_s or line_s.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            current_vars[k.strip()] = v.rstrip("\r\n")

# Helper to check if a value is a placeholder
def is_placeholder(val):
    if not val:
        return True
    val_lower = val.lower().strip()
    placeholder_fragments = [
        "change_me", "change-me", "changeme",
        "mock-key", "mock_key", "secret_pass",
        "brainsos_admin_secret", "brainsos_operator_secret",
        "brainsos_tool_egress_secret", "tool_egress_proxy_secret", "authentik_db_secret",
        "authentik_db_password", "authentik_secret",
        "authentik_bootstrap", "brainsos_authentik", "sogo_secret_pass",
        "sogo_db_password", "admin_mail_pass", "operator_mail_pass",
        "admin_pass", "litellm_password", "litellm_db_password",
        "sk-brainsos-mock-key", "sk-master-brainsos-mock-key", "sk-brainsos-master-key",
        "brainsos_langfuse_secret", "brainsos_langfuse_salt",
        "brainsos_langfuse_nextauth", "miniosecret", "myredissecret",
        "brainsos_lens_", "lens_clickhouse_password"
    ]
    if any(p in val_lower for p in placeholder_fragments):
        return True
    if val_lower == "clickhouse":
        return True
    if "change" in val_lower:
        return True
    return False

SAFE_ENV_VAL_RE = re.compile(r"^[A-Za-z0-9_./:@,+=%-]*$")

def unquote_env(val):
    v = val.strip()
    if len(v) >= 2 and v[0] in ("'", '"') and v[-1] in ("'", '"'):
        try:
            parts = shlex.split(v, posix=True)
            if len(parts) == 1:
                return parts[0]
        except ValueError:
            pass
    while len(v) >= 2 and v[0] == v[-1] and v[0] in ("'", '"'):
        v = v[1:-1]
    return v

def quote_env(val):
    v = unquote_env(val)
    if SAFE_ENV_VAL_RE.fullmatch(v):
        return v
    return "'" + v.replace("'", "'\"'\"'") + "'"

def gen_hex(n=16):
    return secrets.token_hex(n)

def gen_alphanumeric(n=24):
    alphabet = "abcdefghjkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789"
    return "".join(secrets.choice(alphabet) for _ in range(n))

# Secret generation definitions
secret_generators = {
    "BRAINSOS_ADMIN_PASSWORD": lambda: gen_alphanumeric(24),
    "LITELLM_MASTER_KEY": lambda: f"sk-master-{gen_hex(16)}",
    "LITELLM_DB_PASSWORD": lambda: gen_hex(20),
    "SOGO_DB_PASSWORD": lambda: gen_hex(20),
    "AUTHENTIK_SECRET_KEY": lambda: gen_hex(32),
    "AUTHENTIK_POSTGRESQL__PASSWORD": lambda: gen_hex(20),
    "AUTHENTIK_REDIS_PASSWORD": lambda: gen_hex(20),
    "AUTHENTIK_BOOTSTRAP_TOKEN": lambda: f"ak-tok-{gen_hex(16)}",
    "RUNNER_AUTH_TOKEN": lambda: gen_hex(24),
    "MAIL_WEBHOOK_SECRET": lambda: gen_hex(24),
    "AUTH_LITELLM_CLIENT_SECRET": lambda: gen_hex(24),
    "AUTH_LANGFUSE_CLIENT_SECRET": lambda: gen_hex(24),
    "AUTH_OPENBAO_CLIENT_SECRET": lambda: gen_hex(24),
    "HERMES_API_TERRASTELLA_KEY": lambda: f"sk-api-terra-{gen_hex(16)}",
    "HERMES_API_MARVIN_KEY": lambda: f"sk-api-marvin-{gen_hex(16)}",
    "HERMES_API_BAWTFORD_KEY": lambda: f"sk-api-bawt-{gen_hex(16)}",
    "TERRASTELLA_LITELLM_KEY": lambda: f"sk-virt-terra-{gen_hex(16)}",
    "MARVIN_LITELLM_KEY": lambda: f"sk-virt-marvin-{gen_hex(16)}",
    "BAWTFORD_LITELLM_KEY": lambda: f"sk-virt-bawt-{gen_hex(16)}",
    "HERMES_LITELLM_KEY": lambda: f"sk-virt-hermes-{gen_hex(16)}",
    "OPENAI_SDK_LITELLM_KEY": lambda: f"sk-virt-openai-{gen_hex(16)}",
    "CLAUDE_SDK_LITELLM_KEY": lambda: f"sk-virt-claude-{gen_hex(16)}",
    "OPERATOR_LITELLM_KEY": lambda: f"sk-virt-operator-{gen_hex(16)}",
    "ADMIN_MAIL_PASSWORD": lambda: gen_hex(16),
    "OPERATOR_MAIL_PASSWORD": lambda: gen_hex(16),
    "TERRASTELLA_MAIL_PASSWORD": lambda: gen_hex(16),
    "BAWTFORD_MAIL_PASSWORD": lambda: gen_hex(16),
    "MARVIN_MAIL_PASSWORD": lambda: gen_hex(16),
    "PING_MAIL_PASSWORD": lambda: gen_hex(16),
    "CLAUDE_MAIL_PASSWORD": lambda: gen_hex(16),
    "GPT_MAIL_PASSWORD": lambda: gen_hex(16),
    "NEXTAUTH_SECRET": lambda: base64.b64encode(secrets.token_bytes(32)).decode(),
    "SALT": lambda: base64.b64encode(secrets.token_bytes(32)).decode(),
    "ENCRYPTION_KEY": lambda: gen_hex(32),
    "LANGFUSE_DB_PASSWORD": lambda: gen_hex(16),
    "REDIS_AUTH": lambda: gen_hex(16),
    "MINIO_ROOT_PASSWORD": lambda: gen_hex(16),
    "CLICKHOUSE_PASSWORD": lambda: gen_hex(20),
    "LANGFUSE_PUBLIC_KEY": lambda: f"pk-lf-{gen_hex(16)}",
    "LANGFUSE_SECRET_KEY": lambda: f"sk-lf-{gen_hex(16)}",
    "LENS_CLICKHOUSE_PASSWORD": lambda: gen_hex(20),
    "LENS_ADMIN_TOKEN": lambda: gen_hex(32),
    "LENS_GATEWAY_SECRET": lambda: gen_hex(32),
    "LITELLM_LENS_SERVICE_TOKEN": lambda: gen_hex(32),
    "SYSTEM_API_TOKEN": lambda: gen_hex(16),
    "CADDY_INGRESS_TOKEN": lambda: gen_hex(32),
    "GITEA_SECRET_KEY": lambda: gen_hex(32),
    "GITEA_INTERNAL_TOKEN": lambda: gen_hex(32),
    "BRAINSOS_DDNS_OWNER_SECRET": lambda: gen_hex(32),
    "TOOL_EGRESS_PROXY_SECRET": lambda: gen_hex(32),
}

generated_secrets = {}
for key, gen_fn in secret_generators.items():
    current_val = unquote_env(current_vars.get(key, ""))
    invalid_ddns_secret = (
        key == "BRAINSOS_DDNS_OWNER_SECRET"
        and not re.fullmatch(r"[0-9a-fA-F]{64}", current_val)
    )
    if force_passwords or is_placeholder(current_val) or invalid_ddns_secret:
        generated_secrets[key] = gen_fn()
    else:
        generated_secrets[key] = current_val

# Sync dependent values
db_user = unquote_env(current_vars.get("LITELLM_DB_USER", "litellm")) or "litellm"
db_port = unquote_env(current_vars.get("LITELLM_DB_PORT", "5432")) or "5432"
db_name = unquote_env(current_vars.get("LITELLM_DB_NAME", "litellm")) or "litellm"
db_pass = generated_secrets["LITELLM_DB_PASSWORD"]
generated_secrets["DATABASE_URL"] = f"postgresql://{db_user}:{db_pass}@127.0.0.1:{db_port}/{db_name}"

# Sync Langfuse OTel Basic Auth header
lf_pub = generated_secrets.get("LANGFUSE_PUBLIC_KEY", "")
lf_sec = generated_secrets.get("LANGFUSE_SECRET_KEY", "")
if lf_pub and lf_sec:
    generated_secrets["LANGFUSE_OTEL_AUTH"] = f"Basic {base64.b64encode(f'{lf_pub}:{lf_sec}'.encode()).decode()}"

# Format output matching .env.example
output_lines = []
handled_keys = set()

with open(example_file, "r", encoding="utf-8") as f:
    for line in f:
        line_rstrip = line.rstrip("\r\n")
        line_s = line_rstrip.strip()
        if not line_s or line_s.startswith("#"):
            # Check for BRAINSOS_MAIL_DOMAIN comment in example
            if line_s.startswith("# BRAINSOS_MAIL_DOMAIN=") and target_mail_domain:
                output_lines.append(f"BRAINSOS_MAIL_DOMAIN={quote_env(target_mail_domain)}")
                handled_keys.add("BRAINSOS_MAIL_DOMAIN")
            else:
                output_lines.append(line_rstrip)
            continue

        if "=" in line_s:
            k, default_v = line_rstrip.split("=", 1)
            k = k.strip()
            handled_keys.add(k)

            # Check special overrides
            if k == "BRAINSOS_DOMAIN":
                output_lines.append(f"BRAINSOS_DOMAIN={quote_env(target_domain)}")
            elif k == "BRAINSOS_ADMIN_EMAIL":
                output_lines.append(f"BRAINSOS_ADMIN_EMAIL={quote_env(f'admin@{target_domain}')}")
            elif k == "BRAINSOS_MAIL_DOMAIN":
                output_lines.append(f"BRAINSOS_MAIL_DOMAIN={quote_env(target_mail_domain)}")
            elif k == "BRAINSOS_DATA_DIR":
                output_lines.append(f"BRAINSOS_DATA_DIR={quote_env(target_data_dir)}")
            elif k == "BRAINSOS_STAGE":
                stage_val = unquote_env(current_vars.get("BRAINSOS_STAGE", "")) or ("osx" if sys.platform == "darwin" else "dgx")
                output_lines.append(f"BRAINSOS_STAGE={quote_env(stage_val)}")
            elif k in generated_secrets:
                output_lines.append(f"{k}={quote_env(generated_secrets[k])}")
            elif k in current_vars:
                output_lines.append(f"{k}={quote_env(current_vars[k])}")
            else:
                output_lines.append(f"{k}={default_v}")
        else:
            output_lines.append(line_rstrip)

# Ensure BRAINSOS_MAIL_DOMAIN, SYSTEM_API_TOKEN, CADDY_INGRESS_TOKEN, GITEA_*, BRAINSOS_DDNS_OWNER_SECRET, and BRAINSOS_UNIT_NAME are present
if "BRAINSOS_MAIL_DOMAIN" not in handled_keys:
    output_lines.append(f"BRAINSOS_MAIL_DOMAIN={quote_env(target_mail_domain)}")
    handled_keys.add("BRAINSOS_MAIL_DOMAIN")

for req_key in (
    "SYSTEM_API_TOKEN",
    "CADDY_INGRESS_TOKEN",
    "GITEA_SECRET_KEY",
    "GITEA_INTERNAL_TOKEN",
    "BRAINSOS_DDNS_OWNER_SECRET",
    "TOOL_EGRESS_PROXY_SECRET",
    "CLICKHOUSE_PASSWORD",
    "ADMIN_MAIL_PASSWORD",
    "OPERATOR_MAIL_PASSWORD",
):
    if req_key not in handled_keys:
        output_lines.append(f"{req_key}={quote_env(generated_secrets[req_key])}")
        handled_keys.add(req_key)

if sys.platform == "darwin" and "BRAINSOS_MAIL_CONTROL_PLANE_HOST" not in handled_keys and "BRAINSOS_MAIL_CONTROL_PLANE_HOST" not in current_vars:
    output_lines.append("BRAINSOS_MAIL_CONTROL_PLANE_HOST=host-gateway")
    handled_keys.add("BRAINSOS_MAIL_CONTROL_PLANE_HOST")

if "BRAINSOS_UNIT_NAME" not in handled_keys:
    unit_name_val = unquote_env(current_vars.get("BRAINSOS_UNIT_NAME", "")) or "Enterprise Agent Box"
    output_lines.append(f"BRAINSOS_UNIT_NAME={quote_env(unit_name_val)}")
    handled_keys.add("BRAINSOS_UNIT_NAME")

# Filter out legacy redundant variables that inherit from BRAINSOS_ADMIN_PASSWORD
redundant_legacy_keys = {
    "HERMES_DASHBOARD_USER",
    "HERMES_DASHBOARD_PASSWORD",
    "CODE_SERVER_PASSWORD",
    "LANGFUSE_INIT_USER_PASSWORD",
    "LANGFUSE_INIT_USER_EMAIL",
    "AUTHENTIK_BOOTSTRAP_PASSWORD",
    "AUTHENTIK_BOOTSTRAP_EMAIL",
    "TOOL_EGRESS_WEB_PASSWORD",
    "OPERATOR_PASSWORD_HASH",
}

# Appliance installs (#322) intentionally decouple service passwords from the
# instance-id operator password; never collapse them back into the admin password.
if unquote_env(current_vars.get("BRAINSOS_APPLIANCE", "")).lower() == "true":
    redundant_legacy_keys = {"OPERATOR_PASSWORD_HASH"}

# Append any custom unmapped keys from existing .env
unmapped = [
    k for k in current_vars
    if k not in handled_keys
    and not k.startswith("#")
    and k not in redundant_legacy_keys
]
if unmapped:
    output_lines.append("")
    output_lines.append("# ==============================================================================")
    output_lines.append("# Custom & Unmapped Overrides")
    output_lines.append("# ==============================================================================")
    for k in sorted(unmapped):
        output_lines.append(f"{k}={quote_env(current_vars[k])}")

rendered = "\n".join(output_lines) + "\n"
fd, temp_file = tempfile.mkstemp(prefix=".env.", dir=env_dir)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(rendered)
    os.chmod(temp_file, 0o600)
    os.replace(temp_file, target_path)
except Exception:
    if os.path.exists(temp_file):
        os.unlink(temp_file)
    raise

EOF

chmod 600 "${REAL_ENV_FILE}"
log_success "Generated secure .env file with permissions 600."

# Synchronize Langfuse distributed stack environment
if [ -f "${REPO_ROOT}/scripts/setup/setup-langfuse.sh" ]; then
  log_info "Synchronizing Langfuse distributed environment configuration..."
  "${REPO_ROOT}/scripts/setup/setup-langfuse.sh" setup || true
fi

# ------------------------------------------------------------------------------
# Rebuild & Reload Services
# ------------------------------------------------------------------------------
if [ "${REBUILD}" = true ]; then
  echo ""
  log_info "Rebuilding and reloading platform Docker services and control plane..."
  "${SCRIPT_DIR}/reload-env.sh"
else
  log_info "Skipping container rebuild as requested."
fi

echo ""
log_success "Environment generation complete!"
echo -e "To view all service URLs and active credentials, run: ${BOLD}make urls${NC}"
