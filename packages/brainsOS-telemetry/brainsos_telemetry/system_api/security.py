"""Authentication, CSRF/Origin validation, wizard HMAC cookies, and bootstrap rate-limiting."""

from __future__ import annotations

import hashlib
import hmac
import math
import os
import re
import secrets
import threading
import time
from typing import Any, Dict, Optional
from urllib.parse import urlparse

from fastapi import HTTPException, Request

from brainsos_telemetry.alb_auth import (
    SIGNER_ARN_RE,
    is_valid_https_issuer,
    sanitize_env_value,
)

from ._compat import resolve_repo_root
from .env_utils import _query_imds_metadata, normalize_url_host, parse_env_file, parse_env_file_only
from .status import get_appliance_identity

# Active CSRF tokens store (token -> creation_timestamp), mutated strictly in-place.
CSRF_TOKENS: Dict[str, float] = {}

WIZARD_SESSION_COOKIE = "brainsos_wizard_session"
WIZARD_SESSION_TTL_SECONDS = 1800  # 30 minutes
BOOTSTRAP_MAX_FAILURES = 5
BOOTSTRAP_BASE_LOCKOUT_SECONDS = 60
BOOTSTRAP_MAX_LOCKOUT_SECONDS = 3600

ADMIN_GROUP_NAMES = {"authentik admins", "admins", "appliance-admins"}


def issue_csrf_token() -> str:
    """Generate and store an ephemeral CSRF token valid for 24 hours."""
    token = secrets.token_hex(24)
    now = time.time()
    # Prune expired tokens older than 24 hours
    expired = [k for k, v in CSRF_TOKENS.items() if now - v > 86400]
    for k in expired:
        CSRF_TOKENS.pop(k, None)
    CSRF_TOKENS[token] = now
    return token


def validate_csrf_token(token: Optional[str], cookie_token: Optional[str] = None) -> bool:
    """Check if the provided CSRF token is known and not expired (or matches double-submit cookie)."""
    if not token:
        return False
    now = time.time()
    ts = CSRF_TOKENS.get(token)
    if ts and (now - ts <= 86400):
        return True
    # Double-submit fallback: a browser script on our origin can read the response body
    # or header token and echo it alongside the HttpOnly cookie; constant-time compare
    # prevents timing side-channels.
    if cookie_token and len(token) >= 16 and secrets.compare_digest(token, cookie_token):
        return True
    return False


def validate_password_complexity(
    password: str,
    username: str = "",
    instance_id: str = "",
) -> Optional[str]:
    """Validate superuser/administrator password complexity (#332).

    Returns None when valid, or a descriptive error message when invalid.
    """
    if not password or len(password) < 8 or "\n" in password or "\r" in password:
        return "Password must be at least 8 characters long and contain no control characters."
    if not re.search(r"[A-Z]", password):
        return "Password must contain at least one uppercase letter (A-Z)."
    if not re.search(r"[a-z]", password):
        return "Password must contain at least one lowercase letter (a-z)."
    if not re.search(r"[0-9]", password):
        return "Password must contain at least one number (0-9)."
    if not re.search(r"[^A-Za-z0-9]", password):
        return "Password must contain at least one special character (e.g. !@#$%^&*)."
    if username and password.strip().lower() == username.strip().lower():
        return "Password must not match the username."
    if instance_id and password.strip().lower() == instance_id.strip().lower():
        return "Password must not equal the EC2 Instance ID."
    return None


def _validate_alb_oidc_config(
    signer_arns_raw: str,
    issuers_raw: str,
    *,
    required: bool,
) -> None:
    signers = [s.strip() for s in (signer_arns_raw or "").split(",") if s.strip()]
    issuers = [s.strip() for s in (issuers_raw or "").split(",") if s.strip()]

    if (signer_arns_raw or "").strip() and not signers:
        raise HTTPException(status_code=400, detail="Invalid AWS ALB signer ARN")
    for item in signers:
        if not SIGNER_ARN_RE.match(item):
            raise HTTPException(status_code=400, detail=f"Invalid AWS ALB signer ARN: {item}")

    if (issuers_raw or "").strip() and not issuers:
        raise HTTPException(status_code=400, detail="Invalid AWS ALB OIDC issuer URL (must start with https://)")
    for iss in issuers:
        if not is_valid_https_issuer(iss):
            raise HTTPException(
                status_code=400,
                detail=f"Invalid AWS ALB OIDC issuer URL (must start with https://): {iss}",
            )

    if required:
        if not signers:
            raise HTTPException(
                status_code=400,
                detail="AUTH_ALB_OIDC_ENABLED=true requires a valid AUTH_ALB_SIGNER_ARN (arn:aws:elasticloadbalancing:...)",
            )
        if not issuers:
            raise HTTPException(
                status_code=400,
                detail="AUTH_ALB_OIDC_ENABLED=true requires a valid https:// AUTH_ALB_ISSUER URL",
            )


