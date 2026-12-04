#!/usr/bin/env bash
# ==============================================================================
# brainsOS: Bring-Your-Own-Domain (BYOD) & TLS Mode Configuration
# Ticket #323 (Epic #309 / #321)
#
# Configures the appliance primary domain and switches TLS modes:
#   - Public ACME (TLS-ALPN-01 on 443 / HTTP-01 on 80)
#   - AWS Route 53 DNS-01 ACME (ambient EC2 instance profile, zero static keys)
#   - Internal Private CA (self-signed, default offline / private mode)
#
# Usage:
#   ./scripts/control/set-domain.sh --domain <fqdn> --email <addr> [--dns route53]
#   ./scripts/control/set-domain.sh --domain <fqdn> --internal
#   ./scripts/control/set-domain.sh --dry-run [OPTIONS]
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_COMMON_LIB="${SCRIPT_DIR}/../lib/common.sh"
if [ -f "${_COMMON_LIB}" ]; then
  # shellcheck source=../lib/common.sh
  . "${_COMMON_LIB}"
  REPO_ROOT="$(brainsos_resolve_repo_root "${SCRIPT_DIR}")"
else
  # Inline fallback preserves standalone execution without scripts/lib/.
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
    REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
  fi
fi

ENV_FILE="${BRAINSOS_ENV_FILE:-${REPO_ROOT}/.env}"
ENV_UPSERT="${REPO_ROOT}/scripts/control/env-upsert.sh"

