import { describe, expect, it } from "vitest";
import { computeWaveform, decodeWaveform, encodeWaveform, levelFromTimeDomain, resampleBars, WAVEFORM_BARS } from "./waveform";

describe("waveform", () => {
  it("is 64 bars of silence for silence", () => {
    const w = computeWaveform(new Float32Array(48_000));
    expect(w.length).toBe(WAVEFORM_BARS);
    expect([...w].every((v) => v === 0)).toBe(true);
  });
  it("follows loudness: the loud half is higher and the loudest bar is 255", () => {
    const s = new Float32Array(64_000);
    for (let i = 0; i < s.length; i++) s[i] = Math.sin(i / 10) * (i < 32_000 ? 0.05 : 0.8);
    const w = computeWaveform(s);
    expect(Math.max(...w)).toBe(255);
    const quiet = w.slice(0, 32).reduce((a, b) => a + b, 0);
    const loud = w.slice(32).reduce((a, b) => a + b, 0);
    expect(loud).toBeGreaterThan(quiet * 2);
    expect(Math.min(...w.slice(0, 32))).toBeGreaterThan(0);
  });
  it("works for fewer samples than bars", () => {
    const w = computeWaveform(new Float32Array([0.5, -0.5, 0.25]), 64);
    expect(w.length).toBe(64);
  });
  it("survives base64url and decodes to 0..1", () => {
    const w = new Uint8Array([0, 128, 255, 7]);
    const text = encodeWaveform(w);
    expect(text).not.toMatch(/[+/=]/);
    expect(decodeWaveform(text)).toEqual([0, 128 / 255, 1, 7 / 255]);
    expect(decodeWaveform(undefined)).toEqual([]);
    expect(decodeWaveform("!!!")).toEqual([]);
  });
  it("resamples by keeping peaks", () => {
    expect(resampleBars([0, 1, 0, 0], 2)).toEqual([1, 0]);
    expect(resampleBars([0.5], 3)).toEqual([0.5, 0.5, 0.5]);
    expect(resampleBars([], 2)).toEqual([0, 0]);
  });
  it("maps levels from -60 dBFS to 0 dBFS onto 0..1", () => {
    expect(levelFromTimeDomain(new Float32Array(100))).toBe(0);
    expect(levelFromTimeDomain(new Float32Array(100).fill(1))).toBeCloseTo(1);
    expect(levelFromTimeDomain(new Float32Array(100).fill(0.001))).toBeCloseTo(0, 1);
  });
});
