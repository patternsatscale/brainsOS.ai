#!/usr/bin/env bash
# ==============================================================================
# brainsOS: Service URL & Credential Directory (show-urls.sh)
#
# Displays all active service URLs, ports, usernames, and passwords from .env,
# and automatically checks / synchronizes local domain mappings in /etc/hosts.
# ==============================================================================

set -euo pipefail

# Visual styling & logging (sourced from scripts/lib/common.sh with standalone inline fallback)
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_COMMON_LIB="${SCRIPT_DIR}/../lib/common.sh"
if [ -f "${_COMMON_LIB}" ]; then
  # shellcheck source=../lib/common.sh
  . "${_COMMON_LIB}"
  REPO_ROOT="$(brainsos_resolve_repo_root "${SCRIPT_DIR}")"
else
  BOLD="\033[1m"
  RED="\033[0;31m"
  NC="\033[0m"
  log_error() { echo -e "${RED}[ERROR]${NC} $*" >&2; }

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

ENV_FILE="${REPO_ROOT}/.env"

if [ ! -f "${ENV_FILE}" ]; then
  log_error "No .env file found at ${ENV_FILE}."
  echo -e "Run ${BOLD}make env${NC} or ${BOLD}make setup${NC} first to bootstrap your environment."
  exit 1
fi

APPLY_HOSTS=false
NO_HOSTS=false
MASK_SECRETS=false
PORTAL_ONLY=false

show_help() {
  echo -e "${BOLD}brainsOS Service URL & Credential Directory${NC}"
  echo ""
  echo "Usage:"
  echo "  $0 [options]"
  echo ""
  echo "Options:"
  echo "  --portal          Show only the unified portal URL and single sign-on credentials"
  echo "  --apply-hosts     Automatically apply missing /etc/hosts mappings (requires sudo)"
  echo "  --no-hosts        Skip checking or updating /etc/hosts"
  echo "  --mask-secrets    Mask passwords and API tokens in output"
  echo "  -h, --help        Show this help documentation"
  echo ""
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --portal|--portal-only)
      PORTAL_ONLY=true
      shift
      ;;
    --apply-hosts)
      APPLY_HOSTS=true
      shift
      ;;
    --no-hosts)
      NO_HOSTS=true
      shift
      ;;
    --mask-secrets)
      MASK_SECRETS=true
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

# Execute formatting and extraction via Python helper
ENV_FILE="${ENV_FILE}" \
MASK_SECRETS="${MASK_SECRETS}" \
NO_HOSTS="${NO_HOSTS}" \
APPLY_HOSTS="${APPLY_HOSTS}" \
PORTAL_ONLY="${PORTAL_ONLY}" \
python3 - << 'EOF'
import datetime
import os
import re
import subprocess
import sys
import tempfile

env_file = os.environ["ENV_FILE"]
mask_secrets = (os.environ.get("MASK_SECRETS", "false").lower() == "true")
no_hosts = (os.environ.get("NO_HOSTS", "false").lower() == "true")
apply_hosts = (os.environ.get("APPLY_HOSTS", "false").lower() == "true")
portal_only = (os.environ.get("PORTAL_ONLY", "false").lower() == "true")

env = {}
with open(env_file, "r", encoding="utf-8") as f:
    for line in f:
        line_s = line.strip()
        if not line_s or line_s.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        env[k.strip()] = v.rstrip("\r\n").strip('"\'')

domain = env.get("BRAINSOS_DOMAIN", "brainsos.local")
mail_env_val = env.get("BRAINSOS_MAIL_DOMAIN", "").strip()
if not mail_env_val or mail_env_val == domain:
    mail_web_host = f"mail.{domain}"
    email_account_domain = domain
else:
    mail_web_host = mail_env_val
    email_account_domain = mail_env_val if not mail_env_val.startswith("mail.") else domain
mail_domain = mail_web_host

admin_pass = env.get("BRAINSOS_ADMIN_PASSWORD", "")
caddy_http = env.get("CADDY_HTTP_PORT", "80")
caddy_https = env.get("CADDY_HTTPS_PORT", "443")
code_port = env.get("CODE_SERVER_PORT", "8443")
code_user = env.get("OPERATOR_USER", "operator")
code_pass = env.get("CODE_SERVER_PASSWORD") or admin_pass or "(unset)"

litellm_port = env.get("LITELLM_PORT", "4000")
litellm_key = env.get("LITELLM_MASTER_KEY") or "(unset)"
litellm_db_user = env.get("LITELLM_DB_USER", "litellm")
litellm_db_pass = env.get("LITELLM_DB_PASSWORD") or "(unset)"
litellm_db_port = env.get("LITELLM_DB_PORT", "5432")

