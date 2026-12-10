// Per-call technical records, kept on this device. The sanitiser below is
// the single gate every record passes through before it is stored, shown,
// saved or sent: it keeps only known fields with numeric or enumerated
// values. Message text, names, user and device ids, device labels, room
// names, keys, tokens and free-form strings cannot get through it.

export const EVENT_TYPES = [
  "connecting",
  "connected",
  "reconnecting",
  "signal_reconnecting",
  "reconnected",
  "disconnected",
  "participant_joined",
  "participant_left",
  "key_rotated",
  "device_changed",
  "device_lost",
  "route_changed",
  "track_failed",
  "track_republished",
  "mic_blocked",
  "mic_silent",
  "peer_cannot_hear",
  "screen_share_started",
  "screen_share_stopped",
  "camera_on",
  "protection_up",
  "path_stalled",
  "protection_down",
  "camera_off",
  "muted",
  "unmuted",
  "encryption_error",
  "error",
] as const;
export type DiagEventType = (typeof EVENT_TYPES)[number];

/** Device categories. Never the label the browser gives, which can contain a name. */
export const DEVICE_KINDS = ["default", "built_in", "bluetooth", "usb", "headset", "virtual", "other", "none"] as const;
export type DeviceKind = (typeof DEVICE_KINDS)[number];

export const ERROR_NAMES = [
  "NotAllowedError",
  "NotFoundError",
  "NotReadableError",
  "OverconstrainedError",
  "AbortError",
  "SecurityError",
  "TypeError",
  "ConnectionError",
  "MediaDeviceFailure",
  "EncryptionError",
  "NegotiationError",
  "UnexpectedConnectionState",
  "Other",
] as const;

const CANDIDATES = ["host", "srflx", "prflx", "relay", "unknown"] as const;
const PROTOCOLS = ["udp", "tcp", "unknown"] as const;
const VERDICTS = ["good", "fair", "poor", "failed", "short"] as const;
const OUTCOMES = ["hangup", "remote_hangup", "declined", "missed", "elsewhere", "failed", "network", "unknown"] as const;
const MEDIA = ["audio", "video", "screen"] as const;

export interface DiagSample {
  /** Seconds since the call record started. */
  t: number;
  rtt: number | null;
  jitter: number | null;
  lossIn: number | null;
  lossOut: number | null;
  availOut: number | null;
  aIn: number | null;
  aOut: number | null;
  vIn: number | null;
  vOut: number | null;
  wOut: number | null;
  hOut: number | null;
  fpsOut: number | null;
  wIn: number | null;
  hIn: number | null;
  fpsIn: number | null;
  freezes: number;
  freezeSecs: number;
  concealed: number;
  local: (typeof CANDIDATES)[number];
  remote: (typeof CANDIDATES)[number];
  proto: (typeof PROTOCOLS)[number];
  level: number;
}

export interface DiagEvent {
  t: number;
  type: DiagEventType;
  /** For device events: which device and what kind. */
  media?: (typeof MEDIA)[number];
  device?: DeviceKind;
  /** For errors: the error's class name only. */
  error?: (typeof ERROR_NAMES)[number];
  /** For voice protection: the step it moved to, 0 to 3. */
  step?: number;
}

export interface CallRecord {
  v: 1;
  /** A random local id for this record, not the call's id. */
  id: string;
  /** Start time rounded down to the minute. */
  started: number;
  durationSecs: number;
  video: boolean;
  group: boolean;
  maxParticipants: number;
  e2ee: boolean;
  outcome: (typeof OUTCOMES)[number];
  setup: {
    connectMs: number | null;
    firstAudioMs: number | null;
    firstVideoMs: number | null;
  };
  reconnects: number;
  verdict: (typeof VERDICTS)[number];
  browser: { engine: "chromium" | "webkit" | "gecko" | "other"; mobile: boolean };
  samples: DiagSample[];
  events: DiagEvent[];
}

const MAX_SAMPLES = 3600; // two hours at one sample every two seconds
const MAX_EVENTS = 500;

function n(v: unknown, min = -1e9, max = 1e9): number | null {
  if (typeof v !== "number" || !Number.isFinite(v)) return null;
  return Math.round(Math.min(max, Math.max(min, v)) * 100) / 100;
}

function n0(v: unknown, min = 0, max = 1e9): number {
  return n(v, min, max) ?? 0;
}

function oneOf<T extends readonly string[]>(v: unknown, list: T, fallback: T[number]): T[number] {
  return typeof v === "string" && (list as readonly string[]).includes(v) ? (v as T[number]) : fallback;
}

function bool(v: unknown): boolean {
  return v === true;
}

function obj(v: unknown): Record<string, unknown> {
  return v && typeof v === "object" && !Array.isArray(v) ? (v as Record<string, unknown>) : {};
}

export function sanitizeSample(raw: unknown): DiagSample {
  const s = obj(raw);
  return {
    t: n0(s.t, 0, 1e7),
    rtt: n(s.rtt, 0, 1e5),
    jitter: n(s.jitter, 0, 1e5),
    lossIn: n(s.lossIn, 0, 100),
    lossOut: n(s.lossOut, 0, 100),
    availOut: n(s.availOut, 0, 1e6),
    aIn: n(s.aIn, 0, 1e6),
    aOut: n(s.aOut, 0, 1e6),
    vIn: n(s.vIn, 0, 1e6),
    vOut: n(s.vOut, 0, 1e6),
    wOut: n(s.wOut, 0, 10000),
    hOut: n(s.hOut, 0, 10000),
    fpsOut: n(s.fpsOut, 0, 240),
    wIn: n(s.wIn, 0, 10000),
    hIn: n(s.hIn, 0, 10000),
    fpsIn: n(s.fpsIn, 0, 240),
    freezes: n0(s.freezes, 0, 1e6),
    freezeSecs: n0(s.freezeSecs, 0, 1e7),
    concealed: n0(s.concealed, 0, 1e12),
    local: oneOf(s.local, CANDIDATES, "unknown"),
    remote: oneOf(s.remote, CANDIDATES, "unknown"),
    proto: oneOf(s.proto, PROTOCOLS, "unknown"),
    level: n0(s.level, 0, 4),
  };
}

