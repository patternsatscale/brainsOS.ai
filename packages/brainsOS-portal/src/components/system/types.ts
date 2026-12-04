/**
 * Shared TypeScript interfaces for the System Manager Control Center and First-Boot Wizard.
 *
 * `SystemStatus extends ApplianceIdentity` eliminates duplicating the 38 identity/domain/SSO
 * fields returned both at top-level and inside `status.identity` by `/api/v1/system/status`.
 */

export interface GitStatus {
  is_git: boolean;
  branch: string;
  available_branches?: string[];
  current_commit: string;
  remote_commit: string;
  commits_behind: number;
  update_available: boolean;
}

export interface ServiceStatus {
  name: string;
  current_version: string;
  latest_version: string;
  update_available: boolean;
  changelog_url: string;
}

export interface DiskStatus {
  total_gb: number;
  used_gb: number;
  free_gb: number;
  free_pct: number;
  warning: boolean;
}

export interface OsPatchStatus {
  distro?: string;
  kernel?: string;
  arch?: string;
  unattended_upgrades_active?: boolean;
  pending_security_updates?: number;
  pending_packages?: string[];
  reboot_required?: boolean;
  reboot_packages?: string[];
  last_apt_update?: string;
}

export interface RunnerKeyStatus {
  configured: boolean;
  masked: string;
}

export interface RunnerStatus {
  id: string;
  name: string;
  runtime: string;
  status: string;
  version?: string;
  configured?: boolean;
  details?: string;
  endpoint?: string;
  ui_route?: string;
  active_model?: string;
  web_search_mode?: string;
  keys_configured?: string[];
  keys?: Record<string, RunnerKeyStatus>;
}

export interface ApplianceIdentity {
  unit_name?: string;
  instance_id?: string;
  instance_id_masked?: boolean;
  firstboot_wizard_completed?: boolean;
  url?: string;
  local_domain?: string;
  hostname?: string;
  preserve_hostname?: boolean;
  superuser_name?: string;
  superuser_username?: string;
  admin_username?: string;
  admin_email?: string;
  admin_instance_bound?: boolean;
  breakglass_enabled?: boolean;
  admin_bound_to_instance_id?: boolean;
  cognito_enabled?: boolean;
  cognito_region?: string;
  cognito_user_pool_id?: string;
  cognito_domain?: string;
  cognito_client_id?: string;
  cognito_admin_group?: string;
  cognito_redirect_uri?: string;
  cognito_client_secret_configured?: boolean;
  alb_oidc_enabled?: boolean;
  alb_signer_arn?: string;
  alb_issuer?: string;
  user_sub?: string;
  owner_only?: boolean;
  tls_mode?: string;
  acme_email?: string;
  route53_zone_id?: string;
  userdata_routing_configured?: boolean;
  public_ipv4?: string;
  local_ipv4?: string;
  repo_root?: string;
  data_dir?: string;
  mail_domain?: string;
  console_user?: string;
}

export interface SystemStatus extends ApplianceIdentity {
  platform: string;
  platform_name?: string;
  platform_detail?: string;
  identity?: ApplianceIdentity;
  git: GitStatus;
  services: Record<string, ServiceStatus>;
  disk?: DiskStatus;
  os?: OsPatchStatus;
  runners?: RunnerStatus[] | Record<string, unknown>;
  overall_update_available: boolean;
}

export interface DnsCheckResult {
  domain: string;
  valid_syntax: boolean;
  resolved_ip: string | null;
  public_ipv4: string;
  matches_appliance: boolean;
  message: string;
}

export interface UpdateTarget {
  id: string;
  name: string;
  targetVersion?: string;
  service?: string;
  containersOnly?: boolean;
  sourceOnly?: boolean;
  full?: boolean;
  branch?: string;
  resetVersion?: boolean;
}

export interface LogEntry {
  id: number;
  timestamp: string;
  text: string;
  type: 'log' | 'info' | 'error' | 'success';
}

export interface ConsoleEntry {
  id: number;
  type: 'input' | 'output' | 'system' | 'error';
  text: string;
  timestamp: string;
}

export type OsPane = 'overview' | 'console' | 'agents' | 'updates' | 'storage';

export interface SystemManagerProps {
  standaloneWizard?: boolean;
}

export interface BannerMessage {
  type: 'success' | 'error';
  text: string;
}

export interface CognitoFederationState {
  cognitoEnabled: boolean;
  cognitoRegion: string;
  cognitoPoolId: string;
  cognitoDomain: string;
  cognitoClientId: string;
  cognitoClientSecret: string;
  cognitoSecretConfigured: boolean;
  cognitoAdminGroup: string;
  albOidcEnabled: boolean;
  albSignerArn: string;
  albIssuer: string;
  userSub: string;
  ownerOnly: boolean;
}
