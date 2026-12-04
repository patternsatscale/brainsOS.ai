import React from 'react';
import { DEFAULT_RUNNERS_LIST, DEFAULT_STATUS, KNOWN_TOOL_KEY_NAMES } from './defaults';
import { ApplianceIdentity, GitStatus, OsPatchStatus, RunnerKeyStatus, RunnerStatus, ServiceStatus, SystemStatus } from './types';

export function extractToolKeys(rawRunners: unknown): Record<string, RunnerKeyStatus> {
  const result: Record<string, RunnerKeyStatus> = {};
  for (const k of KNOWN_TOOL_KEY_NAMES) {
    result[k] = { configured: false, masked: '' };
  }

  const mergeKeyObj = (source: unknown) => {
    if (!source || typeof source !== 'object' || Array.isArray(source)) return;
    for (const [keyName, rawVal] of Object.entries(source as Record<string, unknown>)) {
      if (rawVal && typeof rawVal === 'object') {
        const entry = rawVal as Record<string, unknown>;
        const configured = Boolean(entry.configured ?? entry.is_set ?? Boolean(entry.masked));
        const masked = typeof entry.masked === 'string' && entry.masked ? entry.masked : configured ? '••••' : '';
        result[keyName] = { configured, masked };
      } else if (typeof rawVal === 'boolean') {
        result[keyName] = { configured: rawVal, masked: rawVal ? '••••' : '' };
      } else if (typeof rawVal === 'string') {
        const configured = rawVal.trim().length > 0;
        result[keyName] = { configured, masked: configured ? rawVal : '' };
      }
    }
  };

  if (Array.isArray(rawRunners)) {
    for (const item of rawRunners) {
      if (item && typeof item === 'object') {
        const rec = item as Record<string, unknown>;
        mergeKeyObj(rec.keys);
        mergeKeyObj(rec.tool_keys);
      }
    }
  } else if (rawRunners && typeof rawRunners === 'object') {
    const dict = rawRunners as Record<string, unknown>;
    mergeKeyObj(dict.tool_keys);
    if (dict.hermes && typeof dict.hermes === 'object') {
      const h = dict.hermes as Record<string, unknown>;
      mergeKeyObj(h.keys);
      mergeKeyObj(h.tool_keys);
    }
  }

  // Keep BRAVE_API_KEY and BRAVE_SEARCH_API_KEY synchronized if either is set
  if (result.BRAVE_API_KEY?.configured && !result.BRAVE_SEARCH_API_KEY?.configured) {
    result.BRAVE_SEARCH_API_KEY = { ...result.BRAVE_API_KEY };
  } else if (result.BRAVE_SEARCH_API_KEY?.configured && !result.BRAVE_API_KEY?.configured) {
    result.BRAVE_API_KEY = { ...result.BRAVE_SEARCH_API_KEY };
  }

  return result;
}

/**
 * Normalize runner metadata into an array regardless of whether the API returned an
 * array (mock/legacy) or a keyed dictionary (`{ hermes, claude, openai, tool_keys }`),
 * preventing `.find` / `.map` crashes on live backend responses (#333).
 */