def is_valid_internal_token(provided: Optional[str], repo_root: str) -> tuple[bool, str]:
    """Validate Caddy's ``X-BrainsOS-Internal`` shared secret against env and disk ``.env``."""
    expected_token = os.environ.get("SYSTEM_API_TOKEN")
    if not expected_token:
        if os.environ.get("BRAINSOS_STAGE") == "test":
            return True, ""
        return False, "Unauthorized: SYSTEM_API_TOKEN is not configured on the host"

    valid_tokens = {expected_token}
    try:
        disk_token = parse_env_file_only(repo_root).get("SYSTEM_API_TOKEN", "").strip()
        if disk_token:
            valid_tokens.add(disk_token)
    except Exception:
        pass
    if not provided or not any(secrets.compare_digest(provided, tok) for tok in valid_tokens if tok):
        return False, "Unauthorized: invalid or missing internal system API token"
    return True, ""


def verify_internal_auth(request: Request) -> None:
    """Enforce shared internal secret injected by Caddy reverse proxy (Rule 2)."""
    ok, reason = is_valid_internal_token(request.headers.get("X-BrainsOS-Internal"), resolve_repo_root())
    if not ok:
        raise HTTPException(status_code=401, detail=reason)


def _resolve_authenticated_identity_from_headers(headers: Any) -> Optional[str]:
    """Extract verified Authentik forward-auth identity; fail closed on outpost fallback or pre-wizard flags."""
    # Fail closed: Caddy/Authentik sets X-Authentik-Outpost-Fallback when forward-auth
    # could not verify a session, so never trust any username header alongside it.
    if (headers.get("X-Authentik-Outpost-Fallback") or "").strip().lower() == "true":
        return None
    if (headers.get("X-BrainsOS-Prelogin-Wizard") or "").strip().lower() == "true":
        return None
    username = (
        headers.get("X-Authentik-Username")
        or headers.get("X-Authentik-Email")
        or headers.get("Remote-User")
    )
    if username and username.strip():
        return str(username).strip()
    return None


def _resolve_authenticated_identity(request: Request) -> Optional[str]:
    """Resolve authenticated operator identity strictly from proxy-verified Authentik headers."""
    return _resolve_authenticated_identity_from_headers(request.headers)


def _is_authorized_admin(headers: Any, username: str, repo_root: str) -> bool:
    """Verify the authenticated user belongs to 'authentik Admins'.

    Fails closed when X-Authentik-Groups is missing (None), except when BRAINSOS_STAGE == 'test'.
    """
    if not username or not username.strip():
        return False

    raw_groups = headers.get("X-Authentik-Groups")
    if raw_groups is not None:
        parsed_groups = {
            part.strip().lower()
            for token in raw_groups.split("|")
            for part in token.split(",")
            if part.strip()
        }
        return bool(parsed_groups & ADMIN_GROUP_NAMES)

    if os.environ.get("BRAINSOS_STAGE") == "test":
        return True

    return False


def _is_allowed_origin(origin: Optional[str], repo_root: str) -> bool:
    """Validate Origin header against configured appliance domains (immune to Host-header DNS rebinding)."""
    if not origin:
        return True
    parsed = urlparse(origin)
    origin_host = (parsed.hostname or "").strip().lower()
    if not origin_host:
        return False
    env = parse_env_file(repo_root)
    domain = normalize_url_host(env.get("BRAINSOS_DOMAIN", "localhost")).lower()
    url_host = normalize_url_host(env.get("BRAINSOS_URL", domain)).lower()
    local_dom = normalize_url_host(env.get("BRAINSOS_LOCAL_DOMAIN", domain)).lower()
    allowed_hosts = {
        "localhost",
        "127.0.0.1",
        domain,
        url_host,
        local_dom,
        f"proxy.{domain}",
    }
    allowed_hosts.discard("")
    return origin_host in allowed_hosts


def _verify_csrf_and_origin(request: Request, repo_root: str) -> None:
    """Defense-in-depth CSRF check: Fetch Metadata (Sec-Fetch-Site) + Origin allowlist + CSRF token."""
    sec_fetch_site = request.headers.get("Sec-Fetch-Site")
    if sec_fetch_site and sec_fetch_site.lower() == "cross-site":
        raise HTTPException(
            status_code=403,
            detail="Forbidden: cross-site requests rejected",
        )

    origin = request.headers.get("Origin")
    if origin and not _is_allowed_origin(origin, repo_root):
        raise HTTPException(
            status_code=403,
            detail=f"Forbidden: Origin '{origin}' is not permitted",
        )

    csrf_token = request.headers.get("X-CSRF-Token")
    if not validate_csrf_token(csrf_token, request.cookies.get("brainsos_csrf_token")):
        raise HTTPException(
            status_code=403,
            detail="Forbidden: missing or invalid CSRF token",
        )


