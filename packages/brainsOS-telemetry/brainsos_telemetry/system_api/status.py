"""Host OS, agent runner, appliance identity, and bounded TTL update-check status."""

from __future__ import annotations

import asyncio
import copy
import json
import logging
import os
import platform
import re
import shutil
import socket
import subprocess
import threading
import time
import weakref
from typing import Any, Dict, Optional

from brainsos_telemetry.alb_auth import current_env_for_repo, is_truthy
from brainsos_telemetry.tracing import resolve_active_backends

from ._compat import resolve_repo_root
from .env_utils import (
    _parse_dotenv_path,
    _query_imds_metadata,
    _resolve_console_user,
    _strip_mail_prefix,
    detect_appliance_platform,
    mask_instance_id,
    normalize_url_host,
    parse_env_file,
    parse_env_file_only,
)

logger = logging.getLogger("brainsos_telemetry.system")

UPDATE_CHECK_CACHE_TTL_SECONDS = 120.0
UPDATE_CHECK_CACHE_MAX_ENTRIES = 16
# Mutated strictly in-place so facade re-exports share identical dict state.
_UPDATE_CHECK_CACHE: Dict[str, tuple[float, Dict[str, Any]]] = {}
_UPDATE_CHECK_SYNC_LOCK = threading.Lock()
# Keyed weakly per asyncio event loop so multiple TestClient/uvicorn loops never share a Lock across loops.
_UPDATE_CHECK_ASYNC_LOCKS: weakref.WeakKeyDictionary[asyncio.AbstractEventLoop, asyncio.Lock] = (
    weakref.WeakKeyDictionary()
)


def get_host_os_status(repo_root: str) -> Dict[str, Any]:
    """Inspect Host OS distribution, kernel, pending APT security packages, and reboot state (#336)."""
    kernel = platform.release() or "unknown"
    distro = f"{platform.system()} {platform.machine()}"
    os_release_path = os.environ.get("BRAINSOS_OS_RELEASE_FILE", "/etc/os-release")
    if os.path.isfile(os_release_path):
        try:
            with open(os_release_path, "r", encoding="utf-8", errors="ignore") as f:
                for line in f:
                    if line.startswith("PRETTY_NAME="):
                        distro = line.split("=", 1)[1].strip().strip('"').strip("'")
                        break
        except Exception:
            pass

    pending_packages = 0
    security_packages = 0
    updates_avail_path = os.environ.get(
        "BRAINSOS_UPDATES_AVAILABLE_FILE", "/var/lib/update-notifier/updates-available"
    )
    if os.path.isfile(updates_avail_path):
        try:
            with open(updates_avail_path, "r", encoding="utf-8", errors="ignore") as f:
                txt = f.read()
            m_all = re.search(r"(\d+)\s+updates?\s+can\s+be\s+applied", txt, re.IGNORECASE)
            if m_all:
                pending_packages = int(m_all.group(1))
            m_sec = re.search(
                r"(\d+)\s+of\s+these\s+updates?\s+(?:are|is)\s+(?:standard\s+)?security",
                txt,
                re.IGNORECASE,
            )
            if m_sec:
                security_packages = int(m_sec.group(1))
        except Exception:
            pass

    reboot_req_path = os.environ.get("BRAINSOS_REBOOT_REQUIRED_FILE", "/var/run/reboot-required")
    reboot_pkgs_path = os.environ.get("BRAINSOS_REBOOT_PACKAGES_FILE", "/var/run/reboot-required.pkgs")
    reboot_required = os.path.isfile(reboot_req_path)
    reboot_packages: list[str] = []
    if os.path.isfile(reboot_pkgs_path):
        try:
            with open(reboot_pkgs_path, "r", encoding="utf-8", errors="ignore") as f:
                reboot_packages = [ln.strip() for ln in f.read().splitlines() if ln.strip()]
        except Exception:
            pass

    unattended_active = os.path.isfile("/etc/apt/apt.conf.d/20auto-upgrades") or os.path.isfile(
        "/etc/apt/apt.conf.d/50unattended-upgrades"
    )
    return {
        "distro": distro,
        "kernel": kernel,
        "pending_packages": pending_packages,
        "security_packages": security_packages,
        "reboot_required": reboot_required,
        "reboot_packages": reboot_packages,
        "unattended_upgrades_active": unattended_active,
    }