sogo_port = env.get("SOGO_PORT", "20000")
mail_smtp_port = env.get("MAIL_SMTP_PORT", "10025")
mail_imap_port = env.get("MAIL_IMAP_PORT", "10143")

admin_mail_pass = env.get("ADMIN_MAIL_PASSWORD") or "(unset)"
op_mail_pass = env.get("OPERATOR_MAIL_PASSWORD") or "(unset)"
terra_mail_pass = env.get("TERRASTELLA_MAIL_PASSWORD") or "(unset)"
marvin_mail_pass = env.get("MARVIN_MAIL_PASSWORD") or "(unset)"
bawt_mail_pass = env.get("BAWTFORD_MAIL_PASSWORD") or "(unset)"
ping_mail_pass = env.get("PING_MAIL_PASSWORD") or "(unset)"

hermes_runner_port = env.get("HERMES_RUNNER_PORT", "8642")
openai_runner_port = env.get("OPENAI_RUNNER_PORT", "8002")
agent_queue_port = env.get("AGENT_QUEUE_PORT", "8000")

langfuse_port = env.get("LANGFUSE_PORT", "3001")
langfuse_user = env.get("LANGFUSE_INIT_USER_EMAIL") or env.get("BRAINSOS_ADMIN_EMAIL") or f"admin@{domain}"
langfuse_pass = env.get("LANGFUSE_INIT_USER_PASSWORD") or admin_pass or "(unset)"

def _resolve_telemetry_backends(file_env):
    disabled = {"false", "0", "no", "off", "disabled"}
    raw_lens = os.environ.get("LENS_ENABLED") if "LENS_ENABLED" in os.environ else file_env.get("LENS_ENABLED", "true")
    raw_lf = os.environ.get("LANGFUSE_ENABLED") if "LANGFUSE_ENABLED" in os.environ else file_env.get("LANGFUSE_ENABLED", "true")
    raw_be = os.environ.get("BRAINSOS_TELEMETRY_BACKEND") if "BRAINSOS_TELEMETRY_BACKEND" in os.environ else file_env.get("BRAINSOS_TELEMETRY_BACKEND", "dual")
    lens_flag = (raw_lens or "true").strip().lower() not in disabled
    lf_flag = (raw_lf or "true").strip().lower() not in disabled
    backend = (raw_be or "").strip().lower()
    if backend in {"none", "off", "disabled", "false", "0"}:
        return False, False
    if backend == "lens":
        return lens_flag, False
    if backend == "langfuse":
        return False, lf_flag
    if "," in backend:
        toks = {t.strip() for t in backend.split(",") if t.strip()}
        if not toks:
            return lens_flag, lf_flag
        if toks <= {"none", "off", "disabled"}:
            return False, False
        return (bool(toks & {"lens", "dual", "both", "all"}) and lens_flag), (bool(toks & {"langfuse", "dual", "both", "all"}) and lf_flag)
    return lens_flag, lf_flag

lens_active, langfuse_active = _resolve_telemetry_backends(env)

egress_port = env.get("TOOL_EGRESS_WEB_PORT", "8081")
egress_pass = env.get("TOOL_EGRESS_WEB_PASSWORD") or admin_pass or "(unset)"

def mask(val):
    if not val:
        return "(none)"
    if not mask_secrets:
        return val
    if len(val) <= 6:
        return "******"
    return val[:3] + "..." + val[-3:]

BOLD = "\033[1m"
CYAN = "\033[0;36m"
GREEN = "\033[0;32m"
BLUE = "\033[0;34m"
YELLOW = "\033[1;33m"
RED = "\033[0;31m"
DIM = "\033[2m"
NC = "\033[0m"

tls_mode = env.get("BRAINSOS_TLS_MODE", "internal")

def get_certificate_info(target_domain, port=443):
    try:
        import ssl, socket
        ctx = ssl.create_default_context()
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        with socket.create_connection(("127.0.0.1", int(port)), timeout=0.8) as sock:
            with ctx.wrap_socket(sock, server_hostname=target_domain) as ssock:
                der = ssock.getpeercert(binary_form=True)
                pem = ssl.DER_cert_to_PEM_cert(der)
                p = subprocess.run(["openssl", "x509", "-noout", "-issuer"], input=pem, text=True, capture_output=True)
                issuer_line = p.stdout.strip()
                if "Caddy Local Authority" in issuer_line:
                    return "internal_ca", issuer_line
                elif any(ca in issuer_line for ca in ["Let's Encrypt", "ZeroSSL", "ISRG", "DigiCert", "Sectigo"]):
                    return "public_acme", issuer_line
                return "other", issuer_line
    except Exception:
        return "unreachable", ""

