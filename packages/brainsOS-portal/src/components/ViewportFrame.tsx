import React, { useState, useRef } from 'react';
import { ExternalLink, RotateCw } from 'lucide-react';
import { Subsystem, SUBSYSTEMS } from '../data/subsystems';
import { HelpView } from './HelpView';
import { SubsystemIcon } from './SubsystemIcon';
import { SystemManager } from './SystemManager';

interface ViewportFrameProps {
  subsystem: Subsystem;
  useLiveUrl?: boolean;
  customUrls?: Record<string, string>;
}

type ScheduleTimerFn = (fn: () => void, delayMs: number) => number;

const AUTH_FLOW_PREFIXES = [
  '/if/flow/default-authentication-flow',
  '/flows/-/default/authentication',
  '/if/flow/default-invalidation-flow',
  '/flows/-/default/invalidation',
] as const;

/**
 * Self-heal transient ingress restarts (e.g. Caddy restarted by First-Boot Wizard's
 * `reload-env.sh` while the operator is already signed in).
 *
 * Same-Origin Policy mechanism: when an iframe lands on a browser error page
 * (`chrome-error://`) or cross-origin error surface, reading `contentWindow.location.href`
 * either returns blank/`chrome-error://` or throws a `SecurityError`. We catch that as a
 * transient failure and retry with linear backoff via `frameEl.dataset.retryCount`.
 */
function handleTransientErrorLoad(
  frameEl: HTMLIFrameElement,
  targetUrl: string,
  useLiveUrl: boolean,
  scheduleTimer: ScheduleTimerFn
): boolean {
  let landedOnErrorPage = false;
  try {
    const href = frameEl.contentWindow?.location?.href || '';
    landedOnErrorPage = href === '' || href.startsWith("chrome-error://");
  } catch (err: unknown) {
    console.debug('[ViewportFrame] Error checking iframe href (treating as transient load failure):', err);
    landedOnErrorPage = true;
  }

  if (landedOnErrorPage && useLiveUrl) {
    const attempts = Number(frameEl.dataset.retryCount || '0');
    if (attempts < 8) {
      frameEl.dataset.retryCount = String(attempts + 1);
      scheduleTimer(() => {
        if (frameEl.isConnected) {
          frameEl.src = targetUrl;
        }
      }, 1500 * (attempts + 1));
    }
    return true;
  }

  frameEl.dataset.retryCount = '0';
  return false;
}

/**
 * Break out of expired-IdP iframe redirects cleanly using a 60-second `sessionStorage`
 * cooldown guard (`brainsos:iframe-auth-redirect-at`).
 *
 * Why: When Authentik's IdP session expires while Caddy's outpost cookie is still valid,
 * a plain top-level reload would bounce straight back into the iframe flow (infinite loop).
 * Redirecting `window.top` once signs the operator back in and returns to the active tab;
 * if another redirect occurred within 60s, the operator can sign in inside the frame.
 */
function redirectTopWindowOnIframeAuth(win: Window): boolean {
  const iframePath = win.location?.pathname || '';
  if (!AUTH_FLOW_PREFIXES.some((prefix) => iframePath.startsWith(prefix))) {
    return false;
  }
  const guardKey = 'brainsos:iframe-auth-redirect-at';
  const last = Number(window.sessionStorage.getItem(guardKey) || '0');
  if (Date.now() - last > 60_000) {
    window.sessionStorage.setItem(guardKey, String(Date.now()));
    const back = `${window.location.pathname}${window.location.search}${window.location.hash}`;
    window.top?.location.assign(
      `/flows/-/default/authentication/?next=${encodeURIComponent(back)}`
    );
  }
  return true;
}

/**
 * Auto-click Langfuse's "brainsOS SSO" button on `/auth/sign-in` so operators don't
 * see an extra login screen after already authenticating at the Caddy perimeter.
 */