def _mask_api_key(val: str) -> Dict[str, Any]:
    """Return boolean configured status without exposing any secret characters."""
    clean = (val or "").strip()
    return {"configured": bool(clean)}


def get_runners_status(repo_root: str) -> Dict[str, Any]:
    """Inspect Agent Runners & Tool API Key configuration (#334)."""
    file_env = parse_env_file_only(repo_root)
    env = parse_env_file(repo_root)

    # Also inspect data/runners/hermes/.env if present
    data_dir = file_env.get("BRAINSOS_DATA_DIR") or env.get("BRAINSOS_DATA_DIR") or os.path.join(repo_root, "data")
    if not os.path.isabs(data_dir):
        data_dir = os.path.join(repo_root, data_dir.lstrip("./"))
    hermes_env_path = os.path.join(data_dir, "runners", "hermes", ".env")
    hermes_env = _parse_dotenv_path(hermes_env_path)

    tool_key_names = (
        "FIRECRAWL_API_KEY",
        "TAVILY_API_KEY",
        "EXA_API_KEY",
        "BRAVE_SEARCH_API_KEY",
    )
    tool_keys: Dict[str, Any] = {}
    for k in tool_key_names:
        raw_val = file_env.get(k) or hermes_env.get(k) or ""
        tool_keys[k] = _mask_api_key(raw_val)

    return {
        "hermes": {
            "id": "hermes-warm",
            "name": "Nous Hermes Warm Runner",
            "container": "brainsos-agent-runner-hermes",
            "endpoint": "http://runner-hermes:8642",
            "dashboard_path": "/runner/",
            "status": "configured",
            "firecrawl_configured": tool_keys["FIRECRAWL_API_KEY"]["configured"],
            "tool_keys": tool_keys,
        },
        "claude": {
            "id": "claude-warm",
            "name": "Anthropic Claude SDK Warm Runner",
            "container": "brainsos-agent-runner-claude",
            "endpoint": "http://runner-claude:8001",
            "status": "configured",
        },
        "openai": {
            "id": "openai-warm",
            "name": "OpenAI SDK Warm Runner",
            "container": "brainsos-agent-runner-openai",
            "endpoint": "http://runner-openai:8002",
            "status": "configured",
        },
        "tool_keys": tool_keys,
    }


