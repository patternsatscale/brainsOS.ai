"""Environment parsing, host/platform detection, IMDSv2 queries, and safe ``.env`` upserts."""

from __future__ import annotations

import getpass
import logging
import os
import platform
import pwd
import re
import socket
import subprocess
import time
import urllib.request
from typing import Any, Dict

from ._compat import get_repo_root, resolve_repo_root

logger = logging.getLogger("brainsos_telemetry.system")

# Mutable singleton dict mutated strictly in-place so facade re-exports share state.
_IMDS_CACHE: Dict[str, Any] = {"ts": 0.0, "data": {}}

_SAFE_ENV_VALUE_RE = re.compile(r"^[A-Za-z0-9_./:@,+=%-]*$")

ALLOWED_HERMES_TOOL_KEYS = {
    "FIRECRAWL_API_KEY",
    "TAVILY_API_KEY",
    "EXA_API_KEY",
    "BRAVE_SEARCH_API_KEY",
    "BRAVE_API_KEY",
    "GITHUB_TOKEN",
    "OPENROUTER_API_KEY",
    "ANTHROPIC_API_KEY",
    "OPENAI_API_KEY",
}
HERMES_CUSTOM_KEY_RE = re.compile(r"^HERMES_CUSTOM_[A-Z0-9_]{1,48}$")


def get_default_api_host() -> str:
    """Resolve the host IP address for the System API daemon.

    Binds strictly to the Docker bridge gateway / private subnet interface, never 0.0.0.0.
    """
    env_host = os.environ.get("BRAINSOS_SYSTEM_API_HOST")
    if env_host:
        if env_host.strip() in ("0.0.0.0", "::"):
            logger.error("Refusing wildcard BRAINSOS_SYSTEM_API_HOST=%r; falling back to auto-detected gateway.", env_host)
        else:
            return env_host

    # Try docker0 on Linux
    try:
        res = subprocess.run(["ip", "-4", "addr", "show", "docker0"], capture_output=True, text=True, timeout=2)
        if res.returncode == 0:
            for line in res.stdout.splitlines():
                line = line.strip()
                if line.startswith("inet "):
                    ip = line.split()[1].split("/")[0]
                    if ip:
                        return ip
    except Exception:
        pass

    if platform.system() != "Linux":
        return "127.0.0.1"

    # Last resort fallback only when docker0 is missing
    return "172.20.0.1"


def detect_appliance_platform(repo_root: str) -> tuple[str, str]:
    """Detect whether the host is an AWS EC2 AMI, ASUS Ascent GX10, macOS, or Linux host."""
    arch = platform.machine() or "ARM64"
    sys_name = platform.system()
    if sys_name == "Darwin":
        return "macOS Workstation", f"Apple Silicon • {arch}"

    def _read_dmi(field: str) -> str:
        for base in ("/sys/class/dmi/id", "/sys/devices/virtual/dmi/id"):
            p = os.path.join(base, field)
            if os.path.isfile(p):
                try:
                    with open(p, "r", encoding="utf-8", errors="ignore") as f:
                        val = f.read().strip()
                        if val:
                            return val
                except Exception:
                    pass
        return ""

    vendor = _read_dmi("sys_vendor")
    product = _read_dmi("product_name")
    board = _read_dmi("board_name")

    is_aws = (
        "amazon" in vendor.lower()
        or os.path.isfile(os.path.join(repo_root, ".brainsos-initialized"))
        or "compose.appliance.yml" in os.environ.get("COMPOSE_FILE", "")
    )
    if is_aws:
        inst_type = product if product and "amazon" not in product.lower() and "gx10" not in product.lower() else ""
        arch_label = "ARM64 Graviton" if arch in ("aarch64", "arm64") else arch
        detail = f"AWS {arch_label} • {inst_type}" if inst_type else f"AWS {arch_label} • EC2"
        return "AWS EC2 Appliance (AMI)", detail

    if "gx10" in product.lower() or ("asus" in vendor.lower() and "gx10" in board.lower()):
        return "ASUS Ascent GX10", "NVIDIA GB10 ARM64 • 273 GB/s"

    return f"Linux Host ({arch})", f"{sys_name} {arch}"


