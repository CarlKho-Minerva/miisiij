/// <reference lib="webworker" />
// The engine worker. The Rust engine is synchronous: it calls back into
// this worker for storage (an OPFS file with a sync access handle) and HTTP
// (synchronous XMLHttpRequest) and waits for the answer. A worker may block;
// a page may not. This worker also owns the WebSocket and the sync loop
// described in docs/ENGINE_API.md, "The host's loop".

import init, { MiisiijEngine, engineVersion } from "./pkg/miisiij_wasm.js";
import wasmUrl from "./pkg/miisiij_wasm_bg.wasm?url";
import { createStorageKey, deleteStorageKey, loadStorageKey } from "./storageKey";
import type { WorkerRequest, WorkerResponse } from "./protocol";
import type { Account, ConnectionStatus, EngineError, EngineEvent } from "./types";

declare const self: DedicatedWorkerGlobalScope;

const STORE_FILE = "miisiij.store";
const TICK_MS = 5000;
const PING_MS = 20000;
const DEAD_MS = 50000;

let engine: MiisiijEngine | null = null;
let handle: FileSystemSyncAccessHandle | null = null;
let account: Account | null = null;
let syncing = false;
let visible = true;
let online = self.navigator.onLine;
let ws: WebSocket | null = null;
let backoff = 1000;
let reconnectTimer: ReturnType<typeof setTimeout> | null = null;
let tickTimer: ReturnType<typeof setInterval> | null = null;
let pingTimer: ReturnType<typeof setInterval> | null = null;
let lastFrameAt = 0;
let everConnected = false;
const status: ConnectionStatus = { state: "starting", retryAt: null, reconnects: 0 };

function post(msg: WorkerResponse, transfer: Transferable[] = []) {
  self.postMessage(msg, transfer);
}

function setStatus(state: ConnectionStatus["state"], retryAt: number | null = null) {
  status.state = state;
  status.retryAt = retryAt;
  post({ kind: "status", status: { ...status } });
}

// ---- host object handed to the engine

const host = {
  storeRead(): Uint8Array {
    const h = handle!;
    const size = h.getSize();
    const buf = new Uint8Array(size);
    if (size > 0) h.read(buf, { at: 0 });
    return buf;
  },
  storeAppend(bytes: Uint8Array): void {
    const h = handle!;
    const at = h.getSize();
    const written = h.write(bytes, { at });
    if (written !== bytes.length) throw new Error(`the store write was short (${written} of ${bytes.length} bytes)`);
    h.flush();
  },
  storeReplace(bytes: Uint8Array): void {
    const h = handle!;
    h.truncate(0);
    const written = bytes.length ? h.write(bytes, { at: 0 }) : 0;
    if (written !== bytes.length) throw new Error(`the store write was short (${written} of ${bytes.length} bytes)`);
    h.flush();
  },
  http(method: string, url: string, token: string | null, body: Uint8Array, json: boolean): { status: number; body: Uint8Array } {
    const xhr = new XMLHttpRequest();
    xhr.open(method, url, false);
    xhr.responseType = "arraybuffer";
    // ENGINE_API.md "Two lanes": 15 seconds, so a dead network cannot hold
    // the engine (and this worker) for long. Blob transfers carry whole
    // files the person chose to send or open, and the message backup
    // carries the whole history (up to the server's cap), so they get longer.
    xhr.timeout = url.includes("/v1/blobs") || /\/v1\/archive(\?|$)/.test(url) ? 300_000 : 15_000;
    xhr.setRequestHeader("X-Miisiij-Protocol", "1");
    if (token) xhr.setRequestHeader("Authorization", `Bearer ${token}`);
    const hasBody = body && body.length > 0;
    if (hasBody || (json && method !== "GET" && method !== "HEAD")) {
      xhr.setRequestHeader("Content-Type", json ? "application/json" : "application/octet-stream");
    }
    try {
      xhr.send(hasBody ? (body as Uint8Array<ArrayBuffer>) : null);
    } catch (e) {
      throw new Error(`the server could not be reached (${(e as Error)?.name ?? "error"})`);
    }
    if (xhr.status === 0) throw new Error("the request did not complete");
    const res = xhr.response as ArrayBuffer | null;
    return { status: xhr.status, body: res ? new Uint8Array(res) : new Uint8Array(0) };
  },
  now(): number {
    return Date.now();
  },
};

// ---- engine calls

class CallError extends Error {
  constructor(public readonly err: EngineError) {
    super(err.message);
  }
}