export function normalizeRunners(rawRunners: unknown): RunnerStatus[] {
  const toolKeys = extractToolKeys(rawRunners);
  const configuredKeyList = Object.entries(toolKeys)
    .filter(([, v]) => v.configured)
    .map(([k]) => k);

  if (Array.isArray(rawRunners)) {
    if (rawRunners.length === 0) return DEFAULT_RUNNERS_LIST;
    return rawRunners
      .filter((r): r is Record<string, unknown> => Boolean(r && typeof r === 'object'))
      .map((r, idx) => {
        const id = String(r.id || `runner-${idx}`);
        const isHermes = id === 'hermes' || id.includes('hermes');
        const mergedKeys = isHermes
          ? { ...toolKeys, ...(r.keys && typeof r.keys === 'object' ? (r.keys as Record<string, RunnerKeyStatus>) : {}) }
          : (r.keys as Record<string, RunnerKeyStatus> | undefined);
        const firecrawlOn = Boolean(mergedKeys?.FIRECRAWL_API_KEY?.configured);
        return {
          id,
          name: String(r.name || (isHermes ? 'Nous Hermes Warm Runner' : id)),
          runtime: String(
            r.runtime ||
              r.details ||
              (isHermes
                ? 'brainsos-agent-hermes-runner (Stateless Multi-Tenant Container)'
                : 'brainsOS-runner Adapter (LiteLLM Serialized)')
          ),
          status: String(r.status || (r.configured === false ? 'standby' : 'online')),
          version: typeof r.version === 'string' ? r.version : undefined,
          configured: typeof r.configured === 'boolean' ? r.configured : true,
          details: typeof r.details === 'string' ? r.details : undefined,
          endpoint: typeof r.endpoint === 'string' ? r.endpoint : undefined,
          ui_route: typeof r.ui_route === 'string' ? r.ui_route : isHermes ? '/runner/' : undefined,
          active_model:
            typeof r.active_model === 'string'
              ? r.active_model
              : typeof r.model === 'string'
              ? r.model
              : isHermes
              ? 'qwen2.5:32b (via LiteLLM :4000)'
              : 'LiteLLM Default',
          web_search_mode:
            typeof r.web_search_mode === 'string'
              ? r.web_search_mode
              : isHermes
              ? firecrawlOn
                ? 'Firecrawl API Key Active'
                : 'Keyless Free Tier (Rate-Limited)'
              : 'Tool Egress Gateway (:8082)',
          keys_configured: Array.isArray(r.keys_configured)
            ? (r.keys_configured as string[])
            : isHermes
            ? configuredKeyList
            : [],
          keys: mergedKeys,
        };
      });
  }

  if (rawRunners && typeof rawRunners === 'object') {
    const dict = rawRunners as Record<string, unknown>;
    const normalized: RunnerStatus[] = [];
    const metaByKey: Record<
      string,
      { name: string; runtime: string; ui_route?: string; defaultModel: string; searchMode: string }
    > = {
      hermes: {
        name: 'Nous Hermes Warm Runner',
        runtime: 'brainsos-agent-hermes-runner (Stateless Multi-Tenant Container)',
        ui_route: '/runner/',
        defaultModel: 'qwen2.5:32b (via LiteLLM :4000)',
        searchMode: toolKeys.FIRECRAWL_API_KEY?.configured
          ? 'Firecrawl API Key Active'
          : 'Keyless Free Tier (Rate-Limited)',
      },
      claude: {
        name: 'Anthropic Claude SDK Runner',
        runtime: 'brainsOS-runner Adapter (LiteLLM Serialized)',
        defaultModel: 'claude-sonnet-4-20250514',
        searchMode: 'Tool Egress Gateway (:8082)',
      },
      'claude-sdk': {
        name: 'Anthropic Claude SDK Runner',
        runtime: 'brainsOS-runner Adapter (LiteLLM Serialized)',
        defaultModel: 'claude-sonnet-4-20250514',
        searchMode: 'Tool Egress Gateway (:8082)',
      },
      openai: {
        name: 'OpenAI Agents SDK Runner',
        runtime: 'brainsOS-runner Adapter (LiteLLM Serialized)',
        defaultModel: 'gpt-4.1',
        searchMode: 'Tool Egress Gateway (:8082)',
      },
      'openai-sdk': {
        name: 'OpenAI Agents SDK Runner',
        runtime: 'brainsOS-runner Adapter (LiteLLM Serialized)',
        defaultModel: 'gpt-4.1',
        searchMode: 'Tool Egress Gateway (:8082)',
      },
    };

    for (const [key, rawVal] of Object.entries(dict)) {
      if (key === 'tool_keys') continue;
      if (!rawVal || typeof rawVal !== 'object' || Array.isArray(rawVal)) continue;
      const entry = rawVal as Record<string, unknown>;
      const meta = metaByKey[key] || {
        name: String(entry.name || key.toUpperCase()),
        runtime: String(entry.runtime || 'brainsOS-runner Adapter'),
        defaultModel: String(entry.active_model || entry.model || 'LiteLLM Default'),
        searchMode: 'Tool Egress Gateway (:8082)',
      };
      const isHermes = key === 'hermes' || key.includes('hermes');
      const containers = Array.isArray(entry.containers) ? entry.containers : [];
      const containerSummary =
        containers.length > 0
          ? containers
              .map((c) =>
                c && typeof c === 'object'
                  ? `${(c as Record<string, unknown>).name || 'hermes'} (${(c as Record<string, unknown>).status || 'running'})`
                  : String(c)
              )
              .join(', ')
          : '';
      const configured =
        typeof entry.configured === 'boolean'
          ? entry.configured
          : isHermes
          ? true
          : key === 'claude' || key === 'claude-sdk'
          ? Boolean(toolKeys.ANTHROPIC_API_KEY?.configured || toolKeys.OPENROUTER_API_KEY?.configured)
          : key === 'openai' || key === 'openai-sdk'
          ? Boolean(toolKeys.OPENAI_API_KEY?.configured || toolKeys.OPENROUTER_API_KEY?.configured)
          : true;
      const statusStr = String(
        entry.status || (isHermes ? 'online' : configured ? 'online' : 'standby')
      );

      normalized.push({
        id: key,
        name: String(entry.name || meta.name),
        runtime: String(entry.runtime || entry.details || containerSummary || meta.runtime),
        status: statusStr,
        version: typeof entry.version === 'string' ? entry.version : undefined,
        configured,
        details: typeof entry.details === 'string' ? entry.details : containerSummary || undefined,
        endpoint: typeof entry.endpoint === 'string' ? entry.endpoint : undefined,
        ui_route: typeof entry.ui_route === 'string' ? entry.ui_route : meta.ui_route,
        active_model: String(entry.active_model || entry.model || meta.defaultModel),
        web_search_mode: String(entry.web_search_mode || meta.searchMode),
        keys_configured: isHermes ? configuredKeyList : [],
        keys: isHermes ? toolKeys : undefined,
      });
    }

    if (normalized.length > 0) {
      return normalized;
    }
  }

  return DEFAULT_RUNNERS_LIST;
}

