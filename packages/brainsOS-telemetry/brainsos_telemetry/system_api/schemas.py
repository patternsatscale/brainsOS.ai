"""Pydantic request schemas and service allowlists for System Management API."""

from __future__ import annotations

from typing import Dict, Optional

from pydantic import BaseModel, Field

ALLOWED_SERVICES = {
    "litellm",
    "lens",
    "telemetry-lens",
    "clickhouse",
    "langfuse",
    "langfuse-web",
    "caddy",
    "sogo",
    "authentik",
    "authentik-server",
    "authentik-worker",
    "code-server",
    "hermes",
    "hermes-runner",
    "litellm-db",
    "langfuse-db",
    "authentik-db",
    "sogo-db",
    "redis",
    "minio",
}


class UpdateRequest(BaseModel):
    """Request payload for triggering Compose/source updates via ``update.sh``."""

    service: Optional[str] = Field(None, description="Optional targeted service name (e.g. litellm, langfuse)")
    version: Optional[str] = Field(None, description="Optional target upstream image version tag (e.g. 1.108.0)")
    reset_version: bool = Field(False, description="Remove .env version override and restore default image tag")
    containers_only: bool = Field(False, description="Update upstream containers only without pulling git source")
    source_only: bool = Field(False, description="Pull git source code and sync assets without pulling upstream containers")
    full: bool = Field(True, description="Full update including git source code and containers")
    branch: Optional[str] = Field(None, description="Optional target git branch name (e.g. main, task/320-appliance-rehearsal)")


class PruneRequest(BaseModel):
    """Request payload for host/container log cleanup via ``prune-logs.sh``."""

    dry_run: bool = Field(False, description="Simulate actions without deleting")
    check: bool = Field(False, description="Audit disk and log usage only")
    retention_days: Optional[int] = Field(None, description="Retention days")


class DnsCheckRequest(BaseModel):
    """Request payload for checking whether an FQDN resolves to this appliance."""

    domain: str = Field(..., description="Domain or URL to verify DNS resolution against this appliance")


class FirstbootSessionRequest(BaseModel):
    """Request payload for exchanging a one-time bootstrap token for a wizard cookie."""

    bootstrap_token: str = Field(..., min_length=1, description="One-time EC2 Instance ID / host bootstrap token")


class SetupRequest(BaseModel):
    """Request payload for First-Boot Wizard, unit identity, domain, TLS, and SSO configuration."""

    bootstrap_token: Optional[str] = Field(None, description="EC2 Instance ID / initial bootstrap password for pre-login first-boot verification")
    unit_name: Optional[str] = Field(default=None, description="Logical unit display name for this appliance")
    local_domain: Optional[str] = Field(None, description="Coherent unit FQDN & local mail domain (BRAINSOS_LOCAL_DOMAIN)")
    superuser_name: Optional[str] = Field(None, description="Superuser full display name (BRAINSOS_SUPERUSER_NAME)")
    superuser_username: Optional[str] = Field(None, description="Named superuser username (BRAINSOS_SUPERUSER_USERNAME)")
    superuser_password: Optional[str] = Field(None, description="Named superuser password (never logged)")
    admin_username: Optional[str] = Field(None, description="Primary administrator username (alias for superuser_username)")
    admin_password: Optional[str] = Field(None, description="New primary administrator password (alias for superuser_password)")
    url: Optional[str] = Field(None, description="External web access URL or hostname (BRAINSOS_URL)")
    tls_mode: Optional[str] = Field(None, description="TLS mode: internal, acme, public_acme, or route53")
    acme_email: Optional[str] = Field(None, description="ACME contact email for Let's Encrypt / Route 53")
    mark_wizard_completed: bool = Field(True, description="Mark First-Boot Setup Wizard as completed")
    dismiss_only: bool = Field(False, description="Only dismiss the First-Boot Setup Wizard without reconfiguring")
    dry_run: bool = Field(False, description="Simulate configuration without modifying disk or restarting services")
    force: bool = Field(True, description="Proceed even if DNS pre-flight check warns")
    breakglass_enabled: Optional[bool] = Field(None, description="Enable/disable custom break-glass admin login (true/false)")
    breakglass_secret: Optional[str] = Field(None, description="Custom high-entropy break-glass admin secret (min 16 chars, distinct from Instance ID)")
    cognito_enabled: Optional[bool] = Field(None, description="Enable optional AWS Cognito OIDC federation during setup")
    cognito_region: Optional[str] = Field(None, description="AWS Cognito region")
    cognito_user_pool_id: Optional[str] = Field(None, description="AWS Cognito User Pool ID")
    cognito_domain: Optional[str] = Field(None, description="Optional Cognito Hosted UI domain")
    cognito_client_id: Optional[str] = Field(None, description="AWS Cognito OAuth2 App Client ID")
    cognito_client_secret: Optional[str] = Field(None, description="AWS Cognito OAuth2 App Client Secret (never logged)")
    cognito_admin_group: Optional[str] = Field(None, description="Cognito admin group name (default: brainsos-admins)")
    alb_oidc_enabled: Optional[bool] = Field(None, description="Enable AWS ALB OIDC pass-through")
    alb_signer_arn: Optional[str] = Field(None, description="Allowlisted AWS ALB signer ARN")
    alb_issuer: Optional[str] = Field(None, description="Expected OIDC issuer URL (https://...) for ALB JWTs")
    user_sub: Optional[str] = Field(None, description="Bound EBS owner Cognito sub UUID")
    owner_only: Optional[bool] = Field(None, description="Reject non-owner Cognito subjects")