function scheduleLangfuseSsoClick(
  frameEl: HTMLIFrameElement,
  key: string,
  iframeSearch: string,
  scheduleTimer: ScheduleTimerFn
): void {
  const win = frameEl.contentWindow as (Window & { __brainsosLangfuseSsoClicked?: boolean }) | null;
  const doc = frameEl.contentDocument;
  if (!doc || !win || (key !== 'telemetry' && key !== 'trace') || iframeSearch.includes('error') || win.__brainsosLangfuseSsoClicked) {
    return;
  }

  let tries = 0;
  const tryClickSso = () => {
    if (!frameEl.isConnected) return;
    tries += 1;
    try {
      const curDoc = frameEl.contentDocument || doc;
      const curWin = (frameEl.contentWindow as (Window & { __brainsosLangfuseSsoClicked?: boolean }) | null) || win;
      const curPath = curWin?.location?.pathname || '';
      const curSearch = curWin?.location?.search || '';
      if (curSearch.includes('error') || curWin?.__brainsosLangfuseSsoClicked) {
        return;
      }
      if (curPath.startsWith('/auth/sign-in')) {
        const btns = Array.from(curDoc.querySelectorAll('button')) as HTMLButtonElement[];
        const ssoBtn = btns.find((b) => /brainsOS SSO|Authentik|SSO/i.test(b.textContent || ''));
        if (ssoBtn && !ssoBtn.disabled) {
          curWin.__brainsosLangfuseSsoClicked = true;
          ssoBtn.click();
          return;
        }
      }
      if (tries < 30) {
        scheduleTimer(tryClickSso, 200);
      }
    } catch (err: unknown) {
      console.debug('[ViewportFrame] Langfuse SSO poll interrupted:', err);
    }
  };
  scheduleTimer(tryClickSso, 200);
}

/**
 * Open a hidden same-origin iframe to complete OpenBao's OIDC authorization redirect
 * without triggering Chrome's popup blocker (which silently blocks `window.open()`
 * when called from a programmatic `.click()` without a direct user gesture).
 *
 * When Authentik redirects back to `/ui/vault/auth/<path>/oidc/callback?state=...&code=...`,
 * we forward the exact `{ source: 'oidc-callback', path, state, code, namespace }` message
 * to OpenBao's iframe window so OpenBao's native `exchangeOIDC` task finishes sign-in.
 */
function openHiddenOidcFrame(
  vaultWin: Window,
  authUrl: string,
  scheduleTimer: ScheduleTimerFn
): { closed: boolean; close: () => void } {
  const hiddenFrame = document.createElement('iframe');
  hiddenFrame.setAttribute('aria-hidden', 'true');
  hiddenFrame.tabIndex = -1;
  hiddenFrame.style.cssText = 'position:fixed;width:0;height:0;border:0;opacity:0;pointer-events:none;';

  const handle = {
    closed: false,
    close: () => {
      if (handle.closed) return;
      handle.closed = true;
      hiddenFrame.onload = null;
      hiddenFrame.remove();
    },
  };

  hiddenFrame.onload = () => {
    if (handle.closed) return;
    try {
      const loc = hiddenFrame.contentWindow?.location;
      if (!loc) return;
      const pathname = loc.pathname || '';
      if (AUTH_FLOW_PREFIXES.some((prefix) => pathname.startsWith(prefix))) {
        handle.close();
        return;
      }
      if (pathname.includes('/oidc/callback')) {
        const params = new URLSearchParams(loc.search || '');
        const state = params.get('state') || '';
        const code = params.get('code') || '';
        const namespace = params.get('namespace') || '';
        const pathMatch = pathname.match(/\/ui\/vault\/auth\/([^/]+)\/oidc\/callback/);
        const path = pathMatch ? decodeURIComponent(pathMatch[1]) : 'oidc';
        if (state && code) {
          vaultWin.postMessage(
            { source: 'oidc-callback', path, state, code, namespace },
            vaultWin.origin
          );
          scheduleTimer(() => handle.close(), 1500);
        } else {
          handle.close();
        }
      }
    } catch (err: unknown) {
      console.debug('[ViewportFrame] Hidden OpenBao OIDC frame load skipped:', err);
    }
  };

  hiddenFrame.src = authUrl;
  document.body.appendChild(hiddenFrame);
  // Safety net: close the hidden frame after 15s if OIDC stalls so OpenBao surfaces its normal button.
  scheduleTimer(() => handle.close(), 15_000);
  return handle;
}