cert_type, issuer_info = get_certificate_info(domain, caddy_https)
acme_fallback_active = (tls_mode in ("acme", "route53") and cert_type == "internal_ca")

if tls_mode in ("acme", "route53"):
    if cert_type == "internal_ca":
        tls_display = f"{YELLOW}⚠️  Self-Signed Fallback (ACME pending/failed){NC}"
    elif cert_type == "public_acme":
        tls_display = f"{GREEN}✅ Public CA ({issuer_info}){NC}"
    elif cert_type == "unreachable":
        tls_display = f"{DIM}Caddy not responding on {caddy_https}{NC}"
    else:
        tls_display = f"{CYAN}{issuer_info}{NC}"
else:
    tls_display = f"{DIM}Self-Signed (Internal CA) | Trust: /system/ca.crt{NC}"

sep_line = f"{CYAN}{'═' * 115}{NC}"
sub_line = f"{DIM}{'─' * 115}{NC}"

def print_row(name, pub_url, local_url, auth_info=""):
    print(f"{BOLD}{name:<28}{NC} {CYAN}{pub_url:<34}{NC} {DIM}{local_url:<24}{NC} {YELLOW}{auth_info}{NC}")

if portal_only:
    print(sep_line)
    print(f"{CYAN}{BOLD}  brainsOS Appliance Portal Gateway{NC}")
    print(f"{DIM}  Target Domain: {BOLD}{domain}{DIM} | TLS: {BOLD}{tls_mode}{DIM} ({tls_display}{DIM}) | Config: {env_file}{NC}")
    print(sep_line)
    print(f"  {BOLD}Portal URL:{NC}              {CYAN}https://{domain}/{NC}  {DIM}(or http://localhost:{caddy_http}/){NC}")
    print(f"  {BOLD}TLS Security:{NC}            {tls_display}")
    print(f"  {BOLD}Username:{NC}                {GREEN}admin{NC} {DIM}(or akadmin / operator){NC}")
    print(f"  {BOLD}Password:{NC}                {YELLOW}{admin_pass if not mask_secrets else mask(admin_pass)}{NC}")
    if acme_fallback_active:
        print(f"  {YELLOW}{BOLD}Notice:{NC}                  {YELLOW}ACME issuance in progress or failed. Caddy is serving internal-CA cert.{NC}")
        print(f"                            {DIM}Inspect ACME logs: docker compose logs caddy{NC}")
    print(sep_line)
    print(f"{DIM}  Authentik SSO provides seamless single sign-on across all platform subsystems:{NC}")
    print(f"{DIM}  - Operator IDE (VS Code)       https://{domain}/editor/{NC}")
    print(f"{DIM}  - Webmail (SOGo Groupware)     https://{domain}/mail/{NC}")
    print(f"{DIM}  - LiteLLM Admin UI             https://{domain}/proxy/ui{NC}")
    if lens_active:
        print(f"{DIM}  - LiteLLM Lens (Telemetry)     https://{domain}/proxy/ui/?page=lens{NC}")
    if langfuse_active:
        print(f"{DIM}  - Langfuse Distributed Traces  https://langfuse.{domain}/{NC}")
    print(sep_line)
    print("")

    required_hosts = [domain]