class HermesConfigRequest(BaseModel):
    """Request payload for updating Hermes runner & tool-egress API secrets."""

    keys: Optional[Dict[str, str]] = Field(default=None, description="Map of tool API keys (e.g. FIRECRAWL_API_KEY)")
    firecrawl_api_key: Optional[str] = Field(None, description="Firecrawl API key for web scraping")
    tavily_api_key: Optional[str] = Field(None, description="Tavily Search API key")
    exa_api_key: Optional[str] = Field(None, description="Exa Search API key")
    brave_search_api_key: Optional[str] = Field(None, description="Brave Search API key")
    brave_api_key: Optional[str] = Field(None, description="Alias for Brave Search API key")
    github_token: Optional[str] = Field(None, description="Optional GitHub token")
    extra_env: Optional[Dict[str, str]] = Field(default=None, description="Additional environment overrides")
    restart_runner: Optional[bool] = Field(True, description="Restart runner-hermes container after saving keys")


class OsUpgradeRequest(BaseModel):
    """Request payload for unattended host APT security upgrades."""

    dry_run: bool = Field(False, description="Simulate APT upgrade without modifying packages")


class RebootRequest(BaseModel):
    """Request payload for graceful appliance shutdown and host reboot."""

    dry_run: bool = Field(False, description="Simulate graceful stop and host reboot")
    confirm: bool = Field(True, description="Operator confirmation")


class TerminalExecRequest(BaseModel):
    """Request payload for single-command HTTP fallback execution in the host console."""

    command: str = Field(..., description="Shell command to execute in host console")
    cwd: Optional[str] = Field(None, description="Working directory (defaults to REPO_ROOT)")


class BreakglassConfigRequest(BaseModel):
    """Request payload for toggling custom high-entropy break-glass admin access."""

    enabled: bool = Field(..., description="Enable or disable custom Break-Glass admin login")
    admin_secret: Optional[str] = Field(None, description="Custom high-entropy break-glass admin secret (min 16 chars, distinct from EC2 Instance ID)")
    apply_now: bool = Field(True, description="Synchronize OS & Authentik account lock state asynchronously")


class CognitoConfigRequest(BaseModel):
    """Request payload for configuring AWS Cognito OIDC federation & ALB pass-through."""

    enabled: Optional[bool] = Field(None, description="Enable Authentik Cognito OAuthSource federation")
    region: Optional[str] = Field(None, description="AWS Cognito region (e.g. us-east-1)")
    user_pool_id: Optional[str] = Field(None, description="Cognito User Pool ID (e.g. us-east-1_AbCdEfG)")
    domain: Optional[str] = Field(None, description="Optional Cognito Hosted UI domain prefix or FQDN")
    client_id: Optional[str] = Field(None, description="Cognito OAuth2 App Client ID")
    client_secret: Optional[str] = Field(None, description="Cognito OAuth2 App Client Secret (never returned in GET responses)")
    admin_group: Optional[str] = Field(None, description="Cognito group granted local admin rights (default: brainsos-admins)")
    alb_oidc_enabled: Optional[bool] = Field(None, description="Enable zero-double-login AWS ALB x-amzn-oidc-data ES256 pass-through")
    alb_signer_arn: Optional[str] = Field(None, description="Allowlisted AWS ALB ARN (or comma-separated ARNs)")
    alb_issuer: Optional[str] = Field(None, description="Optional expected OIDC issuer claim for ALB JWTs")
    user_sub: Optional[str] = Field(None, description="Bound EBS owner Cognito sub UUID (receives local admin on this VM)")
    owner_only: Optional[bool] = Field(None, description="Reject non-owner Cognito subjects with 403 (default: true)")
    breakglass_enabled: Optional[bool] = Field(None, description="Optional explicit break-glass override")
    reload_sso: bool = Field(True, description="Trigger reload-env.sh asynchronously to apply Cognito & Caddy config")
