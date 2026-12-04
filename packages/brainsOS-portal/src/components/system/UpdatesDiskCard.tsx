import React, { useEffect, useRef, useState } from 'react';
import {
  Activity,
  AlertTriangle,
  ArrowUpCircle,
  ExternalLink,
  FileText,
  GitBranch,
  Play,
  Power,
  Shield,
  Trash2,
  X,
} from 'lucide-react';
import { SystemStatus, UpdateTarget } from './types';

interface UpdatesPaneProps {
  status: SystemStatus | null;
  selectedBranch: string;
  setSelectedBranch: React.Dispatch<React.SetStateAction<string>>;
  onConfirmUpdateTarget: (target: UpdateTarget) => void;
  onOsSecurityUpgrade: (checkOnly: boolean) => void;
  onOpenRebootModal: () => void;
}

/**
 * Pane 4: Host Ubuntu LTS security patches, Git source branch switching, and container version matrix.
 */
export const UpdatesPane: React.FC<UpdatesPaneProps> = ({
  status,
  selectedBranch,
  setSelectedBranch,
  onConfirmUpdateTarget,
  onOsSecurityUpgrade,
  onOpenRebootModal,
}) => {
  const [pinVersions, setPinVersions] = useState<Record<string, string>>({});

  return (
    <div className="space-y-5 max-w-5xl">
      {/* Section A: Host OS & Kernel Security Patching */}
      <div className="p-5 rounded-xl border border-white/10 bg-[#0B0E14] space-y-4">
        <div className="flex flex-col sm:flex-row sm:items-center justify-between gap-3 border-b border-white/10 pb-3">
          <div>
            <div className="flex items-center gap-2.5">
              <Shield className="w-4 h-4 text-emerald-400" />
              <h2 className="font-headline font-bold text-base text-white">
                Host OS &amp; Kernel Security Patching (Ubuntu LTS)
              </h2>
              <span className="px-2 py-0.5 rounded bg-emerald-500/15 border border-emerald-500/30 text-emerald-300 font-mono text-[10px]">
                unattended-upgrades: {status?.os?.unattended_upgrades_active !== false ? 'ACTIVE' : 'INACTIVE'}
              </span>
            </div>
            <p className="font-mono text-xs text-slate-400 mt-0.5">
              Daily APT security updates with <code className="text-slate-300">Automatic-Reboot &quot;false&quot;</code> so active agent sessions are never interrupted unexpectedly
            </p>
          </div>

          <div className="flex items-center gap-2 shrink-0">
            <button
              onClick={() => onOsSecurityUpgrade(true)}
              className="px-3 py-1.5 rounded-lg bg-white/5 hover:bg-white/10 border border-white/10 text-xs font-mono text-slate-300 hover:text-white"
            >
              Audit APT Security
            </button>
            <button
              onClick={() => onOsSecurityUpgrade(false)}
              className="px-3.5 py-1.5 rounded-lg bg-emerald-500/20 hover:bg-emerald-500/30 border border-emerald-500/40 text-emerald-300 hover:text-white text-xs font-mono font-semibold flex items-center gap-1.5"
            >
              <ArrowUpCircle className="w-3.5 h-3.5" />
              <span>Apply OS Security Patches</span>
            </button>
          </div>
        </div>

        {status?.os?.reboot_required && (
          <div className="p-3.5 rounded-xl bg-red-500/15 border border-red-500/40 flex flex-col sm:flex-row sm:items-center justify-between gap-3 font-mono text-xs">
            <div className="flex items-center gap-2.5 text-red-200">
              <AlertTriangle className="w-4 h-4 text-red-400 shrink-0" />
              <span>
                <strong>Kernel / Core Library Reboot Required:</strong> <code className="text-white">/var/run/reboot-required</code> is present on the host. Schedule a graceful reboot when convenient.
              </span>
            </div>
            <button
              onClick={onOpenRebootModal}
              className="px-3 py-1.5 rounded-lg bg-red-500/25 hover:bg-red-500/35 border border-red-500/50 text-red-200 font-semibold shrink-0"
            >
              Reboot Appliance...
            </button>
          </div>
        )}

        <div className="grid grid-cols-1 sm:grid-cols-3 gap-3 font-mono text-xs">
          <div className="p-3 rounded-lg bg-white/[0.02] border border-white/5">
            <span className="text-slate-500 block text-[10px] uppercase">Distribution &amp; Kernel</span>
            <span className="text-white font-semibold block mt-0.5">{status?.os?.distro || 'Ubuntu 24.04 LTS'}</span>
            <span className="text-slate-400 text-[11px]">Kernel {status?.os?.kernel || '6.8.0-1018-aws'}</span>
          </div>
          <div className="p-3 rounded-lg bg-white/[0.02] border border-white/5">
            <span className="text-slate-500 block text-[10px] uppercase">Pending Security Packages</span>
            <span className="text-white font-semibold block mt-0.5">
              {status?.os?.pending_security_updates ?? 0} package(s)
            </span>
            <span className="text-emerald-400 text-[11px]">Docker &amp; containerd pinned safe</span>
          </div>
          <div className="p-3 rounded-lg bg-white/[0.02] border border-white/5">
            <span className="text-slate-500 block text-[10px] uppercase">Reboot Status</span>
            <span className={`font-semibold block mt-0.5 ${status?.os?.reboot_required ? 'text-red-400' : 'text-emerald-400'}`}>
              {status?.os?.reboot_required ? 'Reboot Required' : 'No Reboot Needed'}
            </span>
            <span className="text-slate-400 text-[11px]">Manual operator control</span>
          </div>
        </div>
      </div>

      {/* Section B: Platform Core (Git) & Container Plane Versions */}
      <div className="rounded-xl border border-white/10 bg-[#0B0E14] overflow-hidden">
        <div className="px-4 py-3 bg-[#101520] border-b border-white/10 flex flex-wrap items-center justify-between gap-3">
          <div>
            <h3 className="font-headline font-bold text-sm text-white">
              Platform Repository &amp; Container Release Matrix
            </h3>
            <p className="font-mono text-[11px] text-slate-400">
              Pre-flight snapshot via <code className="text-slate-300">scripts/control/backup.sh</code> before every update
            </p>
          </div>
          <button
            onClick={() =>
              onConfirmUpdateTarget({
                id: 'full',
                name: 'brainsOS Platform (Full Stack & Containers)',
                full: true,
                branch: selectedBranch || status?.git?.branch || 'main',
              })
            }
            className="px-3.5 py-1.5 rounded-lg bg-[#00f2fe]/20 hover:bg-[#00f2fe]/30 border border-[#00f2fe]/40 text-[#00f2fe] font-mono text-xs font-semibold flex items-center gap-1.5"
          >
            <ArrowUpCircle className="w-3.5 h-3.5" />
            <span>Update All Planes</span>
          </button>
        </div>

        {/* Git Branch Row */}
        {status?.git && (
          <div className="p-4 border-b border-white/10 bg-white/[0.01] flex flex-col sm:flex-row sm:items-center justify-between gap-3 font-mono text-xs">
            <div className="flex items-center gap-3 flex-wrap">
              <GitBranch className="w-4 h-4 text-purple-400" />
              <span className="text-white font-semibold">brainsOS.ai Core Repository:</span>
              <select
                value={selectedBranch || status.git.branch || 'main'}
                onChange={(e) => setSelectedBranch(e.target.value)}
                className="px-2.5 py-1 rounded bg-[#07090E] border border-purple-500/40 text-white text-xs"
              >
                {(status.git.available_branches && status.git.available_branches.length > 0
                  ? status.git.available_branches
                  : [status.git.branch || 'main']
                ).map((br) => (
                  <option key={br} value={br}>
                    {br}{br === status.git.branch ? ' (active)' : ''}
                  </option>
                ))}
              </select>
              <span className="text-slate-400">
                HEAD <code className="text-[#00f2fe]">{(status.git.current_commit || 'HEAD').substring(0, 7)}</code>
              </span>
            </div>
            <button
              onClick={() => {
                const targetBranch = selectedBranch || status.git.branch || 'main';
                onConfirmUpdateTarget({
                  id: 'git-source',
                  name: `Sync Platform Core (origin/${targetBranch})`,
                  sourceOnly: true,
                  full: true,
                  branch: targetBranch,
                });
              }}
              className="px-3 py-1.5 rounded-lg bg-purple-500/20 hover:bg-purple-500/30 border border-purple-500/40 text-purple-200 text-xs font-mono font-semibold self-start sm:self-auto"
            >
              {selectedBranch && selectedBranch !== status.git.branch
                ? `Switch to ${selectedBranch}`
                : 'Pull Latest Source'}
            </button>
          </div>
        )}

        {/* Services Table */}
        <table className="w-full font-mono text-xs border-collapse">
          <thead>
            <tr className="bg-[#0D121C] text-slate-400 text-[10px] uppercase tracking-wider text-left border-b border-white/10">
              <th className="py-2.5 px-4">Service Plane</th>
              <th className="py-2.5 px-4">Installed Version</th>
              <th className="py-2.5 px-4">Latest Upstream</th>
              <th className="py-2.5 px-4">Target / Pin Tag</th>
              <th className="py-2.5 px-4 text-right">Action</th>
            </tr>
          </thead>
          <tbody className="divide-y divide-white/5">
            {Object.entries(status?.services || {}).map(([svcKey, svc]) => {
              const customVer = pinVersions[svcKey] ?? '';
              return (
                <tr key={svcKey} className="hover:bg-white/[0.02]">
                  <td className="py-3 px-4">
                    <div className="font-semibold text-white">{svc.name}</div>
                    <a
                      href={svc.changelog_url}
                      target="_blank"
                      rel="noreferrer"
                      className="text-[10px] text-slate-500 hover:text-[#00f2fe] inline-flex items-center gap-1"
                    >
                      <span>Release notes</span>
                      <ExternalLink className="w-2.5 h-2.5" />
                    </a>
                  </td>
                  <td className="py-3 px-4 text-slate-200">{svc.current_version}</td>
                  <td className="py-3 px-4">
                    <span className={svc.update_available ? 'text-amber-400 font-semibold' : 'text-emerald-400'}>
                      {svc.latest_version}
                    </span>
                  </td>
                  <td className="py-3 px-4">
                    <input
                      type="text"
                      value={customVer}
                      onChange={(e) => setPinVersions((prev) => ({ ...prev, [svcKey]: e.target.value }))}
                      placeholder={svc.latest_version}
                      className="w-32 px-2 py-1 rounded bg-[#07090E] border border-white/10 text-white text-[11px]"
                    />
                  </td>
                  <td className="py-3 px-4 text-right">
                    <button
                      onClick={() =>
                        onConfirmUpdateTarget({
                          id: svcKey,
                          name: svc.name,
                          service: svcKey,
                          targetVersion: customVer.trim() || svc.latest_version,
                        })
                      }
                      className={`px-3 py-1 rounded-lg border text-[11px] font-semibold transition-all ${
                        svc.update_available || customVer.trim()
                          ? 'bg-amber-500/20 hover:bg-amber-500/30 border-amber-500/40 text-amber-300'
                          : 'bg-white/5 hover:bg-white/10 border-white/10 text-slate-300'
                      }`}
                    >
                      {customVer.trim() ? `Deploy ${customVer.trim()}` : svc.update_available ? 'Update' : 'Redeploy'}
                    </button>
                  </td>
                </tr>
              );
            })}
          </tbody>
        </table>
      </div>
    </div>
  );
};

