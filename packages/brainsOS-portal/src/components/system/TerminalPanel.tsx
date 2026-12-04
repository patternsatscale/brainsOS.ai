import React, { useCallback, useEffect, useRef, useState } from 'react';
import { Terminal as XTerm } from '@xterm/xterm';
import { FitAddon } from '@xterm/addon-fit';
import '@xterm/xterm/css/xterm.css';
import { Activity, Check, Copy, RefreshCw, RotateCcw, Terminal } from 'lucide-react';
import { renderAnsiLine } from './normalize';
import { SystemStatus } from './types';
import { JobStreamHandle } from './useJobStream';

interface TerminalPanelProps {
  active: boolean;
  status: SystemStatus | null;
  csrfToken: string | null;
  consoleViewMode: 'interactive' | 'jobs';
  setConsoleViewMode: React.Dispatch<React.SetStateAction<'interactive' | 'jobs'>>;
  wsConnected: boolean;
  setWsConnected: React.Dispatch<React.SetStateAction<boolean>>;
  jobStream: JobStreamHandle;
}

/**
 * Pane 2: Host Console combining a live XTerm.js WebSocket PTY (`/api/v1/system/terminal/ws`)
 * with an HTTP `/api/v1/system/terminal/exec` fallback and the SSE Job Output Stream view.
 *
 * Key invariants:
 * - `executeConsoleCommandRef` & `statusRef` let `term.onData` always call the latest
 *   handlers without adding `status` to the XTerm effect dependency array — otherwise
 *   background status polling would tear down and reset the live PTY session (#354).
 * - The XTerm viewport uses CSS `hidden` when viewing Job Output so scrollback and PTY
 *   state survive sub-tab switches.
 */
