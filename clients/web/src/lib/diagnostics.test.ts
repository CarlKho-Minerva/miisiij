import { describe, expect, it } from "vitest";
import { deviceKind, sanitizeRecord, verdictOf, verdictSentence } from "./diagnostics";

const secretThings = ["kumusta Mira, the key is under the mat", "Mira's AirPods Pro", "uabcdefghijklmnopqrstuvwxyz", "d0123456789abcdef0123456789abcdef", "460f4ba406e748384517f445b65f3dc2", "eyJhbGciOiJIUzI1NiJ9.payload.sig", "nico@example.com"];

describe("sanitizeRecord", () => {
  it("keeps only known fields, numbers and enumerated values", () => {
    const dirty = {
      v: 1,
      id: "abc12345",
      started: 1_765_300_123_456,
      durationSecs: 61,
      video: true,
      group: "yes",
      e2ee: true,
      outcome: "hangup",
      room: secretThings[4],
      token: secretThings[5],
      participants: [secretThings[2]],
      text: secretThings[0],
      setup: { connectMs: 312.345, firstAudioMs: "fast", extra: secretThings[6] },
      reconnects: 2,
      verdict: "good",
      browser: { engine: "chromium", mobile: false, userAgent: "Mozilla/5.0 ..." },
      samples: [{ t: 2, rtt: 40, local: "host", remote: secretThings[3], proto: "udp", level: 9, label: secretThings[1] }],
      events: [
        { t: 1, type: "device_changed", media: "audio", device: secretThings[1] },
        { t: 2, type: "chat_message", text: secretThings[0] },
        { t: 3, type: "error", error: "NotAllowedError", message: `participant ${secretThings[2]} failed` },
      ],
    };
    const clean = sanitizeRecord(dirty);
    const json = JSON.stringify(clean);
    for (const s of secretThings) expect(json).not.toContain(s);
    expect(json).not.toContain("Mozilla");
    expect(clean.started % 60_000).toBe(0);
    expect(clean.group).toBe(false);
    expect(clean.setup).toEqual({ connectMs: 312.35, firstAudioMs: null, firstVideoMs: null });
    expect(clean.samples[0]).toMatchObject({ rtt: 40, local: "host", remote: "unknown", proto: "udp", level: 4 });
    expect(clean.events).toEqual([
      { t: 1, type: "device_changed", media: "audio", device: "other" },
      { t: 3, type: "error", error: "NotAllowedError" },
    ]);
    expect(Object.keys(clean).sort()).toEqual(["browser", "durationSecs", "e2ee", "events", "group", "id", "maxParticipants", "outcome", "reconnects", "samples", "setup", "started", "v", "verdict", "video"].sort());
  });
  it("replaces an id that is not a short local token", () => {
    expect(sanitizeRecord({ id: secretThings[2] + secretThings[3] }).id).not.toContain("uabc");
  });
  it("survives garbage", () => {
    for (const g of [null, 42, "x", [], { samples: "no", events: [null, 1] }]) expect(() => sanitizeRecord(g)).not.toThrow();
  });
  it("caps very long records", () => {
    const rec = sanitizeRecord({ samples: Array.from({ length: 5000 }, (_, t) => ({ t })) });
    expect(rec.samples.length).toBe(3600);
  });
});

describe("deviceKind", () => {
  it("keeps a category and never the label", () => {
    expect(deviceKind("Mira's AirPods Pro")).toBe("bluetooth");
    expect(deviceKind("MacBook Pro Microphone")).toBe("built_in");
    expect(deviceKind("Default - MacBook Pro Microphone", "default")).toBe("default");
    expect(deviceKind("Jabra Evolve2 65")).toBe("bluetooth");
    expect(deviceKind("Scarlett 2i2 USB")).toBe("usb");
    expect(deviceKind("BlackHole 2ch")).toBe("virtual");
    expect(deviceKind(undefined)).toBe("other");
  });
});

describe("verdicts", () => {
  const s = (level: number) => ({ t: 0, level } as never);
  it("judges a call from its samples", () => {
    expect(verdictOf({ samples: Array(20).fill(s(4)), durationSecs: 60, outcome: "hangup", reconnects: 0 })).toBe("good");
    expect(verdictOf({ samples: [...Array(15).fill(s(4)), ...Array(5).fill(s(2))], durationSecs: 60, outcome: "hangup", reconnects: 1 })).toBe("fair");
    expect(verdictOf({ samples: Array(20).fill(s(1)), durationSecs: 60, outcome: "hangup", reconnects: 0 })).toBe("poor");
    expect(verdictOf({ samples: [], durationSecs: 3, outcome: "hangup", reconnects: 0 })).toBe("short");
    expect(verdictOf({ samples: [], durationSecs: 0, outcome: "failed", reconnects: 0 })).toBe("failed");
  });
  it("says it in a plain sentence", () => {
    const rec = sanitizeRecord({ durationSecs: 240, verdict: "good", video: false });
    expect(verdictSentence(rec)).toBe("Call, 4 minutes. The connection was good the whole time.");
  });
});