export function normalizeStatusPayload(raw: unknown): SystemStatus {
  if (!raw || typeof raw !== 'object') return DEFAULT_STATUS;
  const data = raw as Record<string, unknown>;
  const nestedIdentity =
    data.identity && typeof data.identity === 'object'
      ? (data.identity as Record<string, unknown>)
      : {};

  const firstbootCompleted =
    typeof nestedIdentity.firstboot_wizard_completed === 'boolean'
      ? nestedIdentity.firstboot_wizard_completed
      : typeof data.firstboot_wizard_completed === 'boolean'
      ? data.firstboot_wizard_completed
      : true;

  const rawSuperuserUsername = String(
    nestedIdentity.superuser_username ?? data.superuser_username ?? ''
  ).trim();
  const rawAdminUsername = String(
    nestedIdentity.admin_username ?? data.admin_username ?? ''
  ).trim();

  // Never allow superuser_username to default to 'admin' when wizard is not completed or when it equals 'admin'
  // because 'admin' is strictly reserved for system break-glass recovery.
  const cleanSuperuserUsername =
    !firstbootCompleted || rawSuperuserUsername.toLowerCase() === 'admin'
      ? ''
      : rawSuperuserUsername || (rawAdminUsername.toLowerCase() !== 'admin' ? rawAdminUsername : '');

  const unitName = String(
    nestedIdentity.unit_name ??
      data.unit_name ??
      (cleanSuperuserUsername ? `${cleanSuperuserUsername}'s Agent Box` : 'Enterprise Agent Box')
  ).trim();

  const rawLocalDomain = String(
    nestedIdentity.local_domain ?? data.local_domain ?? 'dgx.local.brainsos.ai'
  )
    .trim()
    .replace(/^mail\./i, '');
  const localDomain = rawLocalDomain || 'dgx.local.brainsos.ai';
  const url = String(nestedIdentity.url ?? data.url ?? localDomain)
    .trim()
    .replace(/^mail\./i, '');
  const hostname = String(nestedIdentity.hostname ?? data.hostname ?? localDomain)
    .trim()
    .replace(/^mail\./i, '');
  const instanceId = String(nestedIdentity.instance_id ?? data.instance_id ?? '').trim();
  const publicIpv4 = String(nestedIdentity.public_ipv4 ?? data.public_ipv4 ?? '').trim();
  const localIpv4 = String(nestedIdentity.local_ipv4 ?? data.local_ipv4 ?? '').trim();
  const tlsMode = String(nestedIdentity.tls_mode ?? data.tls_mode ?? 'internal').trim();
  const acmeEmail = String(nestedIdentity.acme_email ?? data.acme_email ?? '').trim();
  const route53ZoneId = String(nestedIdentity.route53_zone_id ?? data.route53_zone_id ?? '').trim();
  const userdataRoutingConfigured = Boolean(
    nestedIdentity.userdata_routing_configured ?? data.userdata_routing_configured ?? false
  );
  const superuserName = String(nestedIdentity.superuser_name ?? data.superuser_name ?? '').trim();
  const preserveHostname = Boolean(
    nestedIdentity.preserve_hostname ?? data.preserve_hostname ?? true
  );
  const repoRoot = String(
    nestedIdentity.repo_root ?? data.repo_root ?? '/opt/brainsos'
  ).trim() || '/opt/brainsos';
  const dataDir = String(
    nestedIdentity.data_dir ?? data.data_dir ?? '/data'
  ).trim() || '/data';
  const mailDomain = String(
    nestedIdentity.mail_domain ?? data.mail_domain ?? localDomain
  )
    .trim()
    .replace(/^mail\./i, '') || localDomain;
  const consoleUser = String(
    nestedIdentity.console_user ??
      data.console_user ??
      (cleanSuperuserUsername || rawAdminUsername || 'admin')
  ).trim() || 'admin';

  const breakglassEnabled =
    typeof nestedIdentity.breakglass_enabled === 'boolean'
      ? nestedIdentity.breakglass_enabled
      : typeof data.breakglass_enabled === 'boolean'
      ? data.breakglass_enabled
      : true;
  const cognitoEnabled = Boolean(nestedIdentity.cognito_enabled ?? data.cognito_enabled ?? false);
  const cognitoRegion = String(nestedIdentity.cognito_region ?? data.cognito_region ?? '').trim();
  const cognitoUserPoolId = String(nestedIdentity.cognito_user_pool_id ?? data.cognito_user_pool_id ?? '').trim();
  const cognitoDomain = String(nestedIdentity.cognito_domain ?? data.cognito_domain ?? '').trim();
  const cognitoClientId = String(nestedIdentity.cognito_client_id ?? data.cognito_client_id ?? '').trim();
  const cognitoAdminGroup = String(nestedIdentity.cognito_admin_group ?? data.cognito_admin_group ?? 'brainsos-admins').trim() || 'brainsos-admins';
  const cognitoRedirectUri = String(
    nestedIdentity.cognito_redirect_uri ?? data.cognito_redirect_uri ?? `https://${url}/source/oauth/callback/cognito/`
  ).trim();
  const cognitoSecretConfigured = Boolean(
    nestedIdentity.cognito_client_secret_configured ?? data.cognito_client_secret_configured ?? false
  );
  const albOidcEnabled = Boolean(nestedIdentity.alb_oidc_enabled ?? data.alb_oidc_enabled ?? false);
  const albSignerArn = String(nestedIdentity.alb_signer_arn ?? data.alb_signer_arn ?? '').trim();
  const albIssuer = String(nestedIdentity.alb_issuer ?? data.alb_issuer ?? '').trim();
  const userSub = String(nestedIdentity.user_sub ?? data.user_sub ?? '').trim();
  const ownerOnly =
    typeof nestedIdentity.owner_only === 'boolean'
      ? nestedIdentity.owner_only
      : typeof data.owner_only === 'boolean'
      ? data.owner_only
      : true;
  const instanceIdMasked = Boolean(
    nestedIdentity.instance_id_masked ?? data.instance_id_masked ?? (instanceId.includes('•') || false)
  );

  const normalizedIdentity: ApplianceIdentity = {
    unit_name: unitName,
    instance_id: instanceId,
    instance_id_masked: instanceIdMasked,
    firstboot_wizard_completed: firstbootCompleted,
    url,
    local_domain: localDomain,
    hostname,
    preserve_hostname: preserveHostname,
    superuser_name: superuserName,
    superuser_username: cleanSuperuserUsername,
    admin_username: cleanSuperuserUsername || rawAdminUsername || 'admin',
    admin_email: String(
      nestedIdentity.admin_email ??
        data.admin_email ??
        (cleanSuperuserUsername ? `${cleanSuperuserUsername}@${localDomain}` : `admin@${localDomain}`)
    ),
    admin_instance_bound: breakglassEnabled,
    breakglass_enabled: breakglassEnabled,
    admin_bound_to_instance_id: breakglassEnabled,
    cognito_enabled: cognitoEnabled,
    cognito_region: cognitoRegion,
    cognito_user_pool_id: cognitoUserPoolId,
    cognito_domain: cognitoDomain,
    cognito_client_id: cognitoClientId,
    cognito_admin_group: cognitoAdminGroup,
    cognito_redirect_uri: cognitoRedirectUri,
    cognito_client_secret_configured: cognitoSecretConfigured,
    alb_oidc_enabled: albOidcEnabled,
    alb_signer_arn: albSignerArn,
    alb_issuer: albIssuer,
    user_sub: userSub,
    owner_only: ownerOnly,
    tls_mode: tlsMode,
    acme_email: acmeEmail,
    route53_zone_id: route53ZoneId,
    userdata_routing_configured: userdataRoutingConfigured,
    public_ipv4: publicIpv4,
    local_ipv4: localIpv4,
    repo_root: repoRoot,
    data_dir: dataDir,
    mail_domain: mailDomain,
    console_user: consoleUser,
  };

  const rawGit = data.git && typeof data.git === 'object' ? (data.git as Record<string, unknown>) : {};
  const git: GitStatus = {
    is_git: Boolean(rawGit.is_git ?? true),
    branch: String(rawGit.branch || 'main'),
    available_branches: Array.isArray(rawGit.available_branches)
      ? (rawGit.available_branches as string[])
      : [String(rawGit.branch || 'main')],
    current_commit: String(rawGit.current_commit || 'HEAD'),
    remote_commit: String(rawGit.remote_commit || 'HEAD'),
    commits_behind: Number(rawGit.commits_behind || 0),
    update_available: Boolean(rawGit.update_available),
  };

  const rawOs =
    (data.os && typeof data.os === 'object' ? (data.os as Record<string, unknown>) : null) ||
    (data.os_patches && typeof data.os_patches === 'object'
      ? (data.os_patches as Record<string, unknown>)
      : null) ||
    {};

  const os: OsPatchStatus = {
    distro: String(rawOs.distro || DEFAULT_STATUS.os?.distro || 'Ubuntu 24.04 LTS'),
    kernel: String(rawOs.kernel || DEFAULT_STATUS.os?.kernel || '6.8.0-aws'),
    arch: String(rawOs.arch || DEFAULT_STATUS.os?.arch || 'aarch64'),
    unattended_upgrades_active:
      typeof rawOs.unattended_upgrades_active === 'boolean' ? rawOs.unattended_upgrades_active : true,
    pending_security_updates: Number(
      rawOs.pending_security_updates ?? rawOs.security_updates_count ?? 0
    ),
    pending_packages: Array.isArray(rawOs.pending_packages)
      ? (rawOs.pending_packages as string[])
      : [],
    reboot_required: Boolean(rawOs.reboot_required ?? false),
    reboot_packages: Array.isArray(rawOs.reboot_packages)
      ? (rawOs.reboot_packages as string[])
      : [],
    last_apt_update: typeof rawOs.last_apt_update === 'string' ? rawOs.last_apt_update : undefined,
  };

  const rawServices =
    data.services && typeof data.services === 'object' && !Array.isArray(data.services)
      ? (data.services as Record<string, ServiceStatus>)
      : DEFAULT_STATUS.services;

  return {
    ...(data as unknown as SystemStatus),
    platform: String(data.platform || 'brainsOS'),
    platform_name: String(data.platform_name || 'AWS EC2 Appliance (AMI)'),
    platform_detail: String(data.platform_detail || 'AWS ARM64 Graviton • EC2'),
    ...normalizedIdentity,
    identity: normalizedIdentity,
    git,
    os,
    services: rawServices,
    runners: normalizeRunners(data.runners),
    overall_update_available: Boolean(data.overall_update_available),
  };
}

