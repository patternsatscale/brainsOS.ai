import React, { useEffect, useState } from 'react';
import { Download, ExternalLink, Eye, EyeOff } from 'lucide-react';
import { maskInstanceId } from './normalize';
import { BannerMessage, SystemStatus } from './types';

interface IdentityDomainCardProps {
  status: SystemStatus | null;
  csrfToken: string | null;
  fetchStatus: () => Promise<void>;
  runStreamedJob: (
    endpoint: string,
    bodyPayload: Record<string, unknown>,
    initialBanner: string,
    onSuccess?: () => void
  ) => Promise<void>;
}

/**
 * Pane 1 (top half): Unit Identity (`unit_name`, EC2 `instance_id` reveal) and
 * Appliance Hostname / FQDN & Inline TLS Routing Editor.
 */
export const IdentityDomainCard: React.FC<IdentityDomainCardProps> = ({
  status,
  csrfToken,
  fetchStatus,
  runStreamedJob,
}) => {
  const [identityUnitName, setIdentityUnitName] = useState<string>(
    status?.unit_name || 'Enterprise Agent Box'
  );
  const [savingIdentityUnitName, setSavingIdentityUnitName] = useState<boolean>(false);
  const [identitySaveBanner, setIdentitySaveBanner] = useState<BannerMessage | null>(null);
  const [isEditingRouting, setIsEditingRouting] = useState<boolean>(false);
  const [editLocalDomain, setEditLocalDomain] = useState<string>(
    status?.local_domain || 'local.brainsos.ai'
  );
  const [editTlsMode, setEditTlsMode] = useState<'internal' | 'acme' | 'route53'>(
    (status?.tls_mode as 'internal' | 'acme' | 'route53') || 'internal'
  );
  const [editAcmeEmail, setEditAcmeEmail] = useState<string>(status?.acme_email || '');
  const [showInstanceId, setShowInstanceId] = useState<boolean>(false);
  const [revealedInstanceId, setRevealedInstanceId] = useState<string>('');
  const [revealInstanceLoading, setRevealInstanceLoading] = useState<boolean>(false);

  useEffect(() => {
    if (status?.unit_name) {
      setIdentityUnitName(status.unit_name);
    }
  }, [status?.unit_name]);

  const handleSaveIdentityUnitName = async () => {
    const cleanUnitName = identityUnitName.trim() || 'Enterprise Agent Box';
    if (cleanUnitName.includes("'") || cleanUnitName.includes('"')) {
      setIdentitySaveBanner({
        type: 'error',
        text: 'Unit Name cannot contain single or double quotes (e.g. use "Alex Agent Box").',
      });
      return;
    }
    setSavingIdentityUnitName(true);
    setIdentitySaveBanner(null);
    const headers: Record<string, string> = { 'Content-Type': 'application/json' };
    if (csrfToken) headers['X-CSRF-Token'] = csrfToken;

    try {
      const res = await fetch('/api/v1/system/identity', {
        method: 'POST',
        credentials: 'include',
        headers,
        body: JSON.stringify({ unit_name: cleanUnitName }),
      });
      if (res.ok) {
        setIdentitySaveBanner({
          type: 'success',
          text: `Unit Identity updated to "${cleanUnitName}".`,
        });
        fetchStatus();
      } else {
        let detail = res.statusText;
        try {
          const d = await res.json();
          if (d?.detail) detail = d.detail;
        } catch {}
        throw new Error(detail);
      }
    } catch (err: unknown) {
      const msg = err instanceof Error ? err.message : String(err);
      if (import.meta.env.DEV) {
        setIdentitySaveBanner({
          type: 'success',
          text: `[Dev Preview] Unit Identity updated to "${cleanUnitName}".`,
        });
      } else {
        setIdentitySaveBanner({
          type: 'error',
          text: `Failed saving Unit Name: ${msg}`,
        });
      }
    } finally {
      setSavingIdentityUnitName(false);
    }
  };

  const handleToggleRevealInstanceId = async () => {
    if (showInstanceId) {
      setShowInstanceId(false);
      return;
    }
    if (revealedInstanceId) {
      setShowInstanceId(true);
      return;
    }
    setRevealInstanceLoading(true);
    try {
      const res = await fetch('/api/v1/system/identity/instance-id', { credentials: 'include' });
      if (res.ok) {
        const d = await res.json();
        if (d?.instance_id) {
          setRevealedInstanceId(String(d.instance_id));
          setShowInstanceId(true);
          return;
        }
      }
      const fallback = status?.identity?.instance_id || status?.instance_id || '';
      if (fallback && !fallback.includes('•')) {
        setRevealedInstanceId(fallback);
        setShowInstanceId(true);
      } else {
        setIdentitySaveBanner({
          type: 'error',
          text: 'Could not reveal EC2 Instance ID: requires authenticated Administrator session.',
        });
      }
    } catch {
      if (import.meta.env.DEV) {
        setRevealedInstanceId('i-0d32ae443d40e32d4');
        setShowInstanceId(true);
      }
    } finally {
      setRevealInstanceLoading(false);
    }
  };

  const handleStartEditRouting = () => {
    const currentDomain = status?.local_domain || status?.url || 'dgx.local.brainsos.ai';
    setEditLocalDomain(currentDomain);
    const rawTls = (status?.tls_mode || 'internal').toLowerCase();
    setEditTlsMode(
      rawTls === 'acme' || rawTls === 'public_acme'
        ? 'acme'
        : rawTls === 'route53'
          ? 'route53'
          : 'internal'
    );
    setEditAcmeEmail(status?.acme_email || status?.admin_email || '');
    setIsEditingRouting(true);
  };

  const handleSaveRoutingInline = async () => {
    const cleanDomain = editLocalDomain
      .trim()
      .replace(/^https?:\/\//i, '')
      .replace(/\/.*$/, '')
      .replace(/^mail\./i, '');
    if (!cleanDomain) {
      setIdentitySaveBanner({
        type: 'error',
        text: 'Appliance Hostname (FQDN) cannot be empty.',
      });
      return;
    }
    setIsEditingRouting(false);
    await runStreamedJob(
      '/api/v1/system/identity',
      {
        url: cleanDomain,
        local_domain: cleanDomain,
        tls_mode: editTlsMode,
        acme_email: editAcmeEmail.trim() || undefined,
        force: true,
      },
      `🌐 Applying Appliance Hostname (${cleanDomain}) & TLS Mode (${editTlsMode.toUpperCase()})...`,
      () => {
        setIdentitySaveBanner({
          type: 'success',
          text: `Appliance Hostname & Routing updated to ${cleanDomain} (${editTlsMode.toUpperCase()}).`,
        });
        fetchStatus();
      }
    );
  };

  return (
    <>
      <div className="flex flex-col sm:flex-row sm:items-center justify-between gap-3 border-b border-white/10 pb-3">
        <div>
          <h2 className="font-headline font-bold text-base text-white">
            Operating System &amp; Appliance Identity Specification
          </h2>
          <p className="font-mono text-xs text-slate-400">
            Unit Identity (<code className="text-[#00f2fe]">unit_name</code> &amp; <code className="text-slate-300">instance_id</code>), Appliance Hostname (FQDN <code className="text-[#00f2fe]">local_domain</code>), and SSO Superuser bindings
          </p>
        </div>
        <div className="flex items-center gap-2">
          <a
            href="/system/ca.crt"
            download="brainsos-caddy-root-ca.crt"
            className="px-3 py-1.5 rounded-lg bg-white/5 hover:bg-white/10 border border-white/10 text-slate-300 hover:text-white text-xs font-mono flex items-center gap-1.5"
          >
            <Download className="w-3.5 h-3.5 text-[#00f2fe]" />
            <span>Download Root CA</span>
          </a>
        </div>
      </div>

      {identitySaveBanner && (
        <div
          className={`p-3 rounded-lg border font-mono text-xs ${
            identitySaveBanner.type === 'success'
              ? 'bg-emerald-500/15 border-emerald-500/40 text-emerald-200'
              : 'bg-red-500/15 border-red-500/40 text-red-200'
          }`}
        >
          {identitySaveBanner.text}
        </div>
      )}

      {/* Two Distinct Identity Cards: 1. Unit Identity & Source Paths vs. 2. Appliance Hostname (FQDN) & Network Routing */}
      <div className="grid grid-cols-1 lg:grid-cols-2 gap-4 font-mono text-xs">
        {/* Card 1: Unit Identity & Source Paths */}
        <div className="p-4 rounded-xl border border-white/10 bg-[#0B0E14] space-y-3">
          <div className="flex items-center justify-between border-b border-white/10 pb-2.5 gap-2 flex-wrap">
            <span className="text-[11px] uppercase tracking-wider text-[#00f2fe] font-bold">
              1. Unit Identity &amp; Source Paths
            </span>
            <div className="flex items-center gap-1.5 px-2 py-0.5 rounded bg-emerald-500/10 border border-emerald-500/30 text-[10px] text-emerald-300 font-semibold">
              <span>
                Hardware Unit ID:{' '}
                {showInstanceId && revealedInstanceId
                  ? revealedInstanceId
                  : maskInstanceId(status?.identity?.instance_id || status?.instance_id) || 'local-gx10'}
              </span>
              <button
                type="button"
                onClick={handleToggleRevealInstanceId}
                disabled={revealInstanceLoading}
                aria-label={showInstanceId ? 'Hide EC2 Instance ID' : 'Reveal EC2 Instance ID'}
                title={showInstanceId ? 'Mask Instance ID' : 'Reveal Instance ID (Admin Only)'}
                className="text-emerald-200 hover:text-white disabled:opacity-50"
              >
                {showInstanceId ? <EyeOff className="w-3 h-3" /> : <Eye className="w-3 h-3" />}
              </button>
            </div>
          </div>
          <div className="space-y-1.5">
            <label className="block text-slate-300 font-semibold">
              Unit Name (<code className="text-[#00f2fe]">unit_name</code>)
            </label>
            <p className="text-[11px] text-slate-400 font-sans">
              Logical display identity of this Agent-in-a-Box appliance (e.g. &quot;Enterprise Agent Box&quot;).
            </p>
            <div className="flex gap-2">
              <input
                type="text"
                value={identityUnitName}
                onChange={(e) => setIdentityUnitName(e.target.value)}
                placeholder="Enterprise Agent Box"
                className="flex-1 px-3 py-1.5 rounded-lg bg-[#07090E] border border-white/15 focus:border-[#00f2fe] focus:outline-none text-white text-xs"
              />
              <button
                type="button"
                onClick={handleSaveIdentityUnitName}
                disabled={savingIdentityUnitName}
                className="px-3 py-1.5 rounded-lg bg-[#00f2fe]/15 hover:bg-[#00f2fe]/25 border border-[#00f2fe]/40 text-[#00f2fe] font-semibold shrink-0 disabled:opacity-50"
              >
                {savingIdentityUnitName ? 'Saving...' : 'Save'}
              </button>
            </div>
          </div>
          <div className="pt-2 border-t border-white/5 space-y-1.5 text-[11px]">
            <div className="flex items-center justify-between py-0.5 gap-2">
              <span className="text-slate-400">Hardware Unit ID (<code className="text-slate-300">instance_id</code>):</span>
              <div className="flex items-center gap-1.5 px-2 py-0.5 rounded bg-emerald-500/10 border border-emerald-500/30 text-emerald-300 font-semibold">
                <span>
                  {showInstanceId && revealedInstanceId
                    ? revealedInstanceId
                    : maskInstanceId(status?.identity?.instance_id || status?.instance_id) || 'local-gx10'}{' '}
                  (Read-Only)
                </span>
                <button
                  type="button"
                  onClick={handleToggleRevealInstanceId}
                  disabled={revealInstanceLoading}
                  aria-label={showInstanceId ? 'Mask instance_id' : 'Unmask instance_id'}
                  className="text-emerald-200 hover:text-white disabled:opacity-50"
                >
                  {showInstanceId ? <EyeOff className="w-3 h-3" /> : <Eye className="w-3 h-3" />}
                </button>
              </div>
            </div>
            <div className="flex items-center justify-between py-0.5 border-t border-white/5">
              <span className="text-slate-400">brainsOS Source Root:</span>
              <code className="text-slate-200 font-semibold">{status?.repo_root || '/opt/brainsos'}</code>
            </div>
            <div className="flex items-center justify-between py-0.5 border-t border-white/5">
              <span className="text-slate-400">Fleet Data Directory:</span>
              <code className="text-slate-200 font-semibold">{status?.data_dir || '/data'}</code>
            </div>
          </div>
        </div>

        {/* Card 2: Appliance Hostname (FQDN) & Network Routing */}
        <div className="p-4 rounded-xl border border-white/10 bg-[#0B0E14] space-y-3">
          <div className="flex items-center justify-between border-b border-white/10 pb-2.5">
            <span className="text-[11px] uppercase tracking-wider text-emerald-400 font-bold">
              2. Appliance Hostname (FQDN) &amp; Network Routing
            </span>
            <button
              type="button"
              onClick={() => (isEditingRouting ? setIsEditingRouting(false) : handleStartEditRouting())}
              className="px-2.5 py-1 rounded bg-white/5 hover:bg-white/10 border border-white/10 text-[10px] text-[#00f2fe] font-semibold"
            >
              {isEditingRouting ? 'Cancel' : 'Edit Hostname & TLS'}
            </button>
          </div>
          {isEditingRouting ? (
            <div className="space-y-3 pt-1">
              <div className="space-y-1">
                <label className="block text-slate-300 font-semibold">
                  Appliance Hostname (FQDN)
                </label>
                <input
                  type="text"
                  value={editLocalDomain}
                  onChange={(e) => setEditLocalDomain(e.target.value)}
                  placeholder="dgx.local.brainsos.ai"
                  className="w-full px-3 py-1.5 rounded-lg bg-[#07090E] border border-white/15 focus:border-[#00f2fe] focus:outline-none text-white text-xs"
                />
                <p className="text-[11px] text-slate-400 font-sans">
                  Sets primary HTTPS hostname and derives mail domain <code className="text-amber-300">mail.{editLocalDomain.trim().replace(/^mail\./i, '') || 'dgx.local.brainsos.ai'}</code>.
                </p>
              </div>
              <div className="space-y-1">
                <label className="block text-slate-300 font-semibold">
                  TLS Certificate Mode
                </label>
                <select
                  value={editTlsMode}
                  onChange={(e) => setEditTlsMode(e.target.value as 'internal' | 'acme' | 'route53')}
                  className="w-full px-3 py-1.5 rounded-lg bg-[#07090E] border border-white/15 focus:border-[#00f2fe] focus:outline-none text-white text-xs"
                >
                  <option value="internal">Internal Appliance Root CA (LAN / Private)</option>
                  <option value="acme">Let&apos;s Encrypt Public ACME (HTTP-01)</option>
                  <option value="route53">AWS Route 53 Public ACME (DNS-01)</option>
                </select>
              </div>
              {editTlsMode !== 'internal' && (
                <div className="space-y-1">
                  <label className="block text-slate-300 font-semibold">
                    ACME Contact Email
                  </label>
                  <input
                    type="email"
                    value={editAcmeEmail}
                    onChange={(e) => setEditAcmeEmail(e.target.value)}
                    placeholder="admin@brainsos.ai"
                    className="w-full px-3 py-1.5 rounded-lg bg-[#07090E] border border-white/15 focus:border-[#00f2fe] focus:outline-none text-white text-xs"
                  />
                </div>
              )}
              <div className="flex items-center justify-end gap-2 pt-1">
                <button
                  type="button"
                  onClick={() => setIsEditingRouting(false)}
                  className="px-3 py-1.5 rounded-lg bg-white/5 hover:bg-white/10 border border-white/10 text-slate-300 text-xs"
                >
                  Cancel
                </button>
                <button
                  type="button"
                  onClick={handleSaveRoutingInline}
                  className="px-3.5 py-1.5 rounded-lg bg-[#00f2fe]/15 hover:bg-[#00f2fe]/25 border border-[#00f2fe]/40 text-[#00f2fe] font-semibold text-xs"
                >
                  Apply Hostname &amp; Reload Ingress
                </button>
              </div>
            </div>
          ) : (
            <div className="space-y-2">
              <div className="py-1 space-y-0.5">
                <div className="flex items-center justify-between">
                  <span className="text-slate-300 font-semibold">Appliance Hostname (FQDN):</span>
                  <span className="text-[#00f2fe] font-bold">
                    {status?.local_domain || 'dgx.local.brainsos.ai'}
                  </span>
                </div>
                <p className="text-[11px] text-slate-400 font-sans">
                  Primary domain for HTTPS ingress, SSO, and user logins
                </p>
              </div>
              <div className="flex items-center justify-between py-1.5 border-t border-white/5">
                <span className="text-slate-400">Web Portal Ingress:</span>
                <a
                  href={`https://${status?.url || status?.local_domain || 'dgx.local.brainsos.ai'}/`}
                  target="_blank"
                  rel="noreferrer"
                  className="text-white hover:text-[#00f2fe] font-semibold inline-flex items-center gap-1"
                >
                  <span>https://{status?.url || status?.local_domain || 'dgx.local.brainsos.ai'}/</span>
                  <ExternalLink className="w-3 h-3 text-[#00f2fe]" />
                </a>
              </div>
              <div className="flex items-center justify-between py-1.5 border-t border-white/5 text-[11px]">
                <span className="text-slate-400">Internal Mail Domain &amp; MX Host:</span>
                <span className="text-slate-200 font-semibold">
                  @{status?.local_domain || 'dgx.local.brainsos.ai'}{' '}
                  <span className="text-slate-400 font-normal">
                    (MX: <code className="text-amber-300">mail.{status?.local_domain || 'dgx.local.brainsos.ai'}</code>)
                  </span>
                </span>
              </div>
              <div className="flex items-center justify-between py-1.5 border-t border-white/5 text-[11px]">
                <span className="text-slate-400">TLS Certificate Mode:</span>
                <span className="text-emerald-300 font-semibold uppercase">
                  {status?.tls_mode || 'internal'}
                </span>
              </div>
            </div>
          )}
        </div>
      </div>
    </>
  );
};