# Read a single key from ENV_FILE, stripping outer single/double quotes (like env-upsert.sh wraps around $ values).
read_env_key() {
  local key="$1"
  [ -f "${ENV_FILE}" ] || return 0
  local raw
  raw="$(grep -E "^${key}=" "${ENV_FILE}" | head -n 1 | cut -d'=' -f2- || true)"
  raw="${raw%$'\r'}"
  if [[ "${raw}" == \'*\' ]] && [ "${#raw}" -ge 2 ]; then
    raw="${raw:1:${#raw}-2}"
  elif [[ "${raw}" == \"*\" ]] && [ "${#raw}" -ge 2 ]; then
    raw="${raw:1:${#raw}-2}"
  fi
  printf '%s' "${raw}"
}

DOMAIN=""
URL_INPUT=""
UNIT_NAME=""
LOCAL_DOMAIN=""
SUPERUSER_NAME=""
ADMIN_USERNAME=""
ADMIN_PASSWORD=""
EMAIL=""
DNS_PROVIDER=""
INTERNAL_MODE=false
SKIP_DNS_CHECK=false
MARK_WIZARD_COMPLETED=false
FORCE=false
DRY_RUN=false
BREAKGLASS_MODE=""
USER_SUB=""
OWNER_ONLY_MODE=""
COGNITO_ENABLED_MODE=""
COGNITO_REGION=""
COGNITO_POOL_ID=""
COGNITO_DOMAIN=""
COGNITO_CLIENT_ID=""
COGNITO_CLIENT_SECRET=""
COGNITO_ADMIN_GROUP=""
ALB_OIDC_MODE=""
ALB_SIGNER_ARN=""
ALB_ISSUER=""

normalize_url_host() {
  local raw="$1"
  raw="${raw#http://}"
  raw="${raw#https://}"
  raw="${raw%%/*}"
  raw="${raw%%:*}"
  printf '%s' "${raw}" | tr '[:upper:]' '[:lower:]' | tr -d ' '
}

require_arg() {
  if [ -z "${2:-}" ] || [[ "${2}" == --* ]]; then
    log_error "Option $1 requires a value."
    exit 1
  fi
}

usage() {
  cat <<EOF
${BOLD}brainsOS Bring-Your-Own-Domain (BYOD), Local Identity & TLS Configuration${NC}

Usage:
  ./scripts/control/set-domain.sh [OPTIONS]

Options:
  --domain FQDN              External web URL / domain (alias for --url)
  --url URL                  External web access URL or hostname (BRAINSOS_URL, e.g. https://ec2-...amazonaws.com)
  --unit-name NAME           Logical unit display name (BRAINSOS_UNIT_NAME, e.g. "Enterprise Agent Box")
  --local-domain FQDN        Coherent appliance unit FQDN & local mail domain (BRAINSOS_LOCAL_DOMAIN, e.g. jsm.aws.cloud.brainsos.ai)
  --superuser-name NAME      Superuser full display name (BRAINSOS_SUPERUSER_NAME, e.g. "Jane Smith")
  --superuser-username USER  Named superuser username (BRAINSOS_SUPERUSER_USERNAME; 'admin' stays bound to EC2 Instance ID)
  --superuser-password PASS  Named superuser password (or pass via BRAINSOS_NEW_ADMIN_PASSWORD / BRAINSOS_NEW_SUPERUSER_PASSWORD)
  --admin-name NAME          Alias for --superuser-name
  --admin-username USER      Alias for --superuser-username (BRAINSOS_ADMIN_USERNAME)
  --admin-password PASS      Alias for --superuser-password
  --email EMAIL              ACME contact email address for Let's Encrypt / ZeroSSL
  --dns PROVIDER             DNS-01 ACME challenge provider (e.g. 'route53')
  --internal                 Use Caddy's internal private CA (self-signed)
  --mark-wizard-completed    Record completion of the First-Boot Setup Wizard (.brainsos-wizard-completed)
  --breakglass               Enable EC2 Instance-ID Break-Glass admin login (BRAINSOS_BREAKGLASS_ENABLED=true)
  --no-breakglass            Lock EC2 Instance-ID Break-Glass admin login (requires Superuser or BRAINSOS_USER_SUB SSO)
  --user-sub SUB             Bind VM admin access to Cognito owner 'sub' UUID (BRAINSOS_USER_SUB)
  --owner-only               Reject non-owner Cognito subjects (BRAINSOS_OWNER_ONLY=true, default)
  --no-owner-only            Allow non-owner Cognito users as viewers (BRAINSOS_OWNER_ONLY=false)
  --cognito-enabled          Enable Authentik AWS Cognito OIDC federation (AUTH_COGNITO_ENABLED=true)
  --no-cognito               Disable Authentik AWS Cognito OIDC federation (AUTH_COGNITO_ENABLED=false)
  --cognito-region REGION    AWS Cognito region (e.g. us-east-1)
  --cognito-pool-id ID       AWS Cognito User Pool ID (e.g. us-east-1_AbCdEfG)
  --cognito-domain FQDN      Optional Cognito Hosted UI domain
  --cognito-client-id ID     Cognito OAuth2 App Client ID
  --cognito-client-secret S  Cognito OAuth2 App Client Secret
  --cognito-admin-group GRP  Cognito admin group name (default: brainsos-admins)
  --alb-oidc                 Enable zero-double-login AWS ALB x-amzn-oidc-data ES256 verification
  --no-alb-oidc              Disable AWS ALB OIDC pass-through
  --alb-signer-arn ARN       Allowlisted AWS ALB signer ARN
  --alb-issuer URL           Expected HTTPS OIDC issuer URL (AUTH_ALB_ISSUER)
  --skip-dns-check           Skip DNS resolution pre-flight check
  --force                    Proceed even if DNS does not resolve to this instance
  --dry-run                  Simulate configuration changes without writing .env
  -h, --help                 Show this help message

Examples:
  # First-Boot Setup (keep AWS URL with internal CA, set local domain & named superuser):
  ./scripts/control/set-domain.sh --local-domain jsm.aws.cloud.brainsos.ai --superuser-name "Jane Smith" --superuser-username jsm --internal --mark-wizard-completed

  # Public ACME (TLS-ALPN-01 / HTTP-01):
  ./scripts/control/set-domain.sh --domain brainsos.myorg.com --local-domain jsm.myorg.com --email ops@myorg.com

  # Route 53 DNS-01 (wildcard certs via ambient EC2 IAM role):
  ./scripts/control/set-domain.sh --domain brainsos.myorg.com --email ops@myorg.com --dns route53

  # Revert to Caddy internal self-signed CA:
  ./scripts/control/set-domain.sh --domain brainsos.local --internal
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --domain)              require_arg "$1" "${2:-}"; DOMAIN="$2"; shift 2 ;;
    --url)                 require_arg "$1" "${2:-}"; URL_INPUT="$2"; shift 2 ;;
    --unit-name)           require_arg "$1" "${2:-}"; UNIT_NAME="$2"; shift 2 ;;
    --local-domain)        require_arg "$1" "${2:-}"; LOCAL_DOMAIN="$2"; shift 2 ;;
    --superuser-name|--admin-name)       require_arg "$1" "${2:-}"; SUPERUSER_NAME="$2"; shift 2 ;;
    --superuser-username|--admin-username) require_arg "$1" "${2:-}"; ADMIN_USERNAME="$2"; shift 2 ;;
    --superuser-password|--admin-password) require_arg "$1" "${2:-}"; ADMIN_PASSWORD="$2"; shift 2 ;;
    --email)               require_arg "$1" "${2:-}"; EMAIL="$2"; shift 2 ;;
    --dns)                 require_arg "$1" "${2:-}"; DNS_PROVIDER="$2"; shift 2 ;;
    --internal)            INTERNAL_MODE=true; shift ;;
    --mark-wizard-completed) MARK_WIZARD_COMPLETED=true; shift ;;
    --breakglass)          BREAKGLASS_MODE="true"; shift ;;
    --no-breakglass)       BREAKGLASS_MODE="false"; shift ;;
    --user-sub)            require_arg "$1" "${2:-}"; USER_SUB="$2"; shift 2 ;;
    --owner-only)          OWNER_ONLY_MODE="true"; shift ;;
    --no-owner-only)       OWNER_ONLY_MODE="false"; shift ;;
    --cognito-enabled)     COGNITO_ENABLED_MODE="true"; shift ;;
    --no-cognito)          COGNITO_ENABLED_MODE="false"; shift ;;
    --cognito-region)      require_arg "$1" "${2:-}"; COGNITO_REGION="$2"; shift 2 ;;
    --cognito-pool-id)     require_arg "$1" "${2:-}"; COGNITO_POOL_ID="$2"; shift 2 ;;
    --cognito-domain)      require_arg "$1" "${2:-}"; COGNITO_DOMAIN="$2"; shift 2 ;;
    --cognito-client-id)   require_arg "$1" "${2:-}"; COGNITO_CLIENT_ID="$2"; shift 2 ;;
    --cognito-client-secret) require_arg "$1" "${2:-}"; COGNITO_CLIENT_SECRET="$2"; shift 2 ;;
    --cognito-admin-group) require_arg "$1" "${2:-}"; COGNITO_ADMIN_GROUP="$2"; shift 2 ;;
    --alb-oidc)            ALB_OIDC_MODE="true"; shift ;;
    --no-alb-oidc)         ALB_OIDC_MODE="false"; shift ;;
    --alb-signer-arn)      require_arg "$1" "${2:-}"; ALB_SIGNER_ARN="$2"; shift 2 ;;
    --alb-issuer)          require_arg "$1" "${2:-}"; ALB_ISSUER="$2"; shift 2 ;;
    --skip-dns-check)      SKIP_DNS_CHECK=true; shift ;;
    --force)               FORCE=true; shift ;;
    --dry-run)             DRY_RUN=true; shift ;;
    -h|--help)             usage; exit 0 ;;
    *)
      log_error "Unknown option: $1"
      usage
      exit 1
      ;;
  esac