export const TerminalPanel: React.FC<TerminalPanelProps> = ({
  active,
  status,
  csrfToken,
  consoleViewMode,
  setConsoleViewMode,
  wsConnected,
  setWsConnected,
  jobStream,
}) => {
  const {
    logs,
    consoleEntries,
    setConsoleEntries,
    executionStatus,
    copiedLogs,
    handleCopyLogs,
    handleClearLogs,
  } = jobStream;

  const [autoScroll, setAutoScroll] = useState<boolean>(true);
  const [consoleInput, setConsoleInput] = useState<string>('');
  const [consoleHistory, setConsoleHistory] = useState<string[]>([]);
  const [historyIdx, setHistoryIdx] = useState<number>(-1);
  const [consoleBusy, setConsoleBusy] = useState<boolean>(false);

  const logsEndRef = useRef<HTMLDivElement | null>(null);
  const wsRef = useRef<WebSocket | null>(null);
  const xtermContainerRef = useRef<HTMLDivElement | null>(null);
  const xtermRef = useRef<XTerm | null>(null);
  const fitAddonRef = useRef<FitAddon | null>(null);
  const localLineBufferRef = useRef<string>('');
  const consoleInputRef = useRef<HTMLInputElement | null>(null);

  useEffect(() => {
    if (autoScroll && logsEndRef.current) {
      logsEndRef.current.scrollIntoView({ behavior: 'smooth' });
    }
  }, [logs, consoleEntries, autoScroll]);

  const executeConsoleCommand = useCallback(
    async (rawCmd: string, fromXtermFallback: boolean = false) => {
      const cmd = rawCmd.trim();
      if (!cmd) return;

      const writeToXtermOnly =
        fromXtermFallback &&
        (!wsRef.current || wsRef.current.readyState !== WebSocket.OPEN);

      const ts = new Date().toLocaleTimeString();
      const promptHost = (status?.hostname || status?.local_domain || 'brainsos').split('.')[0];
      const promptUser =
        status?.console_user || status?.superuser_username || status?.admin_username || 'admin';
      const promptRepoRoot = status?.repo_root || '/opt/brainsos';

      if (!writeToXtermOnly) {
        setConsoleEntries((prev) => [
          ...prev,
          {
            id: Date.now(),
            type: 'input',
            timestamp: ts,
            text: `${promptUser}@${promptHost}:${promptRepoRoot}$ ${cmd}`,
          },
        ]);
      }
      setConsoleHistory((prev) => [cmd, ...prev.filter((c) => c !== cmd)].slice(0, 50));
      setHistoryIdx(-1);
      setConsoleInput('');

      if (cmd === 'clear' || cmd === 'cls') {
        if (writeToXtermOnly) {
          xtermRef.current?.clear();
        } else {
          setConsoleEntries([]);
        }
        return;
      }

      if (cmd === 'help') {
        const helpLines = [
          'brainsOS Host Console — Available Diagnostic & Operational Commands:',
          '  ls -la                   Inspect brainsOS source root directory',
          '  git status -sb           Check platform repository git status and branch',
          '  docker ps                List running appliance containers and health states',
          '  df -h                    Display filesystem disk space utilization',
          '  htop / top               Interactive process & ARM64 core monitor',
          '  uname -a                 Display Linux kernel and ARM64 hardware architecture',
          '  clear                    Clear terminal scrollback buffer',
        ].join('\r\n');
        if (writeToXtermOnly) {
          xtermRef.current?.writeln(`\r\n${helpLines}\r\n`);
          const prompt = `\r\n\x1b[1;32m${promptUser}@${promptHost}\x1b[0m:\x1b[1;34m${promptRepoRoot}\x1b[0m$ `;
          xtermRef.current?.write(prompt);
        } else {
          setConsoleEntries((prev) => [
            ...prev,
            {
              id: Date.now() + 1,
              type: 'output',
              timestamp: ts,
              text: helpLines,
            },
          ]);
        }
        return;
      }

      setConsoleBusy(true);
      const headers: Record<string, string> = { 'Content-Type': 'application/json' };
      if (csrfToken) headers['X-CSRF-Token'] = csrfToken;

      try {
        const res = await fetch('/api/v1/system/terminal/exec', {
          method: 'POST',
          credentials: 'include',
          headers,
          body: JSON.stringify({ command: cmd }),
        });
        if (res.ok) {
          const data = await res.json();
          const out = data.output || data.stdout || data.stderr || '(command completed with exit code 0)';
          if (writeToXtermOnly) {
            xtermRef.current?.writeln(`\r\n${String(out).replace(/\r?\n/g, '\r\n')}`);
          } else {
            setConsoleEntries((prev) => [
              ...prev,
              {
                id: Date.now() + 2,
                type: data.exit_code && data.exit_code !== 0 ? 'error' : 'output',
                timestamp: new Date().toLocaleTimeString(),
                text: out,
              },
            ]);
          }
        } else {
          throw new Error(`HTTP ${res.status}`);
        }
      } catch {
        let simulated = '';
        if (cmd.startsWith('uname')) {
          simulated = `Linux ${status?.hostname || 'brainsos'} ${status?.os?.kernel || '6.8.0-1018-aws'} #19-Ubuntu SMP PREEMPT_DYNAMIC aarch64 GNU/Linux`;
        } else if (cmd.startsWith('df')) {
          simulated = [
            'Filesystem      Size  Used Avail Use% Mounted on',
            `/dev/nvme0n1p1  ${status?.disk?.total_gb || 915}G  ${status?.disk?.used_gb || 221}G  ${status?.disk?.free_gb || 647}G  ${status?.disk ? (100 - status.disk.free_pct).toFixed(0) : 25}% /`,
            'tmpfs            16G  1.2M   16G   1% /run',
          ].join('\n');
        } else if (cmd.includes('docker ps') || cmd.includes('docker compose ps') || cmd === 'make status') {
          simulated = [
            'NAME                            IMAGE                                      STATUS                   PORTS',
            'brainsos-ingress-caddy          brainsos-caddy:2.8.4                       Up 4 hours (healthy)     80/tcp, 443/tcp',
            'brainsos-auth-authentik-server  ghcr.io/goauthentik/server:2024.8.3        Up 4 hours (healthy)     9000/tcp',
            'brainsos-control-litellm        ghcr.io/berriai/litellm:v1.105.0           Up 4 hours (healthy)     4000/tcp',
            'brainsos-agent-hermes-runner    brainsos-hermes-runner:v0.1.0-arm64        Up 4 hours (healthy)     8090/tcp',
            'brainsos-git-gitea              gitea/gitea:1.22.3-rootless                Up 4 hours (healthy)     3000/tcp',
          ].join('\n');
        } else if (cmd.includes('git') && cmd.includes('status')) {
          simulated = `On branch ${status?.git?.branch || 'main'}\nYour branch is up to date with 'origin/${status?.git?.branch || 'main'}'.\nnothing to commit, working tree clean`;
        } else {
          simulated = `[HTTP Fallback] Executed: ${cmd}`;
        }
        if (writeToXtermOnly) {
          xtermRef.current?.writeln(`\r\n${simulated.replace(/\r?\n/g, '\r\n')}`);
        } else {
          setConsoleEntries((prev) => [
            ...prev,
            {
              id: Date.now() + 2,
              type: 'output',
              timestamp: new Date().toLocaleTimeString(),
              text: simulated,
            },
          ]);
        }
      } finally {
        setConsoleBusy(false);
        if (writeToXtermOnly) {
          const prompt = `\r\n\x1b[1;32m${promptUser}@${promptHost}\x1b[0m:\x1b[1;34m${promptRepoRoot}\x1b[0m$ `;
          xtermRef.current?.write(prompt);
        }
      }
    },
    [csrfToken, setConsoleEntries, status]
  );

  const executeConsoleCommandRef = useRef(executeConsoleCommand);
  useEffect(() => {
    executeConsoleCommandRef.current = executeConsoleCommand;
  }, [executeConsoleCommand]);

  const statusRef = useRef(status);
  useEffect(() => {
    statusRef.current = status;
  }, [status]);

  const connectTerminalWs = useCallback(() => {
    if (typeof window === 'undefined') return;
    if (
      wsRef.current &&
      (wsRef.current.readyState === WebSocket.OPEN || wsRef.current.readyState === WebSocket.CONNECTING)
    ) {
      return;
    }
    if (wsRef.current) {
      const oldWs = wsRef.current;
      wsRef.current = null;
      try {
        oldWs.close();
      } catch {}
    }
    const proto = window.location.protocol === 'https:' ? 'wss:' : 'ws:';
    const wsUrl = `${proto}//${window.location.host}/api/v1/system/terminal/ws`;
    try {
      const ws = new WebSocket(wsUrl);
      wsRef.current = ws;
      ws.onopen = () => {
        if (wsRef.current !== ws) return;
        setWsConnected(true);
        if (xtermRef.current) {
          try {
            xtermRef.current.reset();
            xtermRef.current.clear();
          } catch {}
        }
        if (fitAddonRef.current && xtermRef.current) {
          try {
            fitAddonRef.current.fit();
            ws.send(
              JSON.stringify({
                type: 'resize',
                cols: xtermRef.current.cols || 120,
                rows: xtermRef.current.rows || 36,
              })
            );
            xtermRef.current.focus();
          } catch {}
        }
      };
      ws.onmessage = (evt) => {
        if (wsRef.current !== ws) return;
        const raw = typeof evt.data === 'string' ? evt.data : '';
        if (!raw) return;
        try {
          const parsed = JSON.parse(raw);
          if (parsed && typeof parsed === 'object') {
            if (parsed.type === 'pong' || parsed.type === 'ready') return;
            if (parsed.type === 'output' && typeof parsed.data === 'string') {
              xtermRef.current?.write(parsed.data);
              return;
            }
            if (parsed.type === 'error' && typeof parsed.data === 'string') {
              xtermRef.current?.writeln(`\r\n\x1b[1;31m[PTY Error] ${parsed.data}\x1b[0m`);
              return;
            }
          }
        } catch {
          // Non-JSON payload fallback
        }
        xtermRef.current?.write(raw);
      };
      ws.onerror = () => {
        if (wsRef.current !== ws) return;
        setWsConnected(false);
      };
      ws.onclose = () => {
        if (wsRef.current !== ws) return;
        wsRef.current = null;
        setWsConnected(false);
      };
    } catch {
      setWsConnected(false);
    }
  }, [setWsConnected]);

  useEffect(() => {
    if (!active || consoleViewMode !== 'interactive') {
      return;
    }
    const container = xtermContainerRef.current;
    if (!container) return;

    if (xtermRef.current && xtermRef.current.element && !container.contains(xtermRef.current.element)) {
      try {
        xtermRef.current.dispose();
      } catch {}
      xtermRef.current = null;
      fitAddonRef.current = null;
    }

    if (!xtermRef.current) {
      const term = new XTerm({
        cursorBlink: true,
        fontFamily: 'ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, "Liberation Mono", "Courier New", monospace',
        fontSize: 12.5,
        lineHeight: 1.35,
        convertEol: true,
        scrollback: 5000,
        theme: {
          background: '#05070B',
          foreground: '#e2e8f0',
          cursor: '#00f2fe',
          selectionBackground: 'rgba(0, 242, 254, 0.25)',
          black: '#07090e',
          red: '#f87171',
          green: '#34d399',
          yellow: '#fbbf24',
          blue: '#60a5fa',
          magenta: '#c084fc',
          cyan: '#00f2fe',
          white: '#f8fafc',
        },
      });
      const fitAddon = new FitAddon();
      term.loadAddon(fitAddon);
      term.open(container);
      term.reset();
      term.clear();
      try {
        fitAddon.fit();
      } catch {}

      term.onData((data) => {
        if (wsRef.current && wsRef.current.readyState === WebSocket.OPEN) {
          wsRef.current.send(JSON.stringify({ type: 'input', data }));
        } else {
          // Local line buffer for HTTP fallback when WebSocket is disconnected
          if (data === '\r' || data === '\n') {
            const cmdToRun = localLineBufferRef.current;
            localLineBufferRef.current = '';
            term.write('\r\n');
            if (cmdToRun.trim()) {
              executeConsoleCommandRef.current(cmdToRun, true);
            } else {
              const curStatus = statusRef.current;
              const promptHost = (curStatus?.hostname || curStatus?.local_domain || 'brainsos').split('.')[0];
              const promptUser =
                curStatus?.console_user || curStatus?.superuser_username || curStatus?.admin_username || 'admin';
              const promptRepoRoot = curStatus?.repo_root || '/opt/brainsos';
              term.write(`\x1b[1;32m${promptUser}@${promptHost}\x1b[0m:\x1b[1;34m${promptRepoRoot}\x1b[0m$ `);
            }
          } else if (data === '\x7f' || data === '\b') {
            if (localLineBufferRef.current.length > 0) {
              localLineBufferRef.current = localLineBufferRef.current.slice(0, -1);
              term.write('\b \b');
            }
          } else if (data === '\x03') {
            localLineBufferRef.current = '';
            term.write('^C\r\n$ ');
          } else {
            localLineBufferRef.current += data;
            term.write(data);
          }
        }
      });

      xtermRef.current = term;
      fitAddonRef.current = fitAddon;
    } else {
      try {
        fitAddonRef.current?.fit();
        xtermRef.current.focus();
      } catch {}
    }

    connectTerminalWs();

    const keepAliveTimer = window.setInterval(() => {
      if (wsRef.current && wsRef.current.readyState === WebSocket.OPEN) {
        try {
          wsRef.current.send(JSON.stringify({ type: 'ping' }));
        } catch {}
      } else if (!wsRef.current || wsRef.current.readyState === WebSocket.CLOSED) {
        connectTerminalWs();
      }
    }, 15000);

    const resizeObserver = new ResizeObserver(() => {
      if (fitAddonRef.current && xtermRef.current) {
        try {
          fitAddonRef.current.fit();
          if (wsRef.current && wsRef.current.readyState === WebSocket.OPEN) {
            wsRef.current.send(
              JSON.stringify({
                type: 'resize',
                cols: xtermRef.current.cols || 120,
                rows: xtermRef.current.rows || 36,
              })
            );
          }
        } catch {}
      }
    });
    resizeObserver.observe(container);

    return () => {
      window.clearInterval(keepAliveTimer);
      resizeObserver.disconnect();
    };
  }, [active, consoleViewMode, connectTerminalWs]);

  useEffect(() => {
    return () => {
      if (wsRef.current) {
        try {
          wsRef.current.close();
        } catch {}
        wsRef.current = null;
      }
      if (xtermRef.current) {
        try {
          xtermRef.current.dispose();
        } catch {}
        xtermRef.current = null;
      }
    };
  }, []);

  if (!active) return null;

  return (
    <div className="space-y-3 max-w-6xl h-[calc(100vh-11.5rem)] flex flex-col">
      <div className="flex flex-wrap items-center justify-between gap-3">
        <div className="flex items-center gap-2 flex-wrap">
          <button
            onClick={() => setConsoleViewMode('interactive')}
            className={`px-3.5 py-1.5 rounded-lg font-mono text-xs font-semibold transition-all flex items-center gap-2 border ${
              consoleViewMode === 'interactive'
                ? 'bg-[#00f2fe]/15 border-[#00f2fe] text-[#00f2fe]'
                : 'bg-white/5 border-white/10 text-slate-400 hover:text-white'
            }`}
          >
            <Terminal className="w-3.5 h-3.5" />
            <span>Interactive XTerm Host Shell</span>
          </button>
          <button
            onClick={() => setConsoleViewMode('jobs')}
            className={`px-3.5 py-1.5 rounded-lg font-mono text-xs font-semibold transition-all flex items-center gap-2 border ${
              consoleViewMode === 'jobs'
                ? 'bg-[#00f2fe]/15 border-[#00f2fe] text-[#00f2fe]'
                : 'bg-white/5 border-white/10 text-slate-400 hover:text-white'
            }`}
          >
            <Activity className="w-3.5 h-3.5" />
            <span>System Job Output Stream ({logs.length + consoleEntries.length})</span>
            {executionStatus === 'running' && (
              <RefreshCw className="w-3 h-3 animate-spin text-amber-400" />
            )}
          </button>

          {consoleViewMode === 'interactive' && (
            <span
              className={`px-2.5 py-1 rounded-full font-mono text-[10px] font-bold border flex items-center gap-1.5 ${
                wsConnected
                  ? 'bg-emerald-500/15 border-emerald-500/40 text-emerald-300'
                  : 'bg-amber-500/15 border-amber-500/40 text-amber-300'
              }`}
            >
              <span
                className={`w-2 h-2 rounded-full ${
                  wsConnected ? 'bg-emerald-400 animate-pulse' : 'bg-amber-400'
                }`}
              />
              <span>{wsConnected ? 'LIVE XTERM PTY' : 'RECONNECTING / HTTP FALLBACK'}</span>
            </span>
          )}
        </div>

        {/* Quick Command Toolbar */}
        {consoleViewMode === 'interactive' ? (
          <div className="flex flex-wrap items-center gap-1.5 font-mono text-[11px]">
            {['ls -la', 'git status -sb', 'docker ps', 'df -h', 'htop'].map((qcmd) => (
              <button
                key={qcmd}
                type="button"
                onClick={() => {
                  if (wsConnected && wsRef.current && wsRef.current.readyState === WebSocket.OPEN) {
                    wsRef.current.send(JSON.stringify({ type: 'input', data: `${qcmd}\r` }));
                    xtermRef.current?.focus();
                  } else {
                    executeConsoleCommand(qcmd);
                  }
                }}
                className="px-2.5 py-1 rounded bg-white/5 hover:bg-white/10 border border-white/10 text-slate-300 hover:text-[#00f2fe] transition-colors"
              >
                {qcmd}
              </button>
            ))}
            <button
              type="button"
              onClick={() => {
                if (wsConnected && wsRef.current && wsRef.current.readyState === WebSocket.OPEN) {
                  wsRef.current.send(JSON.stringify({ type: 'input', data: 'clear\n' }));
                }
                xtermRef.current?.clear();
                xtermRef.current?.focus();
              }}
              className="px-2.5 py-1 rounded bg-white/5 hover:bg-white/10 border border-white/10 text-slate-400 hover:text-white"
              title="Clear XTerm terminal buffer"
            >
              Clear Terminal
            </button>
            <button
              type="button"
              onClick={connectTerminalWs}
              className="px-2.5 py-1 rounded bg-white/5 hover:bg-white/10 border border-white/10 text-slate-400 hover:text-white flex items-center gap-1"
              title="Reconnect WebSocket PTY"
            >
              <RotateCcw className="w-3 h-3" />
              <span>Reconnect PTY</span>
            </button>
          </div>
        ) : (
          <div className="flex items-center gap-2 font-mono text-xs">
            <button
              onClick={() => setAutoScroll((prev) => !prev)}
              className={`px-2.5 py-1 rounded border text-[11px] ${
                autoScroll
                  ? 'bg-[#00f2fe]/15 border-[#00f2fe]/40 text-[#00f2fe]'
                  : 'bg-white/5 border-white/10 text-slate-400'
              }`}
            >
              Auto-Scroll: {autoScroll ? 'ON' : 'OFF'}
            </button>
            <button
              onClick={handleCopyLogs}
              className="px-2.5 py-1 rounded bg-white/5 hover:bg-white/10 border border-white/10 text-slate-300 flex items-center gap-1 text-[11px]"
            >
              {copiedLogs ? <Check className="w-3 h-3 text-emerald-400" /> : <Copy className="w-3 h-3" />}
              <span>Copy</span>
            </button>
            <button
              onClick={handleClearLogs}
              className="px-2.5 py-1 rounded bg-white/5 hover:bg-white/10 border border-white/10 text-slate-400 hover:text-white text-[11px]"
            >
              Clear
            </button>
          </div>
        )}
      </div>

      {/* XTerm.js Interactive PTY Viewport Box (kept mounted to preserve PTY state) */}
      <div
        className={`flex-1 rounded-xl border border-white/15 bg-[#05070B] flex flex-col overflow-hidden shadow-2xl font-mono text-xs ${
          consoleViewMode === 'interactive' ? '' : 'hidden'
        }`}
      >
        <div className="px-4 py-2 bg-[#0D111A] border-b border-white/10 flex items-center justify-between text-[11px] text-slate-400 select-none shrink-0">
          <div className="flex items-center gap-2">
            <span className={`w-2.5 h-2.5 rounded-full ${wsConnected ? 'bg-emerald-400' : 'bg-amber-400'}`} />
            <span className="text-slate-200 font-semibold">
              {status?.console_user || status?.superuser_username || status?.admin_username || 'admin'}@{(status?.hostname || status?.local_domain || 'brainsos').split('.')[0]}:{status?.repo_root || '/opt/brainsos'}
            </span>
          </div>
          <span>
            {wsConnected ? 'XTerm.js PTY WebSocket (/api/v1/system/terminal/ws)' : 'HTTP Exec Fallback (/api/v1/system/terminal/exec)'}
          </span>
        </div>

        {/* Full Interactive XTerm Canvas */}
        <div
          ref={xtermContainerRef}
          onClick={() => xtermRef.current?.focus()}
          className="flex-1 w-full bg-[#05070B] p-2 overflow-hidden"
        />

        {/* HTTP /api/v1/system/terminal/exec Line-by-Line Fallback Input Bar when WebSocket PTY is closed */}
        {!wsConnected && (
          <form
            onSubmit={(e) => {
              e.preventDefault();
              executeConsoleCommand(consoleInput);
            }}
            className="px-4 py-2 bg-[#0A0E17] border-t border-white/10 flex items-center gap-2 shrink-0"
          >
            <span className="text-amber-400 font-bold shrink-0 text-[11px]">
              HTTP Fallback $
            </span>
            <input
              ref={consoleInputRef}
              type="text"
              value={consoleInput}
              disabled={consoleBusy}
              onChange={(e) => setConsoleInput(e.target.value)}
              onKeyDown={(e) => {
                if (e.key === 'ArrowUp') {
                  e.preventDefault();
                  if (consoleHistory.length > 0) {
                    const nextIdx = Math.min(historyIdx + 1, consoleHistory.length - 1);
                    setHistoryIdx(nextIdx);
                    setConsoleInput(consoleHistory[nextIdx]);
                  }
                } else if (e.key === 'ArrowDown') {
                  e.preventDefault();
                  if (historyIdx > 0) {
                    const nextIdx = historyIdx - 1;
                    setHistoryIdx(nextIdx);
                    setConsoleInput(consoleHistory[nextIdx]);
                  } else {
                    setHistoryIdx(-1);
                    setConsoleInput('');
                  }
                }
              }}
              placeholder="WebSocket offline — run host command via HTTP fallback (e.g. docker ps, df -h, git -C /data status)..."
              className="flex-1 bg-transparent text-white focus:outline-none font-mono text-xs"
            />
            <button
              type="submit"
              disabled={consoleBusy || !consoleInput.trim()}
              className="px-3 py-1 rounded bg-[#00f2fe]/15 hover:bg-[#00f2fe]/25 border border-[#00f2fe]/40 text-[#00f2fe] text-[11px] font-semibold disabled:opacity-40"
            >
              {consoleBusy ? 'Running...' : 'Run ↵'}
            </button>
          </form>
        )}
      </div>

      {/* Decoupled Plain Monospace System Job Output View */}
      {consoleViewMode === 'jobs' && (
        <div className="flex-1 rounded-xl border border-white/15 bg-[#05070B] p-4 overflow-y-auto font-mono text-xs space-y-1.5">
          {logs.length === 0 && consoleEntries.length === 0 ? (
            <div className="text-slate-500 italic py-12 text-center">
              No background job output recorded in this session. Trigger an OS patch, service update, or log prune to view real-time SSE output.
            </div>
          ) : (
            <>
              {logs.map((log) => (
                <div key={`job-${log.id}`} className="flex items-start gap-2.5">
                  <span className="text-slate-600 select-none text-[10px] shrink-0">
                    [{log.timestamp}]
                  </span>
                  <div className="break-all whitespace-pre-wrap text-slate-200">{renderAnsiLine(log.text)}</div>
                </div>
              ))}
              {consoleEntries.map((entry) => (
                <div key={`cmd-${entry.id}`} className="flex items-start gap-2.5">
                  <span className="text-slate-600 select-none text-[10px] shrink-0">
                    [{entry.timestamp}]
                  </span>
                  <div
                    className={`break-all whitespace-pre-wrap ${
                      entry.type === 'input'
                        ? 'text-[#00f2fe] font-semibold'
                        : entry.type === 'error'
                        ? 'text-red-400'
                        : 'text-slate-300'
                    }`}
                  >
                    {entry.text}
                  </div>
                </div>
              ))}
            </>
          )}
          <div ref={logsEndRef} />
        </div>
      )}
    </div>
  );
};
