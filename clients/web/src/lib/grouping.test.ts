import { describe, expect, it } from "vitest";
import type { Message } from "../core/types";
import { deliveryState, groupMessages, upsertMessage } from "./grouping";

const base = new Date(2026, 11, 9, 10, 0, 0).getTime();
function msg(id: string, sender: string, ts: number, extra: Partial<Message> = {}): Message {
  return { id, conv_id: "c", kind: "text", sender, sender_name: sender, mine: sender === "me", ts, text: id, reply_to: null, attachments: [], reactions: {}, edited: false, deleted: false, state: "received", delivered_to: [], read_by: [], expire_secs: 0, expires_at: null, system: null, read: true, ...extra };
}

describe("groupMessages", () => {
  it("puts a day separator before the first message of each day", () => {
    const items = groupMessages([msg("a", "x", base), msg("b", "x", base + 86_400_000)], base + 86_400_000);
    expect(items.map((i) => i.type)).toEqual(["day", "msg", "day", "msg"]);
    expect(items[2]).toMatchObject({ label: "Today" });
    expect(items[0]).toMatchObject({ label: "Yesterday" });
  });
  it("runs consecutive messages from one sender within five minutes", () => {
    const items = groupMessages([msg("a", "x", base), msg("b", "x", base + 60_000), msg("c", "x", base + 120_000), msg("d", "y", base + 130_000)], base);
    const m = items.filter((i) => i.type === "msg") as Extract<(typeof items)[number], { type: "msg" }>[];
    expect(m.map((i) => [i.first, i.last])).toEqual([[true, false], [false, false], [false, true], [true, true]]);
  });
  it("breaks a run after a five-minute gap and around system notices", () => {
    const items = groupMessages([msg("a", "x", base), msg("b", "x", base + 6 * 60_000), msg("s", "x", base + 7 * 60_000, { kind: "system", system: "member_added" }), msg("c", "x", base + 8 * 60_000)], base);
    const m = items.filter((i) => i.type !== "day");
    expect(m.map((i) => i.type)).toEqual(["msg", "msg", "system", "msg"]);
    expect(m.filter((i) => i.type === "msg").every((i) => i.type === "msg" && i.first && i.last)).toBe(true);
  });
  it("returns nothing for no messages", () => {
    expect(groupMessages([])).toEqual([]);
  });
});

describe("upsertMessage", () => {
  it("inserts in time order and replaces by id", () => {
    let list = [msg("a", "x", 1), msg("c", "x", 3)];
    list = upsertMessage(list, msg("b", "x", 2));
    expect(list.map((m) => m.id)).toEqual(["a", "b", "c"]);
    list = upsertMessage(list, msg("b", "x", 4, { text: "edited" }));
    expect(list.map((m) => m.id)).toEqual(["a", "c", "b"]);
    expect(list[2].text).toBe("edited");
  });
});

describe("deliveryState", () => {
  it("follows sending, sent, delivered, read and failed", () => {
    expect(deliveryState(msg("a", "me", 1, { state: "sending" }), 1)).toBe("sending");
    expect(deliveryState(msg("a", "me", 1, { state: "failed" }), 1)).toBe("failed");
    expect(deliveryState(msg("a", "me", 1, { state: "sent" }), 1)).toBe("sent");
    expect(deliveryState(msg("a", "me", 1, { state: "sent", delivered_to: ["u"] }), 1)).toBe("delivered");
    expect(deliveryState(msg("a", "me", 1, { state: "sent", delivered_to: ["u"], read_by: ["u"] }), 1)).toBe("read");
    expect(deliveryState(msg("a", "me", 1, { state: "sent", delivered_to: ["u"], read_by: ["u"] }), 2)).toBe("delivered");
  });
});
