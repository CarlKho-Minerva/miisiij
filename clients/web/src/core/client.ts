// The page side of the engine worker: request/response plus event stream.
import type { WorkerRequest, WorkerResponse } from "./protocol";
import type { Account, Attachment, ConnectionStatus, EngineError, EngineEvent } from "./types";

export class EngineCallError extends Error {
  readonly code: string;
  constructor(err: EngineError) {
    super(err.message);
    this.code = err.code;
  }
}

export type ReadyInfo = { account: Account | null; version: string };
export type FatalInfo = Extract<WorkerResponse, { kind: "fatal" }>;

type Pending = { resolve: (v: unknown) => void; reject: (e: unknown) => void };

/** Request ops without the id the client adds. */
type Op = WorkerRequest extends infer R ? (R extends { kind: "req" } ? Omit<R, "kind" | "id"> : never) : never;

export class EngineClient {
  private worker: Worker;
  private nextId = 1;
  private pending = new Map<number, Pending>();
  private eventListeners = new Set<(events: EngineEvent[]) => void>();
  private statusListeners = new Set<(s: ConnectionStatus) => void>();
  readonly ready: Promise<ReadyInfo>;
  status: ConnectionStatus = { state: "starting", retryAt: null, reconnects: 0 };

  constructor() {
    this.worker = new Worker(new URL("./worker.ts", import.meta.url), { type: "module", name: "miisiij-engine" });
    let resolveReady!: (r: ReadyInfo) => void;
    let rejectReady!: (f: FatalInfo) => void;
    this.ready = new Promise<ReadyInfo>((res, rej) => {
      resolveReady = res;
      rejectReady = rej;
    });
    this.worker.onmessage = (ev: MessageEvent<WorkerResponse>) => {
      const m = ev.data;
      switch (m.kind) {
        case "res": {
          const p = this.pending.get(m.id);
          if (!p) return;
          this.pending.delete(m.id);
          if ("err" in m) p.reject(new EngineCallError(m.err));
          else p.resolve(m.ok);
          break;
        }
        case "events":
          for (const l of this.eventListeners) l(m.events);
          break;
        case "status":
          this.status = m.status;
          for (const l of this.statusListeners) l(m.status);
          break;
        case "ready":
          resolveReady({ account: m.account, version: m.version });
          break;
        case "fatal":
          rejectReady(m);
          break;
      }
    };
    this.worker.onerror = (e) => {
      rejectReady({ kind: "fatal", code: "open_failed", message: e.message || "The engine worker failed to start." });
    };
  }

  private request<T>(op: Op, transfer: Transferable[] = []): Promise<T> {
    const id = this.nextId++;
    return new Promise<T>((resolve, reject) => {
      this.pending.set(id, { resolve: resolve as (v: unknown) => void, reject });
      this.worker.postMessage({ kind: "req", id, ...op } as WorkerRequest, transfer);
    });
  }

  call<T = unknown>(method: string, args: Record<string, unknown> = {}): Promise<T> {
    return this.request<T>({ op: "call", method, args });
  }

  /** Encrypts and uploads file bytes. The buffer is transferred, not copied. */
  upload(bytes: ArrayBuffer, meta: Record<string, unknown>): Promise<Attachment> {
    return this.request<Attachment>({ op: "upload", bytes, meta }, [bytes]);
  }

  download(attachment: Attachment): Promise<ArrayBuffer> {
    return this.request<ArrayBuffer>({ op: "download", attachment });
  }

  uploadDiagnostics(report: string): Promise<{ id: string; expires_at: number }> {
    return this.request({ op: "diag_upload", report });
  }

  startSync(): Promise<void> {
    return this.request({ op: "start_sync" });
  }

  resetStore(): Promise<void> {
    return this.request({ op: "reset_store" });
  }

  hint(h: { visible?: boolean; online?: boolean }) {
    this.worker.postMessage({ kind: "hint", ...h } satisfies WorkerRequest);
  }

  onEvents(l: (events: EngineEvent[]) => void): () => void {
    this.eventListeners.add(l);
    return () => this.eventListeners.delete(l);
  }

  onStatus(l: (s: ConnectionStatus) => void): () => void {
    this.statusListeners.add(l);
    return () => this.statusListeners.delete(l);
  }

  terminate() {
    this.worker.terminate();
    for (const p of this.pending.values()) p.reject(new EngineCallError({ code: "state", message: "The engine was closed." }));
    this.pending.clear();
  }
}
