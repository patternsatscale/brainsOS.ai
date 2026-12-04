"""Core read/telemetry/CSRF/DNS endpoints for System Management API."""

from __future__ import annotations

import os
import re
import socket
from typing import Optional

from fastapi import Depends, FastAPI, HTTPException, Request
from fastapi.responses import JSONResponse

from . import AppContext
from .env_utils import _query_imds_metadata, mask_instance_id, normalize_url_host, parse_env_file, parse_env_file_only
from .schemas import DnsCheckRequest
from .security import (
    _is_authorized_admin,
    _minimal_prewizard_metadata,
    _resolve_authenticated_identity,
    issue_csrf_token,
    verify_admin_read_security,
    verify_internal_auth,
)
from .status import get_appliance_identity, get_system_status_async


def register_core_routes(app: FastAPI, ctx: AppContext) -> None:
    """Register health, CSRF, status, identity, user profile, and DNS-check routes."""
    repo_root = ctx.repo_root

    @app.get("/health")
    @app.get("/api/v1/system/health")
    async def health() -> dict[str, str]:
        return {"status": "healthy", "service": "brainsos-telemetry-system"}

    @app.get("/api/v1/system/csrf", dependencies=[Depends(verify_internal_auth)])
    async def get_csrf() -> JSONResponse:
        token = issue_csrf_token()
        response = JSONResponse(content={"csrf_token": token})
        response.set_cookie(
            key="brainsos_csrf_token",
            value=token,
            httponly=True,
            samesite="strict",
            secure=True,
        )
        return response

    @app.get("/api/v1/system/status", dependencies=[Depends(verify_internal_auth)])
    async def status(request: Request) -> JSONResponse:
        completed, authorized = ctx.is_admin_or_wizard_session(request)
        if completed:
            verify_admin_read_security(request)
            return JSONResponse(content=await get_system_status_async())
        if authorized:
            return JSONResponse(content=await get_system_status_async())
        return JSONResponse(content=_minimal_prewizard_metadata(get_appliance_identity(repo_root)))

    @app.get("/api/v1/system/identity", dependencies=[Depends(verify_internal_auth)])
    async def identity(request: Request) -> JSONResponse:
        ident = get_appliance_identity(repo_root)
        if ident.get("firstboot_wizard_completed", True):
            username = _resolve_authenticated_identity(request)
            if not username or not _is_authorized_admin(request.headers, username, repo_root):
                return JSONResponse(
                    content={
                        "firstboot_wizard_completed": True,
                        "unit_name": ident["unit_name"],
                        "auth_cognito_enabled": bool(ident.get("cognito_enabled", False)),
                    }
                )
            return JSONResponse(content=ident)
        _, authorized = ctx.is_admin_or_wizard_session(request)
        if not authorized:
            return JSONResponse(content=_minimal_prewizard_metadata(ident))
        return JSONResponse(content=ident)

    @app.get(
        "/api/v1/system/identity/instance-id",
        dependencies=[Depends(verify_internal_auth), Depends(verify_admin_read_security)],
    )
    async def reveal_instance_id() -> JSONResponse:
        file_env = parse_env_file_only(repo_root)
        env = parse_env_file(repo_root)
        imds = _query_imds_metadata()
        raw_iid = (
            imds.get("instance_id")
            or file_env.get("BRAINSOS_INSTANCE_ID")
            or env.get("BRAINSOS_INSTANCE_ID")
            or ""
        ).strip()
        return JSONResponse(
            content={
                "instance_id": raw_iid,
                "masked_instance_id": mask_instance_id(raw_iid),
            }
        )

    @app.get("/api/v1/system/me", dependencies=[Depends(verify_internal_auth)])
    async def current_user_me(request: Request) -> JSONResponse:
        ident = get_appliance_identity(repo_root)
        resolved_user = _resolve_authenticated_identity(request)
        if not resolved_user and os.environ.get("BRAINSOS_STAGE") != "test":
            raise HTTPException(
                status_code=403,
                detail="Forbidden: missing authenticated identity header (X-Authentik-Username)",
            )
        hdr_name = (request.headers.get("X-Authentik-Name") or "").strip()
        hdr_email = (request.headers.get("X-Authentik-Email") or "").strip()

        username = str(resolved_user or ident.get("superuser_username") or ident.get("admin_username") or "admin")
        if hdr_name:
            name = hdr_name
        elif username == ident.get("superuser_username") and ident.get("superuser_name"):
            name = str(ident.get("superuser_name"))
        elif username.lower() == "admin":
            name = str(ident.get("superuser_name") or "Appliance Administrator")
        else:
            name = str(ident.get("superuser_name") or username)

        local_dom = ident.get("local_domain") or "brainsos.ai"
        email = hdr_email or f"{username}@{local_dom}"
        is_su = _is_authorized_admin(request.headers, username, repo_root)
        return JSONResponse(
            content={
                "username": username,
                "name": name,
                "email": email,
                "is_superuser": is_su,
            }
        )

    @app.post("/api/v1/system/dns-check", dependencies=[Depends(verify_internal_auth)])
    async def dns_check(req: DnsCheckRequest, request: Request) -> JSONResponse:
        ctx.require_wizard_or_admin_read(request)
        host = normalize_url_host(req.domain)
        fqdn_re = re.compile(r"^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$")
        valid_syntax = bool(fqdn_re.match(host))
        ident = get_appliance_identity(repo_root)
        pub_ip = ident.get("public_ipv4") or ""
        loc_ip = ident.get("local_ipv4") or ""

        if not valid_syntax:
            return JSONResponse(
                content={
                    "domain": host,
                    "valid_syntax": False,
                    "resolved_ip": None,
                    "public_ipv4": pub_ip,
                    "matches_appliance": False,
                    "message": f"Invalid fully qualified domain name: '{host}'",
                }
            )

        resolved_ip: Optional[str] = None
        try:
            resolved_ip = socket.gethostbyname(host)
        except Exception:
            resolved_ip = None

        if not resolved_ip:
            return JSONResponse(
                content={
                    "domain": host,
                    "valid_syntax": True,
                    "resolved_ip": None,
                    "public_ipv4": pub_ip,
                    "matches_appliance": False,
                    "message": f"Domain '{host}' does not resolve to an IPv4 address yet.",
                }
            )

        matches = bool((pub_ip and resolved_ip == pub_ip) or (loc_ip and resolved_ip == loc_ip))
        if matches:
            msg = f"DNS verified: {host} resolves to this appliance ({resolved_ip})."
        elif pub_ip:
            msg = f"{host} resolves to {resolved_ip} (appliance public IPv4 is {pub_ip})."
        else:
            msg = f"{host} resolves to {resolved_ip}."

        return JSONResponse(
            content={
                "domain": host,
                "valid_syntax": True,
                "resolved_ip": resolved_ip,
                "public_ipv4": pub_ip,
                "matches_appliance": matches,
                "message": msg,
            }
        )
