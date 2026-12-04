import React, { useEffect, useRef, useState } from 'react';
import { Check, Copy, Eye, EyeOff, KeyRound, Shield, UserCheck } from 'lucide-react';
import { BannerMessage, CognitoFederationState, SystemStatus } from './types';

interface AuthFederationCardProps {
  status: SystemStatus | null;
  setStatus: React.Dispatch<React.SetStateAction<SystemStatus | null>>;
  csrfToken: string | null;
  fetchStatus: () => Promise<void>;
  federation: CognitoFederationState;
  setFederation: React.Dispatch<React.SetStateAction<CognitoFederationState>>;
  onBreakglassChanged?: (enabled: boolean) => void;
}

/**
 * Pane 1 (bottom half): Break-glass `admin` recovery toggle, Named Superuser summary,
 * and AWS Cognito User Pool / ALB `X-Amzn-Oidc-Data` ES256 federation settings.
 *
 * Security design:
 * - Disabling break-glass enforces lockout prevention (requires either a named Superuser
 *   or a bound `BRAINSOS_USER_SUB` with Cognito/ALB SSO).
 * - Existing Cognito client secrets are never returned in GET responses; the input field
 *   stays blank unless rotated.
 */
export const AuthFederationCard: React.FC<AuthFederationCardProps> = ({
  status,
  setStatus,
  csrfToken,
  fetchStatus,
  federation,
  setFederation,
  onBreakglassChanged,
}) => {
  const [breakglassAdminSecret, setBreakglassAdminSecret] = useState<string>('');
  const [breakglassToggling, setBreakglassToggling] = useState<boolean>(false);
  const [breakglassBanner, setBreakglassBanner] = useState<BannerMessage | null>(null);
  const [showCognitoSecret, setShowCognitoSecret] = useState<boolean>(false);
  const [savingCognito, setSavingCognito] = useState<boolean>(false);
  const [cognitoBanner, setCognitoBanner] = useState<BannerMessage | null>(null);
  const [copiedCallbackUrl, setCopiedCallbackUrl] = useState<boolean>(false);
  const copyTimerRef = useRef<number | null>(null);

  useEffect(() => {
    return () => {
      if (copyTimerRef.current !== null) {
        window.clearTimeout(copyTimerRef.current);
      }
    };
  }, []);

  const handleToggleBreakglass = async (nextEnabled: boolean) => {
    setBreakglassBanner(null);
    const suUser = (status?.superuser_username || '').trim();
    const hasNamedSu = Boolean(suUser && !['admin', 'akadmin'].includes(suUser.toLowerCase()));
    const hasOwnerSso = Boolean(
      (federation.userSub.trim() || status?.user_sub || '').trim() &&
        (federation.cognitoEnabled ||
          federation.albOidcEnabled ||
          status?.cognito_enabled ||
          status?.alb_oidc_enabled)
    );

    if (!nextEnabled && !hasNamedSu && !hasOwnerSso) {
      setBreakglassBanner({
        type: 'error',
        text: 'Lockout prevention: provision a named Superuser (Wizard) or bind BRAINSOS_USER_SUB with Cognito/ALB SSO before disabling Break-Glass.',
      });
      return;
    }

    const customSecret = breakglassAdminSecret.trim();
    if (nextEnabled && (!customSecret || customSecret.length < 16)) {
      setBreakglassBanner({
        type: 'error',
        text: 'Enabling Break-Glass requires a custom high-entropy admin secret (minimum 16 characters, distinct from EC2 Instance ID).',
      });
      return;
    }

    setBreakglassToggling(true);
    const headers: Record<string, string> = { 'Content-Type': 'application/json' };
    if (csrfToken) headers['X-CSRF-Token'] = csrfToken;

    try {
      const res = await fetch('/api/v1/system/security/breakglass', {
        method: 'POST',
        credentials: 'include',
        headers,
        body: JSON.stringify({
          enabled: nextEnabled,
          apply_now: true,
          ...(nextEnabled ? { admin_secret: customSecret } : {}),
        }),
      });
      if (!res.ok) {
        let detail = res.statusText;
        try {
          const d = await res.json();
          if (d?.detail) detail = d.detail;
        } catch {}
        throw new Error(detail);
      }
      if (nextEnabled) {
        setBreakglassAdminSecret('');
      }
      onBreakglassChanged?.(nextEnabled);
      setStatus((prev) =>
        prev
          ? {
              ...prev,
              breakglass_enabled: nextEnabled,
              admin_bound_to_instance_id: false,
              admin_instance_bound: false,
              identity: {
                ...(prev.identity || {}),
                breakglass_enabled: nextEnabled,
                admin_bound_to_instance_id: false,
              },
            }
          : prev
      );
      setBreakglassBanner({
        type: 'success',
        text: nextEnabled
          ? 'Custom Break-Glass (admin) enabled and synchronized with high-entropy secret.'
          : 'Break-Glass (admin) disabled and locked cleanly.',
      });
    } catch (err: unknown) {
      const msg = err instanceof Error ? err.message : String(err);
      if (import.meta.env.DEV) {
        onBreakglassChanged?.(nextEnabled);
        setStatus((prev) =>
          prev
            ? {
                ...prev,
                breakglass_enabled: nextEnabled,
                admin_bound_to_instance_id: false,
                admin_instance_bound: false,
              }
            : prev
        );
        setBreakglassBanner({
          type: 'success',
          text: `[Dev Preview] Break-Glass ${nextEnabled ? 'enabled' : 'disabled'}.`,
        });
      } else {
        setBreakglassBanner({ type: 'error', text: msg });
      }
    } finally {
      setBreakglassToggling(false);
    }
  };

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
      setCognitoBanner({ type: 'error', text: `Copy manually: ${callbackUrl}` });
    }
  };

  const handleSaveCognitoConfig = async () => {
    setCognitoBanner(null);
    if (
      federation.cognitoEnabled &&
      (!federation.cognitoRegion.trim() ||
        !federation.cognitoPoolId.trim() ||
        !federation.cognitoClientId.trim())
    ) {
      setCognitoBanner({
        type: 'error',
        text: 'Region, User Pool ID, and App Client ID are required when Cognito federation is enabled.',
      });
      return;
    }

    setSavingCognito(true);
    const headers: Record<string, string> = { 'Content-Type': 'application/json' };
    if (csrfToken) headers['X-CSRF-Token'] = csrfToken;

    const payload: Record<string, unknown> = {
      enabled: federation.cognitoEnabled,
      region: federation.cognitoRegion.trim(),
      user_pool_id: federation.cognitoPoolId.trim(),
      domain: federation.cognitoDomain.trim(),
      client_id: federation.cognitoClientId.trim(),
      admin_group: federation.cognitoAdminGroup.trim() || 'brainsos-admins',
      alb_oidc_enabled: federation.albOidcEnabled,
      alb_signer_arn: federation.albSignerArn.trim(),
      alb_issuer: federation.albIssuer.trim(),
      user_sub: federation.userSub.trim(),
      owner_only: federation.ownerOnly,
      reload_sso: true,
    };
    if (federation.cognitoClientSecret.trim()) {
      payload.client_secret = federation.cognitoClientSecret.trim();
    }

    try {
      const res = await fetch('/api/v1/system/sso/cognito', {
        method: 'POST',
        credentials: 'include',
        headers,
        body: JSON.stringify(payload),
      });
      if (!res.ok) {
        let detail = res.statusText;
        try {
          const d = await res.json();
          if (d?.detail) detail = d.detail;
        } catch {}
        throw new Error(detail);
      }
      if (federation.cognitoClientSecret.trim()) {
        setFederation((prev) => ({
          ...prev,
          cognitoSecretConfigured: true,
          cognitoClientSecret: '',
        }));
      }
      setCognitoBanner({
        type: 'success',
        text:
          federation.cognitoEnabled || federation.albOidcEnabled
            ? 'Cognito / ALB Owner SSO settings saved. Synchronizing Authentik & Caddy.'
            : 'Cognito / ALB SSO settings saved (federation disabled).',
      });
      fetchStatus();
    } catch (err: unknown) {
      const msg = err instanceof Error ? err.message : String(err);
      if (import.meta.env.DEV) {
        setCognitoBanner({
          type: 'success',
          text: '[Dev Preview] Cognito / ALB Owner SSO configuration saved.',
        });
      } else {
        setCognitoBanner({ type: 'error', text: msg });
      }
    } finally {
      setSavingCognito(false);
    }
  };

  const liveHost = (status?.url || status?.local_domain || 'local.brainsos.ai')
    .replace(/^https?:\/\//i, '')
    .replace(/\/.*$/, '');
  const callbackUrl = status?.cognito_redirect_uri || `https://${liveHost}/source/oauth/callback/cognito/`;

  return (
    <>
      {/* Clean Administrative & Host OS Accounts Card */}
      <div className="rounded-xl border border-white/10 bg-[#0B0E14] overflow-hidden divide-y divide-white/5 font-mono text-xs">
        <div className="px-4 py-2.5 bg-[#101520] flex flex-wrap items-center justify-between gap-2">
          <span className="text-[10px] uppercase tracking-wider text-slate-300 font-bold">
            Administrative &amp; Host OS Accounts
          </span>
          <span className="text-[11px] text-slate-400">
            {status?.platform_name || 'brainsOS Appliance'} • {status?.os?.distro || 'Ubuntu 24.04 LTS'} ({status?.os?.arch || 'aarch64'})
          </span>
        </div>
        <div className="grid grid-cols-1 sm:grid-cols-3 px-4 py-3.5 gap-3 items-start">
          <div className="flex items-center gap-2 text-amber-300 font-semibold">
            <Shield className="w-3.5 h-3.5 shrink-0" />
            <span>Break-Glass &amp; OS Admin (<code className="text-white">admin</code>)</span>
          </div>
          <div className="sm:col-span-2 space-y-2">
            <div className="flex flex-wrap items-center justify-between gap-2">
              <span
                className={`px-2 py-0.5 rounded text-[10px] font-bold border ${
                  status?.breakglass_enabled !== false
                    ? 'bg-amber-500/15 border-amber-400/40 text-amber-200'
                    : 'bg-emerald-500/15 border-emerald-400/40 text-emerald-200'
                }`}
              >
                {status?.breakglass_enabled !== false
                  ? 'ACTIVE (Custom Break-Glass Secret)'
                  : 'LOCKED (Disabled via Security Policy)'}
              </span>
              <button
                type="button"
                disabled={breakglassToggling}
                onClick={() => handleToggleBreakglass(status?.breakglass_enabled === false)}
                className={`px-3 py-1 rounded-lg text-[11px] font-semibold border transition-all disabled:opacity-50 ${
                  status?.breakglass_enabled !== false
                    ? 'bg-rose-500/15 hover:bg-rose-500/25 border-rose-500/40 text-rose-200'
                    : 'bg-amber-500/15 hover:bg-amber-500/25 border-amber-500/40 text-amber-200'
                }`}
              >
                {breakglassToggling
                  ? 'Updating...'
                  : status?.breakglass_enabled !== false
                  ? 'Disable Break-Glass'
                  : 'Enable Break-Glass'}
              </button>
            </div>
            {status?.breakglass_enabled === false && (
              <input
                type="password"
                value={breakglassAdminSecret}
                onChange={(e) => setBreakglassAdminSecret(e.target.value)}
                placeholder="Custom break-glass admin secret (min 16 chars, upper/lower/num/symbol)"
                className="w-full px-3 py-1.5 rounded-lg bg-[#07090E] border border-amber-500/30 focus:border-[#00f2fe] focus:outline-none text-white font-mono text-xs"
              />
            )}
            <p className="text-slate-300 font-sans text-xs leading-relaxed">
              OS <code className="font-mono text-white">admin</code> password login is locked (<code className="font-mono text-white">passwd -l admin</code>; SSH/SSM only) and EC2 Instance ID is strictly a one-time pre-wizard token. Enabling Authentik break-glass requires a custom high-entropy <code className="font-mono text-white">admin_secret</code> (min 16 chars); disabling requires a named Superuser or <code className="font-mono text-[#00f2fe]">BRAINSOS_USER_SUB</code> SSO.
            </p>
            {breakglassBanner && (
              <div
                className={`p-2.5 rounded-lg border text-[11px] font-mono ${
                  breakglassBanner.type === 'success'
                    ? 'bg-emerald-500/15 border-emerald-500/40 text-emerald-200'
                    : 'bg-red-500/15 border-red-500/40 text-red-200'
                }`}
              >
                {breakglassBanner.text}
              </div>
            )}
          </div>
        </div>
        <div className="grid grid-cols-1 sm:grid-cols-3 px-4 py-3.5 gap-2 items-start">
          <div className="flex items-center gap-2 text-[#00f2fe] font-semibold">
            <UserCheck className="w-3.5 h-3.5 shrink-0" />
            <span>Named Superuser (<code className="text-white">{status?.superuser_username || 'Not Provisioned'}</code>)</span>
          </div>
          <div className="sm:col-span-2 text-slate-300 font-sans text-xs leading-relaxed">
            Provisioned via First-Boot Wizard. Full <code className="font-mono text-[#00f2fe]">proxy_admin</code> in LiteLLM, Authentik Admin, Gitea Admin, and Linux <code className="font-mono text-emerald-300">sudo</code> access.
          </div>
        </div>
      </div>

      {/* Federate with AWS Cognito User Pool & Zero-Double-Login ALB OIDC (#385 / #386) */}
      <div className="rounded-xl border border-white/10 bg-[#0B0E14] overflow-hidden font-mono text-xs">
        <div className="px-4 py-3 bg-[#101520] border-b border-white/10 flex flex-wrap items-center justify-between gap-2">
          <div className="flex items-center gap-2">
            <KeyRound className="w-4 h-4 text-[#00f2fe] shrink-0" />
            <span className="text-[11px] uppercase tracking-wider text-white font-bold">
              Federate with AWS Cognito User Pool &amp; ALB SSO
            </span>
          </div>
          <span
            className={`px-2 py-0.5 rounded text-[10px] font-bold border ${
              federation.cognitoEnabled || federation.albOidcEnabled
                ? 'bg-emerald-500/15 border-emerald-400/40 text-emerald-200'
                : 'bg-white/5 border-white/15 text-slate-400'
            }`}
          >
            {federation.albOidcEnabled
              ? 'ALB JWT Pass-Through + Owner SSO'
              : federation.cognitoEnabled
              ? 'Cognito Direct OIDC Active'
              : 'Disabled (Local Auth Only)'}
          </span>
        </div>

        <div className="p-4 space-y-4">
          {cognitoBanner && (
            <div
              className={`p-3 rounded-lg border text-xs ${
                cognitoBanner.type === 'success'
                  ? 'bg-emerald-500/15 border-emerald-500/40 text-emerald-200'
                  : 'bg-red-500/15 border-red-500/40 text-red-200'
              }`}
            >
              {cognitoBanner.text}
            </div>
          )}

          <div className="flex flex-wrap items-center justify-between gap-3 p-3 rounded-lg bg-[#07090E] border border-white/10">
            <div className="min-w-0">
              <span className="text-[10px] uppercase text-slate-500 block">
                Allowed Cognito Callback URL (Redirect URI)
              </span>
              <code className="text-xs text-[#00f2fe] break-all">{callbackUrl}</code>
            </div>
            <button
              type="button"
              onClick={() => handleCopyCognitoCallback(callbackUrl)}
              className="px-3 py-1.5 rounded-lg bg-white/5 hover:bg-white/10 border border-white/10 text-xs text-slate-200 flex items-center gap-1.5 shrink-0"
            >
              {copiedCallbackUrl ? <Check className="w-3.5 h-3.5 text-emerald-400" /> : <Copy className="w-3.5 h-3.5 text-[#00f2fe]" />}
              <span>{copiedCallbackUrl ? 'Copied' : 'Copy Callback URI'}</span>
            </button>
          </div>

          <div className="grid grid-cols-1 sm:grid-cols-3 gap-3">
            <label className="flex items-center gap-2.5 p-2.5 rounded-lg bg-[#07090E] border border-white/10 cursor-pointer text-slate-200">
              <input
                type="checkbox"
                checked={federation.cognitoEnabled}
                onChange={(e) => setFederation((p) => ({ ...p, cognitoEnabled: e.target.checked }))}
                className="rounded border-white/20 bg-[#0B0E14] text-[#00f2fe] focus:ring-0"
              />
              <span>Enable Cognito OIDC (<code className="text-[#00f2fe]">AUTH_COGNITO</code>)</span>
            </label>
            <label className="flex items-center gap-2.5 p-2.5 rounded-lg bg-[#07090E] border border-white/10 cursor-pointer text-slate-200">
              <input
                type="checkbox"
                checked={federation.albOidcEnabled}
                onChange={(e) => setFederation((p) => ({ ...p, albOidcEnabled: e.target.checked }))}
                className="rounded border-white/20 bg-[#0B0E14] text-[#00f2fe] focus:ring-0"
              />
              <span>ALB JWT Pass-Through (<code className="text-[#00f2fe]">X-Amzn-Oidc-Data</code>)</span>
            </label>
            <label className="flex items-center gap-2.5 p-2.5 rounded-lg bg-[#07090E] border border-white/10 cursor-pointer text-slate-200">
              <input
                type="checkbox"
                checked={federation.ownerOnly}
                onChange={(e) => setFederation((p) => ({ ...p, ownerOnly: e.target.checked }))}
                className="rounded border-white/20 bg-[#0B0E14] text-[#00f2fe] focus:ring-0"
              />
              <span>Single-Owner Lock (<code className="text-[#00f2fe]">OWNER_ONLY</code>)</span>
            </label>
          </div>

          <div className="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-3 gap-3">
            <div className="space-y-1">
              <label className="block text-[11px] text-slate-400">AWS Region</label>
              <input
                type="text"
                value={federation.cognitoRegion}
                onChange={(e) => setFederation((p) => ({ ...p, cognitoRegion: e.target.value }))}
                placeholder="us-east-1"
                className="w-full px-3 py-1.5 rounded-lg bg-[#07090E] border border-white/15 focus:border-[#00f2fe] focus:outline-none text-white text-xs"
              />
            </div>
            <div className="space-y-1">
              <label className="block text-[11px] text-slate-400">Cognito User Pool ID</label>
              <input
                type="text"
                value={federation.cognitoPoolId}
                onChange={(e) => setFederation((p) => ({ ...p, cognitoPoolId: e.target.value }))}
                placeholder="us-east-1_AbCdEfG"
                className="w-full px-3 py-1.5 rounded-lg bg-[#07090E] border border-white/15 focus:border-[#00f2fe] focus:outline-none text-white text-xs"
              />
            </div>
            <div className="space-y-1">
              <label className="block text-[11px] text-slate-400">Hosted UI Domain (optional)</label>
              <input
                type="text"
                value={federation.cognitoDomain}
                onChange={(e) => setFederation((p) => ({ ...p, cognitoDomain: e.target.value }))}
                placeholder="auth.myorg.com"
                className="w-full px-3 py-1.5 rounded-lg bg-[#07090E] border border-white/15 focus:border-[#00f2fe] focus:outline-none text-white text-xs"
              />
            </div>
            <div className="space-y-1">
              <label className="block text-[11px] text-slate-400">App Client ID</label>
              <input
                type="text"
                value={federation.cognitoClientId}
                onChange={(e) => setFederation((p) => ({ ...p, cognitoClientId: e.target.value }))}
                placeholder="app-client-id"
                className="w-full px-3 py-1.5 rounded-lg bg-[#07090E] border border-white/15 focus:border-[#00f2fe] focus:outline-none text-white text-xs"
              />
            </div>
            <div className="space-y-1">
              <label className="block text-[11px] text-slate-400">
                App Client Secret {federation.cognitoSecretConfigured ? <span className="text-emerald-400">(Configured)</span> : ''}
              </label>
              <div className="relative">
                <input
                  type={showCognitoSecret ? 'text' : 'password'}
                  value={federation.cognitoClientSecret}
                  onChange={(e) => setFederation((p) => ({ ...p, cognitoClientSecret: e.target.value }))}
                  placeholder={federation.cognitoSecretConfigured ? '•••••••• (leave blank to keep)' : 'Enter secret (if confidential client)'}
                  className="w-full pl-3 pr-8 py-1.5 rounded-lg bg-[#07090E] border border-white/15 focus:border-[#00f2fe] focus:outline-none text-white text-xs"
                />
                <button
                  type="button"
                  onClick={() => setShowCognitoSecret((prev) => !prev)}
                  aria-label={showCognitoSecret ? 'Hide Cognito secret' : 'Show Cognito secret'}
                  className="absolute right-2 top-1/2 -translate-y-1/2 text-slate-400 hover:text-white"
                >
                  {showCognitoSecret ? <EyeOff className="w-3.5 h-3.5" /> : <Eye className="w-3.5 h-3.5" />}
                </button>
              </div>
            </div>
            <div className="space-y-1">
              <label className="block text-[11px] text-slate-400">Cognito Admin Group</label>
              <input
                type="text"
                value={federation.cognitoAdminGroup}
                onChange={(e) => setFederation((p) => ({ ...p, cognitoAdminGroup: e.target.value }))}
                placeholder="brainsos-admins"
                className="w-full px-3 py-1.5 rounded-lg bg-[#07090E] border border-white/15 focus:border-[#00f2fe] focus:outline-none text-white text-xs"
              />
            </div>
            <div className="space-y-1 sm:col-span-2">
              <label className="block text-[11px] text-slate-400">
                Bound EBS Owner Cognito <code className="text-[#00f2fe]">sub</code> (receives local admin on this VM)
              </label>
              <input
                type="text"
                value={federation.userSub}
                onChange={(e) => setFederation((p) => ({ ...p, userSub: e.target.value }))}
                placeholder="e.g. 94f8a4b8-20c1-709b-..."
                className="w-full px-3 py-1.5 rounded-lg bg-[#07090E] border border-white/15 focus:border-[#00f2fe] focus:outline-none text-white text-xs"
              />
            </div>
            <div className="space-y-1 sm:col-span-2 lg:col-span-1">
              <label className="block text-[11px] text-slate-400">ALB Signer ARN Allowlist</label>
              <input
                type="text"
                value={federation.albSignerArn}
                onChange={(e) => setFederation((p) => ({ ...p, albSignerArn: e.target.value }))}
                placeholder="arn:aws:elasticloadbalancing:..."
                className="w-full px-3 py-1.5 rounded-lg bg-[#07090E] border border-white/15 focus:border-[#00f2fe] focus:outline-none text-white text-xs"
              />
            </div>
            <div className="space-y-1 sm:col-span-2 lg:col-span-3">
              <label className="block text-[11px] text-slate-400">ALB OIDC Issuer URL</label>
              <input
                type="text"
                value={federation.albIssuer}
                onChange={(e) => setFederation((p) => ({ ...p, albIssuer: e.target.value }))}
                placeholder="https://cognito-idp.us-east-1.amazonaws.com/us-east-1_..."
                className="w-full px-3 py-1.5 rounded-lg bg-[#07090E] border border-white/15 focus:border-[#00f2fe] focus:outline-none text-white text-xs"
              />
            </div>
          </div>

          <div className="flex flex-wrap items-center justify-between gap-3 pt-2 border-t border-white/10">
            <span className="text-[11px] font-sans text-slate-400">
              When ALB pass-through is enabled, requests carrying a valid <code className="font-mono text-[#00f2fe]">X-Amzn-Oidc-Data</code> ES256 token sign in seamlessly once; matching <code className="font-mono text-white">sub</code> receives <code className="font-mono text-emerald-300">authentik Admins</code> &amp; <code className="font-mono text-emerald-300">proxy_admin</code>.
            </span>
            <button
              type="button"
              onClick={handleSaveCognitoConfig}
              disabled={savingCognito}
              className="px-4 py-2 rounded-lg bg-[#00f2fe]/15 hover:bg-[#00f2fe]/25 border border-[#00f2fe]/40 text-[#00f2fe] font-semibold shrink-0 disabled:opacity-50"
            >
              {savingCognito ? 'Saving & Syncing...' : 'Save Cognito & ALB SSO'}
            </button>
          </div>
        </div>
      </div>
    </>
  );
};
