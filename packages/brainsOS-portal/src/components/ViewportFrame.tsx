import React, { useState, useRef } from 'react';
import {
  ExternalLink,
  RotateCw,
  Terminal,
  Mail,
  GitBranch,
  Shield,
  Network,
  Activity,
  Cpu,
  Users,
  KeyRound,
  HelpCircle
} from 'lucide-react';
import { Subsystem, SUBSYSTEMS } from '../data/subsystems';
import { HelpView } from './HelpView';
import { SystemManager } from './SystemManager';

interface ViewportFrameProps {
  subsystem: Subsystem;
  useLiveUrl?: boolean;
  customUrls?: Record<string, string>;
}

export const ViewportFrame: React.FC<ViewportFrameProps> = ({
  subsystem,
  useLiveUrl = false,
  customUrls = {}
}) => {
  const iframeRefs = useRef<Record<string, HTMLIFrameElement | null>>({});
  const [visitedKeys, setVisitedKeys] = useState<string[]>(() => [subsystem.id]);
  const [isRefreshing, setIsRefreshing] = useState(false);

  // Lazy-mount: Keep track of all visited subsystems so their iframes persist across tab changes
  React.useEffect(() => {
    setVisitedKeys((prev) => (prev.includes(subsystem.id) ? prev : [...prev, subsystem.id]));
  }, [subsystem.id]);

  const renderIcon = (id: string, color: string) => {
    const props = { className: "w-4 h-4", style: { color } };
    switch (id) {
      case 'editor':
      case 'console':
        return <Terminal {...props} />;
      case 'mail':
      case 'comms':
        return <Mail {...props} />;
      case 'git':
        return <GitBranch {...props} />;
      case 'gateway':
      case 'security':
        return <Shield {...props} />;
      case 'egress':
      case 'network':
        return <Network {...props} />;
      case 'secrets':
      case 'vault':
        return <KeyRound {...props} />;
      case 'telemetry':
      case 'trace':
        return <Activity {...props} />;
      case 'system':
        return <Cpu {...props} />;
      case 'auth':
      case 'users':
        return <Users {...props} />;
      case 'help':
        return <HelpCircle {...props} />;
      default:
        return <Terminal {...props} />;
    }
  };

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
      setTimeout(() => setIsRefreshing(false), 300);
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
    setTimeout(() => setIsRefreshing(false), 500);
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
          {renderIcon(subsystem.id, subsystem.color)}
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
                try {
                  const doc = e.currentTarget.contentDocument;
                  const win = e.currentTarget.contentWindow as any;
                  const iframePath = win?.location?.pathname || '';
                  const iframeSearch = win?.location?.search || '';
                  if (
                    iframePath.startsWith('/if/flow/default-authentication-flow') ||
                    iframePath.startsWith('/flows/-/default/authentication') ||
                    iframePath.startsWith('/if/flow/default-invalidation-flow') ||
                    iframePath.startsWith('/flows/-/default/invalidation')
                  ) {
                    window.top?.location.reload();
                    return;
                  }
                  if (
                    doc &&
                    win &&
                    (key === 'telemetry' || key === 'trace') &&
                    !iframeSearch.includes('error') &&
                    !win.__brainsosLangfuseSsoClicked
                  ) {
                    let tries = 0;
                    const tryClickSso = () => {
                      tries += 1;
                      try {
                        const curDoc = e.currentTarget?.contentDocument || doc;
                        const curWin = (e.currentTarget?.contentWindow as any) || win;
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
                          curWin.setTimeout(tryClickSso, 200);
                        }
                      } catch {}
                    };
                    win.setTimeout(tryClickSso, 200);
                  }
                  if (doc) {
                    doc.documentElement.classList.add('dark');
                    doc.documentElement.setAttribute('data-theme', 'dark');
                    doc.documentElement.style.colorScheme = 'dark';
                    doc.body?.classList.add('dark');
                  }
                  if (doc && win && (key === 'mail' || key === 'comms') && !win.__brainsosMailtoBound) {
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
                } catch {}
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