/**
 * Seamlessly complete OpenBao's "Sign in with OIDC Provider" flow on `/ui/vault/auth`
 * so operators enter the Secrets Vault with zero extra clicks after Authentik login.
 * Temporarily shims `vaultWin.open("vaultOIDCWindow")` to a hidden same-origin iframe
 * so Chrome's popup blocker never interrupts automatic sign-in, with a 60s
 * `sessionStorage` cooldown (`brainsos:openbao-oidc-click-at`) to prevent loops.
 */
function scheduleOpenBaoOidcClick(
  frameEl: HTMLIFrameElement,
  key: string,
  iframeSearch: string,
  scheduleTimer: ScheduleTimerFn
): void {
  const win = frameEl.contentWindow as (Window & { __brainsosOpenBaoOidcClicked?: boolean }) | null;
  const doc = frameEl.contentDocument;
  if (!doc || !win || (key !== 'secrets' && key !== 'vault') || iframeSearch.includes('error') || win.__brainsosOpenBaoOidcClicked) {
    return;
  }

  const guardKey = 'brainsos:openbao-oidc-click-at';
  const lastClick = Number(window.sessionStorage.getItem(guardKey) || '0');
  if (Date.now() - lastClick < 60_000) {
    return;
  }

  let tries = 0;
  const tryClickOidc = () => {
    if (!frameEl.isConnected) return;
    tries += 1;
    try {
      const curDoc = frameEl.contentDocument || doc;
      const curWin = (frameEl.contentWindow as (Window & { __brainsosOpenBaoOidcClicked?: boolean }) | null) || win;
      const curPath = curWin?.location?.pathname || '';
      const curSearch = curWin?.location?.search || '';
      if (curSearch.includes('error') || curWin?.__brainsosOpenBaoOidcClicked) {
        return;
      }
      if (curPath.startsWith('/ui/vault/auth')) {
        const btns = Array.from(curDoc.querySelectorAll('button')) as HTMLButtonElement[];
        const oidcBtn = btns.find((b) => /Sign in with OIDC/i.test(b.textContent || ''));
        if (oidcBtn && !oidcBtn.disabled) {
          curWin.__brainsosOpenBaoOidcClicked = true;
          window.sessionStorage.setItem(guardKey, String(Date.now()));
          const origOpen = curWin.open.bind(curWin);
          let restored = false;
          const restoreOpen = () => {
            if (restored) return;
            restored = true;
            try {
              curWin.open = origOpen;
            } catch {
              // Ignore if iframe navigated away.
            }
          };
          curWin.open = ((url?: string | URL, target?: string, features?: string) => {
            if (target === 'vaultOIDCWindow' && url) {
              restoreOpen();
              return openHiddenOidcFrame(curWin, String(url), scheduleTimer) as unknown as Window;
            }
            return origOpen(url, target, features);
          }) as typeof curWin.open;
          scheduleTimer(restoreOpen, 5000);
          oidcBtn.click();
          return;
        }
      }
      if (tries < 30) {
        scheduleTimer(tryClickOidc, 200);
      }
    } catch (err: unknown) {
      console.debug('[ViewportFrame] OpenBao OIDC poll interrupted:', err);
    }
  };
  scheduleTimer(tryClickOidc, 250);
}

/** Apply obsidian dark-mode root classes and color-scheme hints to same-origin child iframes. */
function applyIframeDarkTheme(doc: Document): void {
  doc.documentElement.classList.add('dark');
  doc.documentElement.setAttribute('data-theme', 'dark');
  doc.documentElement.style.colorScheme = 'dark';
  doc.body?.classList.add('dark');
}

/**
 * Intercept `mailto:` links inside SOGo Webmail in the DOM capture phase so clicking an
 * email address opens SOGo's in-app composer instead of launching an external OS mail client.
 */
