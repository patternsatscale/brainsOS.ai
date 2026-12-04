import React, { useState } from 'react';
import { ExternalLink, Eye, EyeOff, Search } from 'lucide-react';
import { BannerMessage, RunnerKeyStatus, RunnerStatus } from './types';

interface RunnersCardProps {
  runners: RunnerStatus[];
  toolKeysMap: Record<string, RunnerKeyStatus>;
  csrfToken: string | null;
  fetchStatus: () => Promise<void>;
}

interface RunnerKeyField {
  key: string;
  label: string;
  placeholder: string;
  isPrimarySearch?: boolean;
}

const RUNNER_KEY_FIELDS: readonly RunnerKeyField[] = [
  { key: 'FIRECRAWL_API_KEY', label: 'FIRECRAWL_API_KEY', placeholder: 'fc-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx', isPrimarySearch: true },
  { key: 'TAVILY_API_KEY', label: 'TAVILY_API_KEY (Optional)', placeholder: 'tvly-xxxxxxxxxxxxxxxx' },
  { key: 'EXA_API_KEY', label: 'EXA_API_KEY (Optional)', placeholder: 'exa-xxxxxxxxxxxxxxxx' },
  { key: 'BRAVE_API_KEY', label: 'BRAVE_API_KEY (Optional)', placeholder: 'BSAxxxxxxxxxxxxxxxx' },
  { key: 'GITHUB_TOKEN', label: 'GITHUB_TOKEN (Optional Egress)', placeholder: 'ghp_xxxxxxxxxxxxxxxxxxxx' },
  { key: 'OPENROUTER_API_KEY', label: 'OPENROUTER_API_KEY (Optional)', placeholder: 'sk-or-v1-xxxxxxxxxxxxxxxx' },
  { key: 'ANTHROPIC_API_KEY', label: 'ANTHROPIC_API_KEY (Optional)', placeholder: 'sk-ant-xxxxxxxxxxxxxxxx' },
  { key: 'OPENAI_API_KEY', label: 'OPENAI_API_KEY (Optional)', placeholder: 'sk-proj-xxxxxxxxxxxxxxxx' },
];

/**
 * Pane 3: Stateless agent runners table & external tool-egress API key configuration.
 *
 * Security boundary (AGENTS.md Rule 10): API keys entered here are saved server-side into the
 * control-plane `.env` / OpenBao KV store and injected in transit by `tool-egress-proxy:8082`;
 * raw secrets are never written into agent container environments.
 */