def get_appliance_identity(repo_root: str) -> Dict[str, Any]:
    """Assemble live Appliance Identity, Custom Domain, TLS & First-Boot Wizard state (#332/#333)."""
    file_env = parse_env_file_only(repo_root)
    env = parse_env_file(repo_root)
    imds = _query_imds_metadata()

    local_domain = _strip_mail_prefix(
        normalize_url_host(
            file_env.get("BRAINSOS_LOCAL_DOMAIN")
            or env.get("BRAINSOS_LOCAL_DOMAIN")
            or file_env.get("BRAINSOS_MAIL_DOMAIN")
            or file_env.get("BRAINSOS_DOMAIN")
            or env.get("BRAINSOS_DOMAIN")
            or "local.brainsos.ai"
        )
    )
    url = _strip_mail_prefix(
        normalize_url_host(
            file_env.get("BRAINSOS_URL")
            or env.get("BRAINSOS_URL")
            or file_env.get("BRAINSOS_DOMAIN")
            or env.get("BRAINSOS_DOMAIN")
            or imds.get("public_hostname")
            or imds.get("public_ipv4")
            or "local.brainsos.ai"
        )
    )
    raw_mail_dom = (file_env.get("BRAINSOS_MAIL_DOMAIN") or env.get("BRAINSOS_MAIL_DOMAIN") or "").strip()
    if raw_mail_dom and raw_mail_dom.lower().startswith("mail."):
        mail_domain = raw_mail_dom
    else:
        mail_domain = f"mail.{local_domain}"

    raw_data_dir = file_env.get("BRAINSOS_DATA_DIR") or env.get("BRAINSOS_DATA_DIR") or os.path.join(repo_root, "data")
    if not os.path.isabs(raw_data_dir):
        data_dir = os.path.abspath(os.path.join(repo_root, raw_data_dir))
    else:
        data_dir = os.path.abspath(raw_data_dir)

    unit_name = (
        file_env.get("BRAINSOS_UNIT_NAME")
        or env.get("BRAINSOS_UNIT_NAME")
        or "Enterprise Agent Box"
    ).strip() or "Enterprise Agent Box"
    superuser_name = file_env.get("BRAINSOS_SUPERUSER_NAME") or env.get("BRAINSOS_SUPERUSER_NAME") or ""
    raw_su = (
        file_env.get("BRAINSOS_SUPERUSER_USERNAME")
        or env.get("BRAINSOS_SUPERUSER_USERNAME")
        or file_env.get("BRAINSOS_ADMIN_USERNAME")
        or ""
    ).strip()
    superuser_username = "" if raw_su.lower() == "admin" else raw_su
    admin_username = (
        superuser_username
        or file_env.get("BRAINSOS_ADMIN_USERNAME")
        or env.get("BRAINSOS_ADMIN_USERNAME")
        or "admin"
    )
    if "BRAINSOS_ADMIN_EMAIL" in file_env and file_env["BRAINSOS_ADMIN_EMAIL"]:
        raw_adm_email = file_env["BRAINSOS_ADMIN_EMAIL"]
        if "@" in raw_adm_email:
            eu, ed = raw_adm_email.split("@", 1)
            admin_email = f"{eu}@{_strip_mail_prefix(ed)}"
        else:
            admin_email = raw_adm_email
    elif "BRAINSOS_LOCAL_DOMAIN" in file_env or "BRAINSOS_ADMIN_USERNAME" in file_env or "BRAINSOS_SUPERUSER_USERNAME" in file_env:
        admin_email = f"{admin_username}@{local_domain}"
    else:
        admin_email = env.get("BRAINSOS_ADMIN_EMAIL") or f"{admin_username}@{local_domain}"
        if "@" in admin_email:
            eu, ed = admin_email.split("@", 1)
            admin_email = f"{eu}@{_strip_mail_prefix(ed)}"
    env_file_exists = os.path.isfile(os.path.join(repo_root, ".env"))
    raw_tls = file_env.get("BRAINSOS_TLS_MODE") if env_file_exists else env.get("BRAINSOS_TLS_MODE")
    raw_dns_prov = file_env.get("ACME_DNS_PROVIDER") if env_file_exists else env.get("ACME_DNS_PROVIDER")
    tls_mode = raw_tls or ("route53" if raw_dns_prov == "route53" else "internal")
    acme_email = (file_env.get("ACME_EMAIL") if env_file_exists else env.get("ACME_EMAIL")) or ""
    route53_zone_id = (
        (file_env.get("BRAINSOS_ROUTE53_ZONE_ID") if env_file_exists else env.get("BRAINSOS_ROUTE53_ZONE_ID"))
        or ""
    ).strip()
    raw_userdata_routing = (
        (file_env.get("BRAINSOS_USERDATA_ROUTING") if env_file_exists else env.get("BRAINSOS_USERDATA_ROUTING"))
        or ""
    ).strip().lower()
    userdata_routing_configured = raw_userdata_routing in ("true", "1", "yes")

    cloud_cfg_dir = env.get("BRAINSOS_CLOUD_CFG_DIR") or "/etc/cloud/cloud.cfg.d"
    preserve_cfg_path = os.path.join(cloud_cfg_dir, "99-brainsos-hostname.cfg")
    preserve_hostname = False
    if os.path.isfile(preserve_cfg_path):
        try:
            with open(preserve_cfg_path, "r", encoding="utf-8", errors="ignore") as f:
                preserve_hostname = "preserve_hostname: true" in f.read()
        except Exception:
            pass

    wizard_flag = os.path.join(repo_root, ".brainsos-wizard-completed")
    init_flag = os.path.join(repo_root, ".brainsos-initialized")
    force_wizard = env.get("BRAINSOS_APPLIANCE_FORCE_WIZARD", "").lower() == "true"
    env_wizard = file_env.get("BRAINSOS_WIZARD_COMPLETED", "").strip().lower()

    if os.path.isfile(wizard_flag) or env_wizard == "true":
        firstboot_wizard_completed = True
    elif force_wizard or env_wizard == "false" or os.path.isfile(init_flag):
        firstboot_wizard_completed = False
    else:
        firstboot_wizard_completed = True

    try:
        os_hostname = _strip_mail_prefix(socket.getfqdn() or socket.gethostname())
    except Exception:
        os_hostname = local_domain

    raw_instance_id = (
        imds.get("instance_id")
        or file_env.get("BRAINSOS_INSTANCE_ID")
        or env.get("BRAINSOS_INSTANCE_ID")
        or ""
    ).strip()
    if not firstboot_wizard_completed:
        masked_instance_id = ""
    else:
        masked_instance_id = mask_instance_id(raw_instance_id)

    su_prefix = superuser_username.lower() if superuser_username else "username"
    suggested_local_domain = f"{su_prefix}.aws.cloud.brainsos.ai"
    console_user = _resolve_console_user(superuser_username)
    merged_env = current_env_for_repo(file_env, env)
    breakglass_enabled = is_truthy(merged_env.get("BRAINSOS_BREAKGLASS_ENABLED"), default=True)
    cognito_enabled = is_truthy(merged_env.get("AUTH_COGNITO_ENABLED"), default=False)
    alb_oidc_enabled = is_truthy(merged_env.get("AUTH_ALB_OIDC_ENABLED"), default=False)
    user_sub = (merged_env.get("BRAINSOS_USER_SUB") or "").strip()
    owner_only = is_truthy(merged_env.get("BRAINSOS_OWNER_ONLY"), default=True)

    return {
        "firstboot_wizard_completed": firstboot_wizard_completed,
        "unit_name": unit_name,
        "url": url,
        "local_domain": local_domain,
        "mail_domain": mail_domain,
        "suggested_local_domain": suggested_local_domain,
        "superuser_name": superuser_name,
        "superuser_username": superuser_username,
        "admin_username": admin_username,
        "admin_email": admin_email,
        "breakglass_enabled": breakglass_enabled,
        "admin_bound_to_instance_id": breakglass_enabled,
        "cognito_enabled": cognito_enabled,
        "auth_cognito_enabled": cognito_enabled,
        "cognito_region": (merged_env.get("AUTH_COGNITO_REGION") or "").strip(),
        "cognito_user_pool_id": (merged_env.get("AUTH_COGNITO_USER_POOL_ID") or "").strip(),
        "cognito_domain": (merged_env.get("AUTH_COGNITO_DOMAIN") or "").strip(),
        "cognito_client_id": (merged_env.get("AUTH_COGNITO_CLIENT_ID") or "").strip(),
        "cognito_admin_group": (merged_env.get("AUTH_COGNITO_ADMIN_GROUP") or "brainsos-admins").strip(),
        "cognito_redirect_uri": _compute_redirect_uri({**merged_env, "BRAINSOS_DOMAIN": url}),
        "cognito_client_secret_configured": bool((merged_env.get("AUTH_COGNITO_CLIENT_SECRET") or "").strip()),
        "alb_oidc_enabled": alb_oidc_enabled,
        "alb_signer_arn": (merged_env.get("AUTH_ALB_SIGNER_ARN") or "").strip(),
        "alb_issuer": (merged_env.get("AUTH_ALB_ISSUER") or "").strip(),
        "user_sub": user_sub,
        "owner_only": owner_only,
        "tls_mode": tls_mode,
        "acme_email": acme_email,
        "route53_zone_id": route53_zone_id,
        "userdata_routing_configured": userdata_routing_configured,
        "hostname": os_hostname,
        "preserve_hostname": preserve_hostname,
        "public_ipv4": imds.get("public_ipv4", ""),
        "local_ipv4": imds.get("local_ipv4", ""),
        "instance_id": masked_instance_id,
        "instance_id_masked": bool(raw_instance_id and masked_instance_id != raw_instance_id),
        "repo_root": str(repo_root),
        "data_dir": str(data_dir),
        "console_user": console_user,
    }