else:
    print(sep_line)
    print(f"{CYAN}{BOLD}  brainsOS Platform Service Directory & Ingress Gateway{NC}")
    print(f"{DIM}  Target Domain: {BOLD}{domain}{DIM} | TLS: {BOLD}{tls_mode}{DIM} ({tls_display}{DIM}) | Email Host: {BOLD}{mail_domain}{NC}")
    if acme_fallback_active:
        print(f"  {YELLOW}{BOLD}⚠️  TLS Warning:{NC} {YELLOW}Configured for public ACME ({tls_mode}), but Caddy is currently serving{NC}")
        print(f"  {YELLOW}the self-signed internal CA fallback (no outage). Check: docker compose logs caddy{NC}")
    print(sep_line)
    print(f"{BOLD}{'SERVICE':<28} {'PUBLIC / LAN URL':<34} {'LOCALHOST FALLBACK':<24} {'CREDENTIALS / AUTH'}{NC}")
    print(sub_line)

    # Section 1: Ingress & UX (L7 Web Interfaces - Unified Single-Origin Path Topology)
    print_row("BrainsOS Thin-Spine Portal", f"https://{domain}/ (or local.brainsos.ai/)", f"http://localhost:{caddy_http}", "(public portal)")
    authentik_port = os.getenv("AUTHENTIK_PORT", "9002")
    print_row("Authentik SSO Ingress", f"https://{domain}/auth/", f"http://localhost:{authentik_port}", "user: operator (Authentik IdP)")
    print_row("Operator IDE (VS Code)", f"https://{domain}/editor/", f"http://localhost:{code_port}", "SSO Authentik (AUTH: none)")
    print_row("Webmail & SOGo Groupware", f"https://{domain}/mail/", f"http://localhost:{sogo_port}", f"SSO Authentik (Trusted Proxy)")
    print_row("LiteLLM Proxy Admin UI", f"https://{domain}/proxy/ui", f"http://localhost:{litellm_port}/ui", f"SSO Authentik (Injected Key)")
    print_row("External AI Gateway (API)", f"https://api.{domain}/v1", f"http://localhost:{litellm_port}/v1", "Bearer sk-... (virtual key only)")
    if lens_active:
        print_row("LiteLLM Lens (Telemetry)", f"https://{domain}/proxy/ui/?page=lens", f"http://localhost:{litellm_port}/ui/?page=lens", "SSO Authentik (Injected Key)")
    if langfuse_active:
        print_row("Langfuse Observability", f"https://langfuse.{domain}/", f"http://localhost:{langfuse_port}", "SSO Authentik (forward-auth)")
    print_row("Tool Egress Proxy (mitm)", f"https://{domain}/efw/", f"http://localhost:{egress_port}", "SSO Authentik (forward-auth)")
    # compose.agents.yml maps host 127.0.0.1:${HERMES_RUNNER_WEB_PORT:-8787} -> container port 9119.
    print_row("Hermes Runner WebUI", f"https://{domain}/runner/", "http://localhost:8787", "SSO Authentik (forward-auth)")
    print_row("NVIDIA DGX Telemetry", f"https://{domain}/dgx/", "http://localhost:11001", "(system metrics)")

    print(sub_line)
    # Section 2: Cognitive Compute & Agent Runners (L2 Internal IPC & Worker)
    print_row("Shared Hermes Runner (IPC)", "-", f"http://127.0.0.1:{hermes_runner_port}/v1", "(stateless runner)")
    print_row("OpenAI SDK Runner (IPC)", "-", f"http://127.0.0.1:{openai_runner_port}/v1", "(stateless runner)")
    print_row("Agent Queue & Webhook", "-", f"http://127.0.0.1:{agent_queue_port}/api/v1", "(async mail daemon)")

    print(sub_line)
    # Section 3: Multi-Agent Fleet & Communications (Tenant Personas & Mailboxes)
    print_row("Terrastella (Primary Ops)", f"terrastella@{email_account_domain}", "-", f"pass: {mask(terra_mail_pass)}")
    print_row("Marvin (Sports Analytics)", f"marvin@{email_account_domain}", "-", f"pass: {mask(marvin_mail_pass)}")
    print_row("Bawtford (Creative Director)", f"bawtford@{email_account_domain}", "-", f"pass: {mask(bawt_mail_pass)}")
    print_row("Ping (Auto-Responder)", f"ping@{email_account_domain}", "-", f"pass: {mask(ping_mail_pass)}")
    print_row("Operator Mailbox", f"operator@{email_account_domain}", "-", f"pass: {mask(op_mail_pass)}")
    print_row("Admin Mailbox", f"admin@{email_account_domain}", "-", f"pass: {mask(admin_mail_pass)}")

    print(sub_line)
    # Section 4: Mail & Persistence Protocols (L4 Storage)
    print_row("Postfix SMTP Relay", f"smtp://{domain}:{mail_smtp_port}", f"127.0.0.1:{mail_smtp_port}", "STARTTLS optional")
    print_row("Dovecot IMAP Server", f"imap://{domain}:{mail_imap_port}", f"127.0.0.1:{mail_imap_port}", "Plain / LOGIN auth")
    print_row("LiteLLM PostgreSQL DB", "-", f"127.0.0.1:{litellm_db_port}", f"user: {litellm_db_user} | pass: {mask(litellm_db_pass)}")

    print(sep_line)
    print("")

    # ------------------------------------------------------------------------------
    # Check /etc/hosts
    # ------------------------------------------------------------------------------
    required_hosts = [
        domain,
        f"api.{domain}",
        f"editor.{domain}",
        f"code.{domain}",
        f"mail.{domain}",
        f"proxy.{domain}",
        f"dgx.{domain}",
        *([f"langfuse.{domain}"] if langfuse_active else []),
        f"efw.{domain}",
        f"firewall.{domain}"
    ]
    if mail_domain and mail_domain not in required_hosts:
        required_hosts.append(mail_domain)