done

if [ -z "${ADMIN_PASSWORD}" ] && [ -n "${BRAINSOS_NEW_SUPERUSER_PASSWORD:-}" ]; then
  ADMIN_PASSWORD="${BRAINSOS_NEW_SUPERUSER_PASSWORD}"
fi
if [ -z "${ADMIN_PASSWORD}" ] && [ -n "${BRAINSOS_NEW_ADMIN_PASSWORD:-}" ]; then
  ADMIN_PASSWORD="${BRAINSOS_NEW_ADMIN_PASSWORD}"
fi
if [ -z "${COGNITO_CLIENT_SECRET}" ] && [ -n "${BRAINSOS_NEW_COGNITO_CLIENT_SECRET:-}" ]; then
  COGNITO_CLIENT_SECRET="${BRAINSOS_NEW_COGNITO_CLIENT_SECRET}"
fi
if [ -z "${SUPERUSER_NAME}" ] && [ -n "${BRAINSOS_SUPERUSER_NAME:-}" ]; then
  SUPERUSER_NAME="${BRAINSOS_SUPERUSER_NAME}"
fi
if [ -z "${UNIT_NAME}" ] && [ -n "${BRAINSOS_UNIT_NAME:-}" ]; then
  UNIT_NAME="${BRAINSOS_UNIT_NAME}"
fi

if [ -n "${URL_INPUT}" ] && [ -z "${DOMAIN}" ]; then
  DOMAIN="${URL_INPUT}"
fi

regex_match() {
  local pattern="$1"
  local value="$2"
  python3 -c 'import re, sys; sys.exit(0 if re.match(sys.argv[1], sys.argv[2]) else 1)' "${pattern}" "${value}"
}

fetch_imds_value() {
  local path="$1"
  command -v curl >/dev/null 2>&1 || return 0
  local tok
  tok="$(curl -s -f -X PUT "http://169.254.169.254/latest/api/token" \
    -H "X-aws-ec2-metadata-token-ttl-seconds: 60" \
    --connect-timeout 1 --max-time 2 2>/dev/null || true)"
  if [ -n "${tok}" ]; then
    curl -s -f -H "X-aws-ec2-metadata-token: ${tok}" \
      "http://169.254.169.254/latest/meta-data/${path}" --connect-timeout 1 --max-time 2 2>/dev/null || true
  fi
}

if [ -z "${DOMAIN}" ]; then
  if [ "${INTERNAL_MODE}" = true ] || [ -n "${UNIT_NAME}" ] || [ -n "${LOCAL_DOMAIN}" ] || [ -n "${SUPERUSER_NAME}" ] || [ -n "${ADMIN_USERNAME}" ] || [ -n "${ADMIN_PASSWORD}" ] || [ -n "${BREAKGLASS_MODE}" ] || [ -n "${USER_SUB}" ] || [ -n "${OWNER_ONLY_MODE}" ] || [ -n "${COGNITO_ENABLED_MODE}" ] || [ -n "${ALB_OIDC_MODE}" ] || [ -n "${ALB_SIGNER_ARN}" ] || [ -n "${ALB_ISSUER}" ]; then
    if [ -f "${ENV_FILE}" ]; then
      CURRENT_URL="$(read_env_key BRAINSOS_URL)"
      CURRENT_DOMAIN="$(read_env_key BRAINSOS_DOMAIN)"
      DOMAIN="${CURRENT_URL:-${CURRENT_DOMAIN:-localhost}}"
    else
      DOMAIN="localhost"
    fi
    if [ -z "${DNS_PROVIDER}" ] && [ -z "${EMAIL}" ]; then
      INTERNAL_MODE=true
    fi
  else
    log_error "Missing required option: --domain <fqdn> (or --url / --local-domain)"
    usage
    exit 1
  fi
fi

DOMAIN="$(normalize_url_host "${DOMAIN}")"

if [ -n "${LOCAL_DOMAIN}" ]; then
  LOCAL_DOMAIN="$(normalize_url_host "${LOCAL_DOMAIN}")"
  if ! regex_match '^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$' "${LOCAL_DOMAIN}"; then
    log_error "Invalid local domain FQDN: '${LOCAL_DOMAIN}'"
    exit 1
  fi
fi

if [ -n "${ADMIN_USERNAME}" ]; then
  ADMIN_USERNAME="$(printf '%s' "${ADMIN_USERNAME}" | tr -d ' ')"
  if ! regex_match '^[a-zA-Z0-9._-]{2,64}$' "${ADMIN_USERNAME}"; then
    log_error "Invalid admin username: '${ADMIN_USERNAME}'"
    exit 1
  fi
fi

# Validate domain syntax
if ! regex_match '^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$' "${DOMAIN}"; then
  if [ "${DOMAIN}" != "localhost" ] && [ "${INTERNAL_MODE}" != true ]; then
    log_error "Invalid fully qualified domain name: '${DOMAIN}'"
    exit 1
  fi
fi

# Determine target TLS mode
if [ "${INTERNAL_MODE}" = true ]; then
  TLS_MODE="internal"
elif [ "${DNS_PROVIDER}" = "route53" ]; then
  TLS_MODE="route53"
else
  TLS_MODE="acme"
fi

if [ "${TLS_MODE}" != "internal" ]; then
  if [ -z "${EMAIL}" ]; then
    log_error "ACME modes (--email) require a valid operator email address for certificate recovery."
    exit 1
  fi
  if ! regex_match '^[^@\s]+@[^@\s]+\.[^@\s]+$' "${EMAIL}"; then
    log_error "Invalid ACME email address: '${EMAIL}'"
    exit 1
  fi
