"""Authentication, ALB OIDC, break-glass, Cognito SSO, and First-Boot Wizard setup routes."""

from __future__ import annotations

import os
import re
import secrets
import subprocess
from datetime import datetime, timezone
from typing import Dict, Optional

from fastapi import Depends, FastAPI, HTTPException, Request
from fastapi.responses import JSONResponse
from starlette.responses import Response

from brainsos_telemetry.alb_auth import (
    AlbAuthError,
    authenticate_alb_headers,
    build_cognito_well_known_url,
    current_env_for_repo,
    is_truthy,
    sanitize_env_value,
    validate_breakglass_toggle,
)

from . import AppContext
from .env_utils import (
    _query_imds_metadata,
    _strip_mail_prefix,
    _upsert_env_keys,
    normalize_url_host,
    parse_env_file,
    parse_env_file_only,
)
from .jobs import job_conflict_response, job_sse_response
from .schemas import (
    BreakglassConfigRequest,
    CognitoConfigRequest,
    FirstbootSessionRequest,
    SetupRequest,
)
from .security import (
    _clear_wizard_session_cookie,
    _extract_client_ip,
    _is_authorized_admin,
    _mint_wizard_session_token,
    _resolve_authenticated_identity,
    _resolve_expected_bootstrap_tokens,
    _set_wizard_session_cookie,
    _validate_alb_oidc_config,
    _validate_breakglass_secret,
    _verify_wizard_session_cookie,
    validate_password_complexity,
    verify_admin_read_security,
    verify_internal_auth,
    verify_setup_security,
    verify_state_change_security,
)
from .status import get_appliance_identity