function bindSogoMailtoHandler(doc: Document, win: any, key: string): void {
  if ((key !== 'mail' && key !== 'comms') || win.__brainsosMailtoBound) {
    return;
  }
  win.__brainsosMailtoBound = true;
  doc.addEventListener(
    'click',
    (ev: MouseEvent) => {
      const target = ev.target as HTMLElement | null;
      const link = target?.closest
        ? (target.closest('a[href^="mailto:"], a[href^="MAILTO:"]') as HTMLAnchorElement | null)
        : null;
      if (!link) return;
      const href = link.getAttribute('href');
      if (!href || !/^mailto:/i.test(href)) return;

      link.removeAttribute('target');
      ev.preventDefault();
      ev.stopPropagation();
      if (typeof ev.stopImmediatePropagation === 'function') {
        ev.stopImmediatePropagation();
      }

      const synthEvent = {
        target: link,
        currentTarget: link,
        stopPropagation: () => {},
        preventDefault: () => {},
      };

      if (win.$messageController && typeof win.$messageController.newMessage === 'function') {
        win.$messageController.newMessage(synthEvent, href);
        return;
      }

      const mbCtrl = win.$mailboxController;
      if (mbCtrl?.account?.$newMessage && win.angular) {
        const bodyEl = win.angular.element(doc.body);
        const injector = bodyEl.injector?.();
        const scope = bodyEl.scope?.();
        if (injector) {
          const $mdDialog = injector.get('$mdDialog');
          const $q = injector.get('$q');
          mbCtrl.account.$newMessage({ mailto: href }).then((message: any) => {
            const onCompleteDeferred = $q.defer();
            $mdDialog.show({
              parent: bodyEl,
              targetEvent: ev,
              clickOutsideToClose: false,
              escapeToClose: false,
              templateUrl: 'UIxMailEditor',
              controller: 'MessageEditorController',
              controllerAs: 'editor',
              onComplete: (_s: any, el: any) => onCompleteDeferred.resolve(el),
              locals: {
                stateParent: scope,
                stateAccount: mbCtrl.account,
                stateMessage: message,
                onCompletePromise: () => onCompleteDeferred.promise,
              },
            });
          });
        }
      }
    },
    true
  );
}

