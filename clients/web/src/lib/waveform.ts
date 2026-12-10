// Voice-message waveforms: up to 64 loudness values, one byte each.
import { b64urlDecode, b64urlEncode } from "./b64";

export const WAVEFORM_BARS = 64;

/** Loudness per bar from raw samples (-1..1), scaled 0..255. Uses RMS per
 *  bucket, normalised to the loudest bucket, with a square-root curve so
 *  quiet speech is still visible. Silence stays at 0. */
export function computeWaveform(samples: Float32Array, bars: number = WAVEFORM_BARS): Uint8Array {
  const out = new Uint8Array(bars);
  if (!samples.length || bars <= 0) return out;
  const rms = new Float64Array(bars);
  for (let b = 0; b < bars; b++) {
    const start = Math.floor((b * samples.length) / bars);
    const end = Math.max(start + 1, Math.floor(((b + 1) * samples.length) / bars));
    let sum = 0;
    for (let i = start; i < end && i < samples.length; i++) sum += samples[i] * samples[i];
    rms[b] = Math.sqrt(sum / (end - start));
  }
  let max = 0;
  for (const v of rms) max = Math.max(max, v);
  if (max < 1e-4) return out;
  for (let b = 0; b < bars; b++) out[b] = Math.round(Math.sqrt(rms[b] / max) * 255);
  return out;
}

export function encodeWaveform(w: Uint8Array): string {
  return b64urlEncode(w);
}

/** Bar heights 0..1 from the engine's base64url waveform. */
export function decodeWaveform(text: string | undefined): number[] {
  if (!text) return [];
  try {
    return Array.from(b64urlDecode(text), (v) => v / 255);
  } catch {
    return [];
  }
}

/** Stretches or shrinks a list of bar heights to `n` bars (nearest-max). */
export function resampleBars(values: number[], n: number): number[] {
  if (n <= 0) return [];
  if (!values.length) return new Array(n).fill(0);
  const out: number[] = [];
  for (let i = 0; i < n; i++) {
    const start = Math.floor((i * values.length) / n);
    const end = Math.max(start + 1, Math.floor(((i + 1) * values.length) / n));
    let m = 0;
    for (let j = start; j < end && j < values.length; j++) m = Math.max(m, values[j]);
    out.push(m);
  }
  return out;
}

/** Live input level 0..1 from a time-domain buffer (for meters). */
export function levelFromTimeDomain(buf: Float32Array): number {
  let sum = 0;
  for (let i = 0; i < buf.length; i++) sum += buf[i] * buf[i];
  const rms = Math.sqrt(sum / Math.max(1, buf.length));
  // Map roughly -60 dBFS..0 dBFS onto 0..1.
  const db = 20 * Math.log10(Math.max(rms, 1e-6));
  return Math.min(1, Math.max(0, (db + 60) / 60));
}
