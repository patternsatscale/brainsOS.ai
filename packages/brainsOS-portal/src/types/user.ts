export interface AuthenticatedUser {
  username: string;
  name: string;
  email: string;
  isSuperuser: boolean;
  lastLogin: string;
  avatarUrl?: string;
}

export const DEFAULT_USER: AuthenticatedUser = {
  username: 'admin',
  name: 'Appliance Administrator',
  email: 'admin@brainsos.ai',
  isSuperuser: true,
  lastLogin: 'Active SSO Session',
};

export const getInitials = (name?: string, username?: string): string => {
  const target = (name || username || 'AD').trim();
  const parts = target.split(/\s+/).filter(Boolean);
  if (parts.length >= 2) {
    return `${parts[0][0]}${parts[parts.length - 1][0]}`.toUpperCase();
  }
  if (target.length >= 2) {
    return target.substring(0, 2).toUpperCase();
  }
  return target.toUpperCase();
};

/**
 * Normalize either Authentik (`/api/v3/core/users/me/`) or System API (`/api/v1/system/me`)
 * user JSON shapes into a uniform `AuthenticatedUser` object.
 */
export function normalizeUserPayload(raw: unknown): AuthenticatedUser | null {
  if (!raw || typeof raw !== 'object') return null;
  const rec = raw as Record<string, unknown>;
  const u =
    rec.user && typeof rec.user === 'object'
      ? (rec.user as Record<string, unknown>)
      : rec;
  if (typeof u.username !== 'string' || !u.username.trim()) {
    return null;
  }
  const uname = u.username.trim();
  return {
    username: uname,
    name:
      typeof u.name === 'string' && u.name
        ? u.name
        : uname.toLowerCase() === 'admin'
          ? 'Appliance Administrator'
          : uname,
    email: typeof u.email === 'string' && u.email ? u.email : `${uname}@brainsos.ai`,
    isSuperuser: u.is_superuser !== undefined ? Boolean(u.is_superuser) : true,
    lastLogin: u.last_login
      ? new Date(String(u.last_login)).toLocaleString(undefined, {
          month: 'short',
          day: 'numeric',
          hour: '2-digit',
          minute: '2-digit',
        })
      : 'Active SSO Session',
    avatarUrl: typeof u.avatar === 'string' && u.avatar ? u.avatar : undefined,
  };
}

/**
 * Fetch the signed-in operator profile from Authentik, falling back to the local System API.
 *
 * `credentials: 'include'` ensures the browser attaches the `HttpOnly` Authentik session cookie
 * on same-origin API requests. Falls back to `/api/v1/system/me` when Authentik's v3 API is
 * unavailable (e.g. during local dev or outpost-only sessions).
 */
export async function fetchAuthenticatedUser(
  signal?: AbortSignal
): Promise<AuthenticatedUser | null> {
  try {
    const res = await fetch('/api/v3/core/users/me/', { credentials: 'include', signal });
    if (res.ok) {
      const parsed = normalizeUserPayload(await res.json());
      if (parsed) return parsed;
    }
    const fallbackRes = await fetch('/api/v1/system/me', { credentials: 'include', signal });
    if (fallbackRes.ok) {
      return normalizeUserPayload(await fallbackRes.json());
    }
  } catch (err: unknown) {
    if (err instanceof DOMException && err.name === 'AbortError') {
      return null;
    }
    console.debug('[auth] Failed fetching user profile:', err);
  }
  return null;
}