def _compute_redirect_uri(merged_env: Dict[str, str]) -> str:
    from brainsos_telemetry.alb_auth import compute_cognito_redirect_uri

    return compute_cognito_redirect_uri(merged_env)


def clear_update_check_cache() -> None:
    """Clear cached `update.sh --check --json` status payloads (for tests / post-update)."""
    with _UPDATE_CHECK_SYNC_LOCK:
        _UPDATE_CHECK_CACHE.clear()


def _get_async_update_lock() -> asyncio.Lock:
    loop = asyncio.get_running_loop()
    lock = _UPDATE_CHECK_ASYNC_LOCKS.get(loop)
    if lock is None:
        lock = asyncio.Lock()
        _UPDATE_CHECK_ASYNC_LOCKS[loop] = lock
    return lock


def _read_cached_update_check(cache_key: str, now: float) -> Optional[Dict[str, Any]]:
    with _UPDATE_CHECK_SYNC_LOCK:
        entry = _UPDATE_CHECK_CACHE.get(cache_key)
        if entry is None:
            return None
        expires_at, payload = entry
        if expires_at > now:
            return copy.deepcopy(payload)
        _UPDATE_CHECK_CACHE.pop(cache_key, None)
        return None


def _store_cache_entry_locked(cache_key: str, payload: Dict[str, Any], now: float) -> None:
    """Prune expired entries, evict oldest if full, and insert cache entry (caller holds lock)."""
    expired = [k for k, (exp, _) in _UPDATE_CHECK_CACHE.items() if exp <= now]
    for k in expired:
        _UPDATE_CHECK_CACHE.pop(k, None)
    while len(_UPDATE_CHECK_CACHE) >= UPDATE_CHECK_CACHE_MAX_ENTRIES and cache_key not in _UPDATE_CHECK_CACHE:
        oldest_key = min(_UPDATE_CHECK_CACHE.items(), key=lambda item: item[1][0])[0]
        _UPDATE_CHECK_CACHE.pop(oldest_key, None)
    _UPDATE_CHECK_CACHE[cache_key] = (now + UPDATE_CHECK_CACHE_TTL_SECONDS, copy.deepcopy(payload))