export function sanitizeEvent(raw: unknown): DiagEvent | null {
  const e = obj(raw);
  if (typeof e.type !== "string" || !(EVENT_TYPES as readonly string[]).includes(e.type)) return null;
  const out: DiagEvent = { t: n0(e.t, 0, 1e7), type: e.type as DiagEventType };
  if (e.media !== undefined) out.media = oneOf(e.media, MEDIA, "audio");
  if (e.device !== undefined) out.device = oneOf(e.device, DEVICE_KINDS, "other");
  if (e.error !== undefined) out.error = oneOf(e.error, ERROR_NAMES, "Other");
  if (e.step !== undefined) out.step = n0(e.step, 0, 3);
  return out;
}

export function sanitizeRecord(raw: unknown): CallRecord {
  const r = obj(raw);
  const setup = obj(r.setup);
  const browser = obj(r.browser);
  const samples = Array.isArray(r.samples) ? r.samples.slice(-MAX_SAMPLES).map(sanitizeSample) : [];
  const events = Array.isArray(r.events)
    ? r.events
        .slice(-MAX_EVENTS)
        .map(sanitizeEvent)
        .filter((e): e is DiagEvent => e !== null)
    : [];
  const id = typeof r.id === "string" && /^[a-z0-9]{8,24}$/.test(r.id) ? r.id : randomRecordId();
  return {
    v: 1,
    id,
    started: Math.floor(n0(r.started, 0, 1e14) / 60_000) * 60_000,
    durationSecs: n0(r.durationSecs, 0, 1e7),
    video: bool(r.video),
    group: bool(r.group),
    maxParticipants: n0(r.maxParticipants, 0, 1000),
    e2ee: bool(r.e2ee),
    outcome: oneOf(r.outcome, OUTCOMES, "unknown"),
    setup: {
      connectMs: n(setup.connectMs, 0, 1e7),
      firstAudioMs: n(setup.firstAudioMs, 0, 1e7),
      firstVideoMs: n(setup.firstVideoMs, 0, 1e7),
    },
    reconnects: n0(r.reconnects, 0, 1e5),
    verdict: oneOf(r.verdict, VERDICTS, "fair"),
    browser: {
      engine: oneOf(browser.engine, ["chromium", "webkit", "gecko", "other"] as const, "other"),
      mobile: bool(browser.mobile),
    },
    samples,
    events,
  };
}

export function randomRecordId(): string {
  const b = crypto.getRandomValues(new Uint8Array(8));
  return Array.from(b, (x) => x.toString(36).padStart(2, "0")).join("").slice(0, 16);
}

/** A device's kind from its browser label, without keeping the label. */
export function deviceKind(label: string | undefined, deviceId?: string): DeviceKind {
  if (deviceId === "default" || deviceId === "communications") return "default";
  if (!label) return "other";
  const l = label.toLowerCase();
  if (/airpods|bluetooth|beats|bose|sony wh|buds|jabra|hands-free|\bbt\b/.test(l)) return "bluetooth";
  if (/built-?in|macbook|internal|facetime|integrated/.test(l)) return "built_in";
  if (/usb/.test(l)) return "usb";
  if (/headset|headphone|earphone/.test(l)) return "headset";
  if (/virtual|blackhole|loopback|soundflower|obs|fake/.test(l)) return "virtual";
  return "other";
}

/** A one-line verdict on a finished call. */
export function verdictOf(rec: Pick<CallRecord, "samples" | "durationSecs" | "outcome" | "reconnects">): CallRecord["verdict"] {
  if (rec.outcome === "failed") return "failed";
  if (rec.durationSecs < 10 || rec.samples.length < 3) return "short";
  const levels = rec.samples.map((s) => s.level).filter((l) => l > 0);
  if (!levels.length) return "failed";
  const avg = levels.reduce((a, b) => a + b, 0) / levels.length;
  const bad = levels.filter((l) => l <= 2).length / levels.length;
  if (avg >= 3.5 && bad < 0.05 && rec.reconnects === 0) return "good";
  if (avg >= 2.5 && bad <= 0.25) return "fair";
  return "poor";
}

export function verdictSentence(rec: CallRecord): string {
  const kind = rec.video ? "Video call" : "Call";
  const mins = Math.max(1, Math.round(rec.durationSecs / 60));
  const len = rec.durationSecs < 60 ? `${Math.round(rec.durationSecs)} seconds` : `${mins} minute${mins === 1 ? "" : "s"}`;
  switch (rec.verdict) {
    case "good":
      return `${kind}, ${len}. The connection was good the whole time.`;
    case "fair":
      return `${kind}, ${len}. Mostly fine, with some weak moments.`;
    case "poor":
      return `${kind}, ${len}. The connection was poor for much of the call.`;
    case "failed":
      return `${kind}. It did not connect.`;
    default:
      return `${kind}, ${len}. Too short to judge.`;
  }
}