# Read /etc/hosts
existing_resolved = set()
hosts_file_content = ""
try:
    with open("/etc/hosts", "r", encoding="utf-8", errors="ignore") as f:
        hosts_file_content = f.read()
        for line in hosts_file_content.splitlines():
            line_s = line.strip()
            if not line_s or line_s.startswith("#"):
                continue
            parts = line_s.split()
            if len(parts) >= 2:
                ip = parts[0]
                if ip in ("127.0.0.1", "::1"):
                    for host in parts[1:]:
                        existing_resolved.add(host.lower())
except Exception as e:
    print(f"{YELLOW}[WARN] Could not inspect /etc/hosts: {e}{NC}")

missing_hosts = [h for h in required_hosts if h.lower() not in existing_resolved]

if not missing_hosts:
    print(f"{GREEN}[SUCCESS] All {len(required_hosts)} service domains are mapped to 127.0.0.1 in /etc/hosts.{NC}")
    sys.exit(0)

print(f"{YELLOW}[NOTICE] {len(missing_hosts)} service hostnames are missing from /etc/hosts:{NC}")
for h in missing_hosts:
    print(f"  - {h}")
print("")

# Prepare hosts entry block
hosts_block_header = "# brainsOS-managed-hosts-begin"
hosts_block_footer = "# brainsOS-managed-hosts-end"
hosts_line = f"127.0.0.1 " + " ".join(sorted(set(required_hosts)))

new_block = f"{hosts_block_header}\n{hosts_line}\n{hosts_block_footer}\n"

# Output instructions / apply
if no_hosts:
    print(f"{BLUE}[INFO] Skipping /etc/hosts update (--no-hosts specified).{NC}")
    print(f"To configure manually, run:")
    print(f"  echo \"{hosts_line}\" | sudo tee -a /etc/hosts\n")
    sys.exit(0)

# Write temp hosts file safely with 0600 permissions
temp_hosts = None
try:
    if hosts_block_header in hosts_file_content and hosts_block_footer in hosts_file_content:
        # Replace existing managed block
        pattern = re.compile(rf"{re.escape(hosts_block_header)}.*?{re.escape(hosts_block_footer)}\n?", re.DOTALL)
        updated_content = pattern.sub(new_block, hosts_file_content)
    else:
        # Append managed block
        updated_content = hosts_file_content.rstrip() + "\n\n" + new_block

    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", prefix="hosts.brainsos.", delete=False) as tf:
        temp_hosts = tf.name
        os.chmod(temp_hosts, 0o600)
        tf.write(updated_content)
except Exception as e:
    if temp_hosts and os.path.exists(temp_hosts):
        os.unlink(temp_hosts)
    print(f"{RED}[ERROR] Failed to write temporary hosts file: {e}{NC}")
    sys.exit(1)

try:
    should_apply = apply_hosts
    if not should_apply and sys.stdin.isatty():
        resp = input("Would you like to automatically update /etc/hosts now? (Requires sudo) [Y/n]: ").strip()
        if resp.lower() not in ("n", "no"):
            should_apply = True

    if should_apply:
        print(f"{BLUE}[INFO] Updating /etc/hosts (sudo authentication may be requested)...{NC}")
        backup_path = f"/etc/hosts.bak-{datetime.datetime.now().strftime('%Y%m%d%H%M%S')}"
        bak_res = subprocess.run(["sudo", "cp", "/etc/hosts", backup_path], check=False)
        cp_res = subprocess.run(["sudo", "cp", temp_hosts, "/etc/hosts"], check=False) if bak_res.returncode == 0 else bak_res
        if cp_res.returncode == 0:
            subprocess.run(["sudo", "chmod", "0644", "/etc/hosts"], check=False)
            print(f"{GREEN}[SUCCESS] Successfully updated /etc/hosts with brainsOS service domains!{NC}")
        else:
            print(f"{YELLOW}[WARN] Could not update /etc/hosts automatically.{NC}")
            print("Run the following command manually:")
            print(f'  echo "{hosts_line}" | sudo tee -a /etc/hosts\n')
    else:
        print(f"{BLUE}[INFO] To manually add these domains to /etc/hosts, run:{NC}")
        print(f'  echo "{hosts_line}" | sudo tee -a /etc/hosts\n')
finally:
    if temp_hosts and os.path.exists(temp_hosts):
        os.unlink(temp_hosts)

EOF