def _parse_dotenv_path(env_path: str) -> Dict[str, str]:
    """Parse ``KEY=VALUE`` pairs from an arbitrary ``.env`` file path."""
    parsed: Dict[str, str] = {}
    if os.path.isfile(env_path):
        try:
            with open(env_path, "r", encoding="utf-8", errors="ignore") as f:
                for raw in f:
                    line = raw.strip()
                    if not line or line.startswith("#") or "=" not in line:
                        continue
                    k, v = line.split("=", 1)
                    parsed[k.strip()] = v.strip().strip('"').strip("'")
        except Exception:
            pass
    return parsed


def parse_env_file_only(repo_root: str) -> Dict[str, str]:
    """Read key-value pairs strictly from ``<repo_root>/.env`` on disk."""
    return _parse_dotenv_path(os.path.join(repo_root, ".env"))


def parse_env_file(repo_root: str) -> Dict[str, str]:
    """Read key-value pairs from ``.env`` on disk, falling back to ``os.environ``."""
    merged: Dict[str, str] = dict(os.environ)
    merged.update(parse_env_file_only(repo_root))
    return merged


def normalize_url_host(raw: str) -> str:
    """Normalize an input URL or hostname (e.g. 'https://host:443/path' -> 'host')."""
    v = (raw or "").strip()
    v = re.sub(r"^https?://", "", v, flags=re.IGNORECASE)
    v = v.split("/")[0]
    v = re.sub(r":[0-9]+$", "", v)
    return v.strip().lower()


def _strip_mail_prefix(domain: str) -> str:
    """Strip a leading 'mail.' subdomain prefix from a hostname/domain."""
    return re.sub(r"^mail\.", "", (domain or "").strip(), flags=re.IGNORECASE)


def _resolve_console_user(su_username: str = "") -> str:
    """Resolve the effective Linux user for the interactive host console."""
    try:
        if os.geteuid() == 0:
            known_users = {p.pw_name for p in pwd.getpwall()}
            if su_username and su_username in known_users:
                return su_username
            if "admin" in known_users:
                return "admin"
    except Exception:
        pass
    try:
        return getpass.getuser()
    except Exception:
        return "admin"


def _query_imds_metadata() -> Dict[str, str]:
    """Query EC2 IMDSv2 for instance-id, public-ipv4, local-ipv4, and public-hostname (cached 60s)."""
    if os.environ.get("BRAINSOS_STAGE") == "test":
        return {
            "instance_id": os.environ.get("BRAINSOS_TEST_INSTANCE_ID", ""),
            "public_ipv4": os.environ.get("BRAINSOS_TEST_PUBLIC_IPV4", ""),
            "local_ipv4": os.environ.get("BRAINSOS_TEST_LOCAL_IPV4", "127.0.0.1"),
            "public_hostname": os.environ.get("BRAINSOS_TEST_PUBLIC_HOSTNAME", ""),
        }

    now = time.time()
    if now - _IMDS_CACHE["ts"] < 60.0 and _IMDS_CACHE["data"]:
        return dict(_IMDS_CACHE["data"])

    result = {"instance_id": "", "public_ipv4": "", "local_ipv4": "", "public_hostname": ""}
    try:
        # IMDSv2 requires minting a short-lived session token with PUT first, preventing
        # SSRF vulnerabilities that could hit unauthenticated IMDSv1 GET endpoints.
        req = urllib.request.Request(
            "http://169.254.169.254/latest/api/token",
            method="PUT",
            headers={"X-aws-ec2-metadata-token-ttl-seconds": "60"},
        )
        with urllib.request.urlopen(req, timeout=0.4) as resp:
            token = resp.read().decode("utf-8", errors="ignore").strip()
        if token:
            for key, path in (
                ("instance_id", "instance-id"),
                ("public_ipv4", "public-ipv4"),
                ("local_ipv4", "local-ipv4"),
                ("public_hostname", "public-hostname"),
            ):
                try:
                    mreq = urllib.request.Request(
                        f"http://169.254.169.254/latest/meta-data/{path}",
                        headers={"X-aws-ec2-metadata-token": token},
                    )
                    with urllib.request.urlopen(mreq, timeout=0.4) as mresp:
                        result[key] = mresp.read().decode("utf-8", errors="ignore").strip()
                except Exception:
                    pass
    except Exception:
        pass

    if not result["local_ipv4"]:
        try:
            # UDP `connect()` never sends packets on the wire; the OS kernel simply
            # selects the primary outbound interface IP from its routing table.
            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
                s.connect(("10.255.255.255", 1))
                result["local_ipv4"] = s.getsockname()[0]
        except Exception:
            result["local_ipv4"] = "127.0.0.1"

    # Mutate in-place rather than rebinding `_IMDS_CACHE = ...` so facade aliases stay synced.
    _IMDS_CACHE["ts"] = now
    _IMDS_CACHE["data"] = result
    return result


