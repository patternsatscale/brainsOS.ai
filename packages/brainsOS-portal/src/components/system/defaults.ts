import { RunnerStatus, SystemStatus } from './types';

export const DEFAULT_RUNNERS_LIST: RunnerStatus[] = [
  {
    id: 'hermes',
    name: 'Nous Hermes Warm Runner',
    runtime: 'brainsos-agent-hermes-runner (Stateless Multi-Tenant Container)',
    status: 'online',
    version: 'v0.1.0-arm64',
    configured: true,
    endpoint: 'http://hermes-runner:8090',
    ui_route: '/runner/',
    active_model: 'qwen2.5:32b (via LiteLLM :4000)',
    web_search_mode: 'Keyless Free Tier (Rate-Limited)',
    keys: {
      FIRECRAWL_API_KEY: { configured: false, masked: '' },
      TAVILY_API_KEY: { configured: false, masked: '' },
      EXA_API_KEY: { configured: false, masked: '' },
      BRAVE_API_KEY: { configured: false, masked: '' },
      BRAVE_SEARCH_API_KEY: { configured: false, masked: '' },
      GITHUB_TOKEN: { configured: false, masked: '' },
      OPENROUTER_API_KEY: { configured: false, masked: '' },
      ANTHROPIC_API_KEY: { configured: false, masked: '' },
      OPENAI_API_KEY: { configured: false, masked: '' },
    },
  },
  {
    id: 'claude',
    name: 'Anthropic Claude SDK Runner',
    runtime: 'brainsOS-runner Adapter (LiteLLM Serialized)',
    status: 'online',
    configured: false,
    endpoint: 'http://litellm:4000/v1',
    active_model: 'claude-sonnet-4-20250514',
    web_search_mode: 'Tool Egress Gateway (:8082)',
  },
  {
    id: 'openai',
    name: 'OpenAI Agents SDK Runner',
    runtime: 'brainsOS-runner Adapter (LiteLLM Serialized)',
    status: 'online',
    configured: false,
    endpoint: 'http://litellm:4000/v1',
    active_model: 'gpt-4.1',
    web_search_mode: 'Tool Egress Gateway (:8082)',
  },
];

export const DEFAULT_STATUS: SystemStatus = {
  platform: 'brainsOS',
  platform_name: 'AWS EC2 Appliance (AMI)',
  platform_detail: 'AWS ARM64 Graviton • EC2',
  unit_name: 'Enterprise Agent Box',
  firstboot_wizard_completed: true,
  url: 'ec2-32-192-215-107.compute-1.amazonaws.com',
  local_domain: 'jsm.aws.cloud.brainsos.ai',
  superuser_name: 'Jane Operator',
  superuser_username: 'jsm',
  admin_username: 'jsm',
  admin_email: 'jsm@jsm.aws.cloud.brainsos.ai',
  admin_instance_bound: true,
  tls_mode: 'internal',
  acme_email: '',
  hostname: 'jsm.aws.cloud.brainsos.ai',
  preserve_hostname: true,
  public_ipv4: '32.192.215.107',
  local_ipv4: '172.31.24.180',
  instance_id: 'i-••••••••••••32d4',
  instance_id_masked: true,
  breakglass_enabled: true,
  admin_bound_to_instance_id: true,
  cognito_enabled: false,
  cognito_admin_group: 'brainsos-admins',
  alb_oidc_enabled: false,
  alb_issuer: '',
  owner_only: true,
  identity: {
    unit_name: 'Enterprise Agent Box',
    instance_id: 'i-••••••••••••32d4',
    instance_id_masked: true,
    firstboot_wizard_completed: true,
    url: 'ec2-32-192-215-107.compute-1.amazonaws.com',
    local_domain: 'jsm.aws.cloud.brainsos.ai',
    hostname: 'jsm.aws.cloud.brainsos.ai',
    preserve_hostname: true,
    superuser_name: 'Jane Operator',
    superuser_username: 'jsm',
    admin_username: 'jsm',
    admin_email: 'jsm@jsm.aws.cloud.brainsos.ai',
    admin_instance_bound: true,
    breakglass_enabled: true,
    admin_bound_to_instance_id: true,
    cognito_enabled: false,
    cognito_admin_group: 'brainsos-admins',
    alb_oidc_enabled: false,
    alb_issuer: '',
    owner_only: true,
    tls_mode: 'internal',
    acme_email: '',
    public_ipv4: '32.192.215.107',
    local_ipv4: '172.31.24.180',
  },
  disk: {
    total_gb: 915.3,
    used_gb: 221.6,
    free_gb: 647.2,
    free_pct: 70.7,
    warning: false,
  },
  os: {
    distro: 'Ubuntu 24.04.1 LTS (Noble Numbat)',
    kernel: '6.8.0-1018-aws',
    arch: 'aarch64',
    unattended_upgrades_active: true,
    pending_security_updates: 0,
    pending_packages: [],
    reboot_required: false,
    reboot_packages: [],
    last_apt_update: 'Today, 06:00 UTC',
  },
  runners: DEFAULT_RUNNERS_LIST,
  git: {
    is_git: true,
    branch: 'main',
    available_branches: ['main', 'task/333-os-control-center'],
    current_commit: '8e2513c',
    remote_commit: '8e2513c',
    commits_behind: 0,
    update_available: false,
  },
  services: {
    litellm: {
      name: 'LiteLLM Gateway',
      current_version: 'v1.105.0',
      latest_version: '1.106.5',
      update_available: true,
      changelog_url: 'https://github.com/BerriAI/litellm/releases',
    },
    langfuse: {
      name: 'Langfuse Observability',
      current_version: '4.58.0',
      latest_version: '4.71.0',
      update_available: true,
      changelog_url: 'https://github.com/langfuse/langfuse/releases',
    },
    'code-server': {
      name: 'Operator Studio (VS Code IDE)',
      current_version: '4.138.0',
      latest_version: '4.145.2',
      update_available: true,
      changelog_url: 'https://github.com/coder/code-server/releases',
    },
    caddy: {
      name: 'Caddy Ingress',
      current_version: '2.8.4',
      latest_version: '2.8.4',
      update_available: false,
      changelog_url: 'https://github.com/caddyserver/caddy/releases',
    },
    hermes: {
      name: 'Hermes Agent Runner',
      current_version: 'v0.1.0-arm64',
      latest_version: 'v0.1.0-arm64',
      update_available: false,
      changelog_url: 'https://github.com/patternsatscale/brainsOS.ai/releases',
    },
    gitea: {
      name: 'Gitea Source Control',
      current_version: '1.22.3-rootless',
      latest_version: '1.22.3-rootless',
      update_available: false,
      changelog_url: 'https://github.com/go-gitea/gitea/releases',
    },
  },
  overall_update_available: true,
};

