import { useCallback, useEffect, useRef, useState } from 'react';
import { ConsoleEntry, LogEntry } from './types';

export type AddLogFn = (
  text: string,
  type?: 'log' | 'info' | 'error' | 'success'
) => void;

export interface UseJobStreamOptions {
  csrfToken: string | null;
  fetchCsrfToken: () => Promise<string | null>;
  fetchStatus: () => Promise<void>;
  onActivateJobConsole: () => void;
}

export interface JobStreamHandle {
  logs: LogEntry[];
  setLogs: React.Dispatch<React.SetStateAction<LogEntry[]>>;
  consoleEntries: ConsoleEntry[];
  setConsoleEntries: React.Dispatch<React.SetStateAction<ConsoleEntry[]>>;
  executionStatus: 'idle' | 'running' | 'success' | 'failed';
  setExecutionStatus: React.Dispatch<React.SetStateAction<'idle' | 'running' | 'success' | 'failed'>>;
  copiedLogs: boolean;
  handleCopyLogs: () => void;
  handleClearLogs: () => void;
  pollJobUntilComplete: (
    jobId: string,
    addLog: AddLogFn,
    onSuccess?: () => void,
    wizardActive?: boolean
  ) => Promise<'success' | 'failed'>;
  consumeJobSseStream: (
    res: Response,
    addLog: AddLogFn,
    onSuccess?: () => void,
    wizardActive?: boolean
  ) => Promise<{ completedCleanly: boolean; activeJobId: string }>;
  runStreamedJob: (
    endpoint: string,
    bodyPayload: Record<string, unknown>,
    initialBanner: string,
    onSuccess?: () => void
  ) => Promise<void>;
}

/**
 * Shared Server-Sent Events (SSE) job-stream hook with polling fallback.
 *
 * Why fallback to polling: operations like `set-domain.sh` or `update.sh` reload Caddy's
 * reverse proxy mid-execution, dropping the active HTTP SSE stream. When that happens,
 * `pollJobUntilComplete` reattaches to `/api/v1/system/jobs/<jobId>` until completion.
 */