def register_auth_routes(app: FastAPI, ctx: AppContext) -> None:
    """Register ALB forward-auth, break-glass, Cognito SSO, firstboot session, and setup routes."""
    repo_root = ctx.repo_root
    job_manager = ctx.job_manager
    bootstrap_limiter = ctx.bootstrap_limiter
    wizard_hmac_key = ctx.wizard_hmac_key

    @app.api_route(
        "/api/v1/system/auth/alb-verify",
        methods=["GET", "POST", "HEAD"],
        dependencies=[Depends(verify_internal_auth)],
    )
    async def verify_alb_forward_auth(request: Request) -> JSONResponse:
        file_env = parse_env_file_only(repo_root)
        merged_env = current_env_for_repo(file_env, os.environ)
        if is_truthy(merged_env.get("AUTH_ALB_OIDC_ENABLED"), default=False):
            _validate_alb_oidc_config(
                merged_env.get("AUTH_ALB_SIGNER_ARN") or "",
                merged_env.get("AUTH_ALB_ISSUER") or "",
                required=True,
            )
        try:
            auth_result = authenticate_alb_headers(request.headers, merged_env)
        except AlbAuthError as exc:
            return JSONResponse(status_code=exc.status_code, content={"detail": exc.detail})
        return JSONResponse(
            status_code=200,
            content={
                "authenticated": True,
                "sub": auth_result["sub"],
                "username": auth_result["username"],
                "is_owner": auth_result["is_owner"],
                "is_admin": auth_result["is_admin"],
            },
            headers=auth_result["headers"],
        )

    @app.get(
        "/api/v1/system/security/breakglass",
        dependencies=[Depends(verify_internal_auth), Depends(verify_admin_read_security)],
    )
    async def get_breakglass_status() -> JSONResponse:
        file_env = parse_env_file_only(repo_root)
        merged_env = current_env_for_repo(file_env, os.environ)
        enabled = is_truthy(merged_env.get("BRAINSOS_BREAKGLASS_ENABLED"), default=True)
        disable_block_reason = validate_breakglass_toggle(False, merged_env)
        superuser = (
            merged_env.get("BRAINSOS_SUPERUSER_USERNAME")
            or merged_env.get("BRAINSOS_ADMIN_USERNAME")
            or ""
        ).strip()
        return JSONResponse(
            content={
                "breakglass_enabled": enabled,
                "has_named_superuser": bool(superuser and superuser.lower() not in ("admin", "akadmin")),
                "user_sub": (merged_env.get("BRAINSOS_USER_SUB") or "").strip(),
                "cognito_enabled": is_truthy(merged_env.get("AUTH_COGNITO_ENABLED"), default=False),
                "alb_oidc_enabled": is_truthy(merged_env.get("AUTH_ALB_OIDC_ENABLED"), default=False),
                "can_disable": disable_block_reason is None,
                "disable_block_reason": disable_block_reason,
            }
        )

    @app.post(
        "/api/v1/system/security/breakglass",
        dependencies=[Depends(verify_internal_auth), Depends(verify_state_change_security)],
    )
    async def update_breakglass_status(req: BreakglassConfigRequest) -> JSONResponse:
        file_env = parse_env_file_only(repo_root)
        merged_env = current_env_for_repo(file_env, os.environ)
        err = validate_breakglass_toggle(req.enabled, merged_env)
        if err:
            raise HTTPException(status_code=400, detail=err)

        env_file = os.path.join(repo_root, ".env")
        val_str = "true" if req.enabled else "false"
        updates: Dict[str, str] = {
            "BRAINSOS_BREAKGLASS_ENABLED": val_str,
            "BRAINSOS_BREAKGLASS_EXPLICIT": "true" if req.enabled else "false",
        }
        proc_extra_env = dict(os.environ)

        if req.enabled:
            raw_imds = _query_imds_metadata()
            inst_id = (raw_imds.get("instance_id") or merged_env.get("BRAINSOS_INSTANCE_ID") or "").strip()
            raw_secret = (req.admin_secret or "").strip()
            if raw_secret:
                sec_err = _validate_breakglass_secret(raw_secret, inst_id)
                if sec_err:
                    raise HTTPException(status_code=400, detail=sec_err)
                updates["BRAINSOS_INSTANCE_ADMIN_PASSWORD"] = raw_secret
                proc_extra_env["BRAINSOS_NEW_BREAKGLASS_SECRET"] = raw_secret
            else:
                existing_bg_pw = (merged_env.get("BRAINSOS_INSTANCE_ADMIN_PASSWORD") or "").strip()
                if _validate_breakglass_secret(existing_bg_pw, inst_id) is not None:
                    raise HTTPException(
                        status_code=400,
                        detail="Enabling break-glass requires a custom high-entropy admin_secret (min 16 characters, distinct from EC2 Instance ID).",
                    )

        _upsert_env_keys(repo_root, env_file, updates)

        if req.apply_now and os.environ.get("BRAINSOS_STAGE") != "test":
            set_domain_script = os.path.join(repo_root, "scripts/control/set-domain.sh")
            if os.path.isfile(set_domain_script):
                flag = "--breakglass" if req.enabled else "--no-breakglass"
                subprocess.Popen(
                    ["bash", set_domain_script, "--internal", "--skip-dns-check", flag],
                    cwd=repo_root,
                    env=proc_extra_env,
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                )

        return JSONResponse(
            content={
                "status": "updated",
                "breakglass_enabled": req.enabled,
            }
        )

    @app.get(
        "/api/v1/system/sso/cognito",
        dependencies=[Depends(verify_internal_auth), Depends(verify_admin_read_security)],
    )
    async def get_cognito_sso_config() -> JSONResponse:
        ident = get_appliance_identity(repo_root)
        file_env = parse_env_file_only(repo_root)
        merged_env = current_env_for_repo(file_env, os.environ)
        return JSONResponse(
            content={
                "cognito_enabled": ident["cognito_enabled"],
                "region": ident["cognito_region"],
                "user_pool_id": ident["cognito_user_pool_id"],
                "domain": ident["cognito_domain"],
                "client_id": ident["cognito_client_id"],
                "client_secret_configured": ident["cognito_client_secret_configured"],
                "admin_group": ident["cognito_admin_group"],
                "redirect_uri": ident["cognito_redirect_uri"],
                "alb_oidc_enabled": ident["alb_oidc_enabled"],
                "alb_signer_arn": ident["alb_signer_arn"],
                "alb_issuer": (merged_env.get("AUTH_ALB_ISSUER") or "").strip(),
                "user_sub": ident["user_sub"],
                "owner_only": ident["owner_only"],
            }
        )

    @app.post(
        "/api/v1/system/sso/cognito",
        dependencies=[Depends(verify_internal_auth), Depends(verify_state_change_security)],
    )
    async def update_cognito_sso_config(req: CognitoConfigRequest) -> JSONResponse:
        file_env = parse_env_file_only(repo_root)
        merged_env = current_env_for_repo(file_env, os.environ)
        updates: Dict[str, str] = {}

        try:
            str_map = {
                "AUTH_COGNITO_REGION": req.region,
                "AUTH_COGNITO_USER_POOL_ID": req.user_pool_id,
                "AUTH_COGNITO_DOMAIN": req.domain,
                "AUTH_COGNITO_CLIENT_ID": req.client_id,
                "AUTH_COGNITO_CLIENT_SECRET": req.client_secret,
                "AUTH_COGNITO_ADMIN_GROUP": req.admin_group,
                "AUTH_ALB_SIGNER_ARN": req.alb_signer_arn,
                "AUTH_ALB_ISSUER": req.alb_issuer,
                "BRAINSOS_USER_SUB": req.user_sub,
            }
            for k, v in str_map.items():
                if v is not None:
                    updates[k] = sanitize_env_value(v)
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc))

        if req.enabled is not None:
            updates["AUTH_COGNITO_ENABLED"] = "true" if req.enabled else "false"
        if req.alb_oidc_enabled is not None:
            updates["AUTH_ALB_OIDC_ENABLED"] = "true" if req.alb_oidc_enabled else "false"
        if req.owner_only is not None:
            updates["BRAINSOS_OWNER_ONLY"] = "true" if req.owner_only else "false"

        if not updates and req.breakglass_enabled is None:
            raise HTTPException(status_code=400, detail="No Cognito or ALB OIDC fields supplied")

        next_env = {**merged_env, **updates}
        alb_enabled_next = is_truthy(next_env.get("AUTH_ALB_OIDC_ENABLED"), default=False)
        _validate_alb_oidc_config(
            next_env.get("AUTH_ALB_SIGNER_ARN") or "",
            next_env.get("AUTH_ALB_ISSUER") or "",
            required=alb_enabled_next,
        )

        cognito_active = is_truthy(next_env.get("AUTH_COGNITO_ENABLED"), default=False)
        if cognito_active:
            reg = (next_env.get("AUTH_COGNITO_REGION") or "").strip()
            pool = (next_env.get("AUTH_COGNITO_USER_POOL_ID") or "").strip()
            cid = (next_env.get("AUTH_COGNITO_CLIENT_ID") or "").strip()
            if not (reg and pool and cid):
                raise HTTPException(
                    status_code=400,
                    detail="AUTH_COGNITO_ENABLED=true requires region, user_pool_id, and client_id",
                )
            try:
                build_cognito_well_known_url(reg, pool)
            except ValueError as exc:
                raise HTTPException(status_code=400, detail=str(exc))

        if req.breakglass_enabled is True:
            updates["BRAINSOS_BREAKGLASS_ENABLED"] = "true"
            updates["BRAINSOS_BREAKGLASS_EXPLICIT"] = "true"
        elif req.breakglass_enabled is False:
            err = validate_breakglass_toggle(False, next_env)
            if err:
                raise HTTPException(status_code=400, detail=err)
            updates["BRAINSOS_BREAKGLASS_ENABLED"] = "false"
            updates["BRAINSOS_BREAKGLASS_EXPLICIT"] = "false"
        elif (cognito_active or alb_enabled_next) and not is_truthy(
            merged_env.get("BRAINSOS_BREAKGLASS_EXPLICIT"), default=False
        ):
            if validate_breakglass_toggle(False, next_env) is None:
                updates["BRAINSOS_BREAKGLASS_ENABLED"] = "false"
                updates["BRAINSOS_BREAKGLASS_EXPLICIT"] = "false"

        env_file = os.path.join(repo_root, ".env")
        _upsert_env_keys(repo_root, env_file, updates)

        if req.reload_sso and os.environ.get("BRAINSOS_STAGE") != "test":
            reload_script = os.path.join(repo_root, "scripts/control/reload-env.sh")
            if os.path.isfile(reload_script):
                subprocess.Popen(
                    ["bash", reload_script, "--no-urls"],
                    cwd=repo_root,
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                )

        ident = get_appliance_identity(repo_root)
        return JSONResponse(
            content={
                "status": "updated",
                "cognito_enabled": ident["cognito_enabled"],
                "alb_oidc_enabled": ident["alb_oidc_enabled"],
                "redirect_uri": ident["cognito_redirect_uri"],
                "user_sub": ident["user_sub"],
                "owner_only": ident["owner_only"],
            }
        )

    def _verify_bootstrap_token(provided_token: str, client_ip: str) -> None:
        bootstrap_limiter.check_allowed(client_ip)
        expected_tokens = _resolve_expected_bootstrap_tokens(repo_root)
        clean_tok = (provided_token or "").strip()
        matched = bool(
            clean_tok
            and expected_tokens
            and any(secrets.compare_digest(clean_tok, tok) for tok in expected_tokens)
        )
        if not matched:
            bootstrap_limiter.record_failure(client_ip)
            raise HTTPException(
                status_code=403,
                detail="Invalid EC2 Instance ID / bootstrap token. Enter the exact Instance ID or host bootstrap token to authorize initial setup.",
            )
        bootstrap_limiter.reset(client_ip)

    @app.post(
        "/api/v1/system/firstboot/session",
        dependencies=[Depends(verify_internal_auth), Depends(verify_setup_security)],
    )
    async def create_firstboot_session(req: FirstbootSessionRequest, request: Request) -> JSONResponse:
        ident = get_appliance_identity(repo_root)
        if ident.get("firstboot_wizard_completed", True):
            raise HTTPException(
                status_code=403,
                detail="First-boot wizard already completed; bootstrap session disabled.",
            )
        _verify_bootstrap_token(req.bootstrap_token, _extract_client_ip(request))
        session_tok = _mint_wizard_session_token(wizard_hmac_key)
        resp = JSONResponse(
            content={
                "authenticated": True,
                "wizard_session": True,
                "identity": ident,
            }
        )
        _set_wizard_session_cookie(resp, session_tok)
        return resp

    @app.post(
        "/api/v1/system/setup",
        dependencies=[Depends(verify_internal_auth), Depends(verify_setup_security)],
    )
    @app.post(
        "/api/v1/system/domain",
        dependencies=[Depends(verify_internal_auth), Depends(verify_setup_security)],
    )
    @app.post(
        "/api/v1/system/identity",
        dependencies=[Depends(verify_internal_auth), Depends(verify_setup_security)],
    )
    async def trigger_setup(req: SetupRequest, request: Request) -> Response:
        ident = get_appliance_identity(repo_root)
        env = parse_env_file(repo_root)
        completed = bool(ident.get("firstboot_wizard_completed", True))
        resolved_user = _resolve_authenticated_identity(request)
        has_sso = bool(resolved_user and _is_authorized_admin(request.headers, resolved_user, repo_root))
        mint_wizard_cookie = False

        # Pre-wizard: require either a valid brainsos_wizard_session cookie or a valid one-time bootstrap_token.
        # Post-wizard: INSTANCE_ID bootstrap is permanently disabled; verify_setup_security already requires SSO admin.
        if not completed:
            has_wizard_cookie = _verify_wizard_session_cookie(request, repo_root, wizard_hmac_key)
            has_token_arg = req.bootstrap_token is not None and req.bootstrap_token.strip() != ""
            if (not has_sso and not has_wizard_cookie) or has_token_arg:
                _verify_bootstrap_token(req.bootstrap_token or "", _extract_client_ip(request))
                mint_wizard_cookie = True
        elif not has_sso:
            raise HTTPException(
                status_code=403,
                detail="Forbidden: bootstrap token disabled after wizard completion; administrator SSO required.",
            )

        if req.dismiss_only:
            wizard_flag = os.path.join(repo_root, ".brainsos-wizard-completed")
            try:
                with open(wizard_flag, "w", encoding="utf-8") as f:
                    f.write(datetime.now(timezone.utc).isoformat() + "\n")
                env_file = os.path.join(repo_root, ".env")
                dismiss_updates: Dict[str, str] = {"BRAINSOS_WIZARD_COMPLETED": "true"}
                raw_imds = _query_imds_metadata()
                inst_id = (raw_imds.get("instance_id") or env.get("BRAINSOS_INSTANCE_ID") or "").strip()
                existing_bg_pw = (env.get("BRAINSOS_INSTANCE_ADMIN_PASSWORD") or "").strip()
                if not (
                    is_truthy(env.get("BRAINSOS_BREAKGLASS_EXPLICIT"), default=False)
                    and _validate_breakglass_secret(existing_bg_pw, inst_id) is None
                ):
                    dismiss_updates["BRAINSOS_BREAKGLASS_ENABLED"] = "false"
                    dismiss_updates["BRAINSOS_BREAKGLASS_EXPLICIT"] = "false"
                if os.path.isfile(env_file):
                    _upsert_env_keys(repo_root, env_file, dismiss_updates)
                if os.environ.get("BRAINSOS_STAGE") != "test":
                    subprocess.Popen(
                        ["docker", "compose", "up", "-d", "caddy"],
                        cwd=repo_root,
                        stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL,
                    )
            except Exception as e:
                raise HTTPException(status_code=500, detail=f"Failed writing wizard completion flag: {e}")
            dismiss_resp = JSONResponse(content={"status": "dismissed", "firstboot_wizard_completed": True})
            _clear_wizard_session_cookie(dismiss_resp)
            return dismiss_resp

        fqdn_re = re.compile(r"^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$")
        ipv4_re = re.compile(r"^(\d{1,3}\.){3}\d{1,3}$")

        unit_name: Optional[str] = None
        if req.unit_name is not None and req.unit_name.strip():
            unit_name = req.unit_name.strip()
            if "\n" in unit_name or "\r" in unit_name or "'" in unit_name or len(unit_name) > 128:
                raise HTTPException(status_code=400, detail="Invalid unit_name.")

        # Fast-path: When saving ONLY unit_name from the System & Identity card, update .env
        # directly without running set-domain.sh or restarting Caddy/Authentik containers.
        is_unit_name_only = bool(
            unit_name
            and not (req.url and req.url.strip())
            and not (req.local_domain and req.local_domain.strip())
            and not (req.superuser_name and req.superuser_name.strip())
            and not (req.superuser_username and req.superuser_username.strip())
            and not (req.superuser_password and req.superuser_password.strip())
            and not (req.admin_username and req.admin_username.strip())
            and not (req.admin_password and req.admin_password.strip())
            and not (req.acme_email and req.acme_email.strip())
            and req.cognito_enabled is None
            and req.alb_oidc_enabled is None
            and not (req.alb_signer_arn and req.alb_signer_arn.strip())
            and not (req.alb_issuer and req.alb_issuer.strip())
            and req.breakglass_enabled is None
            and not (req.breakglass_secret and req.breakglass_secret.strip())
        )
        if is_unit_name_only and unit_name is not None:
            env_file = os.path.join(repo_root, ".env")
            try:
                _upsert_env_keys(repo_root, env_file, {"BRAINSOS_UNIT_NAME": unit_name})
            except Exception as e:
                raise HTTPException(status_code=500, detail=f"Failed updating BRAINSOS_UNIT_NAME: {e}")
            updated_ident = get_appliance_identity(repo_root)
            return JSONResponse(
                content={
                    "status": "updated",
                    "unit_name": unit_name,
                    "identity": updated_ident,
                }
            )

        superuser_name: Optional[str] = None
        if req.superuser_name is not None and req.superuser_name.strip():
            superuser_name = req.superuser_name.strip()
            if "\n" in superuser_name or "\r" in superuser_name or "'" in superuser_name or len(superuser_name) > 128:
                raise HTTPException(status_code=400, detail="Invalid superuser_name.")

        if req.superuser_username is not None and req.superuser_username.strip().lower() == "admin":
            raise HTTPException(
                status_code=400,
                detail="Superuser username cannot be 'admin' ('admin' is reserved for system break-glass only).",
            )

        raw_username = (
            req.superuser_username
            if (req.superuser_username and req.superuser_username.strip())
            else req.admin_username
        )
        admin_username: Optional[str] = None
        if raw_username is not None and raw_username.strip():
            admin_username = raw_username.strip()
            if not re.match(r"^[a-zA-Z0-9._-]{2,64}$", admin_username):
                raise HTTPException(
                    status_code=400,
                    detail=f"Invalid username '{raw_username}'. Use 2-64 alphanumeric, dot, underscore, or hyphen characters.",
                )

        local_domain: Optional[str] = None
        if req.local_domain is not None and req.local_domain.strip():
            local_domain = _strip_mail_prefix(normalize_url_host(req.local_domain))
            if not fqdn_re.match(local_domain):
                raise HTTPException(
                    status_code=400,
                    detail=f"Invalid local_domain '{req.local_domain}'. Must be a valid FQDN (e.g. jsm.aws.cloud.brainsos.ai).",
                )
        elif ident.get("userdata_routing_configured") and ident.get("local_domain") and fqdn_re.match(str(ident["local_domain"])):
            local_domain = str(ident["local_domain"])
        elif admin_username and admin_username.lower() != "admin":
            if ident.get("local_domain") in ("local.brainsos.ai", "admin.aws.cloud.brainsos.ai"):
                local_domain = f"{admin_username.lower()}.aws.cloud.brainsos.ai"

        raw_password = (
            req.superuser_password
            if (req.superuser_password is not None and req.superuser_password != "")
            else req.admin_password
        )
        if raw_password is not None and raw_password != "":
            raw_imds = _query_imds_metadata()
            inst_id = (raw_imds.get("instance_id") or env.get("BRAINSOS_INSTANCE_ID") or "").strip()
            pw_err = validate_password_complexity(raw_password, username=admin_username or "", instance_id=inst_id)
            if pw_err:
                raise HTTPException(status_code=400, detail=pw_err)

        ident = get_appliance_identity(repo_root)
        target_url = _strip_mail_prefix(normalize_url_host(req.url)) if (req.url and req.url.strip()) else ident["url"]
        if not (fqdn_re.match(target_url) or ipv4_re.match(target_url) or target_url == "localhost"):
            raise HTTPException(
                status_code=400,
                detail=f"Invalid external URL / hostname '{req.url}'.",
            )

        default_tls = str(ident.get("tls_mode") or "internal") if ident.get("userdata_routing_configured") else "internal"
        tls_mode = (req.tls_mode or default_tls).strip().lower()
        if tls_mode == "public_acme":
            tls_mode = "acme"
        if tls_mode not in ("internal", "acme", "route53"):
            raise HTTPException(
                status_code=400,
                detail=f"Invalid tls_mode '{req.tls_mode}'. Must be one of: internal, acme, public_acme, route53.",
            )

        default_acme_email = str(ident.get("acme_email") or "") if ident.get("userdata_routing_configured") else ""
        acme_email = (req.acme_email or default_acme_email).strip()
        if tls_mode in ("acme", "route53"):
            if not acme_email and local_domain and "." in local_domain:
                acme_email = f"{(admin_username or 'ops')}@{local_domain}"
            if not acme_email or not re.match(r"^[^@\s]+@[^@\s]+\.[^@\s]+$", acme_email):
                raise HTTPException(
                    status_code=400,
                    detail="A valid ACME contact email address is required for public ACME or Route 53 TLS modes.",
                )

        set_domain_script = os.path.join(repo_root, "scripts/control/set-domain.sh")
        if not os.path.isfile(set_domain_script):
            raise HTTPException(status_code=500, detail="scripts/control/set-domain.sh not found")

        cmd = [set_domain_script, "--url", target_url]
        if unit_name:
            cmd.extend(["--unit-name", unit_name])
        if local_domain:
            cmd.extend(["--local-domain", local_domain])
        if superuser_name:
            cmd.extend(["--superuser-name", superuser_name])
        if admin_username:
            cmd.extend(["--admin-username", admin_username])
        if tls_mode == "internal":
            cmd.append("--internal")
        elif tls_mode == "route53":
            cmd.extend(["--dns", "route53", "--email", acme_email])
        else:
            cmd.extend(["--email", acme_email])

        if req.mark_wizard_completed:
            cmd.append("--mark-wizard-completed")

        try:
            eff_alb_enabled = (
                req.alb_oidc_enabled
                if req.alb_oidc_enabled is not None
                else is_truthy(env.get("AUTH_ALB_OIDC_ENABLED"), default=False)
            )
            eff_signer = (
                sanitize_env_value(req.alb_signer_arn)
                if req.alb_signer_arn is not None
                else (env.get("AUTH_ALB_SIGNER_ARN") or "").strip()
            )
            eff_issuer = (
                sanitize_env_value(req.alb_issuer)
                if req.alb_issuer is not None
                else (env.get("AUTH_ALB_ISSUER") or "").strip()
            )
            eff_su = admin_username or (env.get("BRAINSOS_SUPERUSER_USERNAME") or "").strip()
            eff_sub = (
                sanitize_env_value(req.user_sub)
                if req.user_sub is not None
                else (env.get("BRAINSOS_USER_SUB") or "").strip()
            )
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc))

        if eff_alb_enabled or req.alb_signer_arn is not None or req.alb_issuer is not None:
            _validate_alb_oidc_config(eff_signer, eff_issuer, required=bool(eff_alb_enabled))

        eff_cog = (
            req.cognito_enabled
            if req.cognito_enabled is not None
            else is_truthy(env.get("AUTH_COGNITO_ENABLED"), default=False)
        )
        next_setup_env = {
            **env,
            "BRAINSOS_SUPERUSER_USERNAME": eff_su,
            "BRAINSOS_USER_SUB": eff_sub,
            "AUTH_COGNITO_ENABLED": "true" if eff_cog else "false",
            "AUTH_ALB_OIDC_ENABLED": "true" if eff_alb_enabled else "false",
        }
        credential_setup_done = bool(
            (admin_username and admin_username.lower() not in ("admin", "akadmin") and raw_password)
            or (eff_sub and (eff_cog or eff_alb_enabled))
        )
        env_file_path = os.path.join(repo_root, ".env")
        breakglass_secret_val = ""
        if req.breakglass_enabled is True:
            raw_imds_bg = _query_imds_metadata()
            bg_inst_id = (raw_imds_bg.get("instance_id") or env.get("BRAINSOS_INSTANCE_ID") or "").strip()
            raw_bg_secret = (req.breakglass_secret or "").strip()
            if raw_bg_secret:
                sec_err = _validate_breakglass_secret(raw_bg_secret, bg_inst_id)
                if sec_err:
                    raise HTTPException(status_code=400, detail=sec_err)
                breakglass_secret_val = raw_bg_secret
            else:
                existing_bg_pw = (env.get("BRAINSOS_INSTANCE_ADMIN_PASSWORD") or "").strip()
                if _validate_breakglass_secret(existing_bg_pw, bg_inst_id) is not None:
                    raise HTTPException(
                        status_code=400,
                        detail="Enabling break-glass requires a custom high-entropy breakglass_secret (min 16 characters, distinct from EC2 Instance ID).",
                    )
            cmd.append("--breakglass")
            if not req.dry_run and os.path.isfile(env_file_path):
                bg_updates = {"BRAINSOS_BREAKGLASS_EXPLICIT": "true"}
                if breakglass_secret_val:
                    bg_updates["BRAINSOS_INSTANCE_ADMIN_PASSWORD"] = breakglass_secret_val
                _upsert_env_keys(repo_root, env_file_path, bg_updates)
        elif req.breakglass_enabled is False:
            err = validate_breakglass_toggle(False, next_setup_env)
            if err:
                raise HTTPException(status_code=400, detail=err)
            cmd.append("--no-breakglass")
            if not req.dry_run and os.path.isfile(env_file_path):
                _upsert_env_keys(repo_root, env_file_path, {"BRAINSOS_BREAKGLASS_EXPLICIT": "false"})
        elif credential_setup_done and not is_truthy(env.get("BRAINSOS_BREAKGLASS_EXPLICIT"), default=False):
            if validate_breakglass_toggle(False, next_setup_env) is None:
                cmd.append("--no-breakglass")
                if not req.dry_run and os.path.isfile(env_file_path):
                    _upsert_env_keys(
                        repo_root,
                        env_file_path,
                        {"BRAINSOS_BREAKGLASS_ENABLED": "false", "BRAINSOS_BREAKGLASS_EXPLICIT": "false"},
                    )

        if req.cognito_enabled is True:
            cmd.append("--cognito-enabled")
            if not (req.cognito_region and req.cognito_user_pool_id and req.cognito_client_id):
                raise HTTPException(
                    status_code=400,
                    detail="Cognito federation requires region, user_pool_id, and client_id.",
                )
            try:
                build_cognito_well_known_url(req.cognito_region, req.cognito_user_pool_id)
            except ValueError as exc:
                raise HTTPException(status_code=400, detail=str(exc))
            cmd.extend(["--cognito-region", sanitize_env_value(req.cognito_region)])
            cmd.extend(["--cognito-pool-id", sanitize_env_value(req.cognito_user_pool_id)])
            cmd.extend(["--cognito-client-id", sanitize_env_value(req.cognito_client_id)])
            if req.cognito_domain and req.cognito_domain.strip():
                cmd.extend(["--cognito-domain", sanitize_env_value(req.cognito_domain)])
            if req.cognito_admin_group and req.cognito_admin_group.strip():
                cmd.extend(["--cognito-admin-group", sanitize_env_value(req.cognito_admin_group)])
        elif req.cognito_enabled is False:
            cmd.append("--no-cognito")
        if req.alb_oidc_enabled is True:
            cmd.append("--alb-oidc")
        elif req.alb_oidc_enabled is False:
            cmd.append("--no-alb-oidc")
        if req.alb_signer_arn and req.alb_signer_arn.strip():
            cmd.extend(["--alb-signer-arn", eff_signer])
        if req.alb_issuer and req.alb_issuer.strip():
            cmd.extend(["--alb-issuer", eff_issuer])
        if req.user_sub and req.user_sub.strip():
            cmd.extend(["--user-sub", eff_sub])
        if req.owner_only is True:
            cmd.append("--owner-only")
        elif req.owner_only is False:
            cmd.append("--no-owner-only")
        if req.force:
            cmd.append("--force")
        if req.dry_run:
            cmd.append("--dry-run")

        extra_env: Dict[str, str] = {}
        if raw_password:
            extra_env["BRAINSOS_NEW_ADMIN_PASSWORD"] = raw_password
            extra_env["BRAINSOS_NEW_SUPERUSER_PASSWORD"] = raw_password
        if breakglass_secret_val:
            extra_env["BRAINSOS_NEW_BREAKGLASS_SECRET"] = breakglass_secret_val
        if req.cognito_client_secret and req.cognito_client_secret.strip():
            extra_env["BRAINSOS_NEW_COGNITO_CLIENT_SECRET"] = sanitize_env_value(req.cognito_client_secret)
        if superuser_name:
            extra_env["BRAINSOS_SUPERUSER_NAME"] = superuser_name
        if unit_name:
            extra_env["BRAINSOS_UNIT_NAME"] = unit_name

        job = await job_manager.start_job("setup", cmd, extra_env=extra_env)
        if "error" in job and job["error"] == "conflict":
            return job_conflict_response(job)

        stream_resp = job_sse_response(job, include_job_id_header=True)
        if mint_wizard_cookie:
            _set_wizard_session_cookie(stream_resp, _mint_wizard_session_token(wizard_hmac_key))
        return stream_resp