export const KNOWN_TOOL_KEY_NAMES = [
  'FIRECRAWL_API_KEY',
  'TAVILY_API_KEY',
  'BRAVE_API_KEY',
  'BRAVE_SEARCH_API_KEY',
  'EXA_API_KEY',
  'GITHUB_TOKEN',
  'OPENROUTER_API_KEY',
  'ANTHROPIC_API_KEY',
  'OPENAI_API_KEY',
] as const;

/**
 * Provide simulated initial status in Vite dev mode (`import.meta.env.DEV`).
 *
 * Supports `?wizard=userdata` and `?wizard=standard` query parameters so developers
 * can preview both First-Boot Wizard flows locally without an EC2 instance.
 * Production builds tree-shake `import.meta.env.DEV` branches out completely.
 */
export const getDevInitialStatus = (): SystemStatus | null => {
  if (!import.meta.env.DEV) return null;
  if (typeof window !== 'undefined') {
    const params = new URLSearchParams(window.location.search);
    const wizardMode = params.get('wizard');
    if (wizardMode === 'userdata') {
      return {
        ...DEFAULT_STATUS,
        firstboot_wizard_completed: false,
        url: 'alice.demo.infotechlabs.io',
        local_domain: 'alice.demo.infotechlabs.io',
        hostname: 'alice.demo.infotechlabs.io',
        superuser_name: '',
        superuser_username: '',
        admin_username: 'admin',
        tls_mode: 'acme',
        acme_email: 'ops@infotechlabs.io',
        route53_zone_id: 'Z0987654321DEMO',
        userdata_routing_configured: true,
        identity: {
          ...DEFAULT_STATUS.identity,
          firstboot_wizard_completed: false,
          url: 'alice.demo.infotechlabs.io',
          local_domain: 'alice.demo.infotechlabs.io',
          hostname: 'alice.demo.infotechlabs.io',
          superuser_name: '',
          superuser_username: '',
          admin_username: 'admin',
          tls_mode: 'acme',
          acme_email: 'ops@infotechlabs.io',
          route53_zone_id: 'Z0987654321DEMO',
          userdata_routing_configured: true,
        },
      };
    }
    if (wizardMode === 'standard') {
      return {
        ...DEFAULT_STATUS,
        firstboot_wizard_completed: false,
        superuser_name: '',
        superuser_username: '',
        admin_username: 'admin',
        userdata_routing_configured: false,
        identity: {
          ...DEFAULT_STATUS.identity,
          firstboot_wizard_completed: false,
          superuser_name: '',
          superuser_username: '',
          admin_username: 'admin',
          userdata_routing_configured: false,
        },
      };
    }
  }
  return DEFAULT_STATUS;
};