function call<T = unknown>(method: string, args: unknown = {}): T {
  if (!engine) throw new CallError({ code: "state", message: "The engine is not open." });
  const raw = engine.call(method, JSON.stringify(args ?? {}));
  const res = JSON.parse(raw) as { ok?: T; err?: EngineError; events?: EngineEvent[]; pending?: boolean };
  if (res.events && res.events.length) onEvents(res.events);
  // Work is queued locally: send it once this answer has reached the page.
  if (res.pending && method !== "sync.flush") scheduleFlush();
  if (res.err) throw new CallError(res.err);
  return res.ok as T;
}

function safeCall(method: string, args: unknown = {}): unknown {
  try {
    return call(method, args);
  } catch {
    return undefined;
  }
}

// ---- the flush rule (ENGINE_API.md, "Two lanes")
// Any answer with `pending: true` asks for one `sync.flush`. Requests that
// pile up while one is scheduled are coalesced. If the flush itself still
// says pending (network down), nothing loops: the 5-second tick retries.
let flushScheduled = false;

function scheduleFlush() {
  if (flushScheduled || !engine) return;
  flushScheduled = true;
  // setTimeout, not a microtask: the answer and its events are posted to
  // the page before the synchronous HTTP inside the flush blocks this worker.
  setTimeout(() => {
    flushScheduled = false;
    safeCall("sync.flush");
  }, 0);
}

function onEvents(events: EngineEvent[]) {
  post({ kind: "events", events });
  for (const e of events) {
    if (e.t === "signed_out" || e.t === "storage_failed") stopSync(e.t === "signed_out" ? "signed_out" : "offline");
  }
}

// ---- the sync loop

function startSync() {
  if (syncing) return;
  account = safeCall("account.get") as Account | null;
  if (!account) return;
  syncing = true;
  tickTimer = setInterval(() => {
    if (visible) safeCall("sync.tick");
  }, TICK_MS);
  connect();
}

function stopSync(state: ConnectionStatus["state"]) {
  syncing = false;
  if (tickTimer) clearInterval(tickTimer);
  if (reconnectTimer) clearTimeout(reconnectTimer);
  if (pingTimer) clearInterval(pingTimer);
  tickTimer = reconnectTimer = pingTimer = null;
  if (ws) {
    ws.onclose = null;
    ws.close();
    ws = null;
  }
  setStatus(state);
}

function connect() {
  if (!syncing || ws) return;
  if (reconnectTimer) {
    clearTimeout(reconnectTimer);
    reconnectTimer = null;
  }
  let info: { url: string; token: string };
  try {
    info = call("sync.ws");
  } catch (e) {
    const code = e instanceof CallError ? e.err.code : "";
    if (code === "unauthorized") return stopSync("signed_out");
    return scheduleReconnect();
  }
  setStatus("connecting");
  const url = `${info.url}${info.url.includes("?") ? "&" : "?"}token=${encodeURIComponent(info.token)}`;
  const sock = new WebSocket(url);
  ws = sock;
  sock.onopen = () => {
    if (ws !== sock) return;
    backoff = 1000;
    lastFrameAt = Date.now();
    if (everConnected) status.reconnects += 1;
    everConnected = true;
    setStatus("online");
    // The server's hello frame makes the engine catch up on the next flush.
    pingTimer = setInterval(() => {
      if (ws !== sock) return;
      if (Date.now() - lastFrameAt > DEAD_MS) {
        sock.close();
        dropSocket(sock);
        return;
      }
      try {
        sock.send('{"t":"ping"}');
      } catch {
        /* the close handler reconnects */
      }
    }, PING_MS);
    safeCall("sync.tick");
  };
  sock.onmessage = (ev) => {
    if (ws !== sock) return;
    lastFrameAt = Date.now();
    if (typeof ev.data !== "string") return;
    if (ev.data.length < 24 && ev.data.includes('"pong"')) return;
    safeCall("sync.push", { frame: ev.data });
  };
  sock.onclose = () => dropSocket(sock);
}

function dropSocket(sock: WebSocket) {
  if (ws !== sock) return;
  ws = null;
  if (pingTimer) clearInterval(pingTimer);
  pingTimer = null;
  if (!syncing) return;
  scheduleReconnect();
}

function scheduleReconnect() {
  if (!syncing || reconnectTimer) return;
  const wait = online ? backoff : 30_000;
  backoff = Math.min(backoff * 2, 30_000);
  setStatus("offline", Date.now() + wait);
  reconnectTimer = setTimeout(() => {
    reconnectTimer = null;
    connect();
  }, wait);
}

function networkBack() {
  if (!syncing) return;
  backoff = 1000;
  if (!ws) connect();
  safeCall("sync.tick");
}

self.addEventListener("online", () => {
  online = true;
  networkBack();
});
self.addEventListener("offline", () => {
  online = false;
});

// ---- opening

