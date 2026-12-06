"""Public facade and FastAPI application factory for the brainsOS System Management API.

All internal implementations live in the acyclic ``brainsos_telemetry.system_api``
subpackage. This module preserves every public and test-monkeypatched symbol
(``get_repo_root``, ``subprocess``, ``time``, ``_UPDATE_CHECK_CACHE``, etc.).
"""

from __future__ import annotations

import logging
import os
import secrets
import subprocess as subprocess
import time as time

from fastapi import FastAPI, HTTPException, Request

from .system_api import AppContext
from .system_api.env_utils import (
    _IMDS_CACHE as _IMDS_CACHE,
)
from .system_api.env_utils import (
    _SAFE_ENV_VALUE_RE as _SAFE_ENV_VALUE_RE,
)
from .system_api.env_utils import (
    ALLOWED_HERMES_TOOL_KEYS as ALLOWED_HERMES_TOOL_KEYS,
)
from .system_api.env_utils import (
    HERMES_CUSTOM_KEY_RE as HERMES_CUSTOM_KEY_RE,
)
from .system_api.env_utils import (
    _parse_dotenv_path as _parse_dotenv_path,
)
from .system_api.env_utils import (
    _query_imds_metadata as _query_imds_metadata,
)
from .system_api.env_utils import (
    _render_safe_env_line as _render_safe_env_line,
)
from .system_api.env_utils import (
    _resolve_console_user as _resolve_console_user,
)
from .system_api.env_utils import (
    _strip_mail_prefix as _strip_mail_prefix,
)
from .system_api.env_utils import (
    _upsert_env_keys as _upsert_env_keys,
)
from .system_api.env_utils import (
    detect_appliance_platform as detect_appliance_platform,
)
from .system_api.env_utils import (
    get_default_api_host as get_default_api_host,
)
from .system_api.env_utils import (
    get_repo_root as get_repo_root,
)
from .system_api.env_utils import (
    mask_instance_id as mask_instance_id,
)
from .system_api.env_utils import (
    normalize_url_host as normalize_url_host,
)
from .system_api.env_utils import (
    parse_env_file as parse_env_file,
)
from .system_api.env_utils import (
    parse_env_file_only as parse_env_file_only,
)
from .system_api.jobs import (
    JobManager as JobManager,
)
from .system_api.jobs import (
    stream_job_logs as stream_job_logs,
)
from .system_api.jobs import (
    stream_prune_logs as stream_prune_logs,
)
from .system_api.jobs import (
    stream_system_update as stream_system_update,
)
from .system_api.routes_auth import register_auth_routes
from .system_api.routes_core import register_core_routes
from .system_api.routes_internal import register_internal_routes
from .system_api.routes_ops import register_ops_routes
from .system_api.schemas import ALLOWED_SERVICES as ALLOWED_SERVICES
from .system_api.security import (
    ADMIN_GROUP_NAMES as ADMIN_GROUP_NAMES,
)
from .system_api.security import (
    BOOTSTRAP_BASE_LOCKOUT_SECONDS as BOOTSTRAP_BASE_LOCKOUT_SECONDS,
)
from .system_api.security import (
    BOOTSTRAP_MAX_FAILURES as BOOTSTRAP_MAX_FAILURES,
)
from .system_api.security import (
    BOOTSTRAP_MAX_LOCKOUT_SECONDS as BOOTSTRAP_MAX_LOCKOUT_SECONDS,
)
from .system_api.security import (
    CSRF_TOKENS as CSRF_TOKENS,
)
from .system_api.security import (
    WIZARD_SESSION_COOKIE as WIZARD_SESSION_COOKIE,
)
from .system_api.security import (
    WIZARD_SESSION_TTL_SECONDS as WIZARD_SESSION_TTL_SECONDS,
)
from .system_api.security import (
    _BootstrapRateLimiter as _BootstrapRateLimiter,
)
from .system_api.security import (
    _clear_wizard_session_cookie as _clear_wizard_session_cookie,
)
from .system_api.security import (
    _extract_client_ip as _extract_client_ip,
)
from .system_api.security import (
    _is_allowed_origin as _is_allowed_origin,
)
from .system_api.security import (
    _is_authorized_admin as _is_authorized_admin,
)
from .system_api.security import (
    _minimal_prewizard_metadata as _minimal_prewizard_metadata,
)
from .system_api.security import (
    _mint_wizard_session_token as _mint_wizard_session_token,
)
from .system_api.security import (
    _resolve_authenticated_identity as _resolve_authenticated_identity,
)
from .system_api.security import (
    _resolve_authenticated_identity_from_headers as _resolve_authenticated_identity_from_headers,
)
from .system_api.security import (
    _resolve_expected_bootstrap_tokens as _resolve_expected_bootstrap_tokens,
)
from .system_api.security import (
    _set_wizard_session_cookie as _set_wizard_session_cookie,
)
from .system_api.security import (
    _validate_alb_oidc_config as _validate_alb_oidc_config,
)
from .system_api.security import (
    _validate_breakglass_secret as _validate_breakglass_secret,
)
from .system_api.security import (
    _verify_wizard_session_cookie as _verify_wizard_session_cookie,
)
from .system_api.security import (
    issue_csrf_token as issue_csrf_token,
)
from .system_api.security import (
    validate_csrf_token as validate_csrf_token,
)
from .system_api.security import (
    validate_password_complexity as validate_password_complexity,
)
from .system_api.security import (
    verify_admin_read_security as verify_admin_read_security,
)
from .system_api.security import (
    verify_internal_auth as verify_internal_auth,
)
from .system_api.security import (
    verify_setup_security as verify_setup_security,
)
from .system_api.security import (
    verify_state_change_security as verify_state_change_security,
)
from .system_api.status import (
    _UPDATE_CHECK_CACHE as _UPDATE_CHECK_CACHE,
)
from .system_api.status import (
    UPDATE_CHECK_CACHE_MAX_ENTRIES as UPDATE_CHECK_CACHE_MAX_ENTRIES,
)
from .system_api.status import (
    UPDATE_CHECK_CACHE_TTL_SECONDS as UPDATE_CHECK_CACHE_TTL_SECONDS,
)
from .system_api.status import (
    _assemble_system_status as _assemble_system_status,
)
from .system_api.status import (
    _mask_api_key as _mask_api_key,
)
from .system_api.status import (
    _read_cached_update_check as _read_cached_update_check,
)
from .system_api.status import (
    _run_update_check_subprocess as _run_update_check_subprocess,
)
from .system_api.status import (
    _write_cached_update_check as _write_cached_update_check,
)
from .system_api.status import (
    clear_update_check_cache as clear_update_check_cache,
)
from .system_api.status import (
    get_appliance_identity as get_appliance_identity,
)
from .system_api.status import (
    get_host_os_status as get_host_os_status,
)
from .system_api.status import (
    get_runners_status as get_runners_status,
)
from .system_api.status import (
    get_system_status as get_system_status,
)
from .system_api.status import (
    get_system_status_async as get_system_status_async,
)
from .system_api.terminal_ws import register_terminal_routes