def _write_cached_update_check(cache_key: str, payload: Dict[str, Any], now: float) -> None:
    with _UPDATE_CHECK_SYNC_LOCK:
        _store_cache_entry_locked(cache_key, payload, now)


def _run_update_check_subprocess(repo_root: str, update_script: str) -> Optional[Dict[str, Any]]:
    try:
        res = subprocess.run(
            [update_script, "--check", "--json"],
            capture_output=True,
            text=True,
            cwd=repo_root,
            timeout=15,
        )
        if res.returncode == 0 and res.stdout.strip():
            parsed = json.loads(res.stdout)
            if isinstance(parsed, dict) and "disk" in parsed:
                return parsed
    except Exception as e:
        logger.warning(f"Error querying update.sh: {e}")
    return None


def _assemble_system_status(repo_root: str, cached_update: Optional[Dict[str, Any]]) -> Dict[str, Any]:
    # Always overlay fresh identity/runners/telemetry onto cached `update.sh` data so
    # changes to `.env` or wizard completion reflect immediately even within the 120s TTL.
    identity = get_appliance_identity(repo_root)
    runners_info = get_runners_status(repo_root)
    os_info = get_host_os_status(repo_root)
    effective_env = {**parse_env_file_only(repo_root), **os.environ}
    telemetry_backend = (effective_env.get("BRAINSOS_TELEMETRY_BACKEND") or "dual").strip().lower() or "dual"
    lens_enabled, langfuse_enabled = resolve_active_backends(effective_env)
    telemetry_fields: Dict[str, Any] = {
        "telemetry_backend": telemetry_backend,
        "lens_enabled": lens_enabled,
        "langfuse_enabled": langfuse_enabled,
    }

    if cached_update is not None:
        status = copy.deepcopy(cached_update)
        if "platform_name" not in status:
            pname, pdetail = detect_appliance_platform(repo_root)
            status["platform_name"] = pname
            status["platform_detail"] = pdetail
        if "os" not in status:
            status["os"] = os_info
        status["runners"] = runners_info
        status.update(identity)
        status["identity"] = identity
        status.update(telemetry_fields)
        return status

    try:
        total, used, free = shutil.disk_usage(repo_root)
        disk_info = {
            "total_gb": round(total / (1024**3), 1),
            "used_gb": round(used / (1024**3), 1),
            "free_gb": round(free / (1024**3), 1),
            "free_pct": round((free / total) * 100.0, 1),
            "warning": (free / total) < 0.15,
        }
    except Exception:
        disk_info = {
            "total_gb": 0.0,
            "used_gb": 0.0,
            "free_gb": 0.0,
            "free_pct": 100.0,
            "warning": False,
        }

    platform_name, platform_detail = detect_appliance_platform(repo_root)
    base_status: Dict[str, Any] = {
        "platform": "brainsOS",
        "platform_name": platform_name,
        "platform_detail": platform_detail,
        "git": {
            "is_git": os.path.isdir(os.path.join(repo_root, ".git")),
            "branch": "unknown",
            "current_commit": "unknown",
            "remote_commit": "unknown",
            "commits_behind": 0,
            "update_available": False,
        },
        "services": {},
        "disk": disk_info,
        "os": os_info,
        "runners": runners_info,
        "overall_update_available": False,
        "identity": identity,
    }
    base_status.update(identity)
    base_status.update(telemetry_fields)
    return base_status