fi

# AWS Route 53 validation
if [ "${TLS_MODE}" = "route53" ]; then
  log_info "Validating AWS Route 53 IAM context..."
  if command -v aws >/dev/null 2>&1; then
    if ! aws sts get-caller-identity >/dev/null 2>&1; then
      log_warn "AWS STS caller identity check failed. Route 53 DNS-01 requires valid AWS credentials or EC2 instance profile."
      if [ "${FORCE}" != true ]; then
        log_error "Aborting. Ensure an instance role with route53 permissions is attached or pass --force."
        exit 1
      fi
    else
      log_success "AWS IAM identity verified for Route 53 DNS-01."
    fi
  else
    log_warn "AWS CLI not found on host; Route 53 validation skipped."
  fi
fi

# DNS pre-flight verification
if [ "${TLS_MODE}" = "acme" ] && [ "${SKIP_DNS_CHECK}" != true ]; then
  log_info "Performing DNS pre-flight resolution check for ${DOMAIN}..."
  RESOLVED_IP="$(python3 -c "import socket, sys
try:
    print(socket.gethostbyname(sys.argv[1]))
except Exception:
    sys.exit(1)" "${DOMAIN}" 2>/dev/null || true)"

  if [ -z "${RESOLVED_IP}" ]; then
    log_warn "Domain '${DOMAIN}' does not resolve to any IPv4 address."
    log_warn "Let's Encrypt / ZeroSSL public issuance requires DNS pointing to this instance."
    if [ "${FORCE}" != true ] && [ "${DRY_RUN}" != true ]; then
      log_error "Please configure DNS A record before requesting ACME certificates, or pass --force."
      exit 1
    fi
  else
    log_info "Domain '${DOMAIN}' resolves to: ${RESOLVED_IP}"

    # Query public IP from IMDSv2
    DETECTED_PUBLIC_IP="$(fetch_imds_value "public-ipv4")"

    if [ -n "${DETECTED_PUBLIC_IP}" ]; then
      if [ "${RESOLVED_IP}" = "${DETECTED_PUBLIC_IP}" ]; then
        log_success "DNS verified: ${DOMAIN} points directly to this EC2 instance (${DETECTED_PUBLIC_IP})."
      else
        log_warn "Domain ${DOMAIN} resolves to ${RESOLVED_IP}, but EC2 public IP is ${DETECTED_PUBLIC_IP}."
        log_warn "If this instance is behind a load balancer or proxy, this may be expected."
        if [ "${FORCE}" != true ] && [ "${DRY_RUN}" != true ]; then
          log_warn "Continuing with internal CA fallback enabled (Caddy will not break on issuance failure)."
        fi
      fi
    fi
  fi
fi

log_info "Configuring brainsOS Domain, Identity & Ingress:"
log_info "  External URL: ${DOMAIN}"
[ -n "${LOCAL_DOMAIN}" ] && log_info "  Local Domain: ${LOCAL_DOMAIN}"
[ -n "${SUPERUSER_NAME}" ] && log_info "  Superuser:    ${SUPERUSER_NAME}"
[ -n "${ADMIN_USERNAME}" ] && log_info "  Admin User:   ${ADMIN_USERNAME}"
[ -n "${ADMIN_PASSWORD}" ] && log_info "  Admin Pass:   [REDACTED - will rotate]"
log_info "  TLS Mode:     ${TLS_MODE}"
[ -n "${EMAIL}" ] && log_info "  ACME Email:   ${EMAIL}"
[ -n "${DNS_PROVIDER}" ] && log_info "  DNS Provider: ${DNS_PROVIDER}"

ENV_CHANGES=(
  "BRAINSOS_URL=${DOMAIN}"
  "BRAINSOS_DOMAIN=${DOMAIN}"
  "AUTHENTIK_COOKIE_DOMAIN="
  "BRAINSOS_TLS_MODE=${TLS_MODE}"
  "NEXTAUTH_URL=https://${DOMAIN}"
)

EFFECTIVE_LOCAL_DOM="$(read_env_key BRAINSOS_LOCAL_DOMAIN)"
[ -z "${EFFECTIVE_LOCAL_DOM}" ] && EFFECTIVE_LOCAL_DOM="$(read_env_key BRAINSOS_MAIL_DOMAIN)"

if [ -n "${LOCAL_DOMAIN}" ]; then
  EFFECTIVE_LOCAL_DOM="${LOCAL_DOMAIN}"
  ENV_CHANGES+=(
    "BRAINSOS_LOCAL_DOMAIN=${LOCAL_DOMAIN}"
    "BRAINSOS_MAIL_DOMAIN=${LOCAL_DOMAIN}"
  )
fi
[ -z "${EFFECTIVE_LOCAL_DOM}" ] && EFFECTIVE_LOCAL_DOM="local.brainsos.ai"

EFFECTIVE_ADMIN_USER="$(read_env_key BRAINSOS_SUPERUSER_USERNAME)"
[ -z "${EFFECTIVE_ADMIN_USER}" ] && EFFECTIVE_ADMIN_USER="$(read_env_key BRAINSOS_ADMIN_USERNAME)"
if [ -n "${ADMIN_USERNAME}" ]; then
  EFFECTIVE_ADMIN_USER="${ADMIN_USERNAME}"
  ENV_CHANGES+=(
    "BRAINSOS_SUPERUSER_USERNAME=${ADMIN_USERNAME}"
    "BRAINSOS_ADMIN_USERNAME=${ADMIN_USERNAME}"
  )
fi
[ -z "${EFFECTIVE_ADMIN_USER}" ] && EFFECTIVE_ADMIN_USER="admin"

