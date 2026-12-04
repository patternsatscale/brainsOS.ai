import React, { useEffect, useMemo, useRef, useState } from 'react';
import {
  AlertTriangle,
  Check,
  CheckCircle2,
  Copy,
  Download,
  ExternalLink,
  Eye,
  EyeOff,
  Globe,
  KeyRound,
  Lock,
  RefreshCw,
  Shield,
  Wand2,
  X,
} from 'lucide-react';
import { deriveUsernameFromFullName, maskInstanceId, renderAnsiLine } from './normalize';
import { CognitoFederationState, DnsCheckResult, SystemStatus } from './types';
import { AddLogFn, JobStreamHandle } from './useJobStream';

interface FirstBootWizardProps {
  standalone: boolean;
  wizardOpen: boolean;
  status: SystemStatus | null;
  csrfToken: string | null;
  fetchCsrfToken: () => Promise<string | null>;
  fetchStatus: () => Promise<void>;
  federation: CognitoFederationState;
  setFederation: React.Dispatch<React.SetStateAction<CognitoFederationState>>;
  newConfiguredUrl: string | null;
  setNewConfiguredUrl: React.Dispatch<React.SetStateAction<string | null>>;
  onClose: () => void;
  onActivateJobConsole: () => void;
  jobStream: JobStreamHandle;
  wizardBreakglassEnabled: boolean;
  setWizardBreakglassEnabled: React.Dispatch<React.SetStateAction<boolean>>;
  wizardBreakglassTouchedRef: React.MutableRefObject<boolean>;
}

/**
 * 2/3-Step First-Boot Superuser Setup & Appliance Identity Wizard (both standalone
 * pre-login gate and re-openable modal from the System Control Center).
 *
 * Security model:
 * - Pre-wizard setups require the EC2 Instance ID (or host bootstrap token) as a
 *   **one-time authorization** exchanged via `/api/v1/system/firstboot/session` for a
 *   short-lived HMAC cookie (`brainsos_wizard_session`), then permanently disabled once
 *   setup completes.
 * - Named Superuser usernames explicitly forbid `'admin'` / `'akadmin'` (reserved for
 *   optional break-glass recovery).
 */
