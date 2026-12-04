import { useState, useCallback, useEffect, useRef } from 'react';
import { ThinSpine } from './components/ThinSpine';
import { SubsystemsDrawer } from './components/SubsystemsDrawer';
import { ViewportFrame } from './components/ViewportFrame';
import { UserProfileModal } from './components/UserProfileModal';
import { SystemManager } from './components/SystemManager';
import { SUBSYSTEMS } from './data/subsystems';
import { useHotkeys } from './hooks/useHotkeys';
import { CheckCircle2, RefreshCw } from 'lucide-react';
import { AuthenticatedUser, DEFAULT_USER, fetchAuthenticatedUser } from './types/user';

const LEGACY_KEY_MAP: Record<string, string> = {
  comms: 'mail',
  users: 'auth',
  security: 'gateway',
  trace: 'telemetry',
  network: 'egress',
  console: 'editor',
};

/**
 * Resolve which subsystem tab should be active on initial load.
 *
 * Priority: URL hash (`#system`, including legacy `#comms` aliases) takes precedence over
 * path prefixes (`/system`, `/editor`, `/mail`, ...), defaulting to `mail`.
 */
const getInitialKey = (): string => {
  if (typeof window === 'undefined') return 'mail';
  const path = window.location.pathname.replace(/\/$/, '');
  const hash = window.location.hash.replace(/^#/, '');
  if (hash) {
    if (SUBSYSTEMS[hash]) return hash;
    if (LEGACY_KEY_MAP[hash] && SUBSYSTEMS[LEGACY_KEY_MAP[hash]]) return LEGACY_KEY_MAP[hash];
  }
  if (path === '/system') return 'system';
  if (path === '/docs') return 'help';
  if (path === '/editor') return 'editor';
  if (path === '/git' || path.startsWith('/git/')) return 'git';
  if (path === '/mail' || path.startsWith('/mail/') || path === '/kurrier') return 'mail';
  if (path === '/proxy' || path.startsWith('/proxy/ui')) return 'gateway';
  if (path === '/efw') return 'egress';
  if (path === '/langfuse' || path === '/lens') return 'telemetry';
  if (path === '/auth' || path.startsWith('/auth/if')) return 'auth';
  return 'mail';
};

export function App() {
  const [activeKey, setActiveKey] = useState<string>(getInitialKey);
  const [drawerOpen, setDrawerOpen] = useState<boolean>(false);
  const [profileModalOpen, setProfileModalOpen] = useState<boolean>(false);
  const [toastMessage, setToastMessage] = useState<string | null>(null);
  const [user, setUser] = useState<AuthenticatedUser>(DEFAULT_USER);
  const [customUrls, setCustomUrls] = useState<Record<string, string>>({});
  const [hasUpdateAvailable, setHasUpdateAvailable] = useState<boolean>(false);
  const toastTimerRef = useRef<number | null>(null);

  // Live mode is enabled by default across all hosts (localhost, LAN IPs, custom domains)
  // Mock mode is only active when explicitly requested via ?mock=true
  const isMockMode = typeof window !== 'undefined' && window.location.search.includes('mock=true');
  const isDevWizardPreview =
    import.meta.env.DEV &&
    typeof window !== 'undefined' &&
    (window.location.search.includes('wizard=userdata') || window.location.search.includes('wizard=standard'));
  const isLiveHost = !isMockMode;
  const [wizardGate, setWizardGate] = useState<'checking' | 'required' | 'completed'>(
    isDevWizardPreview ? 'required' : isMockMode || import.meta.env.DEV ? 'completed' : 'checking'
  );

  // Enforce obsidian dark theme across appliance and same-origin frames
  useEffect(() => {
    try {
      localStorage.setItem('theme', 'dark');
      document.documentElement.classList.add('dark');
      document.documentElement.setAttribute('data-theme', 'dark');
      document.documentElement.style.colorScheme = 'dark';
    } catch (err: unknown) {
      console.debug('[App] Failed persisting dark theme preference:', err);
    }
  }, []);

  // Gate the entire Portal on First-Boot Setup Wizard completion (#333).
  // Polls up to 30 × 1s during cold boot so the Portal waits gracefully while the host
  // System API daemon finishes starting up before deciding whether to show the wizard.
  useEffect(() => {
    if (isDevWizardPreview) {
      setWizardGate('required');
      return;
    }
    if (isMockMode) {
      setWizardGate('completed');
      return;
    }
    let cancelled = false;
    let attempts = 0;

    const checkWizardState = async () => {
      while (!cancelled && attempts < 30) {
        attempts += 1;
        try {
          const identRes = await fetch('/api/v1/system/identity', { credentials: 'include' });
          if (identRes.ok) {
            const ident = await identRes.json();
            if (cancelled) return;
            if (ident && ident.firstboot_wizard_completed === false) {
              setWizardGate('required');
            } else {
              setWizardGate('completed');
            }
            return;
          }
          const res = await fetch('/api/v1/system/status', { credentials: 'include' });
          if (res.ok) {
            const data = await res.json();
            if (cancelled) return;
            if (data && typeof data.overall_update_available === 'boolean') {
              setHasUpdateAvailable(data.overall_update_available);
            }
            if (data && (data.telemetry_backend === 'lens' || data.langfuse_enabled === false)) {
              setCustomUrls((prev) => ({ ...prev, telemetry: '/proxy/ui/?page=lens' }));
            }
            if (data && data.firstboot_wizard_completed === false) {
              setWizardGate('required');
            } else {
              setWizardGate('completed');
            }
            return;
          }
        } catch {
          // System API may still be warming up on first boot
        }
        await new Promise((r) => setTimeout(r, 1000));
      }
      if (!cancelled) {
        setWizardGate('completed');
      }
    };

    checkWizardState();
    return () => {
      cancelled = true;
    };
  }, [isDevWizardPreview, isMockMode]);

  // Keep OS update badge synchronized with System API & SystemManager updates via custom DOM event bridge
  useEffect(() => {
    if (isMockMode) return;
    fetch('/api/v1/system/status', { credentials: 'include' })
      .then((res) => (res.ok ? res.json() : null))
      .then((data) => {
        if (data && typeof data.overall_update_available === 'boolean') {
          setHasUpdateAvailable(data.overall_update_available);
        }
        if (data && (data.telemetry_backend === 'lens' || data.langfuse_enabled === false)) {
          setCustomUrls((prev) => ({ ...prev, telemetry: '/proxy/ui/?page=lens' }));
        }
      })
      .catch(() => {});

    const handleSystemStatusEvent = (ev: Event) => {
      const detail = (ev as CustomEvent<{ overall_update_available?: boolean }>).detail;
      if (detail && typeof detail.overall_update_available === 'boolean') {
        setHasUpdateAvailable(detail.overall_update_available);
      }
    };
    window.addEventListener('brainsos:system-status', handleSystemStatusEvent);
    return () => {
      window.removeEventListener('brainsos:system-status', handleSystemStatusEvent);
    };
  }, [isMockMode]);

  // Fetch real authenticated user identity from Authentik API (with System API fallback) once wizard is completed
  useEffect(() => {
    if (wizardGate !== 'completed') return;
    const controller = new AbortController();
    fetchAuthenticatedUser(controller.signal).then((fetched) => {
      if (fetched) setUser(fetched);
    });
    return () => controller.abort();
  }, [wizardGate]);

  useEffect(() => {
    return () => {
      if (toastTimerRef.current !== null) {
        window.clearTimeout(toastTimerRef.current);
      }
    };
  }, []);

  const showToast = useCallback((msg: string) => {
    setToastMessage(msg);
    if (toastTimerRef.current !== null) {
      window.clearTimeout(toastTimerRef.current);
    }
    toastTimerRef.current = window.setTimeout(() => {
      toastTimerRef.current = null;
      setToastMessage((current) => (current === msg ? null : current));
    }, 2200);
  }, []);

  const handleSelectSubsystem = useCallback((key: string) => {
    if (SUBSYSTEMS[key]) {
      setActiveKey(key);
      try {
        const p = window.location.pathname;
        if (p === '/' || p === '' || p === '/index.html') {
          window.history.replaceState(null, '', `#${key}`);
        }
      } catch (err: unknown) {
        console.debug('[App] Failed updating URL hash:', err);
      }
      // Clear any transient per-tab URL override (e.g. Profile Settings inside `auth`)
      // when explicitly re-selecting a subsystem so the canonical entry URL loads.
      setCustomUrls((prev) => {
        if (!prev[key]) return prev;
        const next = { ...prev };
        delete next[key];
        return next;
      });
      showToast(`Switched to ${SUBSYSTEMS[key].title}`);
    }
  }, [showToast]);

  const handleOpenProfileSettings = useCallback(() => {
    setProfileModalOpen(false);
    setDrawerOpen(false);
    setCustomUrls((prev) => ({
      ...prev,
      auth: '/if/flow/default-user-settings-flow/?next=/if/flow/default-user-settings-flow/',
    }));
    setActiveKey('auth');
    try {
      const p = window.location.pathname;
      if (p === '/' || p === '' || p === '/index.html') {
        window.history.replaceState(null, '', '#auth');
      }
    } catch (err: unknown) {
      console.debug('[App] Failed updating URL hash for settings:', err);
    }
    showToast('Opened Profile Settings');
  }, [showToast]);

  const handleToggleDrawer = useCallback(() => {
    setDrawerOpen((prev) => !prev);
  }, []);

  const handleCloseDrawer = useCallback(() => {
    setDrawerOpen(false);
  }, []);

  const handleToggleProfile = useCallback(() => {
    setProfileModalOpen((prev) => !prev);
  }, []);

  const handleCloseProfile = useCallback(() => {
    setProfileModalOpen(false);
  }, []);

  const handleToggleFullscreen = useCallback(() => {
    if (!document.fullscreenElement) {
      document.documentElement.requestFullscreen().catch(() => {});
      showToast('Full Screen Mode (F11)');
    } else {
      if (document.exitFullscreen) {
        document.exitFullscreen();
      }
    }
  }, [showToast]);

  useHotkeys({
    onSelectSubsystem: handleSelectSubsystem,
    onToggleDrawer: handleToggleDrawer,
    onCloseDrawer: handleCloseDrawer,
    drawerOpen,
    onToggleFullscreen: handleToggleFullscreen,
    onToggleProfile: handleToggleProfile,
    onCloseProfile: handleCloseProfile,
    profileOpen: profileModalOpen,
  });

  const activeSubsystem = SUBSYSTEMS[activeKey] || SUBSYSTEMS.mail || SUBSYSTEMS.editor;

  if (wizardGate === 'checking') {
    return (
      <div className="w-screen h-screen flex flex-col items-center justify-center bg-[#07090E] text-slate-200 font-mono select-none">
        <div className="flex items-center gap-3 px-5 py-3.5 rounded-2xl bg-[#0D111A] border border-white/10 shadow-2xl">
          <RefreshCw className="w-4 h-4 text-[#00f2fe] animate-spin" />
          <span className="text-xs text-slate-300">Connecting to brainsOS Appliance...</span>
        </div>
      </div>
    );
  }

  if (wizardGate === 'required') {
    return (
      <div className="w-screen h-screen bg-[#07090E] overflow-y-auto antialiased selection:bg-[#00f2fe] selection:text-black">
        <SystemManager standaloneWizard={true} />
      </div>
    );
  }

  return (
    <div className="w-screen h-screen flex relative antialiased selection:bg-[#00f2fe] selection:text-black overflow-hidden bg-[#07090E]">
      {/* 1. Thin Spine (56px) with User Account trigger */}
      <ThinSpine
        activeKey={activeKey}
        onSelectSubsystem={handleSelectSubsystem}
        onToggleDrawer={handleToggleDrawer}
        onToggleFullscreen={handleToggleFullscreen}
        onOpenProfile={() => setProfileModalOpen(true)}
        isProfileOpen={profileModalOpen}
        user={user}
        hasUpdateAvailable={hasUpdateAvailable}
      />

      {/* 2. Slide-Over Frosted Glass HUD Drawer */}
      <SubsystemsDrawer
        isOpen={drawerOpen}
        onClose={handleCloseDrawer}
        onSelectSubsystem={handleSelectSubsystem}
        onOpenProfile={() => setProfileModalOpen(true)}
        user={user}
      />

      {/* 3. Full-Bleed 100% iFrame Viewport Area */}
      <ViewportFrame
        subsystem={activeSubsystem}
        useLiveUrl={isLiveHost}
        customUrls={customUrls}
      />

      {/* 4. Google-Style User Account & SSO Session Popout */}
      <UserProfileModal
        isOpen={profileModalOpen}
        onClose={handleCloseProfile}
        user={user}
        onOpenSettings={handleOpenProfileSettings}
      />

      {/* Toast Notification */}
      {toastMessage && (
        <div
          id="toast"
          className="fixed bottom-6 right-6 z-50 bg-[#111622] border border-[#00f2fe]/40 px-5 py-2.5 rounded-xl shadow-2xl text-xs font-mono text-white flex items-center gap-2.5 animate-in fade-in"
          role="status"
        >
          <CheckCircle2 className="w-4 h-4 text-[#00f2fe]" />
          <span>{toastMessage}</span>
        </div>
      )}
    </div>
  );
}

export default App;
