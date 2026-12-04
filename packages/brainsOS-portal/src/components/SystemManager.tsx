import React, { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import {
  AlertTriangle,
  Bot,
  CheckCircle2,
  ChevronRight,
  Cpu,
  ExternalLink,
  HardDrive,
  PackageCheck,
  RefreshCw,
  Sliders,
  Terminal,
  Wand2,
} from 'lucide-react';
import { AuthFederationCard } from './system/AuthFederationCard';
import { DEFAULT_RUNNERS_LIST, getDevInitialStatus } from './system/defaults';
import { FirstBootWizard } from './system/FirstBootWizard';
import { IdentityDomainCard } from './system/IdentityDomainCard';
import { extractToolKeys, normalizeRunners, normalizeStatusPayload } from './system/normalize';
import { RunnersCard } from './system/RunnersCard';
import { TerminalPanel } from './system/TerminalPanel';
import {
  ApplianceIdentity,
  CognitoFederationState,
  OsPane,
  RunnerKeyStatus,
  RunnerStatus,
  SystemManagerProps,
  SystemStatus,
  UpdateTarget,
} from './system/types';
import {
  RebootConfirmModal,
  StoragePowerPane,
  UpdateConfirmModal,
  UpdatesPane,
} from './system/UpdatesDiskCard';
import { useJobStream } from './system/useJobStream';

export { extractToolKeys, normalizeRunners };
export type { ApplianceIdentity, RunnerKeyStatus, RunnerStatus, SystemManagerProps };

/**
 * Thin orchestrator for the brainsOS Operating System Control Center.
 *
 * Holds shared appliance `status`, `csrfToken`, top-level navigation (`#os-nav-*`),
 * Cognito/ALB federation state, and the SSE job stream (`useJobStream`), delegating each
 * control plane pane to focused components under `src/components/system/`.
 */
const SystemManagerInner: React.FC<SystemManagerProps> = ({ standaloneWizard = false }) => {
  const initialDevStatus = useMemo(() => getDevInitialStatus(), []);
  const [activePane, setActivePane] = useState<OsPane>('overview');
  const [consoleViewMode, setConsoleViewMode] = useState<'interactive' | 'jobs'>('interactive');
  const [wsConnected, setWsConnected] = useState<boolean>(false);
  const [status, setStatus] = useState<SystemStatus | null>(initialDevStatus);
  const [statusError, setStatusError] = useState<string | null>(null);
  const [csrfToken, setCsrfToken] = useState<string | null>(null);
  const [isChecking, setIsChecking] = useState<boolean>(false);
  const [lastChecked, setLastChecked] = useState<string>('Just now');
  const [selectedBranch, setSelectedBranch] = useState<string>('');
  const [confirmTarget, setConfirmTarget] = useState<UpdateTarget | null>(null);
  const [rebootModalOpen, setRebootModalOpen] = useState<boolean>(false);
  const [wizardOpen, setWizardOpen] = useState<boolean>(false);
  const [wizardAutoOpened, setWizardAutoOpened] = useState<boolean>(false);
  const [newConfiguredUrl, setNewConfiguredUrl] = useState<string | null>(null);
  const [wizardBreakglassEnabled, setWizardBreakglassEnabled] = useState<boolean>(true);
  const wizardBreakglassTouchedRef = useRef<boolean>(false);

  const [federation, setFederation] = useState<CognitoFederationState>(() => ({
    cognitoEnabled: Boolean(initialDevStatus?.cognito_enabled),
    cognitoRegion: initialDevStatus?.cognito_region || '',
    cognitoPoolId: initialDevStatus?.cognito_user_pool_id || '',
    cognitoDomain: initialDevStatus?.cognito_domain || '',
    cognitoClientId: initialDevStatus?.cognito_client_id || '',
    cognitoClientSecret: '',
    cognitoSecretConfigured: Boolean(initialDevStatus?.cognito_client_secret_configured),
    cognitoAdminGroup: initialDevStatus?.cognito_admin_group || 'brainsos-admins',
    albOidcEnabled: Boolean(initialDevStatus?.alb_oidc_enabled),
    albSignerArn: initialDevStatus?.alb_signer_arn || '',
    albIssuer: initialDevStatus?.alb_issuer || '',
    userSub: initialDevStatus?.user_sub || '',
    ownerOnly: initialDevStatus?.owner_only !== false,
  }));

  const normalizedRunners = useMemo(() => normalizeRunners(status?.runners), [status?.runners]);
  const toolKeysMap = useMemo(() => extractToolKeys(status?.runners), [status?.runners]);

  const fetchCsrfToken = useCallback(async (): Promise<string | null> => {
    try {
      const res = await fetch('/api/v1/system/csrf', { credentials: 'include' });
      if (res.ok) {
        const data = await res.json();
        if (data && data.csrf_token) {
          setCsrfToken(data.csrf_token);
          return String(data.csrf_token);
        }
      }
    } catch {
      // Ignore CSRF pre-fetch failure in offline preview
    }
    return null;
  }, []);

  const fetchStatus = useCallback(async () => {
    setIsChecking(true);
    try {
      const res = await fetch('/api/v1/system/status', { credentials: 'include' });
      if (res.ok) {
        const rawData = await res.json();
        const data = normalizeStatusPayload(rawData);
        setStatus(data);
        if (typeof window !== 'undefined') {
          // Notify App.tsx / ThinSpine so the bottom-rail OS update badge stays synchronized.
          window.dispatchEvent(
            new CustomEvent('brainsos:system-status', {
              detail: { overall_update_available: Boolean(data.overall_update_available) },
            })
          );
        }
        if (data?.git?.branch) {
          setSelectedBranch((prev) => prev || data.git.branch);
        }
        const isFirstBootIncomplete =
          data?.firstboot_wizard_completed === false ||
          data?.identity?.firstboot_wizard_completed === false;
        if (isFirstBootIncomplete && !wizardBreakglassTouchedRef.current) {
          setWizardBreakglassEnabled(false);
        } else if (typeof data?.breakglass_enabled === 'boolean') {
          setWizardBreakglassEnabled(data.breakglass_enabled);
        }
        setFederation((prev) => ({
          ...prev,
          cognitoEnabled:
            typeof data?.cognito_enabled === 'boolean' ? data.cognito_enabled : prev.cognitoEnabled,
          cognitoRegion: prev.cognitoRegion || data?.cognito_region || '',
          cognitoPoolId: prev.cognitoPoolId || data?.cognito_user_pool_id || '',
          cognitoDomain: prev.cognitoDomain || data?.cognito_domain || '',
          cognitoClientId: prev.cognitoClientId || data?.cognito_client_id || '',
          cognitoAdminGroup: prev.cognitoAdminGroup || data?.cognito_admin_group || 'brainsos-admins',
          cognitoSecretConfigured:
            typeof data?.cognito_client_secret_configured === 'boolean'
              ? data.cognito_client_secret_configured
              : prev.cognitoSecretConfigured,
          albOidcEnabled:
            typeof data?.alb_oidc_enabled === 'boolean'
              ? data.alb_oidc_enabled
              : prev.albOidcEnabled,
          albSignerArn: prev.albSignerArn || data?.alb_signer_arn || '',
          albIssuer: prev.albIssuer || data?.alb_issuer || '',
          userSub: prev.userSub || data?.user_sub || '',
          ownerOnly: typeof data?.owner_only === 'boolean' ? data.owner_only : prev.ownerOnly,
        }));
        if (isFirstBootIncomplete && !wizardAutoOpened) {
          setWizardAutoOpened(true);
          setWizardOpen(true);
        }
        setStatusError(null);
      } else {
        if (!import.meta.env.DEV) {
          setStatus(null);
        }
        setStatusError(`System API returned HTTP ${res.status}: ${res.statusText}`);
      }
    } catch (err: unknown) {
      const errMsg = err instanceof Error ? err.message : String(err);
      if (!import.meta.env.DEV) {
        setStatus(null);
      }
      setStatusError(`Failed connecting to System API: ${errMsg}`);
    } finally {
      setIsChecking(false);
      setLastChecked(
        new Date().toLocaleTimeString([], { hour: '2-digit', minute: '2-digit', second: '2-digit' })
      );
    }
  }, [wizardAutoOpened]);

  useEffect(() => {
    fetchStatus();
    fetchCsrfToken();
  }, [fetchStatus, fetchCsrfToken]);

  const onActivateJobConsole = useCallback(() => {
    setActivePane('console');
    setConsoleViewMode('jobs');
  }, []);

  const jobStream = useJobStream({
    csrfToken,
    fetchCsrfToken,
    fetchStatus,
    onActivateJobConsole,
  });

  const handleConfirmUpdate = async () => {
    if (!confirmTarget) return;
    const target = confirmTarget;
    setConfirmTarget(null);
    await jobStream.runStreamedJob(
      '/api/v1/system/update',
      {
        service: target.service,
        version: target.targetVersion,
        reset_version: target.resetVersion || false,
        containers_only: target.containersOnly,
        source_only: target.sourceOnly || false,
        full: target.full,
        branch: target.branch,
      },
      `🚀 Initializing appliance update for: ${target.name}...`
    );
  };

  const handleOsSecurityUpgrade = async (checkOnly: boolean = false) => {
    await jobStream.runStreamedJob(
      '/api/v1/system/os-upgrade',
      { check_only: checkOnly },
      checkOnly
        ? '🔍 Auditing Ubuntu LTS APT security repositories for pending kernel & OS patches...'
        : '🛡️ Applying unattended Ubuntu LTS & Linux Kernel security patches (apt-get upgrade)...'
    );
  };

  const handlePruneLogs = async (checkOnly: boolean = false, dryRun: boolean = false) => {
    const label = checkOnly
      ? 'Auditing storage & log usage'
      : dryRun
      ? 'Simulating log pruning (dry-run)'
      : 'Pruning logs & vacuuming systemd journal';
    await jobStream.runStreamedJob(
      '/api/v1/system/prune-logs',
      { check: checkOnly, dry_run: dryRun },
      `🧹 Initiating maintenance: ${label} (Rule 1 /memories strictly protected)...`
    );
  };

  const isStandaloneWizard = Boolean(standaloneWizard || status?.firstboot_wizard_completed === false);

  if (isStandaloneWizard) {
    return (
      <FirstBootWizard
        standalone={true}
        wizardOpen={true}
        status={status}
        csrfToken={csrfToken}
        fetchCsrfToken={fetchCsrfToken}
        fetchStatus={fetchStatus}
        federation={federation}
        setFederation={setFederation}
        newConfiguredUrl={newConfiguredUrl}
        setNewConfiguredUrl={setNewConfiguredUrl}
        onClose={() => setWizardOpen(false)}
        onActivateJobConsole={onActivateJobConsole}
        jobStream={jobStream}
        wizardBreakglassEnabled={wizardBreakglassEnabled}
        setWizardBreakglassEnabled={setWizardBreakglassEnabled}
        wizardBreakglassTouchedRef={wizardBreakglassTouchedRef}
      />
    );
  }

  const navItems: {
    id: OsPane;
    label: string;
    sublabel: string;
    icon: React.ReactNode;
    badge?: string;
    badgeColor?: string;
  }[] = [
    {
      id: 'overview',
      label: 'System & Identity',
      sublabel: 'Kernel, Hostname & SSO',
      icon: <Sliders className="w-4 h-4" />,
    },
    {
      id: 'console',
      label: 'Host Console',
      sublabel: 'Interactive Shell & Jobs',
      icon: <Terminal className="w-4 h-4" />,
      badge:
        jobStream.executionStatus === 'running' ? 'RUNNING' : wsConnected ? 'PTY' : undefined,
      badgeColor:
        jobStream.executionStatus === 'running'
          ? 'text-amber-300 border-amber-500/40 bg-amber-500/15'
          : 'text-emerald-300 border-emerald-500/40 bg-emerald-500/15',
    },
    {
      id: 'agents',
      label: 'Agents & Runners',
      sublabel: 'Hermes & Search Keys',
      icon: <Bot className="w-4 h-4" />,
    },
    {
      id: 'updates',
      label: 'Software & Updates',
      sublabel: 'OS Patches & Containers',
      icon: <PackageCheck className="w-4 h-4" />,
      badge: status?.os?.reboot_required
        ? 'REBOOT'
        : status?.overall_update_available || (status?.os?.pending_security_updates || 0) > 0
        ? 'UPDATES'
        : undefined,
      badgeColor: status?.os?.reboot_required
        ? 'text-red-300 border-red-500/40 bg-red-500/15'
        : 'text-amber-300 border-amber-500/40 bg-amber-500/15',
    },
    {
      id: 'storage',
      label: 'Storage, Logs & Power',
      sublabel: 'Disk, Journal & Reboot',
      icon: <HardDrive className="w-4 h-4" />,
    },
  ];

  const effectiveRunners = normalizedRunners.length > 0 ? normalizedRunners : DEFAULT_RUNNERS_LIST;

  return (
    <div className="h-full flex flex-col bg-[#07090E] text-slate-200 overflow-hidden font-sans antialiased selection:bg-[#00f2fe] selection:text-black">
      {/* Top OS Control Bar */}
      <div className="border-b border-white/10 bg-[#0B0E14] px-5 py-3 flex flex-wrap items-center justify-between gap-3 shrink-0">
        <div className="flex items-center gap-3">
          <div className="w-8 h-8 rounded-lg bg-[#00f2fe]/15 border border-[#00f2fe]/40 text-[#00f2fe] flex items-center justify-center shadow-[0_0_12px_rgba(0,242,254,0.2)]">
            <Cpu className="w-4 h-4" />
          </div>
          <div>
            <div className="flex items-center gap-2">
              <h1 className="font-headline font-bold text-sm sm:text-base text-white tracking-tight">
                brainsOS Operating System Control Center
              </h1>
              <span className="font-mono text-[10px] px-2 py-0.5 rounded bg-[#00f2fe]/10 border border-[#00f2fe]/30 text-[#00f2fe] font-semibold">
                {status?.identity?.unit_name || status?.unit_name || 'Enterprise Agent Box'}
              </span>
              <span className="font-mono text-[10px] px-2 py-0.5 rounded bg-white/5 border border-white/10 text-slate-300">
                {status?.os?.distro || 'Ubuntu 24.04 LTS'} • {status?.os?.arch || 'ARM64'}
              </span>
              {status?.os?.reboot_required && (
                <span className="font-mono text-[10px] px-2 py-0.5 rounded bg-red-500/20 border border-red-500/40 text-red-300 font-semibold animate-pulse">
                  REBOOT REQUIRED
                </span>
              )}
            </div>
            <p className="font-mono text-[11px] text-slate-400">
              Host: <span className="text-[#00f2fe]">{status?.hostname || status?.local_domain || 'local.brainsos.ai'}</span> • Kernel: <span className="text-slate-300">{status?.os?.kernel || '6.8.0-aws'}</span> • Last probed: {lastChecked}
            </p>
          </div>
        </div>

        <div className="flex items-center gap-2">
          <button
            onClick={() => setWizardOpen(true)}
            className="px-3 py-1.5 rounded-lg bg-white/5 hover:bg-white/10 border border-white/15 text-xs font-mono text-slate-200 hover:text-white transition-all flex items-center gap-1.5"
          >
            <Wand2 className="w-3.5 h-3.5 text-[#00f2fe]" />
            <span>Setup Wizard</span>
          </button>

          <button
            onClick={fetchStatus}
            disabled={isChecking}
            className="px-3 py-1.5 rounded-lg bg-white/5 hover:bg-white/10 border border-white/10 text-xs font-mono text-slate-300 hover:text-white transition-all flex items-center gap-1.5 disabled:opacity-50"
          >
            <RefreshCw className={`w-3.5 h-3.5 text-[#00f2fe] ${isChecking ? 'animate-spin' : ''}`} />
            <span>{isChecking ? 'Refreshing...' : 'Refresh'}</span>
          </button>
        </div>
      </div>

      {/* Main Split OS Layout: Left Sidebar Navigation Rail + Right Content Viewport */}
      <div className="flex-1 flex flex-col md:flex-row overflow-hidden">
        <nav
          className="w-full md:w-60 bg-[#0A0D14] border-b md:border-b-0 md:border-r border-white/10 p-2.5 flex md:flex-col gap-1 overflow-x-auto md:overflow-y-auto shrink-0 select-none"
          aria-label="Operating System Control Center Sections"
        >
          <div className="hidden md:block px-2.5 py-1.5 font-mono text-[10px] uppercase tracking-wider text-slate-500 font-semibold">
            System Control Planes
          </div>
          {navItems.map((item) => {
            const active = activePane === item.id;
            return (
              <button
                key={item.id}
                onClick={() => setActivePane(item.id)}
                id={`os-nav-${item.id}`}
                className={`w-full px-3 py-2.5 rounded-xl text-left transition-all flex items-center justify-between gap-2 shrink-0 ${
                  active
                    ? 'bg-[#00f2fe]/12 border border-[#00f2fe]/40 text-white shadow-sm'
                    : 'bg-transparent border border-transparent text-slate-400 hover:bg-white/[0.04] hover:text-slate-200'
                }`}
              >
                <div className="flex items-center gap-2.5 min-w-0">
                  <span className={active ? 'text-[#00f2fe]' : 'text-slate-400'}>
                    {item.icon}
                  </span>
                  <div className="truncate">
                    <div className="font-headline font-semibold text-xs leading-tight">
                      {item.label}
                    </div>
                    <div className="hidden md:block font-mono text-[10px] text-slate-500 truncate mt-0.5">
                      {item.sublabel}
                    </div>
                  </div>
                </div>
                {item.badge ? (
                  <span className={`px-1.5 py-0.5 rounded text-[9px] font-mono font-bold border ${item.badgeColor}`}>
                    {item.badge}
                  </span>
                ) : (
                  <ChevronRight className={`hidden md:block w-3.5 h-3.5 transition-transform ${active ? 'text-[#00f2fe] translate-x-0.5' : 'text-slate-600'}`} />
                )}
              </button>
            );
          })}

          <div className="hidden md:flex flex-col mt-auto pt-3 border-t border-white/10 px-2.5 space-y-2 font-mono text-[10.5px]">
            <div className="flex items-center justify-between text-slate-400">
              <span>Unit Identity:</span>
              <span className="text-white font-semibold truncate max-w-[110px]">
                {status?.identity?.unit_name || status?.unit_name || 'Enterprise Agent Box'}
              </span>
            </div>
            <div className="flex items-center justify-between text-slate-400">
              <span>Root Disk Free:</span>
              <span className={status?.disk?.warning ? 'text-amber-400 font-semibold' : 'text-emerald-400 font-semibold'}>
                {status?.disk ? `${status.disk.free_gb} GB (${status.disk.free_pct}%)` : '—'}
              </span>
            </div>
            <div className="flex items-center justify-between text-slate-400">
              <span>OS Admin:</span>
              <span className="text-slate-200">admin (SSH/SSM locked)</span>
            </div>
            <div className="flex items-center justify-between text-slate-400">
              <span>Superuser:</span>
              <span className="text-[#00f2fe] font-semibold">
                {status?.superuser_username || 'Not Provisioned'}
              </span>
            </div>
          </div>
        </nav>

        <div className="flex-1 overflow-y-auto p-5 sm:p-6 space-y-5 bg-[#07090E]">
          {(!status || statusError) && (
            <div className="p-4 rounded-xl bg-red-500/10 border border-red-500/30 flex items-center justify-between gap-4">
              <div className="flex items-center gap-3">
                <AlertTriangle className="w-5 h-5 text-red-400 shrink-0" />
                <div className="font-mono text-xs text-red-200">
                  {statusError || 'System API unreachable. Verify brainsos-system-api service is running on host.'}
                </div>
              </div>
              <button
                onClick={fetchStatus}
                className="px-3 py-1.5 rounded-lg bg-red-500/20 hover:bg-red-500/30 border border-red-500/40 text-red-200 text-xs font-mono shrink-0"
              >
                Retry
              </button>
            </div>
          )}

          {newConfiguredUrl && (
            <div className="p-4 rounded-xl bg-emerald-500/15 border border-emerald-500/40 flex flex-col sm:flex-row sm:items-center justify-between gap-4">
              <div className="flex items-center gap-3">
                <CheckCircle2 className="w-5 h-5 text-emerald-400 shrink-0" />
                <div className="font-mono text-xs text-slate-200">
                  Appliance identity &amp; SSO are active at <a href={newConfiguredUrl} className="text-[#00f2fe] underline">{newConfiguredUrl}</a>.
                </div>
              </div>
              <a
                href={newConfiguredUrl}
                className="px-3.5 py-1.5 rounded-lg bg-emerald-500/20 border border-emerald-500/40 text-emerald-200 text-xs font-mono font-semibold flex items-center gap-1.5 shrink-0"
              >
                <span>Open {newConfiguredUrl}</span>
                <ExternalLink className="w-3.5 h-3.5" />
              </a>
            </div>
          )}

          {activePane === 'overview' && (
            <div className="space-y-5 max-w-5xl">
              <IdentityDomainCard
                status={status}
                csrfToken={csrfToken}
                fetchStatus={fetchStatus}
                runStreamedJob={jobStream.runStreamedJob}
              />
              <AuthFederationCard
                status={status}
                setStatus={setStatus}
                csrfToken={csrfToken}
                fetchStatus={fetchStatus}
                federation={federation}
                setFederation={setFederation}
                onBreakglassChanged={(enabled) => setWizardBreakglassEnabled(enabled)}
              />
            </div>
          )}

          <TerminalPanel
            active={activePane === 'console'}
            status={status}
            csrfToken={csrfToken}
            consoleViewMode={consoleViewMode}
            setConsoleViewMode={setConsoleViewMode}
            wsConnected={wsConnected}
            setWsConnected={setWsConnected}
            jobStream={jobStream}
          />

          {activePane === 'agents' && (
            <RunnersCard
              runners={effectiveRunners}
              toolKeysMap={toolKeysMap}
              csrfToken={csrfToken}
              fetchStatus={fetchStatus}
            />
          )}

          {activePane === 'updates' && (
            <UpdatesPane
              status={status}
              selectedBranch={selectedBranch}
              setSelectedBranch={setSelectedBranch}
              onConfirmUpdateTarget={(target) => setConfirmTarget(target)}
              onOsSecurityUpgrade={handleOsSecurityUpgrade}
              onOpenRebootModal={() => setRebootModalOpen(true)}
            />
          )}

          {activePane === 'storage' && (
            <StoragePowerPane
              status={status}
              onPruneLogs={handlePruneLogs}
              onOpenRebootModal={() => setRebootModalOpen(true)}
            />
          )}
        </div>
      </div>

      <UpdateConfirmModal
        confirmTarget={confirmTarget}
        onCancel={() => setConfirmTarget(null)}
        onConfirm={handleConfirmUpdate}
      />

      <RebootConfirmModal
        isOpen={rebootModalOpen}
        csrfToken={csrfToken}
        onClose={() => setRebootModalOpen(false)}
        onComplete={() => {
          setRebootModalOpen(false);
          fetchStatus();
        }}
      />

      <FirstBootWizard
        standalone={false}
        wizardOpen={wizardOpen}
        status={status}
        csrfToken={csrfToken}
        fetchCsrfToken={fetchCsrfToken}
        fetchStatus={fetchStatus}
        federation={federation}
        setFederation={setFederation}
        newConfiguredUrl={newConfiguredUrl}
        setNewConfiguredUrl={setNewConfiguredUrl}
        onClose={() => setWizardOpen(false)}
        onActivateJobConsole={onActivateJobConsole}
        jobStream={jobStream}
        wizardBreakglassEnabled={wizardBreakglassEnabled}
        setWizardBreakglassEnabled={setWizardBreakglassEnabled}
        wizardBreakglassTouchedRef={wizardBreakglassTouchedRef}
      />
    </div>
  );
};

interface SystemManagerErrorBoundaryState {
  hasError: boolean;
  errorMessage: string;
}

class SystemManagerErrorBoundary extends React.Component<
  SystemManagerProps,
  SystemManagerErrorBoundaryState
> {
  constructor(props: SystemManagerProps) {
    super(props);
    this.state = { hasError: false, errorMessage: '' };
  }

  static getDerivedStateFromError(error: unknown): SystemManagerErrorBoundaryState {
    const message = error instanceof Error ? error.message : String(error || 'Unexpected UI runtime error');
    return { hasError: true, errorMessage: message };
  }

  componentDidCatch(error: unknown, errorInfo: React.ErrorInfo): void {
    console.error('[SystemManagerErrorBoundary] Caught runtime exception:', error, errorInfo);
  }

  private handleReload = (): void => {
    this.setState({ hasError: false, errorMessage: '' });
  };

  render(): React.ReactNode {
    if (this.state.hasError) {
      return (
        <div className="w-full h-full min-h-[420px] bg-[#07090E] text-slate-200 flex items-center justify-center p-6 font-sans">
          <div className="w-full max-w-lg rounded-2xl border border-red-500/30 bg-[#0B0E14] p-6 shadow-2xl space-y-4">
            <div className="flex items-center gap-3 text-red-400">
              <div className="w-10 h-10 rounded-xl bg-red-500/15 border border-red-500/30 flex items-center justify-center shrink-0">
                <AlertTriangle className="w-5 h-5" />
              </div>
              <div>
                <h2 className="font-headline font-bold text-base text-white">
                  System Console Recovery Mode
                </h2>
                <p className="font-mono text-xs text-slate-400">
                  brainsOS caught an unexpected UI exception and protected the portal session
                </p>
              </div>
            </div>

            {this.state.errorMessage && (
              <div className="p-3 rounded-xl bg-black/50 border border-white/10 font-mono text-xs text-red-300 break-words">
                {this.state.errorMessage}
              </div>
            )}

            <div className="flex items-center justify-end gap-3 pt-2">
              <button
                type="button"
                onClick={this.handleReload}
                className="px-4 py-2 rounded-xl bg-[#00f2fe]/20 hover:bg-[#00f2fe]/30 border border-[#00f2fe]/50 text-[#00f2fe] font-mono text-xs font-bold flex items-center gap-2 transition-all"
              >
                <RefreshCw className="w-3.5 h-3.5" />
                <span>Reload System Console</span>
              </button>
            </div>
          </div>
        </div>
      );
    }

    return <SystemManagerInner {...this.props} />;
  }
}

export const SystemManager: React.FC<SystemManagerProps> = (props) => (
  <SystemManagerErrorBoundary {...props} />
);

export default SystemManager;
