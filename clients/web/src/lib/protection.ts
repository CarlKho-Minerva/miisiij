// Voice protection: when the network gets weak, give video up step by step
// so the voice stays clear. Pure decision logic, driven by the Health
// samples; CallManager applies the steps. Hysteresis keeps it from flapping:
// it climbs after two bad samples in a row (and at most every 3 seconds, so
// a step has time to take effect), and comes down one step only after the
// link has been healthy for a sustained time that doubles each time the
// link turned bad again soon after a restore.
//
//   0  normal
//   1  incoming video pinned to the lowest layer at 15 fps; Opus at 24 kbit/s
//   2  also: what we publish is capped (lowest layer, 15 fps; screen share 2 fps)
//   3  incoming camera video paused; our own camera paused if the uplink is the problem
//   4  our own camera paused too: the link stayed congested with only audio coming in
//
// Coming down from 3 or 4 puts video back onto a link that just could not
// carry it, so those steps wait longer (20 s), and our own camera comes
// back only when the network says there is room to send it.
import type { Health } from "./stats";

export interface ProtectionState {
  step: number;
  badRun: number;
  healthySince: number | null;
  lastChange: number;
  rtts: number[];
  /** The link's own latency: a low percentile of this call's round trips.
   *  What matters is the queueing delay on top of it, not distance. */
  minRtt: number | null;
  history: number[];
  /** Times we climbed again within 30 s of coming down. */
  relapses: number[];
  lastRestore: number | null;
}

export interface ProtectionInput {
  now: number;
  health: Health;
  /** True while this device publishes camera or screen video. */
  sendingVideo: boolean;
}

export interface ProtectionDecision {
  step: number;
  changed: "up" | "down" | null;
  /** The uplink looks like the bottleneck (pause our own camera at step 3). */
  uplinkProblem: boolean;
  reason: "rtt" | "concealed" | "loss_out" | "uplink" | null;
}

export const RESTORE_MS = 10_000;
export const CLIMB_GAP_MS = 3_000;
export const WARMUP_FLOOR_MS = 500;

export function newProtection(now: number): ProtectionState {
  return { step: 0, badRun: 0, healthySince: null, lastChange: now, rtts: [], minRtt: null, history: [], relapses: [], lastRestore: null };
}

/** Called for samples that are not judged (no audio flowing: an outage). */
export function protectionPause(s: ProtectionState) {
  s.badRun = 0;
  s.healthySince = null;
}

export function restoreDelay(s: ProtectionState, now: number): number {
  const recent = s.relapses.filter((t) => now - t < 120_000).length;
  return Math.min(60_000, RESTORE_MS * 2 ** recent);
}

export function protectionStep(s: ProtectionState, input: ProtectionInput): ProtectionDecision {
  const { now, health: h, sendingVideo } = input;
  if (h.rttMs !== null) {
    s.rtts.push(h.rttMs);
    if (s.rtts.length > 3) s.rtts.shift();
    s.history.push(h.rttMs);
    if (s.history.length > 180) s.history.shift();
    // The 10th percentile, so one lucky sample on a jittery link does not
    // make every ordinary one look like a queue.
    const sorted = [...s.history].sort((a, b) => a - b);
    s.minRtt = sorted[Math.floor((sorted.length - 1) * 0.1)];
  }
  const rtt = h.rttMs;
  const avail = h.availableOutKbps;
  // Queueing delay: how far the round trip sits above this call's floor.
  // A long but steady link (600 ms to the other side of the world) is fine;
  // a queue that fills because video does not fit is not.
  // Until there are enough samples to know the link's floor, assume a
  // generous one (500 ms, a long intercontinental mobile link). A steady
  // long link stays under it; a deep buffer filling with video does not, and
  // waiting to learn the floor would let it fill for seconds.
  const floor = s.history.length >= 8 && s.minRtt !== null ? s.minRtt : WARMUP_FLOOR_MS;
  const queue = rtt !== null ? Math.max(0, rtt - floor) : 0;
  const smoothedQueue = s.rtts.length ? Math.max(0, Math.min(...s.rtts.slice(-2)) - floor) : 0;
  const rttBad = queue > 350 && smoothedQueue > 250;
  // Concealed audio alone cannot say whose link is bad (the other person's
  // outage conceals here too); count it only with trouble on our own path.
  const concealBad = (h.concealedPct ?? 0) > 3 && (queue > 150 || (h.lossInPct ?? 0) > 2);
  const lossOutBad = (h.lossOutPct ?? 0) > 8;
  const uplinkStarved = sendingVideo && avail !== null && avail < 300 && (queue > 300 || (h.lossOutPct ?? 0) > 3);
  const reason = rttBad ? "rtt" : concealBad ? "concealed" : lossOutBad ? "loss_out" : uplinkStarved ? "uplink" : null;
  const uplinkProblem = (avail !== null && avail < 300) || (h.lossOutPct ?? 0) > 5 || uplinkStarved || s.step >= 4;
  const healthy = !reason && queue < 150 && (h.concealedPct ?? 0) < 1.5 && (h.lossOutPct ?? 0) < 3;

  let changed: ProtectionDecision["changed"] = null;
  if (reason) {
    s.badRun++;
    s.healthySince = null;
    if (s.badRun >= 2 && s.step < 4 && now - s.lastChange >= CLIMB_GAP_MS) {
      if (s.lastRestore !== null && now - s.lastRestore < 30_000) s.relapses.push(now);
      // A very deep queue (a second or more) means video plainly does not
      // fit: skip a step.
      s.step = Math.min(4, s.step + (smoothedQueue > 1000 ? 2 : 1));
      s.lastChange = now;
      s.badRun = 0;
      changed = "up";
    }
  } else {
    s.badRun = 0;
    if (!healthy) s.healthySince = null;
    else {
      s.healthySince ??= now;
      const wait = restoreDelay(s, now) * (s.step >= 3 ? 2 : 1);
      // Our own camera comes back only if there is room to send it.
      const roomToSend = s.step !== 4 || avail === null || avail >= 400;
      if (s.step > 0 && roomToSend && now - s.healthySince >= wait && now - s.lastChange >= wait) {
        s.step--;
        s.lastChange = now;
        s.lastRestore = now;
        s.healthySince = now;
        changed = "down";
      }
    }
  }
  return { step: s.step, changed, uplinkProblem, reason };
}

export function protectionWords(step: number, ownCameraPaused: boolean): string | null {
  if (step <= 0) return null;
  if (step >= 4) return "Weak network. Video paused to keep your voice clear.";
  if (step >= 3) return ownCameraPaused ? "Weak network. Video paused to keep your voice clear." : "Weak network. Incoming video paused to keep voices clear.";
  return "Weak network. Video reduced. Voice quality protected.";
}