logger = logging.getLogger("brainsos_telemetry.system")


def create_system_api_app() -> FastAPI:
    """Create a hardened FastAPI application exposing system telemetry & update management endpoints."""
    repo_root = get_repo_root()
    job_manager = JobManager(repo_root)
    bootstrap_limiter = _BootstrapRateLimiter()
    wizard_hmac_key = secrets.token_bytes(32)

    app = FastAPI(
        title="brainsOS System Management & Telemetry API",
        version="0.1.0",
        description="Universal status, version inspection, and live update management API for brainsOS appliances.",
    )
    app.state.bootstrap_limiter = bootstrap_limiter

    def _is_admin_or_wizard_session(request: Request) -> tuple[bool, bool]:
        ident = get_appliance_identity(repo_root)
        completed = bool(ident.get("firstboot_wizard_completed", True))
        username = _resolve_authenticated_identity(request)
        if username and _is_authorized_admin(request.headers, username, repo_root):
            return completed, True
        if not completed and _verify_wizard_session_cookie(request, repo_root, wizard_hmac_key):
            return completed, True
        return completed, False

    def _require_wizard_or_admin_read(request: Request) -> None:
        completed, authorized = _is_admin_or_wizard_session(request)
        if completed:
            verify_admin_read_security(request)
            return
        if not authorized:
            raise HTTPException(
                status_code=403,
                detail="Forbidden: valid wizard session or administrator identity required",
            )

    ctx = AppContext(
        repo_root=repo_root,
        job_manager=job_manager,
        bootstrap_limiter=bootstrap_limiter,
        wizard_hmac_key=wizard_hmac_key,
        is_admin_or_wizard_session=_is_admin_or_wizard_session,
        require_wizard_or_admin_read=_require_wizard_or_admin_read,
    )
    register_core_routes(app, ctx)
    register_auth_routes(app, ctx)
    register_ops_routes(app, ctx)
    register_internal_routes(app, ctx)
    register_terminal_routes(app, ctx)
    return app


def main() -> None:
    """Console entrypoint for brainsos-system-api."""
    import argparse

    import uvicorn

    parser = argparse.ArgumentParser(description="brainsOS System Management & Telemetry API")
    parser.add_argument("--host", default=None, help="Host to bind to (defaults to Docker bridge gateway)")
    parser.add_argument("--port", type=int, default=None, help="Port to bind to (default: 8010)")
    args, _ = parser.parse_known_args()

    raw_host = (args.host or "").strip()
    if raw_host in ("0.0.0.0", "::"):
        logger.error("Refusing wildcard --host %r; falling back to auto-detected gateway.", raw_host)
        raw_host = ""
    host = raw_host or get_default_api_host()
    port = args.port or int(os.environ.get("BRAINSOS_SYSTEM_API_PORT", "8010"))
    logger.info(f"Starting brainsOS System API daemon on http://{host}:{port}")
    uvicorn.run("brainsos_telemetry.system:create_system_api_app", host=host, port=port, factory=True, log_level="info")


if __name__ == "__main__":
    main()
