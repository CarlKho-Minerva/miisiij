// Preparing files for sending: thumbnails, sizes, durations, and the
// decrypted-file cache that hands out object URLs and revokes them when
// nothing shows them any more.
import { useEffect, useState } from "react";
import type { Attachment } from "../core/types";
import { b64urlDecode, b64urlEncode } from "./b64";
import { computeWaveform, encodeWaveform } from "./waveform";

const THUMB_SIDE = 320;
const THUMB_MAX = 24 * 1024;

async function canvasJpeg(source: CanvasImageSource, w: number, h: number): Promise<Uint8Array | null> {
  const scale = Math.min(1, THUMB_SIDE / Math.max(w, h));
  const tw = Math.max(1, Math.round(w * scale));
  const th = Math.max(1, Math.round(h * scale));
  const canvas = document.createElement("canvas");
  canvas.width = tw;
  canvas.height = th;
  const ctx = canvas.getContext("2d");
  if (!ctx) return null;
  ctx.drawImage(source, 0, 0, tw, th);
  for (const q of [0.7, 0.55, 0.4, 0.28]) {
    const blob = await new Promise<Blob | null>((r) => canvas.toBlob(r, "image/jpeg", q));
    if (!blob) return null;
    if (blob.size <= THUMB_MAX) return new Uint8Array(await blob.arrayBuffer());
  }
  return null;
}

export interface FileMeta {
  mime: string;
  name: string;
  width?: number;
  height?: number;
  duration_ms?: number;
  thumb?: string;
  voice?: boolean;
  waveform?: string;
}

export async function imageMeta(file: Blob, name: string): Promise<FileMeta> {
  const meta: FileMeta = { mime: file.type || "image/jpeg", name };
  try {
    const bmp = await createImageBitmap(file);
    meta.width = bmp.width;
    meta.height = bmp.height;
    const t = await canvasJpeg(bmp, bmp.width, bmp.height);
    if (t) meta.thumb = b64urlEncode(t);
    bmp.close();
  } catch {
    /* an image the browser can't decode is sent as a file */
  }
  return meta;
}

export async function videoMeta(file: Blob, name: string): Promise<FileMeta> {
  const meta: FileMeta = { mime: file.type || "video/mp4", name };
  const url = URL.createObjectURL(file);
  try {
    const v = document.createElement("video");
    v.muted = true;
    v.playsInline = true;
    v.preload = "auto";
    v.src = url;
    await new Promise<void>((res, rej) => {
      v.onloadeddata = () => res();
      v.onerror = () => rej(new Error("video"));
      setTimeout(() => rej(new Error("timeout")), 8000);
    });
    meta.width = v.videoWidth;
    meta.height = v.videoHeight;
    meta.duration_ms = Number.isFinite(v.duration) ? Math.round(v.duration * 1000) : 0;
    v.currentTime = Math.min(0.5, (v.duration || 1) / 4);
    await new Promise<void>((res) => {
      v.onseeked = () => res();
      setTimeout(res, 2000);
    });
    const t = await canvasJpeg(v, v.videoWidth, v.videoHeight);
    if (t) meta.thumb = b64urlEncode(t);
  } catch {
    /* sent without a thumbnail */
  } finally {
    URL.revokeObjectURL(url);
  }
  return meta;
}

export async function fileMeta(file: File): Promise<FileMeta> {
  if (file.type.startsWith("image/") && file.type !== "image/svg+xml") return imageMeta(file, file.name);
  if (file.type.startsWith("video/")) return videoMeta(file, file.name);
  return { mime: file.type || "application/octet-stream", name: file.name || "file" };
}

/** Decodes a recording and returns its waveform and length. */
export async function voiceMeta(blob: Blob): Promise<{ duration_ms: number; waveform: string }> {
  const ctx = new AudioContext();
  try {
    const buf = await ctx.decodeAudioData(await blob.arrayBuffer());
    return { duration_ms: Math.round(buf.duration * 1000), waveform: encodeWaveform(computeWaveform(buf.getChannelData(0))) };
  } finally {
    void ctx.close();
  }
}

export function thumbUrl(att: Attachment): string | null {
  if (!att.thumb) return null;
  try {
    const bytes = b64urlDecode(att.thumb);
    return `data:image/jpeg;base64,${btoa(String.fromCharCode(...bytes))}`;
  } catch {
    return null;
  }
}

export function kindOf(att: Attachment): "voice" | "image" | "video" | "audio" | "file" {
  if (att.voice) return "voice";
  if (att.mime.startsWith("image/")) return "image";
  if (att.mime.startsWith("video/")) return "video";
  if (att.mime.startsWith("audio/")) return "audio";
  return "file";
}

// ---- decrypted files, shared by every view that shows them

type Entry = { url: string | null; promise: Promise<string> | null; refs: number; error: string | null };
const cache = new Map<string, Entry>();
const listeners = new Set<() => void>();

function emit() {
  for (const l of listeners) l();
}

export function fetchAttachment(att: Attachment, download: (a: Attachment) => Promise<ArrayBuffer>): Promise<string> {
  let e = cache.get(att.blob_id);
  if (!e) {
    e = { url: null, promise: null, refs: 0, error: null };
    cache.set(att.blob_id, e);
  }
  if (e.url) return Promise.resolve(e.url);
  if (!e.promise) {
    const entry = e;
    entry.error = null;
    entry.promise = download(att)
      .then((buf) => {
        const url = URL.createObjectURL(new Blob([buf], { type: att.mime || "application/octet-stream" }));
        if (cache.get(att.blob_id) !== entry) {
          // Nothing shows it any more: hand it out once, then let it go.
          setTimeout(() => URL.revokeObjectURL(url), 60_000);
          return url;
        }
        entry.url = url;
        emit();
        return url;
      })
      .catch((err) => {
        entry.promise = null;
        entry.error = (err as Error).message || "The file could not be downloaded.";
        emit();
        throw err;
      });
    emit();
  }
  return e.promise!;
}

function retain(id: string) {
  let e = cache.get(id);
  if (!e) {
    e = { url: null, promise: null, refs: 0, error: null };
    cache.set(id, e);
  }
  e.refs++;
}

function release(id: string) {
  const e = cache.get(id);
  if (!e) return;
  e.refs--;
  // Revoke a moment later, so a quick re-render or opening the full view reuses it.
  setTimeout(() => {
    const cur = cache.get(id);
    if (cur && cur.refs <= 0) {
      if (cur.url) URL.revokeObjectURL(cur.url);
      cache.delete(id);
    }
  }, 2000);
}

/** The object URL of a downloaded attachment while this view shows it. */
export function useAttachmentUrl(att: Attachment): { url: string | null; loading: boolean; error: string | null } {
  const [, force] = useState(0);
  useEffect(() => {
    retain(att.blob_id);
    const l = () => force((x) => x + 1);
    listeners.add(l);
    return () => {
      listeners.delete(l);
      release(att.blob_id);
    };
  }, [att.blob_id]);
  const e = cache.get(att.blob_id);
  return { url: e?.url ?? null, loading: !!e?.promise && !e.url, error: e?.error ?? null };
}

/** Number of decrypted files held in memory (for tests and diagnostics). */
export function cachedFileCount(): number {
  return [...cache.values()].filter((e) => e.url).length;
}