if [ -n "${SUPERUSER_NAME}" ]; then
  ENV_CHANGES+=("BRAINSOS_SUPERUSER_NAME=${SUPERUSER_NAME}")
fi
if [ -n "${UNIT_NAME}" ]; then
  ENV_CHANGES+=("BRAINSOS_UNIT_NAME=${UNIT_NAME}")
fi

if [ -n "${LOCAL_DOMAIN}" ] || [ -n "${ADMIN_USERNAME}" ] || [ -n "${SUPERUSER_NAME}" ]; then
  TARGET_ADMIN_EMAIL="${EFFECTIVE_ADMIN_USER}@${EFFECTIVE_LOCAL_DOM}"
  if [[ "${TARGET_ADMIN_EMAIL}" == *.local ]]; then
    TARGET_ADMIN_EMAIL="${EFFECTIVE_ADMIN_USER}@brainsos.ai"
  fi
  NEW_NEXTAUTH_SECRET="$(python3 -c 'import base64, secrets; print(base64.b64encode(secrets.token_bytes(32)).decode())' 2>/dev/null || openssl rand -base64 32)"
  ENV_CHANGES+=(
    "BRAINSOS_SUPERUSER_EMAIL=${TARGET_ADMIN_EMAIL}"
    "BRAINSOS_ADMIN_EMAIL=${TARGET_ADMIN_EMAIL}"
    "AUTHENTIK_BOOTSTRAP_EMAIL=${TARGET_ADMIN_EMAIL}"
    "LANGFUSE_INIT_USER_EMAIL=${TARGET_ADMIN_EMAIL}"
    "NEXTAUTH_SECRET=${NEW_NEXTAUTH_SECRET}"
  )
fi

# Detect EC2 Instance ID strictly to verify passwords NEVER reuse it (#405 HIGH-3)
DETECTED_INSTANCE_ID="$(read_env_key BRAINSOS_INSTANCE_ID)"
if [ -z "${DETECTED_INSTANCE_ID}" ] && [ "${DRY_RUN}" != true ]; then
  DETECTED_INSTANCE_ID="$(fetch_imds_value "instance-id")"
fi

_gen_rand_secret24() {
  python3 -c 'import secrets; print(secrets.token_hex(24))' 2>/dev/null || openssl rand -hex 24
}

EXISTING_BG_PASS="$(read_env_key BRAINSOS_INSTANCE_ADMIN_PASSWORD)"
EXISTING_AK_PASS="$(read_env_key AUTHENTIK_BOOTSTRAP_PASSWORD)"

NEW_BG_SECRET="${BRAINSOS_NEW_BREAKGLASS_SECRET:-}"
if [ -n "${NEW_BG_SECRET}" ] && [ "${NEW_BG_SECRET}" != "${DETECTED_INSTANCE_ID}" ]; then
  ENV_CHANGES+=("BRAINSOS_INSTANCE_ADMIN_PASSWORD=${NEW_BG_SECRET}")
fi

if [ -n "${ADMIN_PASSWORD}" ]; then
  if [ -n "${NEW_BG_SECRET}" ] && [ "${NEW_BG_SECRET}" != "${DETECTED_INSTANCE_ID}" ]; then
    INSTANCE_BOOTSTRAP_PASS="${NEW_BG_SECRET}"
  elif [ -n "${EXISTING_BG_PASS}" ] && [ "${#EXISTING_BG_PASS}" -ge 16 ] && [ "${EXISTING_BG_PASS}" != "${DETECTED_INSTANCE_ID}" ]; then
    INSTANCE_BOOTSTRAP_PASS="${EXISTING_BG_PASS}"
  else
    INSTANCE_BOOTSTRAP_PASS="$(_gen_rand_secret24)"
  fi

  if [ -n "${EXISTING_AK_PASS}" ] && [ "${#EXISTING_AK_PASS}" -ge 16 ] && [ "${EXISTING_AK_PASS}" != "${DETECTED_INSTANCE_ID}" ]; then
    AK_BOOTSTRAP_PASS="${EXISTING_AK_PASS}"
  else
    AK_BOOTSTRAP_PASS="$(_gen_rand_secret24)"
  fi

  ENV_CHANGES+=(
    "BRAINSOS_SUPERUSER_PASSWORD=${ADMIN_PASSWORD}"
    "BRAINSOS_ADMIN_PASSWORD=${ADMIN_PASSWORD}"
    "BRAINSOS_INSTANCE_ADMIN_PASSWORD=${INSTANCE_BOOTSTRAP_PASS}"
    "AUTHENTIK_BOOTSTRAP_PASSWORD=${AK_BOOTSTRAP_PASS}"
    "ADMIN_MAIL_PASSWORD=${ADMIN_PASSWORD}"
    "OPERATOR_MAIL_PASSWORD=${ADMIN_PASSWORD}"
    "LANGFUSE_INIT_USER_PASSWORD=${ADMIN_PASSWORD}"
  )
elif [ -n "${EXISTING_AK_PASS}" ] && [ -n "${DETECTED_INSTANCE_ID}" ] && [ "${EXISTING_AK_PASS}" = "${DETECTED_INSTANCE_ID}" ]; then
  ENV_CHANGES+=("AUTHENTIK_BOOTSTRAP_PASSWORD=$(_gen_rand_secret24)")
fi

if [ "${TLS_MODE}" = "route53" ]; then
  ENV_CHANGES+=("ACME_DNS_PROVIDER=route53")
  ENV_CHANGES+=("ACME_EMAIL=${EMAIL}")
elif [ "${TLS_MODE}" = "acme" ]; then
  ENV_CHANGES+=("ACME_DNS_PROVIDER=")
  ENV_CHANGES+=("ACME_EMAIL=${EMAIL}")