export function useJobStream({
  csrfToken,
  fetchCsrfToken,
  fetchStatus,
  onActivateJobConsole,
}: UseJobStreamOptions): JobStreamHandle {
  const [logs, setLogs] = useState<LogEntry[]>([]);
  const [consoleEntries, setConsoleEntries] = useState<ConsoleEntry[]>([]);
  const [executionStatus, setExecutionStatus] = useState<'idle' | 'running' | 'success' | 'failed'>('idle');
  const [copiedLogs, setCopiedLogs] = useState<boolean>(false);
  const copyTimerRef = useRef<number | null>(null);

  useEffect(() => {
    return () => {
      if (copyTimerRef.current !== null) {
        window.clearTimeout(copyTimerRef.current);
      }
    };
  }, []);

  const pollJobUntilComplete = useCallback(
    async (
      jobId: string,
      addLog: AddLogFn,
      onSuccess?: () => void,
      wizardActive: boolean = false
    ): Promise<'success' | 'failed'> => {
      addLog(`🔄 Ingress proxy reloading — reattaching to background job ${jobId}...`, 'info');
      let seenCount = 0;
      for (let attempt = 0; attempt < 180; attempt++) {
        await new Promise((r) => setTimeout(r, 2000));
        let jobStillRunningOrUnreachable = false;
        try {
          const res = await fetch(`/api/v1/system/jobs/${jobId}`, { credentials: 'include' });
          if (!res.ok) {
            jobStillRunningOrUnreachable = true;
          } else {
            const job = await res.json();
            const jobLogs: string[] = Array.isArray(job.logs) ? job.logs : [];
            if (seenCount === 0 && jobLogs.length > 0) {
              seenCount = Math.max(0, jobLogs.length - 3);
            }
            while (seenCount < jobLogs.length) {
              addLog(jobLogs[seenCount], 'log');
              seenCount++;
            }
            if (job.status === 'success') {
              addLog(`✅ Background job ${jobId} completed successfully!`, 'success');
              setExecutionStatus('success');
              if (onSuccess) onSuccess();
              fetchStatus();
              return 'success';
            }
            if (job.status === 'failed') {
              addLog(`❌ Background job ${jobId} exited with code ${job.exit_code}.`, 'error');
              setExecutionStatus('failed');
              fetchStatus();
              return 'failed';
            }
            jobStillRunningOrUnreachable = true;
          }
        } catch {
          // Wait for Caddy ingress to finish restarting
          jobStillRunningOrUnreachable = true;
        }

        // After the first 3 polls during wizard setup, also probe /api/v1/system/identity (or /api/v1/system/status).
        // If firstboot_wizard_completed === true, treat the setup job as 'success' immediately!
        if (wizardActive && attempt >= 3 && jobStillRunningOrUnreachable) {
          try {
            const idRes = await fetch('/api/v1/system/identity', { credentials: 'include' });
            if (idRes.ok) {
              const idData = await idRes.json();
              const completed =
                idData?.firstboot_wizard_completed === true ||
                idData?.identity?.firstboot_wizard_completed === true;
              if (completed) {
                addLog(`✅ Appliance identity & TLS reload verified active!`, 'success');
                setExecutionStatus('success');
                if (onSuccess) onSuccess();
                fetchStatus();
                return 'success';
              }
            } else {
              const stRes = await fetch('/api/v1/system/status', { credentials: 'include' });
              if (stRes.ok) {
                const stData = await stRes.json();
                const completed =
                  stData?.firstboot_wizard_completed === true ||
                  stData?.identity?.firstboot_wizard_completed === true;
                if (completed) {
                  addLog(`✅ Appliance identity & TLS reload verified active!`, 'success');
                  setExecutionStatus('success');
                  if (onSuccess) onSuccess();
                  fetchStatus();
                  return 'success';
                }
              }
            }
          } catch {
            // Continue polling while Caddy finishes reloading
          }
        }
      }
      setExecutionStatus('failed');
      addLog(`⚠️ Timed out waiting for background job ${jobId}.`, 'error');
      return 'failed';
    },
    [fetchStatus]
  );

  const consumeJobSseStream = useCallback(
    async (
      res: Response,
      addLog: AddLogFn,
      onSuccess?: () => void,
      wizardActive: boolean = false
    ): Promise<{ completedCleanly: boolean; activeJobId: string }> => {
      if (!res.body) throw new Error('Response body is null');

      let activeJobId = res.headers.get('X-Job-ID') || '';
      const reader = res.body.getReader();
      const decoder = new TextDecoder();
      let buffer = '';
      let completedCleanly = false;

      try {
        while (true) {
          const { value, done } = await reader.read();
          if (done) break;

          // SSE frames are delimited by blank lines (`\n\n`). Carry trailing partial chunks
          // in `buffer` across TCP/stream reads so split JSON lines never fail to parse.
          buffer += decoder.decode(value, { stream: true });
          const lines = buffer.split('\n\n');
          buffer = lines.pop() || '';

          for (const line of lines) {
            if (line.startsWith('data: ')) {
              try {
                const payload = JSON.parse(line.slice(6));
                if (payload.job_id && !activeJobId) {
                  activeJobId = String(payload.job_id);
                }
                if (payload.type === 'log') {
                  addLog(payload.line, 'log');
                } else if (payload.type === 'start') {
                  addLog(
                    wizardActive ? `⚙️ Executing: ${payload.cmd}` : `⚙️ Command launched: ${payload.cmd}`,
                    'info'
                  );
                } else if (payload.type === 'complete') {
                  completedCleanly = true;
                  if (payload.exit_code === 0) {
                    addLog(
                      wizardActive
                        ? `✅ Superuser account, unit identity, hostname, Gitea repo, mailboxes, and TLS configured!`
                        : `✅ Operation completed successfully (exit code 0).`,
                      'success'
                    );
                    setExecutionStatus('success');
                    if (onSuccess) onSuccess();
                  } else {
                    addLog(
                      wizardActive
                        ? `❌ Setup exited with code ${payload.exit_code}.`
                        : `❌ Operation exited with error code ${payload.exit_code}.`,
                      'error'
                    );
                    setExecutionStatus('failed');
                  }
                } else if (payload.type === 'error') {
                  completedCleanly = true;
                  addLog(`⚠️ Error: ${payload.line}`, 'error');
                  setExecutionStatus('failed');
                }
              } catch {
                addLog(line.slice(6));
              }
            }
          }
        }
      } catch (streamErr: unknown) {
        if (!completedCleanly && (activeJobId || !wizardActive)) {
          await pollJobUntilComplete(activeJobId || 'latest', addLog, onSuccess, wizardActive);
          return { completedCleanly: true, activeJobId };
        }
        throw streamErr;
      }

      if (!completedCleanly && activeJobId) {
        await pollJobUntilComplete(activeJobId, addLog, onSuccess, wizardActive);
        return { completedCleanly: true, activeJobId };
      }

      return { completedCleanly, activeJobId };
    },
    [pollJobUntilComplete]
  );

  const runStreamedJob = useCallback(
    async (
      endpoint: string,
      bodyPayload: Record<string, unknown>,
      initialBanner: string,
      onSuccess?: () => void
    ) => {
      onActivateJobConsole();
      setExecutionStatus('running');

      const startTimestamp = new Date().toLocaleTimeString();
      setLogs([
        {
          id: 1,
          timestamp: startTimestamp,
          text: initialBanner,
          type: 'info',
        },
      ]);

      let logCounter = 2;
      const addLog: AddLogFn = (text, type = 'log') => {
        const ts = new Date().toLocaleTimeString();
        setLogs((prev) => [...prev, { id: logCounter++, timestamp: ts, text, type }]);
      };

      const headers: Record<string, string> = { 'Content-Type': 'application/json' };
      let effectiveCsrf = csrfToken;
      if (!effectiveCsrf) {
        effectiveCsrf = await fetchCsrfToken();
      }
      if (effectiveCsrf) headers['X-CSRF-Token'] = effectiveCsrf;

      let activeJobId = '';
      let completedCleanly = false;

      try {
        let res = await fetch(endpoint, {
          method: 'POST',
          headers,
          credentials: 'include',
          body: JSON.stringify(bodyPayload),
        });

        if (res.status === 403) {
          const refreshed = await fetchCsrfToken();
          if (refreshed) {
            headers['X-CSRF-Token'] = refreshed;
            res = await fetch(endpoint, {
              method: 'POST',
              headers,
              credentials: 'include',
              body: JSON.stringify(bodyPayload),
            });
          }
        }

        if (res.status === 409) {
          try {
            const conflictData = await res.json();
            if (conflictData?.active_job_id) {
              addLog(`ℹ️ Attaching to active background job ${conflictData.active_job_id}...`, 'info');
              await pollJobUntilComplete(conflictData.active_job_id, addLog, onSuccess);
              return;
            }
          } catch {}
        }

        if (!res.ok) {
          let errorDetail = res.statusText;
          try {
            const errData = await res.json();
            if (errData && errData.detail) errorDetail = errData.detail;
          } catch {}
          throw new Error(`HTTP ${res.status}: ${errorDetail}`);
        }

        activeJobId = res.headers.get('X-Job-ID') || '';
        const outcome = await consumeJobSseStream(res, addLog, onSuccess, false);
        completedCleanly = outcome.completedCleanly;
        activeJobId = outcome.activeJobId || activeJobId;

        fetchStatus();
      } catch (err: unknown) {
        const errMsg = err instanceof Error ? err.message : String(err);
        if (!completedCleanly && /failed to fetch|network|load failed/i.test(errMsg)) {
          try {
            const probeRes = await fetch(`/api/v1/system/jobs/${activeJobId || 'latest'}`, {
              credentials: 'include',
            });
            if (probeRes.ok) {
              const probeJob = await probeRes.json();
              if (probeJob?.id && (probeJob.status === 'running' || activeJobId)) {
                await pollJobUntilComplete(probeJob.id, addLog, onSuccess);
                return;
              }
            }
          } catch {}
        }
        if (import.meta.env.DEV) {
          addLog(`[Local Simulation Mode: ${errMsg}]`, 'info');
          await new Promise((r) => setTimeout(r, 500));
          addLog(`[INFO] Executing ${endpoint} with pre-flight backup snapshot...`, 'log');
          await new Promise((r) => setTimeout(r, 600));
          addLog(`[SUCCESS] Operation verified cleanly on all planes.`, 'success');
          setExecutionStatus('success');
          if (onSuccess) onSuccess();
        } else {
          setExecutionStatus('failed');
          addLog(`❌ Execution failed: ${errMsg}`, 'error');
        }
      }
    },
    [consumeJobSseStream, csrfToken, fetchCsrfToken, fetchStatus, onActivateJobConsole, pollJobUntilComplete]
  );

  const handleCopyLogs = useCallback(() => {
    const logLines = logs.map((l) => `[${l.timestamp}] ${l.text}`);
    const entryLines = consoleEntries.map((e) => `[${e.timestamp}] ${e.text}`);
    const text = [...logLines, ...entryLines].join('\n');
    navigator.clipboard.writeText(text);
    setCopiedLogs(true);
    if (copyTimerRef.current !== null) {
      window.clearTimeout(copyTimerRef.current);
    }
    copyTimerRef.current = window.setTimeout(() => {
      copyTimerRef.current = null;
      setCopiedLogs(false);
    }, 2000);
  }, [consoleEntries, logs]);

  const handleClearLogs = useCallback(() => {
    setLogs([]);
    setConsoleEntries([]);
    setExecutionStatus('idle');
  }, []);

  return {
    logs,
    setLogs,
    consoleEntries,
    setConsoleEntries,
    executionStatus,
    setExecutionStatus,
    copiedLogs,
    handleCopyLogs,
    handleClearLogs,
    pollJobUntilComplete,
    consumeJobSseStream,
    runStreamedJob,
  };
}
