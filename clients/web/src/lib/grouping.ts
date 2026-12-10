// Turns a flat, time-ordered message list into what the chat draws:
// day separators, and runs of consecutive messages from the same person
// (so only the last bubble of a run shows the time and the first shows
// the sender's name in groups).
import type { Message } from "../core/types";
import { dayLabel, sameDay } from "./format";

export const RUN_GAP_MS = 5 * 60_000;

export type ChatItem =
  | { type: "day"; key: string; label: string }
  | { type: "system"; key: string; msg: Message }
  | { type: "msg"; key: string; msg: Message; first: boolean; last: boolean };

export function groupMessages(messages: Message[], now: number = Date.now()): ChatItem[] {
  const items: ChatItem[] = [];
  let prev: Message | null = null;
  for (let i = 0; i < messages.length; i++) {
    const m = messages[i];
    if (!prev || !sameDay(prev.ts, m.ts)) {
      items.push({ type: "day", key: `day-${m.ts}-${m.id}`, label: dayLabel(m.ts, now) });
      prev = null;
    }
    if (m.kind === "system") {
      items.push({ type: "system", key: m.id, msg: m });
      prev = m;
      continue;
    }
    const next = messages[i + 1];
    const first = !prev || !continues(prev, m);
    const last = !next || !continues(m, next);
    items.push({ type: "msg", key: m.id, msg: m, first, last });
    prev = m;
  }
  return items;
}

function continues(a: Message, b: Message): boolean {
  return (
    a.kind === "text" &&
    b.kind === "text" &&
    a.sender === b.sender &&
    b.ts - a.ts < RUN_GAP_MS &&
    sameDay(a.ts, b.ts)
  );
}

/** Inserts or replaces a message, keeping the list ordered by time. */
export function upsertMessage(list: Message[], m: Message): Message[] {
  const idx = list.findIndex((x) => x.id === m.id);
  const out = idx >= 0 ? list.filter((_, i) => i !== idx) : list.slice();
  let lo = 0;
  let hi = out.length;
  while (lo < hi) {
    const mid = (lo + hi) >> 1;
    if (out[mid].ts <= m.ts) lo = mid + 1;
    else hi = mid;
  }
  out.splice(lo, 0, m);
  return out;
}

/** The delivery state of one of my messages, in a word, for a quiet label. */
export function deliveryState(m: Message, othersCount: number): "sending" | "failed" | "sent" | "delivered" | "read" {
  if (m.state === "failed") return "failed";
  if (m.state === "sending") return "sending";
  const n = Math.max(1, othersCount);
  if (m.read_by.length >= n) return "read";
  if (m.delivered_to.length >= n || m.read_by.length > 0) return "delivered";
  return "sent";
}