def _render_safe_env_line(key: str, raw_val: str) -> str:
    """Format KEY=VALUE safely for bash-sourced .env files (POSIX single-quoted when needed)."""
    val = str(raw_val)
    if any(ch in val for ch in ("\n", "\r", "\x00")):
        raise ValueError(f"Control character in value for {key}")
    if len(val) >= 2 and val[0] == val[-1] and val[0] in ("'", '"'):
        val = val[1:-1]
    if "'" in val:
        raise ValueError(f"Single quote in value for {key}")
    # Safe shell characters need no quoting; values with spaces or `$` get POSIX
    # single-quotes so bash never performs variable expansion when sourcing `.env`.
    if _SAFE_ENV_VALUE_RE.match(val):
        return f"{key}={val}"
    return f"{key}='{val}'"


def mask_instance_id(raw_id: str) -> str:
    """Mask EC2 Hardware Instance ID (i-0d32ae443d40e32d4 -> i-••••••••••••32d4) while preserving local-* labels."""
    clean = (raw_id or "").strip()
    if not clean:
        return ""
    if clean.lower().startswith("local-"):
        return clean
    if clean.lower().startswith("i-") and len(clean) >= 8:
        return f"i-••••••••••••{clean[-4:]}"
    if len(clean) >= 8:
        return f"{clean[:2]}••••••••••••{clean[-4:]}"
    return "••••••••"


def _upsert_env_keys(repo_root: str, target_file: str, updates: Dict[str, str]) -> None:
    """Safely upsert key=value pairs into an .env file with 0600 permissions."""
    os.makedirs(os.path.dirname(os.path.abspath(target_file)), exist_ok=True)
    env_upsert = os.path.join(repo_root, "scripts", "control", "env-upsert.sh")
    if not os.path.isfile(env_upsert):
        fallback_root = resolve_repo_root()
        candidate = os.path.join(fallback_root, "scripts", "control", "env-upsert.sh")
        if os.path.isfile(candidate):
            env_upsert = candidate

    pairs = [f"{k}={v}" for k, v in updates.items()]
    if os.path.isfile(env_upsert) and os.access(env_upsert, os.X_OK):
        if not os.path.isfile(target_file):
            with open(target_file, "w", encoding="utf-8") as f:
                f.write("")
            os.chmod(target_file, 0o600)
        res = subprocess.run(
            [env_upsert, "--file", target_file, *pairs],
            capture_output=True,
            text=True,
            check=False,
            timeout=10,
        )
        if res.returncode == 0:
            return
        raise ValueError(res.stderr.strip() or f"env-upsert.sh rejected update for {target_file}")

    existing_lines: list[str] = []
    if os.path.isfile(target_file):
        with open(target_file, "r", encoding="utf-8", errors="ignore") as f:
            existing_lines = f.read().splitlines()

    remaining = dict(updates)
    new_lines: list[str] = []
    for line in existing_lines:
        stripped = line.strip()
        if stripped and not stripped.startswith("#") and "=" in stripped:
            k = stripped.split("=", 1)[0].strip()
            if k in remaining:
                new_lines.append(_render_safe_env_line(k, remaining.pop(k)))
                continue
        new_lines.append(line)
    for k, v in remaining.items():
        new_lines.append(_render_safe_env_line(k, v))

    with open(target_file, "w", encoding="utf-8") as f:
        f.write("\n".join(new_lines) + "\n")
    os.chmod(target_file, 0o600)


__all__ = [
    "ALLOWED_HERMES_TOOL_KEYS",
    "HERMES_CUSTOM_KEY_RE",
    "_IMDS_CACHE",
    "_SAFE_ENV_VALUE_RE",
    "_parse_dotenv_path",
    "_query_imds_metadata",
    "_render_safe_env_line",
    "_resolve_console_user",
    "_strip_mail_prefix",
    "_upsert_env_keys",
    "detect_appliance_platform",
    "get_default_api_host",
    "get_repo_root",
    "mask_instance_id",
    "normalize_url_host",
    "parse_env_file",
    "parse_env_file_only",
    "resolve_repo_root",
]
