import { describe, expect, it } from "vitest";
import { noticeSentence, type NoticeContext } from "./systemNotice";

const direct: NoticeContext = { me: "u_me", kind: "direct", peerName: "Mira" };
const group: NoticeContext = { me: "u_me", kind: "group" };
const n = (system: string, sender: string, sender_name: string, text = "", subject_name = "") => ({ system, sender, sender_name, text, subject_name });

describe("noticeSentence", () => {
  it("membership changes name who did what to whom", () => {
    expect(noticeSentence(n("member_added", "u_d", "Mira", "u_i", "Jun"), group)).toBe("Mira added Jun.");
    expect(noticeSentence(n("member_added", "u_me", "Nico", "u_i", "Jun"), group)).toBe("You added Jun.");
    expect(noticeSentence(n("member_added", "u_d", "Mira", "u_me", "Nico"), group)).toBe("Mira added you.");
    expect(noticeSentence(n("member_removed", "u_d", "Mira", "u_i", "Jun"), group)).toBe("Mira removed Jun.");
    expect(noticeSentence(n("member_left", "u_i", "Jun", "u_i", "Jun"), group)).toBe("Jun left.");
    expect(noticeSentence(n("removed", "u_d", "Mira", "u_me"), group)).toBe("Mira removed you.");
  });
  it("devices and timers", () => {
    expect(noticeSentence(n("device_added", "u_d", "Mira", "u_d"), direct)).toBe("Mira added a new device.");
    expect(noticeSentence(n("device_removed", "u_me", "Nico", "u_me"), direct)).toBe("You removed a device.");
    expect(noticeSentence(n("timer_changed", "u_d", "Mira", "86400"), direct)).toBe("Mira set messages to disappear after 1 day.");
    expect(noticeSentence(n("timer_changed", "u_me", "Nico", "0"), direct)).toBe("You turned off disappearing messages.");
  });
  it("calls, with durations in words", () => {
    expect(noticeSentence(n("call_ended", "u_me", "Nico", "245000"), direct)).toBe("You called Mira. The call lasted 4 minutes.");
    expect(noticeSentence(n("call_ended_video", "u_d", "Mira", "3900000"), direct)).toBe("Mira called you. The video call lasted 1 hour 5 minutes.");
    expect(noticeSentence(n("call_missed", "u_d", "Mira"), direct)).toBe("You missed a call from Mira.");
    expect(noticeSentence(n("call_missed_video", "u_me", "Nico"), direct)).toBe("Mira missed your video call.");
    expect(noticeSentence(n("call_unanswered", "u_me", "Nico", "30000"), direct)).toBe("You called Mira. There was no answer.");
    expect(noticeSentence(n("call_unanswered", "u_me", "Nico", "30000"), group)).toBe("You started a call. Nobody answered.");
    expect(noticeSentence(n("call_ended", "u_d", "Mira", "30000"), group)).toBe("Mira started a call. It lasted 30 seconds.");
  });
  it("calls that never connected", () => {
    expect(noticeSentence(n("call_failed", "u_me", "Nico"), direct)).toBe("The call could not connect.");
    expect(noticeSentence(n("call_failed_video", "u_d", "Mira"), group)).toBe("The video call could not connect.");
  });
  it("never shows an empty name or an unknown tag raw", () => {
    expect(noticeSentence(n("member_added", "u_x", "", "u_y", ""), group)).toBe("Someone added someone.");
    expect(noticeSentence(n("something_new", "u_x", "X"), group)).toBe("Something changed in this conversation.");
  });
  it("contains no exclamation marks or dashes", () => {
    const all = ["member_added", "member_removed", "member_left", "removed", "device_added", "device_removed", "timer_changed", "call_missed", "call_missed_video", "call_ended", "call_ended_video", "call_unanswered", "call_unanswered_video", "call_failed", "call_failed_video"];
    for (const tag of all) for (const ctx of [direct, group]) {
      const s = noticeSentence(n(tag, "u_d", "Mira", "60000", "Jun"), ctx);
      expect(s).not.toMatch(/[!–—]/);
      expect(s.endsWith(".")).toBe(true);
    }
  });
});