export const FirstBootWizard: React.FC<FirstBootWizardProps> = ({
  standalone,
  wizardOpen,
  status,
  csrfToken,
  fetchCsrfToken,
  fetchStatus,
  federation,
  setFederation,
  newConfiguredUrl,
  setNewConfiguredUrl,
  onClose,
  onActivateJobConsole,
  jobStream,
  wizardBreakglassEnabled,
  setWizardBreakglassEnabled,
  wizardBreakglassTouchedRef,
}) => {
  const {
    logs,
    setLogs,
    executionStatus,
    setExecutionStatus,
    consumeJobSseStream,
    pollJobUntilComplete,
  } = jobStream;

  const [wizardStep, setWizardStep] = useState<1 | 2 | 3>(1);
  const [setupBootstrapToken, setSetupBootstrapToken] = useState<string>('');
  const [showBootstrapToken, setShowBootstrapToken] = useState<boolean>(false);
  const [wizardSessionVerifying, setWizardSessionVerifying] = useState<boolean>(false);
  const [wizardSessionVerified, setWizardSessionVerified] = useState<boolean>(false);
  const [setupSuperuserName, setSetupSuperuserName] = useState<string>('');
  const [setupAdminUsername, setSetupAdminUsername] = useState<string>('');
  const [wizardUsernameTouched, setWizardUsernameTouched] = useState<boolean>(false);
  const [setupUnitName, setSetupUnitName] = useState<string>(
    status?.identity?.unit_name || status?.unit_name || 'Enterprise Agent Box'
  );
  const [wizardUnitNameTouched, setWizardUnitNameTouched] = useState<boolean>(false);
  const [setupAdminPassword, setSetupAdminPassword] = useState<string>('');
  const [setupAdminPasswordConfirm, setSetupAdminPasswordConfirm] = useState<string>('');
  const [showSetupPasswords, setShowSetupPasswords] = useState<boolean>(false);
  const [setupLocalDomain, setSetupLocalDomain] = useState<string>(
    status?.local_domain || 'local.brainsos.ai'
  );
  const [localDomainManuallyEdited, setLocalDomainManuallyEdited] = useState<boolean>(false);
  const [setupUrl, setSetupUrl] = useState<string>(status?.url || 'local.brainsos.ai');
  const [setupTlsMode, setSetupTlsMode] = useState<'internal' | 'acme' | 'route53'>(
    (status?.tls_mode as 'internal' | 'acme' | 'route53') || 'internal'
  );
  const [setupAcmeEmail, setSetupAcmeEmail] = useState<string>(status?.acme_email || '');
  const [setupError, setSetupError] = useState<string | null>(null);
  const [dnsChecking, setDnsChecking] = useState<boolean>(false);
  const [dnsCheckResult, setDnsCheckResult] = useState<DnsCheckResult | null>(null);
  const [wizardBreakglassTouched, setWizardBreakglassTouched] = useState<boolean>(false);
  const [wizardBreakglassSecret, setWizardBreakglassSecret] = useState<string>('');
  const [wizardCognitoExpanded, setWizardCognitoExpanded] = useState<boolean>(false);
  const [copiedCallbackUrl, setCopiedCallbackUrl] = useState<boolean>(false);

  const logsEndRef = useRef<HTMLDivElement | null>(null);
  const copyTimerRef = useRef<number | null>(null);
  const wasOpenRef = useRef<boolean>(false);

  useEffect(() => {
    return () => {
      if (copyTimerRef.current !== null) {
        window.clearTimeout(copyTimerRef.current);
      }
    };
  }, []);

  useEffect(() => {
    if (standalone && logsEndRef.current) {
      logsEndRef.current.scrollIntoView({ behavior: 'smooth' });
    }
  }, [logs, standalone]);

  // Synchronize wizard inputs whenever opened or when status finishes loading.
  useEffect(() => {
    const active = standalone || wizardOpen;
    if (!active) {
      wasOpenRef.current = false;
      return;
    }
    const justOpened = !wasOpenRef.current;
    wasOpenRef.current = true;

    const isFirstBootIncomplete =
      status?.firstboot_wizard_completed === false ||
      status?.identity?.firstboot_wizard_completed === false;

    if (justOpened) {
      wizardBreakglassTouchedRef.current = false;
      setWizardBreakglassTouched(false);
      setSetupAdminPassword('');
      setSetupAdminPasswordConfirm('');
      setSetupError(null);
      setDnsCheckResult(null);
      setWizardStep(1);
    }

    if (status?.unit_name || status?.identity?.unit_name) {
      const incoming = status.identity?.unit_name || status.unit_name || 'Enterprise Agent Box';
      setSetupUnitName((prev) =>
        justOpened || prev === 'Enterprise Agent Box' ? incoming : prev
      );
    }
    if (status?.local_domain) {
      setSetupLocalDomain((prev) =>
        justOpened || status.userdata_routing_configured || prev === 'local.brainsos.ai'
          ? status.local_domain!
          : prev
      );
    }
    if (status?.url) {
      setSetupUrl((prev) =>
        justOpened || status.userdata_routing_configured || prev === 'local.brainsos.ai'
          ? status.url!
          : prev
      );
    }
    if (status?.tls_mode && ['internal', 'acme', 'route53'].includes(status.tls_mode)) {
      setSetupTlsMode(status.tls_mode as 'internal' | 'acme' | 'route53');
    }
    if (status?.acme_email) {
      setSetupAcmeEmail((prev) => (justOpened ? status.acme_email! : prev || status.acme_email!));
    }

    const rawCandidate = (
      status?.identity?.superuser_username ||
      status?.superuser_username ||
      status?.admin_username ||
      ''
    ).trim();
    const existingSuperuser =
      isFirstBootIncomplete || rawCandidate.toLowerCase() === 'admin' ? '' : rawCandidate;
    if (justOpened) {
      setSetupAdminUsername(existingSuperuser);
      setWizardUsernameTouched(Boolean(existingSuperuser));
      if (status?.superuser_name) setSetupSuperuserName(status.superuser_name);
    } else {
      if (isFirstBootIncomplete || rawCandidate.toLowerCase() === 'admin') {
        setSetupAdminUsername((prev) => (prev.toLowerCase() === 'admin' ? '' : prev));
      } else if (existingSuperuser) {
        setSetupAdminUsername((prev) => prev || existingSuperuser);
      }
      if (status?.superuser_name) {
        setSetupSuperuserName((prev) => prev || status.superuser_name!);
      }
    }

    if (isFirstBootIncomplete && !wizardBreakglassTouchedRef.current) {
      setWizardBreakglassEnabled(false);
    } else if (typeof status?.breakglass_enabled === 'boolean' && justOpened) {
      setWizardBreakglassEnabled(status.breakglass_enabled);
    }
  }, [standalone, wizardOpen, status, setWizardBreakglassEnabled, wizardBreakglassTouchedRef]);

  const isUserdataRouting = Boolean(
    status?.userdata_routing_configured || status?.identity?.userdata_routing_configured
  );

  const handleSuperuserFullNameChange = (val: string) => {
    setSetupSuperuserName(val);
    const firstWordRaw = (val.trim().split(/\s+/)[0] || '').replace(/['"`]/g, '');
    if (!wizardUnitNameTouched) {
      if (firstWordRaw.length >= 2) {
        const capitalized = firstWordRaw.charAt(0).toUpperCase() + firstWordRaw.slice(1);
        setSetupUnitName(`${capitalized} Agent Box`);
      } else {
        setSetupUnitName('Enterprise Agent Box');
      }
    }
    if (!wizardUsernameTouched) {
      const derived = deriveUsernameFromFullName(val);
      setSetupAdminUsername(derived);
      if (!localDomainManuallyEdited && !isUserdataRouting) {
        if (derived.length >= 2) {
          setSetupLocalDomain(`${derived}.aws.cloud.brainsos.ai`);
        } else {
          setSetupLocalDomain('local.brainsos.ai');
        }
      }
    }
  };

  const handleSuperuserUsernameChange = (val: string) => {
    setWizardUsernameTouched(true);
    setSetupAdminUsername(val);
    const clean = val.trim().toLowerCase().replace(/[^a-z0-9-]/g, '');
    if (!localDomainManuallyEdited && !isUserdataRouting) {
      if (clean.length >= 2 && clean !== 'admin' && clean !== 'akadmin') {
        setSetupLocalDomain(`${clean}.aws.cloud.brainsos.ai`);
      } else {
        setSetupLocalDomain('local.brainsos.ai');
      }
    }
  };

  const passwordChecks = useMemo(() => {
    const pw = setupAdminPassword;
    const user = setupAdminUsername.trim().toLowerCase();
    const token = setupBootstrapToken.trim().toLowerCase();
    const minLen = pw.length >= 10;
    const hasUpperLower = /[A-Z]/.test(pw) && /[a-z]/.test(pw);
    const hasNumber = /[0-9]/.test(pw);
    const hasSpecial = /[!@#$%^&*()_+\-=[\]{};':"\\|,.<>/?~`]/.test(pw);
    const notMatchingIdOrUser =
      pw.length > 0 &&
      (!user || pw.toLowerCase() !== user) &&
      pw.toLowerCase() !== 'admin' &&
      (!token || pw.toLowerCase() !== token);
    const matchesConfirm = pw.length > 0 && pw === setupAdminPasswordConfirm;
    const allValid = minLen && hasUpperLower && hasNumber && hasSpecial && notMatchingIdOrUser && matchesConfirm;
    return {
      minLen,
      hasUpperLower,
      hasNumber,
      hasSpecial,
      notMatchingIdOrUser,
      matchesConfirm,
      allValid,
    };
  }, [setupAdminPassword, setupAdminPasswordConfirm, setupAdminUsername, setupBootstrapToken]);

  const handleCopyCognitoCallback = async (callbackUrl: string) => {
    try {
      await navigator.clipboard.writeText(callbackUrl);
      setCopiedCallbackUrl(true);
      if (copyTimerRef.current !== null) {
        window.clearTimeout(copyTimerRef.current);
      }
      copyTimerRef.current = window.setTimeout(() => {
        copyTimerRef.current = null;
        setCopiedCallbackUrl(false);
      }, 2000);
    } catch {
      setSetupError(`Copy callback URI manually: ${callbackUrl}`);
    }
  };

  const handleVerifyDns = async () => {
    if (!setupUrl.trim()) return;
    setDnsChecking(true);
    setDnsCheckResult(null);
    const headers: Record<string, string> = { 'Content-Type': 'application/json' };
    let effectiveCsrf = csrfToken;
    if (!effectiveCsrf) {
      effectiveCsrf = await fetchCsrfToken();
    }
    if (effectiveCsrf) headers['X-CSRF-Token'] = effectiveCsrf;
    try {
      const res = await fetch('/api/v1/system/dns-check', {
        method: 'POST',
        credentials: 'include',
        headers,
        body: JSON.stringify({ domain: setupUrl.trim() }),
      });
      if (res.ok) {
        const data: DnsCheckResult = await res.json();
        setDnsCheckResult(data);
      } else {
        let detail = `DNS check failed (HTTP ${res.status})`;
        try {
          const errData = await res.json();
          if (errData?.detail) detail = errData.detail;
        } catch {}
        setDnsCheckResult({
          domain: setupUrl.trim(),
          valid_syntax: false,
          resolved_ip: null,
          public_ipv4: status?.public_ipv4 || '',
          matches_appliance: false,
          message: detail,
        });
      }
    } catch (err: unknown) {
      const errMsg = err instanceof Error ? err.message : String(err);
      setDnsCheckResult({
        domain: setupUrl.trim(),
        valid_syntax: false,
        resolved_ip: null,
        public_ipv4: status?.public_ipv4 || '',
        matches_appliance: false,
        message: `DNS check error: ${errMsg}`,
      });
    } finally {
      setDnsChecking(false);
    }
  };

  const handleDismissWizard = async () => {
    setSetupError(null);
    if (status?.firstboot_wizard_completed === false && !setupBootstrapToken.trim() && !wizardSessionVerified) {
      setSetupError('Please enter your EC2 Instance ID or Host Bootstrap Token in Step 1 to verify ownership before skipping first-boot setup.');
      setWizardStep(1);
      return;
    }
    const headers: Record<string, string> = { 'Content-Type': 'application/json' };
    let effectiveCsrf = csrfToken;
    if (!effectiveCsrf) {
      effectiveCsrf = await fetchCsrfToken();
    }
    if (effectiveCsrf) headers['X-CSRF-Token'] = effectiveCsrf;
    try {
      const res = await fetch('/api/v1/system/setup', {
        method: 'POST',
        credentials: 'include',
        headers,
        body: JSON.stringify({
          dismiss_only: true,
          bootstrap_token: setupBootstrapToken.trim() || undefined,
        }),
      });
      if (!res.ok) {
        let errorDetail = res.statusText;
        try {
          const errData = await res.json();
          if (errData && errData.detail) errorDetail = errData.detail;
        } catch {}
        setSetupError(errorDetail);
        if (res.status === 403 || res.status === 429) setWizardStep(1);
        return;
      }
    } catch {}
    onClose();
    if (standalone || status?.firstboot_wizard_completed === false) {
      window.location.href = '/';
      return;
    }
    fetchStatus();
  };

  const handleApplySetup = async () => {
    setSetupError(null);
    const cleanLocal = setupLocalDomain.trim().replace(/^https?:\/\//i, '').replace(/\/.*$/, '');
    const cleanUser = setupAdminUsername.trim();
    const cleanName = setupSuperuserName.trim() || cleanUser;
    const cleanUnitName = setupUnitName.trim() || 'Enterprise Agent Box';
    const cleanUrl = setupUrl.trim().replace(/^https?:\/\//i, '').replace(/\/.*$/, '');
    const isInitialBoot = Boolean(standalone || status?.firstboot_wizard_completed === false);

    if (isInitialBoot && !setupBootstrapToken.trim() && !wizardSessionVerified) {
      setSetupError('Please enter the EC2 Instance ID or Host Bootstrap Token of this appliance to authorize first-boot setup.');
      setWizardStep(1);
      return;
    }
    if (!cleanUser || !/^[a-zA-Z0-9._-]{2,64}$/.test(cleanUser)) {
      setSetupError('Superuser username must be 2–64 alphanumeric characters (e.g. alex or jdoe, not admin).');
      setWizardStep(1);
      return;
    }
    if (cleanUser.toLowerCase() === 'admin' || cleanUser.toLowerCase() === 'akadmin') {
      setSetupError('The "admin" account is reserved for system break-glass only. Please choose a personal Superuser username (e.g. alex or jdoe).');
      setWizardStep(1);
      return;
    }
    if (cleanName.includes("'") || cleanName.includes('"')) {
      setSetupError('Superuser Display Name cannot contain single or double quotes.');
      setWizardStep(1);
      return;
    }
    if (setupAdminPassword || isInitialBoot) {
      if (!passwordChecks.allValid) {
        setSetupError('Please satisfy all Superuser password complexity requirements and ensure both passwords match.');
        setWizardStep(1);
        return;
      }
    }
    if (wizardBreakglassTouched && wizardBreakglassEnabled && wizardBreakglassSecret.trim().length < 16) {
      setSetupError('Enabling custom Break-Glass requires a high-entropy admin secret (minimum 16 characters, distinct from EC2 Instance ID).');
      setWizardStep(1);
      return;
    }
    if (cleanUnitName.includes("'") || cleanUnitName.includes('"')) {
      setSetupError('Unit Name cannot contain single or double quotes (e.g. use "Alex Agent Box").');
      setWizardStep(2);
      return;
    }
    if (!cleanLocal || !/^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$/i.test(cleanLocal)) {
      setSetupError('Please enter a valid fully-qualified local domain (e.g. jdoe.aws.cloud.brainsos.ai).');
      setWizardStep(2);
      return;
    }
    if (!cleanUrl) {
      setSetupError('Please enter a valid external web URL or hostname.');
      setWizardStep(3);
      return;
    }
    if ((setupTlsMode === 'acme' || setupTlsMode === 'route53') && (!setupAcmeEmail.trim() || !setupAcmeEmail.includes('@'))) {
      setSetupError("A valid ACME contact email address is required for Let's Encrypt / Route 53 TLS.");
      setWizardStep(3);
      return;
    }
    if (
      federation.cognitoEnabled &&
      (!federation.cognitoRegion.trim() ||
        !federation.cognitoPoolId.trim() ||
        !federation.cognitoClientId.trim())
    ) {
      setSetupError('AWS Cognito Region, User Pool ID, and App Client ID are required when Cognito federation is enabled.');
      setWizardStep(1);
      return;
    }

    const previousUrl = status?.url || '';
    const wasFirstBoot = isInitialBoot;
    const headers: Record<string, string> = { 'Content-Type': 'application/json' };
    let effectiveCsrf = csrfToken;
    if (!effectiveCsrf) {
      effectiveCsrf = await fetchCsrfToken();
    }
    if (effectiveCsrf) headers['X-CSRF-Token'] = effectiveCsrf;

    let res: Response;
    try {
      res = await fetch('/api/v1/system/setup', {
        method: 'POST',
        credentials: 'include',
        headers,
        body: JSON.stringify({
          bootstrap_token: setupBootstrapToken.trim() || undefined,
          unit_name: cleanUnitName,
          local_domain: cleanLocal,
          superuser_name: cleanName,
          superuser_username: cleanUser,
          superuser_password: setupAdminPassword || undefined,
          admin_username: cleanUser,
          admin_password: setupAdminPassword || undefined,
          url: cleanUrl,
          tls_mode: setupTlsMode,
          acme_email: setupAcmeEmail.trim() || undefined,
          mark_wizard_completed: true,
          force: true,
          breakglass_enabled: wizardBreakglassTouched ? wizardBreakglassEnabled : undefined,
          breakglass_secret:
            wizardBreakglassTouched && wizardBreakglassEnabled && wizardBreakglassSecret.trim()
              ? wizardBreakglassSecret.trim()
              : undefined,
          cognito_enabled: wizardCognitoExpanded ? federation.cognitoEnabled : undefined,
          cognito_region:
            wizardCognitoExpanded && federation.cognitoEnabled ? federation.cognitoRegion.trim() : undefined,
          cognito_user_pool_id:
            wizardCognitoExpanded && federation.cognitoEnabled ? federation.cognitoPoolId.trim() : undefined,
          cognito_domain:
            wizardCognitoExpanded && federation.cognitoDomain.trim()
              ? federation.cognitoDomain.trim()
              : undefined,
          cognito_client_id:
            wizardCognitoExpanded && federation.cognitoEnabled ? federation.cognitoClientId.trim() : undefined,
          cognito_client_secret:
            wizardCognitoExpanded && federation.cognitoClientSecret.trim()
              ? federation.cognitoClientSecret.trim()
              : undefined,
          cognito_admin_group:
            wizardCognitoExpanded && federation.cognitoAdminGroup.trim()
              ? federation.cognitoAdminGroup.trim()
              : undefined,
          alb_oidc_enabled: wizardCognitoExpanded ? federation.albOidcEnabled : undefined,
          alb_signer_arn:
            wizardCognitoExpanded && federation.albSignerArn.trim() ? federation.albSignerArn.trim() : undefined,
          alb_issuer:
            wizardCognitoExpanded && federation.albIssuer.trim() ? federation.albIssuer.trim() : undefined,
          user_sub: wizardCognitoExpanded && federation.userSub.trim() ? federation.userSub.trim() : undefined,
          owner_only: wizardCognitoExpanded ? federation.ownerOnly : undefined,
        }),
      });
    } catch (netErr: unknown) {
      const errMsg = netErr instanceof Error ? netErr.message : String(netErr);
      setSetupError(`Failed connecting to System API: ${errMsg}`);
      return;
    }

    if (!res.ok) {
      let errorDetail = res.statusText;
      try {
        const errData = await res.json();
        if (errData && errData.detail) errorDetail = errData.detail;
      } catch {}
      setSetupError(errorDetail);
      if (res.status === 403 || res.status === 429) {
        setWizardStep(1);
      }
      return;
    }

    onClose();
    onActivateJobConsole();
    setExecutionStatus('running');

    const startTimestamp = new Date().toLocaleTimeString();
    setLogs([
      {
        id: 1,
        timestamp: startTimestamp,
        text: `🪄 Provisioning Superuser (${cleanUser}) & Applying Unit Identity (${cleanUnitName})...`,
        type: 'info',
      },
      {
        id: 2,
        timestamp: startTimestamp,
        text: `🌐 Unit: ${cleanUnitName} | Hostname/FQDN: ${cleanLocal} | Superuser: ${cleanUser}@${cleanLocal} | Web URL: https://${cleanUrl}/ (${setupTlsMode})`,
        type: 'info',
      },
    ]);

    let logCounter = 3;
    const addLog: AddLogFn = (text, type = 'log') => {
      const ts = new Date().toLocaleTimeString();
      setLogs((prev) => [...prev, { id: logCounter++, timestamp: ts, text, type }]);
    };

    const markUrlReady = () => {
      if (wasFirstBoot || (previousUrl && cleanUrl.toLowerCase() !== previousUrl.toLowerCase())) {
        setNewConfiguredUrl(`https://${cleanUrl}/`);
      }
    };

    try {
      const activeJobId = res.headers.get('X-Job-ID') || '';
      const outcome = await consumeJobSseStream(res, addLog, markUrlReady, true);
      if (!outcome.completedCleanly && (outcome.activeJobId || activeJobId)) {
        await pollJobUntilComplete(outcome.activeJobId || activeJobId, addLog, markUrlReady, true);
        return;
      }
      fetchStatus();
    } catch (err: unknown) {
      const errMsg = err instanceof Error ? err.message : String(err);
      setExecutionStatus('failed');
      addLog(`❌ Setup failed: ${errMsg}`, 'error');
    }
  };

  const renderWizardCardContent = (isStandaloneMode: boolean) => {
    const cleanWizardSlug = setupAdminUsername.trim().toLowerCase().replace(/[^a-z0-9-]/g, '');
    const suggestedDom =
      cleanWizardSlug && cleanWizardSlug !== 'admin' && cleanWizardSlug !== 'akadmin'
        ? `${cleanWizardSlug}.aws.cloud.brainsos.ai`
        : 'username.aws.cloud.brainsos.ai';
    const totalWizardSteps = isUserdataRouting ? 2 : 3;
    const preconfiguredHost = (
      setupUrl.trim() ||
      status?.url ||
      setupLocalDomain.trim() ||
      status?.local_domain ||
      suggestedDom
    )
      .replace(/^https?:\/\//i, '')
      .replace(/\/.*$/, '');
    const tlsModeLabel =
      setupTlsMode === 'acme'
        ? "Let's Encrypt Public ACME"
        : setupTlsMode === 'route53'
          ? "Let's Encrypt Route 53 DNS-01"
          : 'Internal Private CA';

    return (
      <div className="w-full max-w-2xl bg-[#0D111A] border border-white/15 rounded-2xl p-6 sm:p-7 shadow-2xl space-y-5 animate-in zoom-in-95">
        {/* Wizard Header */}
        <div className="flex items-start justify-between gap-4 border-b border-white/10 pb-4">
          <div className="flex items-center gap-3">
            <div className="p-2.5 rounded-xl bg-gradient-to-br from-[#00f2fe]/20 to-emerald-500/20 border border-[#00f2fe]/40 text-[#00f2fe]">
              <Wand2 className="w-5 h-5" />
            </div>
            <div>
              <div className="flex items-center gap-2 flex-wrap">
                <h3 className="font-headline font-bold text-base sm:text-lg text-white">
                  brainsOS Operating System • First-Boot Superuser Setup
                </h3>
                <span className="px-2 py-0.5 rounded bg-[#00f2fe]/15 border border-[#00f2fe]/40 font-mono text-[10px] text-[#00f2fe] font-semibold">
                  STEP {wizardStep} OF {totalWizardSteps}
                </span>
              </div>
              <p className="font-mono text-xs text-slate-400 mt-0.5">
                {isUserdataRouting
                  ? 'Provision your personal Superuser account and Unit Identity — DNS & SSL are pre-configured via EC2 User Data'
                  : 'Provision your personal Superuser account, Unit Identity, Appliance Hostname (FQDN), and HTTPS ingress'}
              </p>
            </div>
          </div>
          {!isStandaloneMode && (
            <button
              onClick={onClose}
              className="w-8 h-8 rounded-lg bg-white/5 hover:bg-white/10 text-slate-400 hover:text-white flex items-center justify-center transition-colors shrink-0"
              title="Close Wizard"
            >
              <X className="w-4 h-4" />
            </button>
          )}
        </div>

        {/* Step Progress Pills */}
        <div className={`grid ${isUserdataRouting ? 'grid-cols-2' : 'grid-cols-3'} gap-2 font-mono text-xs`}>
          <button
            type="button"
            onClick={() => setWizardStep(1)}
            className={`p-2.5 rounded-xl border text-left transition-all ${
              wizardStep === 1
                ? 'bg-[#00f2fe]/15 border-[#00f2fe] text-white'
                : 'bg-white/[0.03] border-white/10 text-slate-400 hover:text-white'
            }`}
          >
            <div className="text-[10px] text-[#00f2fe] font-bold">1. SUPERUSER &amp; KEY</div>
            <div className="truncate font-semibold mt-0.5">Create Superuser Account</div>
          </button>
          <button
            type="button"
            onClick={() => setWizardStep(2)}
            className={`p-2.5 rounded-xl border text-left transition-all ${
              wizardStep === 2
                ? 'bg-[#00f2fe]/15 border-[#00f2fe] text-white'
                : 'bg-white/[0.03] border-white/10 text-slate-400 hover:text-white'
            }`}
          >
            <div className="text-[10px] text-[#00f2fe] font-bold">
              {isUserdataRouting ? '2. UNIT & LAUNCH ROUTING' : '2. UNIT & HOSTNAME'}
            </div>
            <div className="truncate font-semibold mt-0.5">
              {isUserdataRouting ? 'Unit Identity & SSL Summary' : 'Unit Identity & FQDN'}
            </div>
          </button>
          {!isUserdataRouting && (
            <button
              type="button"
              onClick={() => setWizardStep(3)}
              className={`p-2.5 rounded-xl border text-left transition-all ${
                wizardStep === 3
                  ? 'bg-[#00f2fe]/15 border-[#00f2fe] text-white'
                  : 'bg-white/[0.03] border-white/10 text-slate-400 hover:text-white'
              }`}
            >
              <div className="text-[10px] text-[#00f2fe] font-bold">3. WEB ACCESS &amp; TLS</div>
              <div className="truncate font-semibold mt-0.5">Browser URL &amp; Certificates</div>
            </button>
          )}
        </div>

        {setupError && (
          <div className="p-3 rounded-xl bg-red-500/15 border border-red-500/40 text-red-200 font-mono text-xs flex items-center gap-2">
            <AlertTriangle className="w-4 h-4 text-red-400 shrink-0" />
            <span>{setupError}</span>
          </div>
        )}

        {/* STEP 1 */}
        {wizardStep === 1 && (
          <div className="space-y-4 font-mono text-xs">
            <div className="p-3 rounded-xl bg-cyan-500/10 border border-cyan-500/30 text-[11px] text-slate-300 space-y-1">
              <div className="text-[#00f2fe] font-bold flex items-center gap-1.5">
                <Shield className="w-3.5 h-3.5" />
                <span>One-Time Pre-Wizard Verification (<code className="text-white">i-...</code> / Host Bootstrap Token)</span>
              </div>
              <p className="font-sans text-slate-300 leading-relaxed">
                Your EC2 Instance ID (or host bootstrap token) is a <strong>one-time pre-wizard verification key</strong> that is permanently disabled once setup completes. Linux OS <code className="font-mono text-white">admin</code> password login is locked (<code className="font-mono text-white">passwd -l admin</code>; SSH/SSM only). Below, create your personal <strong>Superuser</strong> account for day-to-day SSO, Kurrier Workspace, Gitea Source Control, and Operator IDE.
              </p>
            </div>

            {(isStandaloneMode || status?.firstboot_wizard_completed === false) && (
              <div className="p-3.5 rounded-xl bg-purple-500/10 border border-purple-500/40 space-y-2">
                <label className="block text-purple-200 font-semibold flex items-center justify-between">
                  <span className="flex items-center gap-1.5">
                    <KeyRound className="w-3.5 h-3.5 text-[#00f2fe]" />
                    <span>EC2 Instance ID / Host Bootstrap Token (One-Time Authorization)</span>
                  </span>
                  <button
                    type="button"
                    onClick={() => setShowBootstrapToken((prev) => !prev)}
                    className="text-[10px] text-slate-300 hover:text-white flex items-center gap-1"
                  >
                    {showBootstrapToken ? <EyeOff className="w-3 h-3" /> : <Eye className="w-3 h-3" />}
                    <span>{showBootstrapToken ? 'Hide' : 'Show'}</span>
                  </button>
                </label>
                <input
                  type={showBootstrapToken ? 'text' : 'password'}
                  value={setupBootstrapToken}
                  onChange={(e) => {
                    setSetupBootstrapToken(e.target.value);
                    setWizardSessionVerified(false);
                  }}
                  placeholder="e.g. i-0123456789abcdef0 or bt-..."
                  className="w-full px-3.5 py-2 rounded-xl bg-[#07090E] border border-purple-500/40 focus:border-[#00f2fe] focus:outline-none text-white font-mono text-sm"
                />
              </div>
            )}

            <div className="grid grid-cols-1 sm:grid-cols-2 gap-3">
              <div className="space-y-1.5">
                <label className="block text-slate-200 font-semibold">
                  Superuser Full Name
                </label>
                <input
                  type="text"
                  value={setupSuperuserName}
                  onChange={(e) => handleSuperuserFullNameChange(e.target.value)}
                  placeholder="e.g. Jane Doe"
                  className="w-full px-3.5 py-2 rounded-xl bg-[#07090E] border border-white/15 focus:border-[#00f2fe] focus:outline-none text-white font-mono text-sm"
                />
              </div>

              <div className="space-y-1.5">
                <label className="block text-slate-200 font-semibold">
                  Superuser Username (<code className="text-[#00f2fe]">not admin</code>)
                </label>
                <input
                  type="text"
                  value={setupAdminUsername}
                  onChange={(e) => handleSuperuserUsernameChange(e.target.value)}
                  placeholder="e.g. alex or jdoe (not admin)"
                  className="w-full px-3.5 py-2 rounded-xl bg-[#07090E] border border-white/15 focus:border-[#00f2fe] focus:outline-none text-white font-mono text-sm"
                />
              </div>
            </div>

            {isUserdataRouting ? (
              <div className="px-3 py-2 rounded-lg bg-emerald-500/10 border border-emerald-500/30 text-[11px] flex flex-wrap items-center justify-between gap-2">
                <span className="text-emerald-200 flex items-center gap-1.5">
                  <Globe className="w-3.5 h-3.5 text-emerald-400 shrink-0" />
                  <span>Pre-configured Appliance URL &amp; SSL (EC2 User Data):</span>
                </span>
                <span className="text-white font-semibold">
                  https://{preconfiguredHost}/ <span className="text-emerald-400">({tlsModeLabel})</span>
                </span>
              </div>
            ) : (
              setupAdminUsername.trim() && (
                <div className="px-3 py-2 rounded-lg bg-white/[0.03] border border-white/10 text-[11px] flex items-center justify-between">
                  <span className="text-slate-400">Suggested Appliance Hostname / FQDN (Step 2):</span>
                  <span className="text-[#00f2fe] font-semibold">{suggestedDom}</span>
                </div>
              )
            )}

            <div className="grid grid-cols-1 sm:grid-cols-2 gap-3">
              <div className="space-y-1.5">
                <label className="block text-slate-200 font-semibold">
                  Superuser Password
                </label>
                <div className="relative">
                  <input
                    type={showSetupPasswords ? 'text' : 'password'}
                    value={setupAdminPassword}
                    onChange={(e) => setSetupAdminPassword(e.target.value)}
                    placeholder="Min 10 chars, upper/lower/num/symbol"
                    className="w-full pl-3.5 pr-9 py-2 rounded-xl bg-[#07090E] border border-white/15 focus:border-[#00f2fe] focus:outline-none text-white font-mono text-sm"
                  />
                  <button
                    type="button"
                    onClick={() => setShowSetupPasswords((prev) => !prev)}
                    className="absolute right-2.5 top-1/2 -translate-y-1/2 text-slate-400 hover:text-white"
                    title={showSetupPasswords ? 'Hide password' : 'Show password'}
                  >
                    {showSetupPasswords ? <EyeOff className="w-4 h-4" /> : <Eye className="w-4 h-4" />}
                  </button>
                </div>
              </div>
              <div className="space-y-1.5">
                <label className="block text-slate-200 font-semibold">
                  Confirm Superuser Password
                </label>
                <input
                  type={showSetupPasswords ? 'text' : 'password'}
                  value={setupAdminPasswordConfirm}
                  onChange={(e) => setSetupAdminPasswordConfirm(e.target.value)}
                  placeholder="Re-enter password"
                  className="w-full px-3.5 py-2 rounded-xl bg-[#07090E] border border-white/15 focus:border-[#00f2fe] focus:outline-none text-white font-mono text-sm"
                />
              </div>
            </div>

            <div className="flex items-center justify-between pt-0.5">
              <label className="inline-flex items-center gap-2 cursor-pointer select-none text-slate-300 hover:text-white text-xs">
                <input
                  type="checkbox"
                  checked={showSetupPasswords}
                  onChange={(e) => setShowSetupPasswords(e.target.checked)}
                  className="rounded border-white/20 bg-[#07090E] text-[#00f2fe] focus:ring-0"
                />
                <span>Show passwords in plain text</span>
              </label>
              <span className="text-[11px] text-slate-500">
                Synchronized across Authentik SSO, Kurrier Workspace, Gitea &amp; Console
              </span>
            </div>

            <div className="p-3.5 rounded-xl bg-[#07090E] border border-white/10 space-y-2">
              <div className="text-[10px] uppercase tracking-wider text-slate-400 font-semibold">
                Password Complexity &amp; Security Checklist
              </div>
              <div className="grid grid-cols-1 sm:grid-cols-2 gap-1.5 text-[11px]">
                {[
                  { ok: passwordChecks.minLen, label: 'At least 10 characters' },
                  { ok: passwordChecks.hasUpperLower, label: 'Uppercase & lowercase letters (A-Z, a-z)' },
                  { ok: passwordChecks.hasNumber, label: 'At least one number (0-9)' },
                  { ok: passwordChecks.hasSpecial, label: 'At least one special character (!@#$...)' },
                  { ok: passwordChecks.notMatchingIdOrUser, label: 'Distinct from username & Instance ID' },
                  { ok: passwordChecks.matchesConfirm, label: 'Passwords match' },
                ].map((item) => (
                  <div
                    key={item.label}
                    className={`flex items-center gap-2 ${
                      item.ok ? 'text-emerald-400' : 'text-slate-500'
                    }`}
                  >
                    <span
                      className={`w-4 h-4 rounded-full flex items-center justify-center text-[10px] border ${
                        item.ok
                          ? 'bg-emerald-500/20 border-emerald-500/50 text-emerald-300'
                          : 'bg-white/5 border-white/10 text-slate-600'
                      }`}
                    >
                      {item.ok ? '✓' : '•'}
                    </span>
                    <span>{item.label}</span>
                  </div>
                ))}
              </div>
            </div>

            <div className="p-3.5 rounded-xl bg-[#07090E] border border-amber-500/25 space-y-2.5">
              <div className="flex flex-wrap items-center justify-between gap-2">
                <div className="flex items-center gap-2">
                  <Shield className="w-4 h-4 text-amber-400 shrink-0" />
                  <span className="text-slate-200 font-semibold">
                    Custom Break-Glass Recovery (<code className="text-amber-300">admin</code>)
                  </span>
                </div>
                <button
                  type="button"
                  role="switch"
                  aria-checked={wizardBreakglassEnabled}
                  aria-label="Toggle Custom Break-Glass Recovery"
                  onClick={() => {
                    const nextVal = !wizardBreakglassEnabled;
                    if (!nextVal && !setupAdminUsername.trim() && !federation.userSub.trim()) {
                      setSetupError('Provision a personal Superuser username or Cognito owner sub before disabling Break-Glass.');
                      return;
                    }
                    wizardBreakglassTouchedRef.current = true;
                    setWizardBreakglassTouched(true);
                    setWizardBreakglassEnabled(nextVal);
                  }}
                  className={`px-3 py-1 rounded-full text-[11px] font-bold border transition-all ${
                    wizardBreakglassEnabled
                      ? 'bg-amber-500/20 border-amber-400/50 text-amber-200'
                      : 'bg-emerald-500/20 border-emerald-400/50 text-emerald-200'
                  }`}
                >
                  {wizardBreakglassEnabled ? 'Enabled (Custom Secret)' : 'Disabled After Setup (Hardened)'}
                </button>
              </div>
              <p className="text-[11px] text-slate-400 font-sans">
                {wizardBreakglassEnabled
                  ? 'Requires a custom high-entropy break-glass secret (min 16 chars, distinct from EC2 Instance ID). OS admin password login remains locked (SSH/SSM only).'
                  : 'Break-glass admin / akadmin SSO recovery will be locked (unusable password + passwd -l admin) immediately after Superuser setup completes.'}
              </p>
              {wizardBreakglassEnabled && wizardBreakglassTouched && (
                <input
                  type="password"
                  value={wizardBreakglassSecret}
                  onChange={(e) => setWizardBreakglassSecret(e.target.value)}
                  placeholder="Custom break-glass admin secret (min 16 chars, upper/lower/num/symbol)"
                  className="w-full px-3 py-1.5 rounded-lg bg-[#0B0E14] border border-amber-500/30 focus:border-[#00f2fe] focus:outline-none text-white font-mono text-xs"
                />
              )}
            </div>

            {/* Optional Cognito Federation Accordion */}
            {(() => {
              const wizHost = (setupUrl.trim() || status?.url || setupLocalDomain.trim() || 'local.brainsos.ai')
                .replace(/^https?:\/\//i, '')
                .replace(/\/.*$/, '');
              const wizCallbackUrl = `https://${wizHost}/source/oauth/callback/cognito/`;
              return (
                <div className="rounded-xl bg-[#07090E] border border-white/10 overflow-hidden">
                  <button
                    type="button"
                    onClick={() => setWizardCognitoExpanded((prev) => !prev)}
                    className="w-full px-3.5 py-2.5 flex items-center justify-between text-left hover:bg-white/[0.03] transition-colors"
                  >
                    <span className="flex items-center gap-2 text-slate-200 font-semibold">
                      <KeyRound className="w-4 h-4 text-[#00f2fe] shrink-0" />
                      <span>Optional: Federate with AWS Cognito User Pool &amp; ALB SSO</span>
                    </span>
                    <span className="text-[10px] text-[#00f2fe] font-bold uppercase tracking-wider">
                      {wizardCognitoExpanded ? 'Hide' : federation.cognitoEnabled ? 'Configured' : 'Configure'}
                    </span>
                  </button>
                  {wizardCognitoExpanded && (
                    <div className="p-3.5 pt-2 border-t border-white/10 space-y-3">
                      <div className="flex flex-wrap items-center justify-between gap-2 p-2.5 rounded-lg bg-[#0B0E14] border border-white/10">
                        <div className="min-w-0">
                          <span className="text-[10px] uppercase text-slate-500 block">
                            Allowed Cognito Callback URL (Redirect URI)
                          </span>
                          <code className="text-[11px] text-[#00f2fe] break-all">{wizCallbackUrl}</code>
                        </div>
                        <button
                          type="button"
                          onClick={() => handleCopyCognitoCallback(wizCallbackUrl)}
                          className="px-2.5 py-1 rounded-lg bg-white/5 hover:bg-white/10 border border-white/10 text-[10px] text-slate-200 flex items-center gap-1 shrink-0"
                        >
                          {copiedCallbackUrl ? <Check className="w-3 h-3 text-emerald-400" /> : <Copy className="w-3 h-3" />}
                          <span>{copiedCallbackUrl ? 'Copied' : 'Copy'}</span>
                        </button>
                      </div>

                      <div className="flex flex-wrap items-center gap-4">
                        <label className="inline-flex items-center gap-2 cursor-pointer text-slate-200">
                          <input
                            type="checkbox"
                            checked={federation.cognitoEnabled}
                            onChange={(e) => setFederation((p) => ({ ...p, cognitoEnabled: e.target.checked }))}
                            className="rounded border-white/20 bg-[#0B0E14] text-[#00f2fe] focus:ring-0"
                          />
                          <span>Enable Cognito OIDC Sign-In</span>
                        </label>
                        <label className="inline-flex items-center gap-2 cursor-pointer text-slate-200">
                          <input
                            type="checkbox"
                            checked={federation.albOidcEnabled}
                            onChange={(e) => setFederation((p) => ({ ...p, albOidcEnabled: e.target.checked }))}
                            className="rounded border-white/20 bg-[#0B0E14] text-[#00f2fe] focus:ring-0"
                          />
                          <span>ALB JWT Pass-Through (<code className="text-[#00f2fe]">X-Amzn-Oidc-Data</code>)</span>
                        </label>
                      </div>

                      <div className="grid grid-cols-1 sm:grid-cols-2 gap-2.5">
                        <input
                          type="text"
                          value={federation.cognitoRegion}
                          onChange={(e) => setFederation((p) => ({ ...p, cognitoRegion: e.target.value }))}
                          placeholder="AWS Region (e.g. us-east-1)"
                          className="w-full px-3 py-1.5 rounded-lg bg-[#0B0E14] border border-white/15 focus:border-[#00f2fe] focus:outline-none text-white text-xs"
                        />
                        <input
                          type="text"
                          value={federation.cognitoPoolId}
                          onChange={(e) => setFederation((p) => ({ ...p, cognitoPoolId: e.target.value }))}
                          placeholder="User Pool ID (e.g. us-east-1_AbCdEfG)"
                          className="w-full px-3 py-1.5 rounded-lg bg-[#0B0E14] border border-white/15 focus:border-[#00f2fe] focus:outline-none text-white text-xs"
                        />
                        <input
                          type="text"
                          value={federation.cognitoClientId}
                          onChange={(e) => setFederation((p) => ({ ...p, cognitoClientId: e.target.value }))}
                          placeholder="App Client ID"
                          className="w-full px-3 py-1.5 rounded-lg bg-[#0B0E14] border border-white/15 focus:border-[#00f2fe] focus:outline-none text-white text-xs"
                        />
                        <input
                          type="password"
                          value={federation.cognitoClientSecret}
                          onChange={(e) => setFederation((p) => ({ ...p, cognitoClientSecret: e.target.value }))}
                          placeholder="App Client Secret (optional for public)"
                          className="w-full px-3 py-1.5 rounded-lg bg-[#0B0E14] border border-white/15 focus:border-[#00f2fe] focus:outline-none text-white text-xs"
                        />
                        <input
                          type="text"
                          value={federation.userSub}
                          onChange={(e) => setFederation((p) => ({ ...p, userSub: e.target.value }))}
                          placeholder="EBS Owner Cognito Sub UUID (BRAINSOS_USER_SUB)"
                          className="w-full px-3 py-1.5 rounded-lg bg-[#0B0E14] border border-white/15 focus:border-[#00f2fe] focus:outline-none text-white text-xs sm:col-span-2"
                        />
                        <input
                          type="text"
                          value={federation.albSignerArn}
                          onChange={(e) => setFederation((p) => ({ ...p, albSignerArn: e.target.value }))}
                          placeholder="ALB Signer ARN (arn:aws:elasticloadbalancing:...)"
                          className="w-full px-3 py-1.5 rounded-lg bg-[#0B0E14] border border-white/15 focus:border-[#00f2fe] focus:outline-none text-white text-xs"
                        />
                        <input
                          type="text"
                          value={federation.albIssuer}
                          onChange={(e) => setFederation((p) => ({ ...p, albIssuer: e.target.value }))}
                          placeholder="ALB OIDC Issuer URL (https://cognito-idp....)"
                          className="w-full px-3 py-1.5 rounded-lg bg-[#0B0E14] border border-white/15 focus:border-[#00f2fe] focus:outline-none text-white text-xs"
                        />
                      </div>
                    </div>
                  )}
                </div>
              );
            })()}
          </div>
        )}

        {/* STEP 2 */}
        {wizardStep === 2 && (
          <div className="space-y-4 font-mono text-xs">
            <div className="p-4 rounded-xl bg-[#07090E] border border-white/10 space-y-3">
              <div className="flex items-center justify-between">
                <span className="text-[11px] uppercase tracking-wider text-[#00f2fe] font-bold">
                  1. Unit Identity (Logical Display Name &amp; Hardware Unit ID)
                </span>
                <span className="px-2 py-0.5 rounded bg-white/5 border border-white/10 text-[10px] text-slate-300 flex items-center gap-1.5">
                  <span>
                    Hardware Unit ID:{' '}
                    <strong className="text-white">
                      {showBootstrapToken
                        ? (setupBootstrapToken.trim() || status?.identity?.instance_id || status?.instance_id || 'local-dev')
                        : maskInstanceId(setupBootstrapToken.trim() || status?.identity?.instance_id || status?.instance_id)}
                    </strong>
                  </span>
                  <button
                    type="button"
                    onClick={() => setShowBootstrapToken((prev) => !prev)}
                    aria-label={showBootstrapToken ? 'Hide Hardware Unit ID' : 'Show Hardware Unit ID'}
                    className="text-slate-400 hover:text-white"
                  >
                    {showBootstrapToken ? <EyeOff className="w-3 h-3" /> : <Eye className="w-3 h-3" />}
                  </button>
                </span>
              </div>
              <div className="grid grid-cols-1 sm:grid-cols-3 gap-3 items-end">
                <div className="sm:col-span-2 space-y-1">
                  <label className="block text-slate-200 font-semibold">
                    Unit Name (<code className="text-[#00f2fe]">unit_name</code>)
                  </label>
                  <p className="text-[11px] text-slate-400 font-sans">
                    Logical display identity of this Agent-in-a-Box appliance (e.g. &quot;Enterprise Agent Box&quot; or &quot;Alex Agent Box&quot;).
                  </p>
                  <input
                    type="text"
                    value={setupUnitName}
                    onChange={(e) => {
                      setWizardUnitNameTouched(true);
                      setSetupUnitName(e.target.value);
                      if (setupError && !e.target.value.includes("'") && !e.target.value.includes('"')) {
                        setSetupError(null);
                      }
                    }}
                    placeholder="e.g. Enterprise Agent Box"
                    className={`w-full px-3.5 py-2 rounded-xl bg-[#0B0E14] border focus:outline-none text-white font-mono text-sm ${
                      setupUnitName.includes("'") || setupUnitName.includes('"')
                        ? 'border-rose-500/70 focus:border-rose-400'
                        : 'border-white/15 focus:border-[#00f2fe]'
                    }`}
                  />
                  {(setupUnitName.includes("'") || setupUnitName.includes('"')) && (
                    <p className="text-[11px] text-rose-400 font-sans mt-1">
                      Single or double quotes are not permitted in Unit Name (e.g. use &quot;Alex Agent Box&quot;).
                    </p>
                  )}
                </div>
                <div className="p-2.5 rounded-xl bg-white/[0.03] border border-white/10 space-y-0.5">
                  <span className="text-[10px] uppercase text-slate-500 block">Immutable Hardware ID</span>
                  <span className="text-white font-semibold block truncate">
                    {showBootstrapToken
                      ? (setupBootstrapToken.trim() || status?.identity?.instance_id || status?.instance_id || 'local-dev')
                      : maskInstanceId(setupBootstrapToken.trim() || status?.identity?.instance_id || status?.instance_id)}
                  </span>
                  <span className="text-[10px] text-emerald-400 block">Read-only cloud/hardware binding</span>
                </div>
              </div>
            </div>

            {isUserdataRouting ? (
              <div className="p-4 rounded-xl bg-[#07090E] border border-emerald-500/30 space-y-3">
                <div className="flex items-center justify-between gap-2 flex-wrap">
                  <span className="text-[11px] uppercase tracking-wider text-emerald-400 font-bold flex items-center gap-1.5">
                    <Shield className="w-3.5 h-3.5" />
                    <span>2. Launch Routing, Custom DNS &amp; SSL (Pre-Configured via EC2 User Data)</span>
                  </span>
                  <span className="px-2 py-0.5 rounded bg-emerald-500/15 border border-emerald-500/40 text-[10px] text-emerald-300 font-semibold">
                    Managed at Launch
                  </span>
                </div>
                <p className="text-[11px] text-slate-400 font-sans">
                  Your organization provisioned this appliance&apos;s permanent DNS hostname and TLS certificate policy via EC2 User Data. Dynamic Route 53 <code className="font-mono text-slate-200">A</code> record sync keeps this URL live across reboots and hibernation.
                </p>
                <div className="grid grid-cols-1 sm:grid-cols-2 gap-2.5 text-[11px]">
                  <div className="p-2.5 rounded-lg bg-white/[0.03] border border-white/10">
                    <span className="text-slate-500 block">Permanent HTTPS Endpoint:</span>
                    <span className="text-white font-semibold truncate block">https://{preconfiguredHost}/</span>
                  </div>
                  <div className="p-2.5 rounded-lg bg-white/[0.03] border border-white/10">
                    <span className="text-slate-500 block">SSL / TLS Certificate Policy:</span>
                    <span className="text-emerald-400 font-semibold truncate block">{tlsModeLabel}</span>
                  </div>
                  <div className="p-2.5 rounded-lg bg-white/[0.03] border border-white/10">
                    <span className="text-slate-500 block">Appliance FQDN &amp; Mail Domain:</span>
                    <span className="text-[#00f2fe] font-semibold truncate block">
                      {(setupLocalDomain.trim() || preconfiguredHost).replace(/^https?:\/\//i, '').replace(/\/.*$/, '')}
                    </span>
                  </div>
                  <div className="p-2.5 rounded-lg bg-white/[0.03] border border-white/10">
                    <span className="text-slate-500 block">Dynamic DNS Reconciliation:</span>
                    <span className="text-slate-200 font-semibold truncate block">
                      {status?.route53_zone_id || status?.identity?.route53_zone_id
                        ? `Route 53 (${status?.route53_zone_id || status?.identity?.route53_zone_id} • TTL 60s)`
                        : 'EC2 User Data Routing'}
                    </span>
                  </div>
                </div>
              </div>
            ) : (
              <div className="p-4 rounded-xl bg-[#07090E] border border-white/10 space-y-3">
                <div className="flex items-center justify-between">
                  <span className="text-[11px] uppercase tracking-wider text-emerald-400 font-bold">
                    2. Appliance Hostname (FQDN) &amp; External Routing
                  </span>
                  {localDomainManuallyEdited && setupAdminUsername.trim() && (
                    <button
                      type="button"
                      onClick={() => {
                        setLocalDomainManuallyEdited(false);
                        setSetupLocalDomain(suggestedDom);
                      }}
                      className="text-[10px] text-[#00f2fe] hover:underline"
                    >
                      Reset to {suggestedDom}
                    </button>
                  )}
                </div>
                <div className="space-y-1.5">
                  <label className="block text-slate-200 font-semibold">
                    Appliance Hostname / Local Domain (<code className="text-[#00f2fe]">local_domain</code>)
                  </label>
                  <p className="text-[11px] text-slate-400 font-sans">
                    Network FQDN (<code className="font-mono text-[#00f2fe]">&lt;username&gt;.aws.cloud.brainsos.ai</code>), TLS certificate SAN, OS <code className="font-mono">hostname -f</code>, and internal mail domain.
                  </p>
                  <input
                    type="text"
                    value={setupLocalDomain}
                    onChange={(e) => {
                      setLocalDomainManuallyEdited(true);
                      setSetupLocalDomain(e.target.value);
                    }}
                    placeholder="e.g. jdoe.aws.cloud.brainsos.ai"
                    className="w-full px-3.5 py-2.5 rounded-xl bg-[#0B0E14] border border-white/15 focus:border-[#00f2fe] focus:outline-none text-white font-mono text-sm"
                  />
                </div>
                <div className="flex items-center justify-between text-[11px] pt-1 border-t border-white/5 text-slate-400">
                  <span>External Web URL (<code className="text-slate-300">url</code>):</span>
                  <span className="text-white font-semibold">
                    https://{(setupUrl.trim() || setupLocalDomain.trim() || suggestedDom).replace(/^https?:\/\//i, '').replace(/\/.*$/, '')}/
                  </span>
                </div>
              </div>
            )}

            {(() => {
              const previewDom = (setupLocalDomain.trim() || suggestedDom).replace(/^https?:\/\//i, '').replace(/\/.*$/, '');
              const shortHost = previewDom.split('.')[0] || 'brainsos';
              const previewUser = setupAdminUsername.trim() || 'jdoe';
              const mailboxes = [
                `${previewUser}@${previewDom}`,
                `admin@${previewDom}`,
                `terrastella@${previewDom}`,
                `bawtford@${previewDom}`,
                `marvin@${previewDom}`,
                `ping@${previewDom}`,
              ];
              return (
                <div className="p-4 rounded-xl bg-[#07090E]/90 border border-white/10 space-y-3">
                  <div className="text-[11px] uppercase tracking-wider text-[#00f2fe] font-semibold">
                    Live Coherent Identity &amp; Routing Preview
                  </div>
                  <div className="grid grid-cols-1 sm:grid-cols-3 gap-2 text-[11px]">
                    <div className="p-2.5 rounded-lg bg-white/[0.03] border border-white/5">
                      <span className="text-slate-500 block">Unit Identity:</span>
                      <span className="text-white font-semibold truncate block">{setupUnitName.trim() || 'Enterprise Agent Box'}</span>
                      <span className="text-emerald-400 block text-[10px] mt-0.5">
                        ID: {showBootstrapToken
                          ? (setupBootstrapToken.trim() || status?.identity?.instance_id || status?.instance_id || 'local-dev')
                          : maskInstanceId(setupBootstrapToken.trim() || status?.identity?.instance_id || status?.instance_id)}
                      </span>
                    </div>
                    <div className="p-2.5 rounded-lg bg-white/[0.03] border border-white/5">
                      <span className="text-slate-500 block">Appliance Hostname (FQDN):</span>
                      <span className="text-[#00f2fe] font-semibold truncate block">{previewDom}</span>
                      <span className="text-slate-400 block text-[10px] mt-0.5">short: {shortHost} • OTel synced</span>
                    </div>
                    <div className="p-2.5 rounded-lg bg-white/[0.03] border border-white/5">
                      <span className="text-slate-500 block">Gitea Source Control:</span>
                      <span className="text-orange-400 font-semibold truncate block">{previewUser} / agent-box</span>
                      <span className="text-slate-400 block text-[10px] mt-0.5">Owner &amp; Collaborator</span>
                    </div>
                  </div>
                  <div>
                    <span className="text-slate-400 text-[11px] block mb-1.5">Provisioned Postfix / Dovecot / Kurrier Mailboxes:</span>
                    <div className="flex flex-wrap gap-1.5">
                      {mailboxes.map((mb, i) => (
                        <span
                          key={mb}
                          className={`px-2 py-0.5 rounded-md text-[10px] border ${
                            i === 0
                              ? 'bg-emerald-500/15 border-emerald-500/40 text-emerald-300 font-semibold'
                              : 'bg-white/5 border-white/10 text-slate-300'
                          }`}
                        >
                          {mb}
                        </span>
                      ))}
                    </div>
                  </div>
                </div>
              );
            })()}
          </div>
        )}

        {/* STEP 3 */}
        {!isUserdataRouting && wizardStep === 3 && (
          <div className="space-y-4 font-mono text-xs">
            <div className="space-y-1.5">
              <label className="block text-slate-200 font-semibold">
                External Web Access URL / Hostname (<code className="text-[#00f2fe]">BRAINSOS_URL</code>)
              </label>
              <p className="text-[11px] text-slate-400 font-sans">
                The browser-facing hostname or URL used to reach the Portal, Authentik SSO, Gitea, LiteLLM, and Langfuse.
              </p>
              <div className="flex gap-2">
                <input
                  type="text"
                  value={setupUrl}
                  onChange={(e) => {
                    setSetupUrl(e.target.value);
                    setDnsCheckResult(null);
                  }}
                  placeholder="e.g. ec2-32-192-215-107.compute-1.amazonaws.com"
                  className="flex-1 px-3.5 py-2.5 rounded-xl bg-[#07090E] border border-white/15 focus:border-[#00f2fe] focus:outline-none text-white font-mono text-sm"
                />
                <button
                  type="button"
                  onClick={handleVerifyDns}
                  disabled={dnsChecking || !setupUrl.trim()}
                  className="px-3.5 py-2 rounded-xl bg-white/5 hover:bg-white/10 border border-white/15 text-xs font-mono text-[#00f2fe] transition-all shrink-0 disabled:opacity-50"
                >
                  {dnsChecking ? 'Checking...' : 'Verify DNS'}
                </button>
              </div>
            </div>

            {dnsCheckResult && (
              <div
                className={`p-3 rounded-xl border text-[11px] ${
                  dnsCheckResult.matches_appliance
                    ? 'bg-emerald-500/15 border-emerald-500/40 text-emerald-200'
                    : 'bg-amber-500/15 border-amber-500/40 text-amber-200'
                }`}
              >
                <div>{dnsCheckResult.message}</div>
              </div>
            )}

            <div className="space-y-2">
              <label className="block text-slate-200 font-semibold">
                TLS Certificate Mode
              </label>
              <div className="grid grid-cols-1 sm:grid-cols-3 gap-2.5">
                <button
                  type="button"
                  onClick={() => setSetupTlsMode('internal')}
                  className={`p-3 rounded-xl border text-left transition-all space-y-1 ${
                    setupTlsMode === 'internal'
                      ? 'bg-[#00f2fe]/15 border-[#00f2fe] text-white'
                      : 'bg-[#07090E] border-white/10 text-slate-400 hover:text-white'
                  }`}
                >
                  <div className="font-bold text-xs flex items-center gap-1.5">
                    <Lock className="w-3.5 h-3.5 text-[#00f2fe]" />
                    <span>Internal CA</span>
                  </div>
                  <p className="text-[10px] font-sans text-slate-400">
                    Self-signed Caddy CA. Ideal for raw EC2 <code className="font-mono">.amazonaws.com</code> URLs or LAN.
                  </p>
                </button>

                <button
                  type="button"
                  onClick={() => setSetupTlsMode('acme')}
                  className={`p-3 rounded-xl border text-left transition-all space-y-1 ${
                    setupTlsMode === 'acme'
                      ? 'bg-emerald-500/15 border-emerald-400 text-white'
                      : 'bg-[#07090E] border-white/10 text-slate-400 hover:text-white'
                  }`}
                >
                  <div className="font-bold text-xs flex items-center gap-1.5">
                    <Shield className="w-3.5 h-3.5 text-emerald-400" />
                    <span>Public ACME</span>
                  </div>
                  <p className="text-[10px] font-sans text-slate-400">
                    Automatic Let&apos;s Encrypt HTTP-01 cert (requires DNS A record → {status?.public_ipv4 || 'appliance IP'}).
                  </p>
                </button>

                <button
                  type="button"
                  onClick={() => setSetupTlsMode('route53')}
                  className={`p-3 rounded-xl border text-left transition-all space-y-1 ${
                    setupTlsMode === 'route53'
                      ? 'bg-purple-500/15 border-purple-400 text-white'
                      : 'bg-[#07090E] border-white/10 text-slate-400 hover:text-white'
                  }`}
                >
                  <div className="font-bold text-xs flex items-center gap-1.5">
                    <Globe className="w-3.5 h-3.5 text-purple-400" />
                    <span>Route 53 DNS-01</span>
                  </div>
                  <p className="text-[10px] font-sans text-slate-400">
                    Automatic Let&apos;s Encrypt DNS-01 cert via AWS Route 53 IAM role.
                  </p>
                </button>
              </div>
            </div>

            {(setupTlsMode === 'acme' || setupTlsMode === 'route53') && (
              <div className="space-y-1.5">
                <label className="block text-slate-200 font-semibold">
                  ACME Contact Email (<code className="text-emerald-300">ACME_EMAIL</code>)
                </label>
                <input
                  type="email"
                  value={setupAcmeEmail}
                  onChange={(e) => setSetupAcmeEmail(e.target.value)}
                  placeholder={`e.g. ${setupAdminUsername.trim() || 'jdoe'}@${setupLocalDomain.trim() || 'brainsos.ai'}`}
                  className="w-full px-3.5 py-2.5 rounded-xl bg-[#07090E] border border-white/15 focus:border-[#00f2fe] focus:outline-none text-white font-mono text-sm"
                />
              </div>
            )}
          </div>
        )}

        {/* Wizard Footer Navigation */}
        <div className="flex flex-wrap items-center justify-between gap-3 pt-3 border-t border-white/10">
          <div>
            {(isStandaloneMode || status?.firstboot_wizard_completed === false) && (
              <button
                type="button"
                onClick={handleDismissWizard}
                className="px-3 py-1.5 rounded-xl bg-white/5 hover:bg-white/10 text-[11px] font-mono text-slate-400 hover:text-white transition-colors"
              >
                Skip &amp; Keep Defaults
              </button>
            )}
          </div>

          <div className="flex items-center gap-2.5">
            {wizardStep > 1 && (
              <button
                type="button"
                onClick={() => setWizardStep((prev) => (prev === 3 ? 2 : 1))}
                className="px-4 py-2 rounded-xl bg-white/5 hover:bg-white/10 text-xs font-mono text-slate-300 hover:text-white transition-colors"
              >
                ← Back
              </button>
            )}

            {wizardStep < totalWizardSteps ? (
              <button
                type="button"
                disabled={wizardSessionVerifying}
                onClick={async () => {
                  if (wizardStep === 1 && (setupSuperuserName.includes("'") || setupSuperuserName.includes('"'))) {
                    setSetupError('Superuser Display Name cannot contain single or double quotes.');
                    return;
                  }
                  if (wizardStep === 1 && (isStandaloneMode || status?.firstboot_wizard_completed === false)) {
                    const tok = setupBootstrapToken.trim();
                    if (!tok) {
                      setSetupError('Please enter your EC2 Instance ID or Host Bootstrap Token to authorize first-boot setup.');
                      return;
                    }
                    if (!wizardSessionVerified) {
                      setWizardSessionVerifying(true);
                      try {
                        let effectiveCsrf = csrfToken;
                        if (!effectiveCsrf) {
                          effectiveCsrf = await fetchCsrfToken();
                        }
                        const headers: Record<string, string> = { 'Content-Type': 'application/json' };
                        if (effectiveCsrf) headers['X-CSRF-Token'] = effectiveCsrf;
                        const res = await fetch('/api/v1/system/firstboot/session', {
                          method: 'POST',
                          credentials: 'include',
                          headers,
                          body: JSON.stringify({ bootstrap_token: tok }),
                        });
                        if (!res.ok) {
                          let detail = res.statusText || `HTTP ${res.status}`;
                          try {
                            const errData = await res.json();
                            if (errData?.detail) detail = errData.detail;
                          } catch {}
                          setSetupError(detail);
                          return;
                        }
                        setWizardSessionVerified(true);
                        await fetchStatus();
                      } catch (err: unknown) {
                        if (!import.meta.env.DEV) {
                          const msg = err instanceof Error ? err.message : String(err);
                          setSetupError(`Failed verifying bootstrap token: ${msg}`);
                          return;
                        }
                      } finally {
                        setWizardSessionVerifying(false);
                      }
                    }
                  }
                  if (wizardStep === 2 && (setupUnitName.includes("'") || setupUnitName.includes('"'))) {
                    setSetupError('Unit Name cannot contain single or double quotes (e.g. use "Alex Agent Box").');
                    return;
                  }
                  setSetupError(null);
                  setWizardStep((prev) => (prev === 1 ? 2 : 3));
                }}
                className="px-5 py-2 rounded-xl bg-[#00f2fe]/20 hover:bg-[#00f2fe]/30 border border-[#00f2fe]/50 text-[#00f2fe] font-mono text-xs font-bold transition-all disabled:opacity-50"
              >
                {wizardSessionVerifying ? 'Verifying...' : 'Next Step →'}
              </button>
            ) : (
              <button
                type="button"
                onClick={handleApplySetup}
                className="px-5 py-2 rounded-xl bg-gradient-to-r from-[#00f2fe] to-emerald-400 hover:opacity-95 text-slate-950 font-mono text-xs font-bold transition-all shadow-[0_0_18px_rgba(0,242,254,0.3)] flex items-center gap-1.5"
              >
                <Check className="w-4 h-4" />
                <span>Create Superuser &amp; Complete Setup</span>
              </button>
            )}
          </div>
        </div>
      </div>
    );
  };

  if (standalone) {
    return (
      <div className="min-h-screen w-full bg-[#07090E] text-slate-200 flex flex-col items-center justify-center p-4 sm:p-8 font-sans antialiased selection:bg-[#00f2fe] selection:text-black">
        <div className="w-full max-w-2xl flex items-center justify-between mb-4 px-1">
          <div className="flex items-center gap-2.5">
            <div className="w-2.5 h-2.5 rounded-full bg-[#00f2fe] shadow-[0_0_10px_#00f2fe]" />
            <span className="font-mono text-xs uppercase tracking-widest text-slate-300 font-bold">
              brainsOS.ai • Operating System First-Boot Setup
            </span>
          </div>
          {(!status?.tls_mode || status.tls_mode === 'internal') ? (
            <a
              href="/system/ca.crt"
              download="brainsos-caddy-root-ca.crt"
              className="px-3 py-1.5 rounded-xl bg-white/5 hover:bg-white/10 border border-white/10 text-slate-300 hover:text-white text-[11px] font-mono transition-all flex items-center gap-1.5"
              title="Download Caddy Root CA certificate to trust self-signed HTTPS in your browser/OS"
            >
              <Download className="w-3.5 h-3.5 text-[#00f2fe]" />
              <span>Download Root CA</span>
            </a>
          ) : (
            <span className="px-3 py-1.5 rounded-xl bg-emerald-500/10 border border-emerald-500/30 text-emerald-300 text-[11px] font-mono flex items-center gap-1.5">
              <Shield className="w-3.5 h-3.5 text-emerald-400" />
              <span>Let&apos;s Encrypt TLS Active</span>
            </span>
          )}
        </div>

        {executionStatus === 'idle' ? (
          renderWizardCardContent(true)
        ) : (
          <div className="w-full max-w-2xl bg-[#0D111A] border border-white/15 rounded-2xl p-6 sm:p-8 shadow-2xl space-y-5 animate-in fade-in">
            <div className="flex items-center justify-between gap-4 border-b border-white/10 pb-4">
              <div className="flex items-center gap-3">
                <div className="p-2.5 rounded-xl bg-[#00f2fe]/10 border border-[#00f2fe]/30 text-[#00f2fe]">
                  {executionStatus === 'running' ? (
                    <RefreshCw className="w-6 h-6 animate-spin" />
                  ) : executionStatus === 'success' ? (
                    <CheckCircle2 className="w-6 h-6 text-emerald-400" />
                  ) : (
                    <AlertTriangle className="w-6 h-6 text-red-400" />
                  )}
                </div>
                <div>
                  <h3 className="font-headline font-bold text-lg text-white">
                    {executionStatus === 'running'
                      ? 'Provisioning Superuser & Applying Appliance Identity...'
                      : executionStatus === 'success'
                      ? 'Appliance Setup Complete — Ready for Sign-In'
                      : 'Appliance Setup Encountered an Error'}
                  </h3>
                  <p className="font-mono text-xs text-slate-400 mt-0.5">
                    {executionStatus === 'running'
                      ? 'Configuring OS hostname, Postfix/Dovecot/Kurrier mailboxes, Authentik SSO, Gitea, and Caddy TLS'
                      : executionStatus === 'success'
                      ? 'All identity, mail, source control, observability, and ingress planes are synchronized.'
                      : 'Review the execution log below and return to the wizard to adjust settings.'}
                  </p>
                </div>
              </div>
            </div>

            <div className="p-4 rounded-xl bg-[#05070B] border border-white/10 font-mono text-[11.5px] leading-5 text-slate-300 max-h-80 min-h-48 overflow-y-auto space-y-1">
              {logs.map((log) => (
                <div key={log.id} className="flex items-start gap-2.5">
                  <span className="text-slate-600 select-none text-[10px] shrink-0 font-mono">
                    [{log.timestamp}]
                  </span>
                  <div className="break-all font-mono">
                    {renderAnsiLine(log.text)}
                  </div>
                </div>
              ))}
              <div ref={logsEndRef} />
            </div>

            {executionStatus === 'success' && (
              <div className="p-4 rounded-xl bg-emerald-500/15 border border-emerald-500/40 flex flex-col sm:flex-row sm:items-center justify-between gap-4">
                <div className="text-xs font-mono text-emerald-200">
                  Sign in with Superuser <strong className="text-white">{setupAdminUsername.trim()}</strong> via Authentik SSO. One-time bootstrap verification is now disabled.
                </div>
                <a
                  href={newConfiguredUrl || '/'}
                  className="px-5 py-2.5 rounded-xl bg-gradient-to-r from-emerald-400 to-[#00f2fe] text-slate-950 font-mono text-xs font-bold transition-all flex items-center justify-center gap-2 shrink-0 shadow-[0_0_18px_rgba(16,185,129,0.35)]"
                >
                  <span>Proceed to Sign In</span>
                  <ExternalLink className="w-4 h-4" />
                </a>
              </div>
            )}

            {executionStatus === 'failed' && (
              <div className="flex items-center justify-end pt-2">
                <button
                  type="button"
                  onClick={() => {
                    setExecutionStatus('idle');
                  }}
                  className="px-4 py-2 rounded-xl bg-white/10 hover:bg-white/15 text-xs font-mono text-white transition-colors"
                >
                  ← Return to Setup Wizard
                </button>
              </div>
            )}
          </div>
        )}
      </div>
    );
  }

  if (!wizardOpen) return null;

  return (
    <div className="fixed inset-0 bg-black/80 backdrop-blur-md z-50 flex items-center justify-center p-4 animate-in fade-in overflow-y-auto">
      {renderWizardCardContent(false)}
    </div>
  );
};