def verify_admin_read_security(request: Request) -> None:
    """Require authenticated Authentik administrator identity on sensitive read endpoints."""
    repo_root = resolve_repo_root()
    username = _resolve_authenticated_identity(request)
    if not username:
        raise HTTPException(
            status_code=403,
            detail="Forbidden: missing authenticated identity header (X-Authentik-Username)",
        )
    if not _is_authorized_admin(request.headers, username, repo_root):
        raise HTTPException(
            status_code=403,
            detail="Forbidden: administrator group ('authentik Admins') required",
        )


def verify_state_change_security(request: Request) -> None:
    """Enforce CSRF token, Origin check, and Authentik admin identity on state-changing endpoints."""
    repo_root = resolve_repo_root()
    username = _resolve_authenticated_identity(request)
    if not username:
        raise HTTPException(
            status_code=403,
            detail="Forbidden: missing authenticated identity header (X-Authentik-Username)",
        )
    if not _is_authorized_admin(request.headers, username, repo_root):
        raise HTTPException(
            status_code=403,
            detail="Forbidden: administrator group ('authentik Admins') required",
        )

    _verify_csrf_and_origin(request, repo_root)


def verify_setup_security(request: Request) -> None:
    """Enforce CSRF token, Origin check, and either Authentik SSO admin identity or Pre-Login First-Boot Wizard mode."""
    repo_root = resolve_repo_root()
    ident = get_appliance_identity(repo_root)
    username = _resolve_authenticated_identity(request)
    if username:
        if not _is_authorized_admin(request.headers, username, repo_root):
            raise HTTPException(
                status_code=403,
                detail="Forbidden: administrator group ('authentik Admins') required",
            )
    elif ident.get("firstboot_wizard_completed", True):
        raise HTTPException(
            status_code=403,
            detail="Forbidden: missing authenticated identity header (X-Authentik-Username)",
        )

    _verify_csrf_and_origin(request, repo_root)


def _extract_client_ip(request: Request) -> str:
    """Resolve client IP for bootstrap rate limiting.

    Uses the rightmost IP in ``X-Forwarded-For`` because reverse proxies (Caddy)
    append the true socket peer at the end, whereas attackers can spoof leftmost entries.
    """
    xff = (request.headers.get("X-Forwarded-For") or "").strip()
    if xff:
        parts = [p.strip() for p in xff.split(",") if p.strip()]
        if parts:
            return parts[-1]
    if request.client and request.client.host:
        return str(request.client.host)
    return "unknown"


class _BootstrapRateLimiter:
    """Per-IP brute-force lockout with exponential backoff after 5 failed bootstrap attempts."""

    def __init__(self, max_entries: int = 4096) -> None:
        self._lock = threading.Lock()
        self._records: Dict[str, Dict[str, Any]] = {}
        self._max_entries = max_entries

    def check_allowed(self, ip: str) -> None:
        now = time.monotonic()
        with self._lock:
            rec = self._records.get(ip)
            if rec and now < rec["lockout_until"]:
                retry_after = max(1, int(math.ceil(rec["lockout_until"] - now)))
                raise HTTPException(
                    status_code=429,
                    detail=f"Too many failed bootstrap verification attempts. Retry in {retry_after} seconds.",
                    headers={"Retry-After": str(retry_after)},
                )

    def record_failure(self, ip: str) -> None:
        now = time.monotonic()
        with self._lock:
            if ip not in self._records and len(self._records) >= self._max_entries:
                expired = [
                    k
                    for k, v in self._records.items()
                    if v["lockout_until"] <= now and (now - v["last_failure"]) > BOOTSTRAP_MAX_LOCKOUT_SECONDS
                ]
                for k in expired:
                    self._records.pop(k, None)
                if len(self._records) >= self._max_entries:
                    oldest = min(self._records.items(), key=lambda item: item[1]["last_failure"])[0]
                    self._records.pop(oldest, None)
            rec = self._records.setdefault(
                ip,
                {"failures": 0, "lockout_until": 0.0, "last_failure": now},
            )
            rec["failures"] += 1
            rec["last_failure"] = now
            if rec["failures"] >= BOOTSTRAP_MAX_FAILURES:
                exponent = min(rec["failures"] - BOOTSTRAP_MAX_FAILURES, 6)
                lockout_seconds = min(
                    BOOTSTRAP_MAX_LOCKOUT_SECONDS,
                    BOOTSTRAP_BASE_LOCKOUT_SECONDS * (2**exponent),
                )
                rec["lockout_until"] = now + lockout_seconds
                raise HTTPException(
                    status_code=429,
                    detail=f"Too many failed bootstrap verification attempts. Locked for {lockout_seconds} seconds.",
                    headers={"Retry-After": str(lockout_seconds)},
                )

    def reset(self, ip: str) -> None:
        with self._lock:
            self._records.pop(ip, None)