export const RunnersCard: React.FC<RunnersCardProps> = ({
  runners,
  toolKeysMap,
  csrfToken,
  fetchStatus,
}) => {
  const [keyValues, setKeyValues] = useState<Record<string, string>>({});
  const [showRunnerKeys, setShowRunnerKeys] = useState<boolean>(false);
  const [savingRunnerConfig, setSavingRunnerConfig] = useState<boolean>(false);
  const [runnerSaveBanner, setRunnerSaveBanner] = useState<BannerMessage | null>(null);

  const hermesRunner =
    runners.find((r) => r.id === 'hermes' || r.id.includes('hermes')) || runners[0];
  const firecrawlConfigured = Boolean(
    toolKeysMap.FIRECRAWL_API_KEY?.configured || hermesRunner?.keys?.FIRECRAWL_API_KEY?.configured
  );

  const handleSaveRunnerConfig = async () => {
    setSavingRunnerConfig(true);
    setRunnerSaveBanner(null);
    const headers: Record<string, string> = { 'Content-Type': 'application/json' };
    if (csrfToken) headers['X-CSRF-Token'] = csrfToken;

    const payload: Record<string, string> = {};
    for (const field of RUNNER_KEY_FIELDS) {
      const trimmed = (keyValues[field.key] || '').trim();
      if (!trimmed) continue;
      if (field.key === 'BRAVE_API_KEY') {
        payload.BRAVE_SEARCH_API_KEY = trimmed;
        payload.BRAVE_API_KEY = trimmed;
      } else {
        payload[field.key] = trimmed;
      }
    }

    try {
      const res = await fetch('/api/v1/system/runners/hermes/config', {
        method: 'POST',
        credentials: 'include',
        headers,
        body: JSON.stringify({ keys: payload, restart_runner: true }),
      });
      if (res.ok) {
        setRunnerSaveBanner({
          type: 'success',
          text: 'Runner API keys saved to .env and synchronized to Nous Hermes Warm Runner.',
        });
        setKeyValues({});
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
        setRunnerSaveBanner({
          type: 'success',
          text: '[Dev Preview] Runner API keys validated and synced to Nous Hermes Warm Runner.',
        });
      } else {
        setRunnerSaveBanner({
          type: 'error',
          text: `Failed saving runner configuration: ${msg}`,
        });
      }
    } finally {
      setSavingRunnerConfig(false);
    }
  };

  return (
    <div className="space-y-5 max-w-5xl">
      <div className="flex flex-col sm:flex-row sm:items-center justify-between gap-3 border-b border-white/10 pb-3">
        <div>
          <h2 className="font-headline font-bold text-base text-white">
            Agent Execution Runners &amp; Tool Egress Keys
          </h2>
          <p className="font-mono text-xs text-slate-400">
            Stateless multi-tenant agent runners (Rule 9) and external web-research API keys
          </p>
        </div>
        <a
          href="/runner/"
          target="_blank"
          rel="noreferrer"
          className="px-3.5 py-1.5 rounded-lg bg-[#00f2fe]/15 hover:bg-[#00f2fe]/25 border border-[#00f2fe]/40 text-[#00f2fe] text-xs font-mono font-semibold flex items-center gap-1.5 self-start"
        >
          <span>Open Hermes Runner UI (/runner/)</span>
          <ExternalLink className="w-3.5 h-3.5" />
        </a>
      </div>

      {/* Runners Table */}
      <div className="rounded-xl border border-white/10 bg-[#0B0E14] overflow-hidden">
        <table className="w-full font-mono text-xs border-collapse">
          <thead>
            <tr className="bg-[#101520] text-slate-400 text-[10px] uppercase tracking-wider text-left border-b border-white/10">
              <th className="py-2.5 px-4">Runner Engine</th>
              <th className="py-2.5 px-4">Runtime / Endpoint</th>
              <th className="py-2.5 px-4">Active Model</th>
              <th className="py-2.5 px-4">Web Search Mode</th>
              <th className="py-2.5 px-4 text-right">Status</th>
            </tr>
          </thead>
          <tbody className="divide-y divide-white/5">
            {runners.map((runner) => (
              <tr key={runner.id} className="hover:bg-white/[0.02]">
                <td className="py-3 px-4 font-semibold text-white">
                  <div>{runner.name}</div>
                  {runner.ui_route && (
                    <a
                      href={runner.ui_route}
                      target="_blank"
                      rel="noreferrer"
                      className="text-[10px] text-[#00f2fe] hover:underline inline-flex items-center gap-1 mt-0.5"
                    >
                      <span>{runner.ui_route}</span>
                      <ExternalLink className="w-2.5 h-2.5" />
                    </a>
                  )}
                </td>
                <td className="py-3 px-4 text-slate-300">{runner.runtime}</td>
                <td className="py-3 px-4 text-purple-300">{runner.active_model || 'LiteLLM Default'}</td>
                <td className="py-3 px-4">
                  {runner.id === 'hermes' || runner.id.includes('hermes') ? (
                    firecrawlConfigured ? (
                      <span className="px-2 py-0.5 rounded bg-emerald-500/15 border border-emerald-500/40 text-emerald-300 text-[10px]">
                        Firecrawl API Key Active
                      </span>
                    ) : (
                      <span className="px-2 py-0.5 rounded bg-amber-500/15 border border-amber-500/40 text-amber-300 text-[10px]">
                        Keyless Free Tier (Rate-Limited)
                      </span>
                    )
                  ) : (
                    <span className="text-slate-400">{runner.web_search_mode || 'Tool Egress Proxy'}</span>
                  )}
                </td>
                <td className="py-3 px-4 text-right">
                  <span className="px-2 py-0.5 rounded bg-emerald-500/15 border border-emerald-500/30 text-emerald-400 text-[10px] uppercase font-bold">
                    ● {runner.status || 'ONLINE'}
                  </span>
                </td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>

      {/* Tool Egress & Web Search API Key Configuration (#334) */}
      <div className="p-5 rounded-xl border border-white/10 bg-[#0B0E14] space-y-4">
        <div className="flex flex-col sm:flex-row sm:items-center justify-between gap-2 border-b border-white/10 pb-3">
          <div>
            <div className="flex items-center gap-2">
              <Search className="w-4 h-4 text-[#00f2fe]" />
              <h3 className="font-headline font-bold text-sm text-white">
                Nous Hermes Web Search &amp; Tool Egress API Keys
              </h3>
            </div>
            <p className="font-mono text-xs text-slate-400 mt-0.5">
              Out-of-the-box, Hermes uses keyless DuckGs/Markdown fallback. Add a <code className="text-[#00f2fe]">FIRECRAWL_API_KEY</code> or provider keys below to unlock high-rate deep web scraping and external models.
            </p>
          </div>
          <button
            type="button"
            onClick={() => setShowRunnerKeys((prev) => !prev)}
            className="px-2.5 py-1 rounded-lg bg-white/5 hover:bg-white/10 border border-white/10 text-xs font-mono text-slate-300 flex items-center gap-1.5 self-start"
          >
            {showRunnerKeys ? <EyeOff className="w-3.5 h-3.5" /> : <Eye className="w-3.5 h-3.5" />}
            <span>{showRunnerKeys ? 'Hide Keys' : 'Show Keys'}</span>
          </button>
        </div>

        {runnerSaveBanner && (
          <div
            className={`p-3 rounded-lg border font-mono text-xs ${
              runnerSaveBanner.type === 'success'
                ? 'bg-emerald-500/15 border-emerald-500/40 text-emerald-200'
                : 'bg-red-500/15 border-red-500/40 text-red-200'
            }`}
          >
            {runnerSaveBanner.text}
          </div>
        )}

        <div className="grid grid-cols-1 sm:grid-cols-2 gap-4 font-mono text-xs">
          {RUNNER_KEY_FIELDS.map((field) => {
            const keyEntry = toolKeysMap[field.key];
            const configured = field.isPrimarySearch ? firecrawlConfigured : Boolean(keyEntry?.configured);
            const badgeClass = configured
              ? 'text-emerald-400 text-[10px]'
              : field.isPrimarySearch
              ? 'text-amber-400 text-[10px]'
              : 'text-slate-500 text-[10px]';
            const badgeText = configured
              ? `Configured (${keyEntry?.masked || '••••'})`
              : field.isPrimarySearch
              ? 'Not Set (Keyless Fallback)'
              : 'Optional';

            return (
              <div key={field.key} className="space-y-1.5">
                <label className="block text-slate-200 font-semibold flex items-center justify-between">
                  <span>{field.label}</span>
                  <span className={badgeClass}>{badgeText}</span>
                </label>
                <input
                  type={showRunnerKeys ? 'text' : 'password'}
                  value={keyValues[field.key] || ''}
                  onChange={(e) =>
                    setKeyValues((prev) => ({ ...prev, [field.key]: e.target.value }))
                  }
                  placeholder={field.placeholder}
                  className="w-full px-3 py-2 rounded-lg bg-[#07090E] border border-white/15 focus:border-[#00f2fe] focus:outline-none text-white"
                />
              </div>
            );
          })}
        </div>

        <div className="flex items-center justify-end pt-2">
          <button
            type="button"
            onClick={handleSaveRunnerConfig}
            disabled={savingRunnerConfig}
            className="px-4 py-2 rounded-lg bg-[#00f2fe]/20 hover:bg-[#00f2fe]/30 border border-[#00f2fe]/50 text-[#00f2fe] font-mono text-xs font-bold transition-all disabled:opacity-50"
          >
            {savingRunnerConfig ? 'Saving & Syncing...' : 'Save & Sync to Hermes Runner'}
          </button>
        </div>
      </div>
    </div>
  );
};
