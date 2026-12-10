// Messages between the page and the engine worker.
import type { Account, ConnectionStatus, EngineError, EngineEvent } from "./types";

export type WorkerRequest =
  | { kind: "req"; id: number; op: "call"; method: string; args: unknown }
  | { kind: "req"; id: number; op: "upload"; bytes: ArrayBuffer; meta: unknown }
  | { kind: "req"; id: number; op: "download"; attachment: unknown }
  | { kind: "req"; id: number; op: "diag_upload"; report: string }
  | { kind: "req"; id: number; op: "start_sync" }
  | { kind: "req"; id: number; op: "reset_store" }
  | { kind: "hint"; visible?: boolean; online?: boolean };

export type WorkerResponse =
  | { kind: "res"; id: number; ok: unknown }
  | { kind: "res"; id: number; err: EngineError }
  | { kind: "events"; events: EngineEvent[] }
  | { kind: "status"; status: ConnectionStatus }
  | { kind: "ready"; account: Account | null; version: string }
  | { kind: "fatal"; code: "store_busy" | "store_key_lost" | "open_failed" | "unsupported"; message: string };