export function maskInstanceId(raw?: string): string {
  const clean = (raw || '').trim();
  if (!clean) return 'local-dev';
  if (clean.includes('•')) return clean;
  if (clean.length <= 6) return '••••••';
  const prefix = clean.startsWith('i-') ? 'i-' : clean.slice(0, 2);
  return `${prefix}${'•'.repeat(Math.max(4, clean.length - prefix.length - 4))}${clean.slice(-4)}`;
}

export function deriveUsernameFromFullName(fullName: string): string {
  const trimmed = fullName.trim().toLowerCase();
  if (!trimmed) return '';
  const parts = trimmed.split(/\s+/).filter(Boolean);
  const firstWord = (parts[0] || '').replace(/[^a-z0-9]/g, '');
  const fullSlug = trimmed.replace(/[^a-z0-9]/g, '');
  let candidate = firstWord.length >= 2 ? firstWord : fullSlug;
  if (candidate === 'admin' || candidate === 'akadmin') {
    candidate = parts.length > 1 ? fullSlug : '';
  }
  if (candidate === 'admin' || candidate === 'akadmin') {
    return '';
  }
  return candidate.slice(0, 32);
}

/**
 * Tokenize ANSI SGR color escape sequences into safe React `<span>` nodes.
 *
 * Avoids `dangerouslySetInnerHTML` so untrusted subprocess log lines cannot inject HTML/XSS.
 */
