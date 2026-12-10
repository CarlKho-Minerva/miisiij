import { describe, expect, it } from "vitest";
import { newProtection, protectionStep, protectionWords, restoreDelay } from "./protection";
import type { Health } from "./stats";

const h = (p: Partial<Health>): Health => ({ rttMs: 40, jitterMs: 5, lossInPct: 0, lossOutPct: 0, availableOutKbps: 2000, audioInKbps: 30, audioOutKbps: 30, videoInKbps: 500, videoOutKbps: 500, audioCodec: "opus", videoCodecIn: "VP8", videoCodecOut: "VP8", videoOut: null, videoIn: null, freezeCount: 0, freezeSecs: 0, concealedSamples: 0, concealedPct: 0, audioPacketsIn: 0, audioEnergyIn: 0, route: null, level: 4, ...p });

function run(s: ReturnType<typeof newProtection>, from: number, secs: number, health: Health, sendingVideo = true) {
  let last;
  for (let i = 0; i < secs; i++) last = protectionStep(s, { now: from + i * 1000, health, sendingVideo });
  return last!;
}

describe("voice protection", () => {
  it("does nothing on a healthy link", () => {
    const s = newProtection(0);
    expect(run(s, 10_000, 60, h({})).step).toBe(0);
  });
  it("ignores a single bad sample", () => {
    const s = newProtection(0);
    protectionStep(s, { now: 10_000, health: h({ rttMs: 900 }), sendingVideo: true });
    expect(protectionStep(s, { now: 11_000, health: h({}), sendingVideo: true }).step).toBe(0);
  });
  it("climbs at most every 3 seconds, two steps at a time for a very deep queue, up to 4", () => {
    const s = newProtection(0);
    run(s, 0, 10, h({ rttMs: 60 }));
    const steps: number[] = [];
    for (let i = 0; i < 12; i++) steps.push(protectionStep(s, { now: 10_000 + i * 1000, health: h({ rttMs: 2000, availableOutKbps: 150 }), sendingVideo: true }).step);
    expect(steps).toEqual([0, 2, 2, 2, 4, 4, 4, 4, 4, 4, 4, 4]);
  });
  it("climbs one step at a time for a moderate queue", () => {
    const s = newProtection(0);
    run(s, 0, 10, h({ rttMs: 60 }));
    const steps: number[] = [];
    for (let i = 0; i < 8; i++) steps.push(protectionStep(s, { now: 10_000 + i * 1000, health: h({ rttMs: 600 }), sendingVideo: true }).step);
    expect(steps).toEqual([0, 0, 1, 1, 1, 2, 2, 2]);
  });
  it("climbs on concealed audio and outbound loss too", () => {
    expect(run(newProtection(0), 10_000, 3, h({ concealedPct: 12, lossInPct: 6 })).step).toBe(1);
    // Concealment with a clean path of our own is the other side's problem.
    expect(run(newProtection(0), 10_000, 6, h({ concealedPct: 40 })).step).toBe(0);
    expect(run(newProtection(0), 10_000, 3, h({ lossOutPct: 15 })).step).toBe(1);
  });
  it("restores one step at a time: 20 healthy seconds from steps 3 and 4, 10 below", () => {
    const s = newProtection(0);
    run(s, 0, 10, h({ rttMs: 60 }));
    run(s, 10_000, 12, h({ rttMs: 2000 }));
    expect(s.step).toBe(4);
    expect(run(s, 30_000, 19, h({})).step).toBe(4);
    expect(run(s, 49_000, 3, h({})).step).toBe(3);
    expect(run(s, 52_000, 18, h({})).step).toBe(3);
    expect(run(s, 70_000, 4, h({})).step).toBe(2);
    expect(run(s, 74_000, 11, h({})).step).toBe(1);
  });
  it("does not bring our camera back without room to send it", () => {
    const s = newProtection(0);
    run(s, 0, 10, h({ rttMs: 60 }));
    run(s, 10_000, 12, h({ rttMs: 2000 }));
    expect(s.step).toBe(4);
    expect(run(s, 30_000, 40, h({ availableOutKbps: 200 })).step).toBe(4);
    expect(run(s, 70_000, 1, h({ availableOutKbps: 900 })).step).toBe(3);
  });

  it("waits longer to restore after a relapse (no flapping)", () => {
    const s = newProtection(0);
    run(s, 0, 10, h({ rttMs: 60 }));
    run(s, 10_000, 3, h({ rttMs: 700 }));
    expect(s.step).toBe(1);
    run(s, 20_000, 12, h({}));
    expect(s.step).toBe(0);
    run(s, 33_000, 4, h({ rttMs: 700 }));
    expect(s.step).toBe(1);
    expect(restoreDelay(s, 37_000)).toBe(20_000);
    expect(run(s, 37_000, 15, h({})).step).toBe(1);
    expect(run(s, 52_000, 8, h({})).step).toBe(0);
  });

  it("a long but steady link is not a reason to climb, even with jitter", () => {
    const s = newProtection(0);
    let step = 0;
    for (let i = 0; i < 60; i++) step = protectionStep(s, { now: 10_000 + i * 1000, health: h({ rttMs: 600 + ((i * 37) % 160) - 80 }), sendingVideo: true }).step;
    expect(step).toBe(0);
  });
  it("climbs when a queue builds on top of the link's own latency", () => {
    const s = newProtection(0);
    run(s, 0, 10, h({ rttMs: 600 }));
    expect(run(s, 15_000, 3, h({ rttMs: 1300 })).step).toBe(1);
  });
  it("before it knows the link's floor, a steady long link is left alone but a filling queue is not", () => {
    expect(run(newProtection(0), 0, 6, h({ rttMs: 650 })).step).toBe(0);
    expect(run(newProtection(0), 0, 4, h({ rttMs: 1800 })).step).toBeGreaterThan(0);
  });
  it("flags the uplink when we send video into a starved uplink", () => {
    const s = newProtection(0);
    run(s, 0, 3, h({ rttMs: 60 }));
    const d = run(s, 10_000, 3, h({ rttMs: 600, availableOutKbps: 120 }));
    expect(d.uplinkProblem).toBe(true);
    const d2 = run(newProtection(0), 10_000, 3, h({ rttMs: 600, availableOutKbps: 3000 }));
    expect(d2.uplinkProblem).toBe(false);
  });
  it("says what it did in plain words", () => {
    expect(protectionWords(0, false)).toBeNull();
    expect(protectionWords(1, false)).toBe("Weak network. Video reduced. Voice quality protected.");
    expect(protectionWords(3, true)).toBe("Weak network. Video paused to keep your voice clear.");
  });
});
