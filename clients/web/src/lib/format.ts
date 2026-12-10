// Small formatting helpers. Plain words, sentence case.

const DAY = 86_400_000;

function startOfDay(ts: number): number {
  const d = new Date(ts);
  d.setHours(0, 0, 0, 0);
  return d.getTime();
}

/** "Today", "Yesterday", "Monday", or "3 March 2026". */
export function dayLabel(ts: number, now: number = Date.now()): string {
  const diff = Math.round((startOfDay(now) - startOfDay(ts)) / DAY);
  if (diff === 0) return "Today";
  if (diff === 1) return "Yesterday";
  const d = new Date(ts);
  if (diff > 1 && diff < 7) return d.toLocaleDateString(undefined, { weekday: "long" });
  const sameYear = d.getFullYear() === new Date(now).getFullYear();
  return d.toLocaleDateString(undefined, { day: "numeric", month: "long", ...(sameYear ? {} : { year: "numeric" }) });
}

export function sameDay(a: number, b: number): boolean {
  return startOfDay(a) === startOfDay(b);
}

export function clockTime(ts: number): string {
  return new Date(ts).toLocaleTimeString(undefined, { hour: "numeric", minute: "2-digit" });
}

/** Short time for the conversation list: a clock time today, else a day. */
export function listTime(ts: number, now: number = Date.now()): string {
  if (!ts) return "";
  if (sameDay(ts, now)) return clockTime(ts);
  const diff = Math.round((startOfDay(now) - startOfDay(ts)) / DAY);
  if (diff === 1) return "Yesterday";
  const d = new Date(ts);
  if (diff < 7) return d.toLocaleDateString(undefined, { weekday: "short" });
  return d.toLocaleDateString(undefined, { day: "numeric", month: "short" });
}

function plural(n: number, word: string): string {
  return `${n} ${word}${n === 1 ? "" : "s"}`;
}

/** A call or recording length in words: "4 minutes", "1 hour 5 minutes". */
export function durationWords(ms: number): string {
  const secs = Math.max(0, Math.round(ms / 1000));
  if (secs < 60) return secs <= 1 ? "less than a minute" : plural(secs, "second");
  const mins = Math.round(secs / 60);
  if (mins < 60) return plural(mins, "minute");
  const h = Math.floor(mins / 60);
  const m = mins % 60;
  return m ? `${plural(h, "hour")} ${plural(m, "minute")}` : plural(h, "hour");
}

/** "0:42", "12:03", "1:02:03" for timers and players. */
export function clockDuration(ms: number): string {
  const s = Math.max(0, Math.floor(ms / 1000));
  const h = Math.floor(s / 3600);
  const m = Math.floor((s % 3600) / 60);
  const sec = s % 60;
  const mm = h ? String(m).padStart(2, "0") : String(m);
  return `${h ? h + ":" : ""}${mm}:${String(sec).padStart(2, "0")}`;
}

/** Disappearing-message timer in words. */
export function timerWords(secs: number): string {
  if (secs <= 0) return "off";
  if (secs % 604_800 === 0) return plural(secs / 604_800, "week");
  if (secs % 86_400 === 0) return plural(secs / 86_400, "day");
  if (secs % 3600 === 0) return plural(secs / 3600, "hour");
  if (secs % 60 === 0) return plural(secs / 60, "minute");
  return plural(secs, "second");
}

export const TIMER_CHOICES = [0, 30, 300, 3600, 28_800, 86_400, 604_800, 2_419_200];

export function fileSize(bytes: number): string {
  if (bytes < 1024) return `${bytes} bytes`;
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(0)} KB`;
  if (bytes < 1024 * 1024 * 1024) return `${(bytes / 1024 / 1024).toFixed(1)} MB`;
  return `${(bytes / 1024 / 1024 / 1024).toFixed(2)} GB`;
}

export function initials(name: string): string {
  const parts = name.trim().split(/\s+/).filter(Boolean);
  if (!parts.length) return "?";
  const first = [...parts[0]][0] ?? "";
  const second = parts.length > 1 ? ([...parts[parts.length - 1]][0] ?? "") : "";
  return (first + second).toUpperCase();
}