export const ViewportFrame: React.FC<ViewportFrameProps> = ({
  subsystem,
  useLiveUrl = false,
  customUrls = {}
}) => {
  const iframeRefs = useRef<Record<string, HTMLIFrameElement | null>>({});
  const timersRef = useRef<Set<number>>(new Set());
  // Lazy-mount persistence: keep visited subsystem iframes mounted (CSS-hidden when inactive)
  // so switching tabs never discards unsaved editor buffers, mail drafts, or PTY scrollback.
  const [visitedKeys, setVisitedKeys] = useState<string[]>(() => [subsystem.id]);
  const [isRefreshing, setIsRefreshing] = useState(false);

  const scheduleTimer = React.useCallback<ScheduleTimerFn>((fn, delayMs) => {
    const id = window.setTimeout(() => {
      timersRef.current.delete(id);
      fn();
    }, delayMs);
    timersRef.current.add(id);
    return id;
  }, []);

  React.useEffect(() => {
    return () => {
      timersRef.current.forEach((id) => window.clearTimeout(id));
      timersRef.current.clear();
    };
  }, []);

  // Lazy-mount: Keep track of all visited subsystems so their iframes persist across tab changes
  React.useEffect(() => {
    setVisitedKeys((prev) => (prev.includes(subsystem.id) ? prev : [...prev, subsystem.id]));
  }, [subsystem.id]);

  const computeLiveUrl = (item: Subsystem, overrideUrl?: string) => {
    if (overrideUrl) return overrideUrl;
    if (typeof window === 'undefined') return item.route;
    const host = window.location.hostname;
    const proto = window.location.protocol;
    const port = window.location.port ? `:${window.location.port}` : '';

    if (item.id === 'secrets' || item.id === 'vault' || item.route.includes('/secrets')) {
      return `${proto}//${host}${port}/ui/vault/`;
    }
    if (item.id === 'telemetry' || item.id === 'trace' || item.route.includes('/langfuse')) {
      return `${proto}//${host}${port}/project/brainsos/sessions`;
    }
    if (item.id === 'gateway' || item.id === 'security' || item.route.includes('/proxy') || item.route.includes('/ui')) {
      return `${proto}//${host}${port}/sso/key/generate`;
    }
    return item.route;
  };

  const currentCustomUrl = customUrls[subsystem.id];
  const liveUrl = React.useMemo(
    () => computeLiveUrl(subsystem, currentCustomUrl),
    [subsystem, currentCustomUrl]
  );

  // Sync iframe src whenever active URL changes
  React.useEffect(() => {
    const frame = iframeRefs.current[subsystem.id];
    if (frame && useLiveUrl && liveUrl) {
      if (frame.src !== liveUrl && !frame.src.endsWith(liveUrl)) {
        frame.src = liveUrl;
      }
    }
  }, [subsystem.id, liveUrl, useLiveUrl]);

  // Branded full URL for the viewport header
  const displayUrl = React.useMemo(() => {
    if (typeof window === 'undefined') return currentCustomUrl || subsystem.route;
    const host = window.location.host;
    if (subsystem.id === 'help') {
      return `${host} • Knowledge Base`;
    }
    if (subsystem.id === 'system') {
      return `${host} • Operating System Control Center`;
    }
    if (currentCustomUrl) {
      if (currentCustomUrl.includes('default-user-settings-flow')) {
        return `${host}/if/flow/default-user-settings-flow/`;
      }
      return `${host}${currentCustomUrl.startsWith('/') ? '' : '/'}${currentCustomUrl}`;
    }
    if (subsystem.id === 'secrets' || subsystem.id === 'vault') {
      return `${host}/ui/vault/`;
    }
    if (subsystem.id === 'telemetry' || subsystem.id === 'trace') {
      return `${host}/project/brainsos/sessions`;
    }
    if (subsystem.id === 'gateway' || subsystem.id === 'security') {
      return `${host}/proxy/ui/usage/`;
    }
    if (subsystem.route.startsWith('/')) {
      return `${host}${subsystem.route}`;
    }
    return subsystem.route.replace(/^https?:\/\//, '');
  }, [subsystem, currentCustomUrl]);

  const handleRefresh = () => {
    setIsRefreshing(true);
    if (subsystem.id === 'help' || subsystem.id === 'system') {
      scheduleTimer(() => setIsRefreshing(false), 300);
      return;
    }
    const activeFrame = iframeRefs.current[subsystem.id];
    if (activeFrame) {
      if (useLiveUrl) {
        activeFrame.src = liveUrl;
      } else {
        activeFrame.srcdoc = `<!DOCTYPE html><html><head><meta charset="utf-8"><style>body{margin:0;padding:0;background:#0B0E14;overflow:hidden;}</style></head><body>${subsystem.previewHtml}</body></html>`;
      }
    }
    scheduleTimer(() => setIsRefreshing(false), 500);
  };

  const handleOpenExternal = () => {
    if (subsystem.id === 'help') {
      window.open('https://github.com/patternsatscale/brainsOS.ai#readme', '_blank');
      return;
    }
    window.open(useLiveUrl ? liveUrl : (currentCustomUrl || subsystem.route), '_blank');
  };

  return (
    <main className="flex-1 h-screen flex flex-col bg-[#07090E] relative overflow-hidden">
      {/* Ultra-Slim Subsystem Header Bar (h-10) */}
      <header className="h-10 px-4 border-b border-white/10 bg-[#0B0E14]/90 backdrop-blur-md flex items-center justify-between text-xs font-mono shrink-0 z-10 select-none">
        <div className="flex items-center gap-2.5">
          <SubsystemIcon id={subsystem.id} color={subsystem.color} className="w-4 h-4" />
          <span className="font-headline font-bold text-white tracking-tight">
            {currentCustomUrl && currentCustomUrl.includes('/settings')
              ? 'Profile Settings'
              : subsystem.title}
          </span>
          <span className="text-slate-600">•</span>
          <span className="text-slate-400 text-[11px] truncate max-w-xs sm:max-w-md">
            {displayUrl}
          </span>
        </div>

        <div className="flex items-center gap-2">
          {/* Reload button */}
          <button
            onClick={handleRefresh}
            className={`p-1 px-2 rounded-lg bg-white/5 hover:bg-white/15 border border-white/10 text-slate-400 hover:text-white transition-all text-xs flex items-center gap-1 ${
              isRefreshing ? 'opacity-50 pointer-events-none' : ''
            }`}
            title="Reload Viewport"
          >
            <RotateCw className={`w-3 h-3 ${isRefreshing ? 'animate-spin' : ''}`} />
          </button>

          {/* Open in Clean Tab */}
          <button
            onClick={handleOpenExternal}
            className="p-1 px-2.5 rounded-lg bg-white/5 hover:bg-white/15 border border-white/10 text-slate-400 hover:text-white transition-all text-xs flex items-center gap-1.5"
            title="Open in Clean Browser Tab"
          >
            <ExternalLink className="w-3 h-3" />
            <span className="text-[10px] hidden sm:inline">Open in New Tab</span>
          </button>
        </div>
      </header>

      {/* The Active 100% Full-Bleed Viewport Area (96%+ screen real estate) */}
      <div className="flex-1 w-full h-full relative overflow-hidden bg-[#090C12]">
        {visitedKeys.map((key) => {
          const isActive = key === subsystem.id;

          // Help / Documentation Viewport: Render native React Knowledge Base (zero iframe recursion)
          if (key === 'help') {
            return (
              <div
                key="help"
                className={`absolute inset-0 w-full h-full transition-opacity duration-150 ${
                  isActive
                    ? 'visible opacity-100 pointer-events-auto z-10'
                    : 'invisible opacity-0 pointer-events-none -z-10'
                }`}
              >
                <HelpView />
              </div>
            );
          }

          // System Manager Viewport: Render native React System Manager (zero iframe recursion)
          if (key === 'system') {
            return (
              <div
                key="system"
                className={`absolute inset-0 w-full h-full transition-opacity duration-150 ${
                  isActive
                    ? 'visible opacity-100 pointer-events-auto z-10'
                    : 'invisible opacity-0 pointer-events-none -z-10'
                }`}
              >
                <SystemManager />
              </div>
            );
          }

          const item = SUBSYSTEMS[key];
          if (!item) return null;
          const targetUrl = computeLiveUrl(item, customUrls[key]);

          return (
            <iframe
              key={key}
              ref={(el) => {
                iframeRefs.current[key] = el;
              }}
              id={isActive ? "subsystem-frame" : `subsystem-frame-${key}`}
              name={`subsystem-frame-${key}`}
              className={`absolute inset-0 w-full h-full border-0 block transition-opacity duration-150 ${
                isActive
                  ? 'visible opacity-100 pointer-events-auto z-10'
                  : 'invisible opacity-0 pointer-events-none -z-10'
              }`}
              title={`${item.title} Subsystem Viewport`}
              sandbox="allow-same-origin allow-scripts allow-forms allow-popups allow-modals"
              onLoad={(e) => {
                const frameEl = e.currentTarget;
                if (handleTransientErrorLoad(frameEl, targetUrl, useLiveUrl, scheduleTimer)) {
                  return;
                }
                try {
                  const doc = frameEl.contentDocument;
                  const win = frameEl.contentWindow;
                  if (win && redirectTopWindowOnIframeAuth(win)) {
                    return;
                  }
                  const iframeSearch = win?.location?.search || '';
                  scheduleLangfuseSsoClick(frameEl, key, iframeSearch, scheduleTimer);
                  scheduleOpenBaoOidcClick(frameEl, key, iframeSearch, scheduleTimer);
                  if (doc) {
                    applyIframeDarkTheme(doc);
                  }
                  if (doc && win) {
                    bindSogoMailtoHandler(doc, win, key);
                  }
                } catch (err: unknown) {
                  console.debug('[ViewportFrame] Cross-origin or detached iframe skipped during onLoad:', err);
                }
              }}
              src={useLiveUrl ? targetUrl : undefined}
              srcDoc={
                useLiveUrl
                  ? undefined
                  : `<!DOCTYPE html><html><head><meta charset="utf-8"><style>body{margin:0;padding:0;background:#0B0E14;overflow:hidden;}</style></head><body>${item.previewHtml}</body></html>`
              }
            />
          );
        })}
      </div>
    </main>
  );
};