async function openStoreFile(): Promise<FileSystemSyncAccessHandle> {
  const root = await navigator.storage.getDirectory();
  const file = await root.getFileHandle(STORE_FILE, { create: true });
  // The previous owner (another tab that just gave up the lock) may still
  // be closing its handle. Give it a few seconds.
  let lastError: unknown;
  for (let i = 0; i < 40; i++) {
    try {
      return await file.createSyncAccessHandle();
    } catch (e) {
      lastError = e;
      await new Promise((r) => setTimeout(r, 150));
    }
  }
  throw lastError;
}

async function open() {
  if (!("storage" in navigator) || !navigator.storage.getDirectory) {
    post({ kind: "fatal", code: "unsupported", message: "This browser cannot keep Miisiij's encrypted store." });
    return;
  }
  try {
    handle = await openStoreFile();
  } catch (e) {
    post({ kind: "fatal", code: "store_busy", message: String((e as Error)?.message ?? e) });
    return;
  }
  let key = await loadStorageKey().catch(() => null);
  if (!key) {
    if (handle.getSize() > 0) {
      post({ kind: "fatal", code: "store_key_lost", message: "The key for this device's store is gone." });
      return;
    }
    key = await createStorageKey();
  }
  try {
    await init({ module_or_path: wasmUrl });
    engine = new MiisiijEngine(host, key);
  } catch (e) {
    post({ kind: "fatal", code: "open_failed", message: String((e as Error)?.message ?? e) });
    return;
  }
  account = safeCall("account.get") as Account | null;
  post({ kind: "ready", account, version: engineVersion() });
  if (account) startSync();
  else setStatus("offline");
}

async function resetStore() {
  stopSync("offline");
  try {
    engine?.free();
  } catch {
    /* already gone */
  }
  engine = null;
  handle?.close();
  handle = null;
  const root = await navigator.storage.getDirectory();
  await root.removeEntry(STORE_FILE).catch(() => undefined);
  await deleteStorageKey().catch(() => undefined);
}

async function uploadDiagnostics(report: string): Promise<unknown> {
  const acc = (account ?? call("account.get")) as Account | null;
  if (!acc) throw new CallError({ code: "state", message: "There is no account on this device." });
  const { token } = call<{ url: string; token: string }>("sync.ws");
  const base = acc.server.replace(/\/+$/, "");
  const res = await fetch(`${base}/v1/diagnostics`, {
    method: "POST",
    headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json", "X-Miisiij-Protocol": "1" },
    body: report,
  });
  const text = await res.text();
  if (!res.ok) {
    let message = `The server answered ${res.status}.`;
    try {
      message = JSON.parse(text).message ?? message;
    } catch {
      /* not JSON */
    }
    throw new CallError({ code: "server", message });
  }
  return JSON.parse(text);
}

// ---- requests from the page

self.onmessage = async (ev: MessageEvent<WorkerRequest>) => {
  const msg = ev.data;
  if (msg.kind === "hint") {
    if (typeof msg.visible === "boolean") {
      const wasHidden = !visible;
      visible = msg.visible;
      if (visible && wasHidden) networkBack();
    }
    if (typeof msg.online === "boolean") {
      online = msg.online;
      if (online) networkBack();
    }
    return;
  }
  const { id } = msg;
  try {
    let ok: unknown = null;
    const transfer: Transferable[] = [];
    switch (msg.op) {
      case "call":
        ok = call(msg.method, msg.args);
        if (msg.method === "account.register" || msg.method === "recovery.restore") startSync();
        if (msg.method === "link.poll" && (ok as { done?: boolean })?.done) startSync();
        if (msg.method === "account.sign_out" || msg.method === "account.delete") stopSync("signed_out");
        break;
      case "upload": {
        const res = JSON.parse(engine!.attachmentUpload(new Uint8Array(msg.bytes), JSON.stringify(msg.meta))) as {
          ok?: unknown;
          err?: EngineError;
        };
        if (res.err) throw new CallError(res.err);
        ok = res.ok;
        break;
      }
      case "download": {
        let bytes: Uint8Array;
        try {
          bytes = engine!.attachmentDownload(JSON.stringify(msg.attachment));
        } catch (e) {
          throw new CallError({ code: "download", message: String((e as Error)?.message ?? e) });
        }
        const buf = bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength) as ArrayBuffer;
        ok = buf;
        transfer.push(buf);
        break;
      }
      case "diag_upload":
        ok = await uploadDiagnostics(msg.report);
        break;
      case "start_sync":
        startSync();
        break;
      case "reset_store":
        await resetStore();
        break;
    }
    post({ kind: "res", id, ok }, transfer);
  } catch (e) {
    const err: EngineError =
      e instanceof CallError ? e.err : { code: "internal", message: String((e as Error)?.message ?? e) };
    post({ kind: "res", id, err });
  }
};

open().catch((e) => post({ kind: "fatal", code: "open_failed", message: String((e as Error)?.message ?? e) }));