else
  ENV_CHANGES+=("ACME_DNS_PROVIDER=")
fi

if [ "${MARK_WIZARD_COMPLETED}" = true ]; then
  ENV_CHANGES+=("BRAINSOS_WIZARD_COMPLETED=true")
fi

EFFECTIVE_USER_SUB="${USER_SUB:-$(read_env_key BRAINSOS_USER_SUB)}"
EFFECTIVE_COGNITO_ENABLED="${COGNITO_ENABLED_MODE:-$(read_env_key AUTH_COGNITO_ENABLED)}"
EFFECTIVE_ALB_OIDC="${ALB_OIDC_MODE:-$(read_env_key AUTH_ALB_OIDC_ENABLED)}"
EFFECTIVE_BREAKGLASS="${BREAKGLASS_MODE:-$(read_env_key BRAINSOS_BREAKGLASS_ENABLED)}"
[ -z "${EFFECTIVE_BREAKGLASS}" ] && EFFECTIVE_BREAKGLASS="true"

if [ "${EFFECTIVE_BREAKGLASS}" = "false" ]; then
  HAS_NAMED_SU=false
  if [ -n "${EFFECTIVE_ADMIN_USER}" ] && [ "${EFFECTIVE_ADMIN_USER}" != "admin" ] && [ "${EFFECTIVE_ADMIN_USER}" != "akadmin" ]; then
    HAS_NAMED_SU=true
  fi
  HAS_OWNER_SSO=false
  if [ -n "${EFFECTIVE_USER_SUB}" ] && { [ "${EFFECTIVE_COGNITO_ENABLED}" = "true" ] || [ "${EFFECTIVE_ALB_OIDC}" = "true" ]; }; then
    HAS_OWNER_SSO=true
  fi
  if [ "${HAS_NAMED_SU}" != true ] && [ "${HAS_OWNER_SSO}" != true ]; then
    log_error "Refusing to set BRAINSOS_BREAKGLASS_ENABLED=false without a named Superuser (--superuser-username) or owner-bound Cognito/ALB SSO (--user-sub)."
    exit 1
  fi
fi

[ -n "${BREAKGLASS_MODE}" ] && ENV_CHANGES+=("BRAINSOS_BREAKGLASS_ENABLED=${BREAKGLASS_MODE}")
[ -n "${USER_SUB}" ] && ENV_CHANGES+=("BRAINSOS_USER_SUB=${USER_SUB}")
[ -n "${OWNER_ONLY_MODE}" ] && ENV_CHANGES+=("BRAINSOS_OWNER_ONLY=${OWNER_ONLY_MODE}")
[ -n "${COGNITO_ENABLED_MODE}" ] && ENV_CHANGES+=("AUTH_COGNITO_ENABLED=${COGNITO_ENABLED_MODE}")
[ -n "${COGNITO_REGION}" ] && ENV_CHANGES+=("AUTH_COGNITO_REGION=${COGNITO_REGION}")
[ -n "${COGNITO_POOL_ID}" ] && ENV_CHANGES+=("AUTH_COGNITO_USER_POOL_ID=${COGNITO_POOL_ID}")
[ -n "${COGNITO_DOMAIN}" ] && ENV_CHANGES+=("AUTH_COGNITO_DOMAIN=${COGNITO_DOMAIN}")
[ -n "${COGNITO_CLIENT_ID}" ] && ENV_CHANGES+=("AUTH_COGNITO_CLIENT_ID=${COGNITO_CLIENT_ID}")
[ -n "${COGNITO_CLIENT_SECRET}" ] && ENV_CHANGES+=("AUTH_COGNITO_CLIENT_SECRET=${COGNITO_CLIENT_SECRET}")
[ -n "${COGNITO_ADMIN_GROUP}" ] && ENV_CHANGES+=("AUTH_COGNITO_ADMIN_GROUP=${COGNITO_ADMIN_GROUP}")
[ -n "${ALB_OIDC_MODE}" ] && ENV_CHANGES+=("AUTH_ALB_OIDC_ENABLED=${ALB_OIDC_MODE}")
[ -n "${ALB_SIGNER_ARN}" ] && ENV_CHANGES+=("AUTH_ALB_SIGNER_ARN=${ALB_SIGNER_ARN}")
[ -n "${ALB_ISSUER}" ] && ENV_CHANGES+=("AUTH_ALB_ISSUER=${ALB_ISSUER}")

CLOUD_CFG_DIR="${BRAINSOS_CLOUD_CFG_DIR:-/etc/cloud/cloud.cfg.d}"
HOSTS_FILE="${BRAINSOS_HOSTS_FILE:-/etc/hosts}"
WIZARD_FLAG="${REPO_ROOT}/.brainsos-wizard-completed"

if [ "${DRY_RUN}" = true ]; then
  log_info "[DRY-RUN] Would apply the following environment updates to ${ENV_FILE}:"
  for line in "${ENV_CHANGES[@]}"; do
    case "${line}" in
      *PASSWORD=*|*SECRET=*)
        echo -e "  ${YELLOW}${line%%=*}=[REDACTED]${NC}"
        ;;
      *)
        echo -e "  ${YELLOW}${line}${NC}"
        ;;
    esac
  done
  if [ -n "${LOCAL_DOMAIN}" ]; then
    SHORT_HOST="${LOCAL_DOMAIN%%.*}"
    log_info "[DRY-RUN] Would set OS hostname via hostnamectl set-hostname ${LOCAL_DOMAIN}"
    log_info "[DRY-RUN] Would update ${HOSTS_FILE} with: 127.0.1.1 ${LOCAL_DOMAIN} ${SHORT_HOST}"
    log_info "[DRY-RUN] Would write ${CLOUD_CFG_DIR}/99-brainsos-hostname.cfg (preserve_hostname: true)"
  fi
  if [ "${MARK_WIZARD_COMPLETED}" = true ]; then
    log_info "[DRY-RUN] Would write ${WIZARD_FLAG}"
  fi
  log_info "[DRY-RUN] Would execute: ${REPO_ROOT}/scripts/control/reload-env.sh --no-urls"
  log_info "[DRY-RUN] Would execute: ${REPO_ROOT}/scripts/setup/setup-portal.sh"
  log_success "[DRY-RUN] Domain configuration simulation complete."
  exit 0