export const renderAnsiLine = (text: string): React.ReactNode => {
  const clean = text.replace(/\x1B\[[0-9;]*[a-zA-Z]/g, (match) => {
    if (match === '\x1b[0;32m' || match === '\x1b[32m') return '§GREEN§';
    if (match === '\x1b[0;34m' || match === '\x1b[34m') return '§BLUE§';
    if (match === '\x1b[1;33m' || match === '\x1b[33m') return '§YELLOW§';
    if (match === '\x1b[0;31m' || match === '\x1b[31m') return '§RED§';
    if (match === '\x1b[1m') return '§BOLD§';
    if (match === '\x1b[0m') return '§RESET§';
    return '';
  });

  const parts = clean.split(/(§GREEN§|§BLUE§|§YELLOW§|§RED§|§BOLD§|§RESET§)/);
  let currentClass = 'text-slate-300';

  return parts.map((part, idx) => {
    if (part === '§GREEN§') { currentClass = 'text-emerald-400 font-medium'; return null; }
    if (part === '§BLUE§') { currentClass = 'text-cyan-400'; return null; }
    if (part === '§YELLOW§') { currentClass = 'text-amber-300'; return null; }
    if (part === '§RED§') { currentClass = 'text-red-400 font-semibold'; return null; }
    if (part === '§BOLD§') { currentClass = 'text-white font-bold'; return null; }
    if (part === '§RESET§') { currentClass = 'text-slate-300'; return null; }
    if (!part) return null;
    return <span key={idx} className={currentClass}>{part}</span>;
  });
};