def _resolve_expected_bootstrap_tokens(repo_root: str) -> list[str]:
    """Return valid one-time bootstrap tokens strictly when pre-wizard (firstboot_wizard_completed is False)."""
    ident = get_appliance_identity(repo_root)
    if ident.get("firstboot_wizard_completed", True):
        return []

    file_env = parse_env_file_only(repo_root)
    env = parse_env_file(repo_root)
    imds = _query_imds_metadata()
    candidates: list[str] = [
        str(imds.get("instance_id") or "").strip(),
        str(file_env.get("BRAINSOS_INSTANCE_ID") or "").strip(),
        str(env.get("BRAINSOS_INSTANCE_ID") or "").strip(),
        str(file_env.get("BRAINSOS_BOOTSTRAP_TOKEN") or "").strip(),
        str(env.get("BRAINSOS_BOOTSTRAP_TOKEN") or "").strip(),
        str(file_env.get("BRAINSOS_ADMIN_PASSWORD") or "").strip(),
    ]

    data_dir = str(ident.get("data_dir") or os.path.join(repo_root, "data"))
    bt_file = os.path.join(data_dir, "control_plane", "bootstrap-token")
    if os.path.isfile(bt_file):
        try:
            with open(bt_file, "r", encoding="utf-8", errors="ignore") as f:
                candidates.append(f.read().strip())
        except Exception:
            pass

    seen: set[str] = set()
    unique: list[str] = []
    for tok in candidates:
        if tok and tok not in seen:
            seen.add(tok)
            unique.append(tok)
    return unique


def _validate_breakglass_secret(secret: str, instance_id: str = "") -> Optional[str]:
    """Validate custom high-entropy break-glass admin secret (min 16 chars, complex, != instance_id)."""
    clean = (secret or "").strip()
    if len(clean) < 16:
        return "Break-glass admin secret must be at least 16 characters long."
    try:
        sanitize_env_value(clean)
    except ValueError as exc:
        return str(exc)
    pw_err = validate_password_complexity(clean, username="admin", instance_id=instance_id)
    if pw_err:
        return pw_err
    if instance_id and clean.lower() == instance_id.strip().lower():
        return "Break-glass admin secret must not equal the EC2 Instance ID."
    return None


def _mint_wizard_session_token(wizard_hmac_key: bytes, ttl_seconds: int = WIZARD_SESSION_TTL_SECONDS) -> str:
    """Sign a stateless ``<exp>.<nonce>.<hmac_sha256>`` wizard session token."""
    exp = int(time.time()) + ttl_seconds
    nonce = secrets.token_hex(16)
    payload = f"{exp}.{nonce}"
    sig = hmac.new(wizard_hmac_key, payload.encode("utf-8"), hashlib.sha256).hexdigest()
    return f"{payload}.{sig}"


def _set_wizard_session_cookie(response: Any, token: str) -> None:
    response.set_cookie(
        key=WIZARD_SESSION_COOKIE,
        value=token,
        httponly=True,
        secure=True,
        samesite="strict",
        path="/",
        max_age=WIZARD_SESSION_TTL_SECONDS,
    )


def _clear_wizard_session_cookie(response: Any) -> None:
    response.delete_cookie(
        key=WIZARD_SESSION_COOKIE,
        path="/",
        httponly=True,
        secure=True,
        samesite="strict",
    )


def _verify_wizard_session_cookie(request: Request, repo_root: str, wizard_hmac_key: bytes) -> bool:
    """Verify stateless HMAC-SHA256 wizard cookie in constant time and reject post-wizard use."""
    ident = get_appliance_identity(repo_root)
    if ident.get("firstboot_wizard_completed", True):
        return False
    raw = (request.cookies.get(WIZARD_SESSION_COOKIE) or "").strip()
    parts = raw.split(".")
    if len(parts) != 3:
        return False
    exp_str, nonce, sig = parts
    if not exp_str.isdigit() or len(nonce) < 16 or not sig:
        return False
    if int(exp_str) < int(time.time()):
        return False
    expected_sig = hmac.new(
        wizard_hmac_key,
        f"{exp_str}.{nonce}".encode("utf-8"),
        hashlib.sha256,
    ).hexdigest()
    return secrets.compare_digest(sig, expected_sig)


def _minimal_prewizard_metadata(ident: Dict[str, Any]) -> Dict[str, Any]:
    """Return strictly non-sensitive pre-wizard metadata for unauthenticated wizard bootstrap."""
    return {
        "firstboot_wizard_completed": False,
        "unit_name": ident["unit_name"],
        "url": ident["url"],
        "tls_mode": ident["tls_mode"],
    }