fi

if [ ! -f "${ENV_FILE}" ]; then
  log_error "Environment file not found: ${ENV_FILE}. Run make env or make setup first."
  exit 1
fi

log_info "Updating .env configuration..."
"${ENV_UPSERT}" --file "${ENV_FILE}" \
  --section "Domain & Ingress Settings (configured via set-domain.sh)" \
  "${ENV_CHANGES[@]}"
log_success "Updated ${ENV_FILE}."

# Synchronize Linux OS 'admin' and Superuser accounts (#332)
sync_linux_admin_accounts() {
  if [ "$(uname -s)" != "Linux" ]; then
    return 0
  fi
  local sudo_prefix=""
  if [ "$(id -u)" -ne 0 ]; then
    if command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
      sudo_prefix="sudo -n"
    else
      return 0
    fi
  fi

  local su_user="${EFFECTIVE_ADMIN_USER:-}"
  local su_pass="${ADMIN_PASSWORD:-}"

  if ! id -u admin >/dev/null 2>&1; then
    ${sudo_prefix} useradd -m -s /bin/bash admin 2>/dev/null || true
  fi
  ${sudo_prefix} usermod -aG sudo,docker admin 2>/dev/null || ${sudo_prefix} usermod -aG sudo admin 2>/dev/null || true
  if command -v passwd >/dev/null 2>&1; then
    ${sudo_prefix} passwd -l admin 2>/dev/null || true
  fi
  if [ -d /home/admin ]; then
    grep -qF "cd ${REPO_ROOT}" /home/admin/.bashrc 2>/dev/null || printf '\ncd %s 2>/dev/null || true\n' "${REPO_ROOT}" | ${sudo_prefix} tee -a /home/admin/.bashrc >/dev/null 2>&1 || true
    ${sudo_prefix} chown -R admin:admin /home/admin 2>/dev/null || true
  fi

  if [ -n "${su_user}" ] && [ "${su_user}" != "admin" ] && [ "${su_user}" != "root" ]; then
    if ! id -u "${su_user}" >/dev/null 2>&1; then
      ${sudo_prefix} useradd -m -s /bin/bash "${su_user}" 2>/dev/null || true
    fi
    ${sudo_prefix} usermod -aG sudo,docker "${su_user}" 2>/dev/null || ${sudo_prefix} usermod -aG sudo "${su_user}" 2>/dev/null || true
    if [ -n "${su_pass}" ] && command -v chpasswd >/dev/null 2>&1; then
      printf '%s:%s\n' "${su_user}" "${su_pass}" | ${sudo_prefix} chpasswd 2>/dev/null || true
    fi
    if [ -d "/home/${su_user}" ]; then
      grep -qF "cd ${REPO_ROOT}" "/home/${su_user}/.bashrc" 2>/dev/null || printf '\ncd %s 2>/dev/null || true\n' "${REPO_ROOT}" | ${sudo_prefix} tee -a "/home/${su_user}/.bashrc" >/dev/null 2>&1 || true
      ${sudo_prefix} chown -R "${su_user}:${su_user}" "/home/${su_user}" 2>/dev/null || true
    fi
  fi

  if [ -d /etc/sudoers.d ]; then
    {
      echo "# Managed by brainsOS set-domain.sh (#332)"
      echo "admin ALL=(ALL:ALL) ALL"
      if [ -n "${su_user}" ] && [ "${su_user}" != "admin" ] && [ "${su_user}" != "root" ]; then
        echo "${su_user} ALL=(ALL:ALL) ALL"
      fi
    } | ${sudo_prefix} tee /etc/sudoers.d/90-brainsos-admin >/dev/null 2>&1 || true
    ${sudo_prefix} chmod 0440 /etc/sudoers.d/90-brainsos-admin 2>/dev/null || true
  fi
  log_success "Synchronized Linux OS 'admin' and '${su_user}' accounts with sudo/docker access."
}

sync_linux_admin_accounts