interface StoragePowerPaneProps {
  status: SystemStatus | null;
  onPruneLogs: (checkOnly: boolean, dryRun: boolean) => void;
  onOpenRebootModal: () => void;
}

/**
 * Pane 5: Disk utilization, log/journal pruning (Rule 1 `/memories` exempt), and graceful host reboot.
 */
export const StoragePowerPane: React.FC<StoragePowerPaneProps> = ({
  status,
  onPruneLogs,
  onOpenRebootModal,
}) => (
  <div className="space-y-5 max-w-5xl">
    {/* Storage & Log Retention */}
    <div className="p-5 rounded-xl border border-white/10 bg-[#0B0E14] space-y-4">
      <div className="flex flex-col sm:flex-row sm:items-center justify-between gap-3 border-b border-white/10 pb-3">
        <div>
          <h2 className="font-headline font-bold text-base text-white">
            Storage Capacity &amp; Log Retention Policy
          </h2>
          <p className="font-mono text-xs text-slate-400">
            Root partition utilization, systemd journal bounds, and Rule 1 OKF Markdown protection
          </p>
        </div>
        <div className="flex items-center gap-2">
          <button
            onClick={() => onPruneLogs(true, false)}
            className="px-3 py-1.5 rounded-lg bg-white/5 hover:bg-white/10 border border-white/10 text-xs font-mono text-slate-300 flex items-center gap-1.5"
          >
            <Activity className="w-3.5 h-3.5 text-[#00f2fe]" />
            <span>Audit Storage</span>
          </button>
          <button
            onClick={() => onPruneLogs(false, true)}
            className="px-3 py-1.5 rounded-lg bg-white/5 hover:bg-white/10 border border-white/10 text-xs font-mono text-slate-300 flex items-center gap-1.5"
          >
            <FileText className="w-3.5 h-3.5 text-amber-400" />
            <span>Dry Run</span>
          </button>
          <button
            onClick={() => onPruneLogs(false, false)}
            className="px-3.5 py-1.5 rounded-lg bg-[#00f2fe]/20 hover:bg-[#00f2fe]/30 border border-[#00f2fe]/40 text-[#00f2fe] text-xs font-mono font-semibold flex items-center gap-1.5"
          >
            <Trash2 className="w-3.5 h-3.5" />
            <span>Prune Logs &amp; Vacuum Journal</span>
          </button>
        </div>
      </div>

      <div className="space-y-2 font-mono text-xs">
        <div className="flex items-center justify-between">
          <span className="text-slate-300">Root Filesystem (/opt/brainsos &amp; /data)</span>
          <span className="text-[#00f2fe] font-semibold">
            {status?.disk ? `${status.disk.free_gb} GB Free of ${status.disk.total_gb} GB (${status.disk.free_pct}%)` : '—'}
          </span>
        </div>
        <div className="w-full h-2.5 rounded-full bg-slate-800 overflow-hidden">
          <div
            className={`h-full rounded-full ${
              status?.disk?.warning ? 'bg-amber-500' : 'bg-gradient-to-r from-[#00f2fe] to-emerald-400'
            }`}
            style={{ width: `${status?.disk ? Math.min(100, Math.max(0, 100 - status.disk.free_pct)) : 25}%` }}
          />
        </div>
      </div>

      <div className="grid grid-cols-1 sm:grid-cols-3 gap-3 font-mono text-xs pt-2">
        <div className="p-3 rounded-lg bg-white/[0.02] border border-white/5">
          <span className="text-slate-500 block text-[10px] uppercase">systemd-journald</span>
          <span className="text-slate-200 font-semibold">500 MB max • 30d retention</span>
        </div>
        <div className="p-3 rounded-lg bg-white/[0.02] border border-white/5">
          <span className="text-slate-500 block text-[10px] uppercase">Docker JSON Logs</span>
          <span className="text-slate-200 font-semibold">50 MB max • 3 files bound</span>
        </div>
        <div className="p-3 rounded-lg bg-white/[0.02] border border-white/5">
          <span className="text-slate-500 block text-[10px] uppercase">Rule 1 Memory Invariant</span>
          <span className="text-emerald-400 font-semibold">/memories &amp; Gitea Exempt</span>
        </div>
      </div>
    </div>

    {/* Appliance Power & Graceful Reboot Section (#336) */}
    <div className="p-5 rounded-xl border border-red-500/30 bg-[#0B0E14] flex flex-col sm:flex-row sm:items-center justify-between gap-4">
      <div className="space-y-1">
        <div className="flex items-center gap-2 text-red-300 font-headline font-bold text-sm">
          <Power className="w-4 h-4 text-red-400" />
          <span>Appliance Power &amp; Graceful Host Reboot</span>
        </div>
        <p className="font-mono text-xs text-slate-400">
          Flushes PostgreSQL &amp; Gitea buffers, stops agent containers cleanly, and executes <code className="text-slate-300">systemctl reboot</code>.
        </p>
      </div>
      <button
        onClick={onOpenRebootModal}
        className="px-4 py-2 rounded-lg bg-red-500/20 hover:bg-red-500/30 border border-red-500/40 text-red-200 font-mono text-xs font-bold flex items-center gap-2 shrink-0"
      >
        <Power className="w-3.5 h-3.5" />
        <span>Graceful Appliance Reboot...</span>
      </button>
    </div>
  </div>
);

