// Avatar colours, in order of first sight (design/tokens.md, "Avatars").
//
// Each browser profile keeps its own lasting list of who has which colour.
// The first time it sees a person (itself included) it gives them the
// least-used colour, taking the earliest in the order below when several are
// equally unused, and never changes it afterwards. So the first five people
// are terracotta, dusty blue, sage, clay rose and ochre, and a family of up to
// twelve never shows two people in one colour.
//
// The list is kept in localStorage, but never with raw user ids: each id is
// replaced by a salted hash, and the salt is random per browser profile.

export const AVATAR_COLORS = [
  "#B5654A", // terracotta
  "#6C8296", // dusty blue
  "#7D8B6A", // sage
  "#B87A78", // clay rose
  "#B0823A", // ochre
  "#7D5A66", // mulberry
  "#5F8A85", // verdigris
  "#9A4F3F", // brick
  "#7A7A45", // olive
  "#6E7480", // slate
  "#8C5A3C", // sienna
  "#5E7352", // moss
] as const;

const KEY = "miisiij.avatars.v1";

export interface KeyValue {
  getItem(key: string): string | null;
  setItem(key: string, value: string): void;
}

interface Saved {
  salt: string;
  /** salted hash -> colour index */
  map: Record<string, number>;
}

/** cyrb53: a fast 53-bit string hash. Salted, it hides which ids are listed. */
function hash(text: string): string {
  let h1 = 0xdeadbeef;
  let h2 = 0x41c6ce57;
  for (let i = 0; i < text.length; i++) {
    const c = text.charCodeAt(i);
    h1 = Math.imul(h1 ^ c, 2654435761);
    h2 = Math.imul(h2 ^ c, 1597334677);
  }
  h1 = Math.imul(h1 ^ (h1 >>> 16), 2246822507) ^ Math.imul(h2 ^ (h2 >>> 13), 3266489909);
  h2 = Math.imul(h2 ^ (h2 >>> 16), 2246822507) ^ Math.imul(h1 ^ (h1 >>> 13), 3266489909);
  return (4294967296 * (2097151 & h2) + (h1 >>> 0)).toString(36);
}

function randomSalt(): string {
  const b = new Uint8Array(16);
  crypto.getRandomValues(b);
  return [...b].map((x) => x.toString(16).padStart(2, "0")).join("");
}

export class AvatarColors {
  private saved: Saved;
  private counts: number[];

  constructor(private kv: KeyValue | null) {
    this.saved = this.load();
    this.counts = AVATAR_COLORS.map(() => 0);
    for (const i of Object.values(this.saved.map)) if (i >= 0 && i < AVATAR_COLORS.length) this.counts[i]++;
  }

  private load(): Saved {
    try {
      const raw = this.kv?.getItem(KEY);
      if (raw) {
        const s = JSON.parse(raw) as Saved;
        if (typeof s.salt === "string" && s.salt && s.map && typeof s.map === "object") return s;
      }
    } catch {
      /* unreadable: start a fresh list */
    }
    return { salt: randomSalt(), map: {} };
  }

  /** The colour index for a person, assigning one the first time. */
  index(personId: string): number {
    const k = hash(this.saved.salt + "\u0000" + personId);
    const have = this.saved.map[k];
    if (have !== undefined && have >= 0 && have < AVATAR_COLORS.length) return have;
    let best = 0;
    for (let i = 1; i < this.counts.length; i++) if (this.counts[i] < this.counts[best]) best = i;
    this.saved.map[k] = best;
    this.counts[best]++;
    try {
      this.kv?.setItem(KEY, JSON.stringify(this.saved));
    } catch {
      /* private mode or full: keep it for this session */
    }
    return best;
  }

  color(personId: string): string {
    return AVATAR_COLORS[this.index(personId)];
  }
}

let shared: AvatarColors | null = null;

/** The colour for a person in this browser profile. An empty id (someone not
 *  known yet) gets the first colour without being recorded. */
export function avatarColor(personId: string | null | undefined): string {
  if (!personId) return AVATAR_COLORS[0];
  if (!shared) shared = new AvatarColors(typeof localStorage !== "undefined" ? localStorage : null);
  return shared.color(personId);
}

/** Forget the list, for "start over on this device". */
export function resetAvatarColors() {
  shared = null;
}