# Apply reboot-persistent OS hostname & cloud-init preserve_hostname (#332)
if [ -n "${LOCAL_DOMAIN}" ]; then
  SHORT_HOST="${LOCAL_DOMAIN%%.*}"
  log_info "Configuring reboot-persistent OS hostname: ${LOCAL_DOMAIN} (short: ${SHORT_HOST})..."
  if command -v hostnamectl >/dev/null 2>&1; then
    hostnamectl set-hostname "${LOCAL_DOMAIN}" 2>/dev/null || sudo -n hostnamectl set-hostname "${LOCAL_DOMAIN}" 2>/dev/null || hostname "${LOCAL_DOMAIN}" 2>/dev/null || log_warn "Could not set live hostname via hostnamectl (insufficient privileges or container environment)."
  fi

  # Write /etc/cloud/cloud.cfg.d/99-brainsos-hostname.cfg (preserve_hostname: true)
  if [ -d "${CLOUD_CFG_DIR}" ] || [ -n "${BRAINSOS_CLOUD_CFG_DIR:-}" ]; then
    mkdir -p "${CLOUD_CFG_DIR}" 2>/dev/null || sudo -n mkdir -p "${CLOUD_CFG_DIR}" 2>/dev/null || true
    if [ -w "${CLOUD_CFG_DIR}" ]; then
      printf "# Managed by brainsOS set-domain.sh (#332)\npreserve_hostname: true\n" > "${CLOUD_CFG_DIR}/99-brainsos-hostname.cfg"
      log_success "Wrote ${CLOUD_CFG_DIR}/99-brainsos-hostname.cfg (preserve_hostname: true)."
    elif command -v sudo >/dev/null 2>&1; then
      printf "# Managed by brainsOS set-domain.sh (#332)\npreserve_hostname: true\n" | sudo -n tee "${CLOUD_CFG_DIR}/99-brainsos-hostname.cfg" >/dev/null 2>&1 && \
        log_success "Wrote ${CLOUD_CFG_DIR}/99-brainsos-hostname.cfg (preserve_hostname: true)." || \
        log_warn "Could not write ${CLOUD_CFG_DIR}/99-brainsos-hostname.cfg."
    fi
  fi

  # Update /etc/hosts with 127.0.1.1 <fqdn> <short-host> atomically
  update_hosts_entry() {
    local prefix_cmd="${1:-}"
    ${prefix_cmd} python3 - "${HOSTS_FILE}" "${LOCAL_DOMAIN}" "${SHORT_HOST}" <<'PYEOF' 2>/dev/null || return 1
import os, sys, tempfile
hosts_path, fqdn, short_host = sys.argv[1], sys.argv[2], sys.argv[3]
entry = f"127.0.1.1\t{fqdn} {short_host}"
with open(hosts_path, "r", encoding="utf-8") as f:
    lines = f.read().splitlines()
new_lines = []
replaced = False
for line in lines:
    if line.strip().startswith("127.0.1.1"):
        if not replaced:
            new_lines.append(entry)
            replaced = True
    else:
        new_lines.append(line)
if not replaced:
    new_lines.append(entry)
content = "\n".join(new_lines) + "\n"
# Stage and rename within the same directory for atomic replacement.
hosts_dir = os.path.dirname(os.path.abspath(hosts_path)) or "."
fd, tmp_path = tempfile.mkstemp(prefix=".hosts.tmp.", dir=hosts_dir)
try:
    os.chmod(tmp_path, 0o644)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(content)
    os.replace(tmp_path, hosts_path)
except Exception:
    try:
        os.unlink(tmp_path)
    except OSError:
        pass
    raise
PYEOF
  }

  if [ -f "${HOSTS_FILE}" ]; then
    update_hosts_entry || true
    if ! grep -qF "${LOCAL_DOMAIN}" "${HOSTS_FILE}" 2>/dev/null && command -v sudo >/dev/null 2>&1; then
      update_hosts_entry "sudo -n" || true
    fi
    if grep -qF "${LOCAL_DOMAIN}" "${HOSTS_FILE}" 2>/dev/null; then
      log_success "Updated ${HOSTS_FILE} with 127.0.1.1 ${LOCAL_DOMAIN} ${SHORT_HOST}."
    fi
  fi
fi

# Rebuild portal bundle for the new hostname so client-side API routing matches
if [ -x "${REPO_ROOT}/scripts/setup/setup-portal.sh" ]; then
  log_info "Rebuilding portal bundle for ${DOMAIN}..."
  "${REPO_ROOT}/scripts/setup/setup-portal.sh" || log_warn "Portal build encountered a warning."
fi

# Reload environment and restart Caddy ingress
log_info "Reloading Caddy ingress gateway & synchronizing credentials..."
RELOAD_ENV_SKIP_PULL=true "${REPO_ROOT}/scripts/control/reload-env.sh" --no-urls

# Synchronize LiteLLM proxy_admin privileges for both admin and Superuser (#332)
if [ -x "${REPO_ROOT}/scripts/setup/setup-litellm-sso.sh" ]; then
  log_info "Synchronizing LiteLLM proxy_admin SSO roles for admin & superuser..."
  "${REPO_ROOT}/scripts/setup/setup-litellm-sso.sh" || true
fi

# Refresh high-contrast Welcome Email in administrator & superuser Maildirs (#332)
if [ -f "${REPO_ROOT}/scripts/control/send-welcome-email.py" ]; then
  python3 "${REPO_ROOT}/scripts/control/send-welcome-email.py" --repo-root "${REPO_ROOT}" >/dev/null 2>&1 || true
fi

if [ "${MARK_WIZARD_COMPLETED}" = true ]; then
  date -u +"%Y-%m-%dT%H:%M:%SZ" > "${WIZARD_FLAG}"
  chmod 644 "${WIZARD_FLAG}" 2>/dev/null || true
  log_success "Marked First-Boot Setup Wizard completed (${WIZARD_FLAG})."
fi

# Surface current URLs and TLS certificate status
echo ""
"${REPO_ROOT}/scripts/control/show-urls.sh" --portal

cat <<SUMMARY

================================================================================
 ${GREEN}${BOLD}Domain & Appliance Identity Configuration Complete${NC}
--------------------------------------------------------------------------------
 External URL: https://${DOMAIN}/
 Local Domain: ${EFFECTIVE_LOCAL_DOM}
 Admin User:   ${EFFECTIVE_ADMIN_USER} (${EFFECTIVE_ADMIN_USER}@${EFFECTIVE_LOCAL_DOM})
 TLS Mode:     ${TLS_MODE}
 ACME Email:   ${EMAIL:-none}

 Note: If public ACME certificate issuance takes a few moments or fails,
 Caddy will seamlessly continue serving the internal self-signed certificate.
 You can check certificate status anytime with:
   make urls
================================================================================

SUMMARY