interface UpdateConfirmModalProps {
  confirmTarget: UpdateTarget | null;
  onCancel: () => void;
  onConfirm: () => void;
}

export const UpdateConfirmModal: React.FC<UpdateConfirmModalProps> = ({
  confirmTarget,
  onCancel,
  onConfirm,
}) => {
  if (!confirmTarget) return null;
  return (
    <div className="fixed inset-0 bg-black/75 backdrop-blur-sm z-50 flex items-center justify-center p-4 animate-in fade-in">
      <div className="w-full max-w-lg bg-[#0E131F] border border-white/15 rounded-2xl p-6 shadow-2xl space-y-5">
        <div className="flex items-start justify-between">
          <div className="flex items-center gap-3">
            <div className="p-2.5 rounded-xl bg-amber-500/15 border border-amber-500/30 text-amber-400">
              <AlertTriangle className="w-5 h-5" />
            </div>
            <div>
              <h3 className="font-headline font-bold text-base text-white">
                Confirm Appliance Update
              </h3>
              <p className="font-mono text-xs text-slate-400 mt-0.5">
                Automated pre-flight snapshot will be created prior to changes
              </p>
            </div>
          </div>
          <button
            onClick={onCancel}
            className="w-7 h-7 rounded-lg bg-white/5 hover:bg-white/10 text-slate-400 hover:text-white flex items-center justify-center"
          >
            <X className="w-4 h-4" />
          </button>
        </div>

        <div className="p-4 rounded-xl bg-white/[0.03] border border-white/5 space-y-2.5 font-mono text-xs">
          <div className="flex items-center justify-between">
            <span className="text-slate-400">Target:</span>
            <span className="text-[#00f2fe] font-semibold">{confirmTarget.name}</span>
          </div>
          {confirmTarget.targetVersion && (
            <div className="flex items-center justify-between">
              <span className="text-slate-400">Version Tag:</span>
              <span className="text-amber-400 font-semibold">{confirmTarget.targetVersion}</span>
            </div>
          )}
          {confirmTarget.branch && (
            <div className="flex items-center justify-between">
              <span className="text-slate-400">Git Branch:</span>
              <span className="text-purple-400 font-semibold">origin/{confirmTarget.branch}</span>
            </div>
          )}
        </div>

        <div className="flex items-center justify-end gap-3 pt-2">
          <button
            onClick={onCancel}
            className="px-4 py-2 rounded-xl bg-white/5 hover:bg-white/10 text-xs font-mono text-slate-300"
          >
            Cancel
          </button>
          <button
            onClick={onConfirm}
            className="px-5 py-2 rounded-xl bg-amber-500 hover:bg-amber-400 text-slate-950 font-mono text-xs font-bold flex items-center gap-1.5"
          >
            <Play className="w-3.5 h-3.5 fill-current" />
            <span>Confirm &amp; Stream Logs</span>
          </button>
        </div>
      </div>
    </div>
  );
};

