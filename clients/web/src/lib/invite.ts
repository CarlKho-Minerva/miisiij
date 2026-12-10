// Invitation links:
//   https://<server>/i/<code>#<inviter user id>            one person
//   https://<server>/i/<code>#<inviter user id>.<token>    a family group (the QR code)
// The part after # never goes to the server.

export interface ParsedInvite {
  code: string;
  inviter: string | null;
  /** Present for a group invitation: asks to be let into that group. */
  token: string | null;
  server: string | null;
}

/** Splits a link's fragment into the inviter's user id and the group token. */
export function parseFragment(fragment: string): { inviter: string | null; token: string | null } {
  const f = fragment.replace(/^#/, "").trim();
  const m = f.match(/^(u[a-z0-9]+)(?:\.([A-Za-z0-9_-]+))?$/);
  return m ? { inviter: m[1], token: m[2] ?? null } : { inviter: null, token: null };
}

/** Reads an invitation link or a bare code. */
export function parseInvite(text: string): ParsedInvite | null {
  const t = text.trim();
  if (!t) return null;
  const m = t.match(/^(?:(https?:\/\/[^/\s]+)|([a-z0-9.-]+(?::\d+)?))?\/i\/([A-Za-z0-9_-]+)(#\S*)?\s*$/i);
  if (m) {
    const server = m[1] ?? (m[2] ? `https://${m[2]}` : null);
    const { inviter, token } = parseFragment(m[4] ?? "");
    return { code: m[3], inviter, token, server };
  }
  if (/^[A-Za-z0-9_-]{6,64}$/.test(t)) return { code: t, inviter: null, token: null, server: null };
  return null;
}

/** iPhone and iPad Safari (iPadOS reports itself as a Mac with touch). */
export function isAppleMobile(ua: string = navigator.userAgent, touchPoints: number = navigator.maxTouchPoints ?? 0): boolean {
  return /iPhone|iPad|iPod/.test(ua) || (/Macintosh/.test(ua) && touchPoints > 1);
}

export const APP_STORE_URL = "https://apps.apple.com/app/id6845294234";