def get_system_status() -> Dict[str, Any]:
    """Query current platform status and available updates via scripts/control/update.sh."""
    repo_root = resolve_repo_root()
    update_script = os.path.join(repo_root, "scripts/control/update.sh")
    cached_update: Optional[Dict[str, Any]] = None

    if os.path.isfile(update_script) and os.access(update_script, os.X_OK):
        now = time.monotonic()
        cached_update = _read_cached_update_check(repo_root, now)
        if cached_update is None:
            # Double-checked locking: re-read inside the sync lock so concurrent threads
            # only execute `update.sh --check` once per cache miss.
            with _UPDATE_CHECK_SYNC_LOCK:
                now = time.monotonic()
                entry = _UPDATE_CHECK_CACHE.get(repo_root)
                if entry is not None and entry[0] > now:
                    cached_update = copy.deepcopy(entry[1])
                else:
                    if entry is not None:
                        _UPDATE_CHECK_CACHE.pop(repo_root, None)
                    parsed = _run_update_check_subprocess(repo_root, update_script)
                    if parsed is not None:
                        _store_cache_entry_locked(repo_root, parsed, now)
                        cached_update = parsed

    return _assemble_system_status(repo_root, cached_update)


async def get_system_status_async() -> Dict[str, Any]:
    """Async non-blocking variant of `get_system_status()` with bounded 120s TTL cache."""
    repo_root = resolve_repo_root()
    update_script = os.path.join(repo_root, "scripts/control/update.sh")
    cached_update: Optional[Dict[str, Any]] = None

    if os.path.isfile(update_script) and os.access(update_script, os.X_OK):
        cached_update = _read_cached_update_check(repo_root, time.monotonic())
        if cached_update is None:
            async with _get_async_update_lock():
                cached_update = _read_cached_update_check(repo_root, time.monotonic())
                if cached_update is None:
                    parsed = await asyncio.to_thread(_run_update_check_subprocess, repo_root, update_script)
                    if parsed is not None:
                        _write_cached_update_check(repo_root, parsed, time.monotonic())
                        cached_update = parsed

    return _assemble_system_status(repo_root, cached_update)