interface RebootConfirmModalProps {
  isOpen: boolean;
  csrfToken: string | null;
  onClose: () => void;
  onComplete: () => void;
}

export const RebootConfirmModal: React.FC<RebootConfirmModalProps> = ({
  isOpen,
  csrfToken,
  onClose,
  onComplete,
}) => {
  const [rebootConfirmText, setRebootConfirmText] = useState<string>('');
  const [isRebooting, setIsRebooting] = useState<boolean>(false);
  const rebootTimerRef = useRef<number | null>(null);

  useEffect(() => {
    if (!isOpen) {
      setRebootConfirmText('');
      setIsRebooting(false);
    }
  }, [isOpen]);

  useEffect(() => {
    return () => {
      if (rebootTimerRef.current !== null) {
        window.clearTimeout(rebootTimerRef.current);
      }
    };
  }, []);

  if (!isOpen) return null;

  const handleGracefulReboot = async () => {
    if (rebootConfirmText.trim().toUpperCase() !== 'REBOOT') return;
    setIsRebooting(true);
    const headers: Record<string, string> = { 'Content-Type': 'application/json' };
    if (csrfToken) headers['X-CSRF-Token'] = csrfToken;
    try {
      await fetch('/api/v1/system/reboot', {
        method: 'POST',
        credentials: 'include',
        headers,
        body: JSON.stringify({ confirm: true, delay_seconds: 3 }),
      });
    } catch {
      // Expected if connection drops immediately
    }
    if (rebootTimerRef.current !== null) {
      window.clearTimeout(rebootTimerRef.current);
    }
    rebootTimerRef.current = window.setTimeout(() => {
      rebootTimerRef.current = null;
      setIsRebooting(false);
      setRebootConfirmText('');
      onComplete();
    }, 6000);
  };

  return (
    <div className="fixed inset-0 bg-black/80 backdrop-blur-sm z-50 flex items-center justify-center p-4 animate-in fade-in">
      <div className="w-full max-w-md bg-[#0E131F] border border-red-500/40 rounded-2xl p-6 shadow-2xl space-y-4 font-mono text-xs">
        <div className="flex items-center justify-between">
          <div className="flex items-center gap-2.5 text-red-400 font-headline font-bold text-base">
            <Power className="w-5 h-5" />
            <span>Confirm Graceful Appliance Reboot</span>
          </div>
          <button
            onClick={onClose}
            className="w-7 h-7 rounded-lg bg-white/5 text-slate-400 hover:text-white flex items-center justify-center"
          >
            <X className="w-4 h-4" />
          </button>
        </div>
        <p className="text-slate-300 font-sans leading-relaxed">
          This will cleanly stop running containers, sync filesystems, and reboot the host operating system. The portal will reconnect automatically in ~45 seconds.
        </p>
        <div className="space-y-1.5">
          <label className="block text-slate-400">
            Type <code className="text-red-300 font-bold">REBOOT</code> to confirm:
          </label>
          <input
            type="text"
            value={rebootConfirmText}
            onChange={(e) => setRebootConfirmText(e.target.value)}
            placeholder="REBOOT"
            className="w-full px-3 py-2 rounded-lg bg-[#07090E] border border-white/15 text-white focus:border-red-400 focus:outline-none"
          />
        </div>
        <div className="flex items-center justify-end gap-2.5 pt-2">
          <button
            onClick={onClose}
            className="px-4 py-2 rounded-lg bg-white/5 text-slate-300"
          >
            Cancel
          </button>
          <button
            onClick={handleGracefulReboot}
            disabled={isRebooting || rebootConfirmText.trim().toUpperCase() !== 'REBOOT'}
            className="px-4 py-2 rounded-lg bg-red-500 hover:bg-red-400 text-slate-950 font-bold disabled:opacity-40"
          >
            {isRebooting ? 'Rebooting Host...' : 'Reboot Now'}
          </button>
        </div>
      </div>
    </div>
  );
};
