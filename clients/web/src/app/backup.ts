// When the browser backs up messages (docs/ENGINE_API.md, "Message
// archive", what a host does, step 2). A browser has no background task, so
// it asks only when the app opens and when the tab becomes visible again:
// `archive.due` (instant), and only when that says true, one
// `archive.backup_now` (network). A failure is recorded by the engine in
// `last_error`; the next due check tries again, never sooner than
// RETRY_GAP_MS, so switching tabs back and forth does not hammer the server.
//
// One tab only: just the tab that owns the store has an engine
// (core/tabLock.ts), so a second tab never gets here.
import type { ServerInfo } from "../core/types";
import { getState, setState, useApp } from "../state/store";
import { serverKeepsBackups } from "../lib/backup";
import { services } from "./services";
import { useEffect, useState } from "react";

/** Wait after opening or becoming visible, so the first screens load before
 *  the engine is busy building a backup. */
const SETTLE_MS = 4000;
const RETRY_GAP_MS = 15 * 60_000;

let running = false;
let lastAttempt = 0;
let timer: ReturnType<typeof setTimeout> | null = null;

export function bumpBackup() {
  setState((s) => ({ backupVersion: s.backupVersion + 1 }));
}

/** Asks once whether a backup is due and runs it if so. */
export async function backUpIfDue(now: number = Date.now()): Promise<"ran" | "not_due" | "skipped"> {
  const engine = services.engine;
  if (!engine || running || getState().phase !== "app") return "skipped";
  if (lastAttempt && now - lastAttempt < RETRY_GAP_MS) return "skipped";
  running = true;
  try {
    const { due } = await engine.call<{ due: boolean }>("archive.due");
    if (!due) return "not_due";
    lastAttempt = now;
    // The outcome, good or bad, is in `archive.status` afterwards.
    await engine.call("archive.backup_now").catch(() => undefined);
    return "ran";
  } catch {
    return "skipped";
  } finally {
    running = false;
    bumpBackup();
  }
}

/** Called when the app opens and whenever the tab becomes visible. */
export function scheduleBackupCheck() {
  if (timer) clearTimeout(timer);
  timer = setTimeout(() => {
    timer = null;
    if (!document.hidden) void backUpIfDue();
  }, SETTLE_MS);
}

/** Called when the tab is hidden: a check that has not started yet waits for
 *  the next time the person comes back. */
export function cancelBackupCheck() {
  if (timer) clearTimeout(timer);
  timer = null;
}

// ---- does this server keep backups? Asked once per server and page.

const keeps = new Map<string, boolean>();
const asking = new Map<string, Promise<boolean | null>>();

function askServer(server: string): Promise<boolean | null> {
  const known = keeps.get(server);
  if (known !== undefined) return Promise.resolve(known);
  let p = asking.get(server);
  if (!p) {
    const engine = services.engine;
    p = engine
      ? engine
          .call<ServerInfo>("server.info", { server })
          .then((info) => {
            const v = serverKeepsBackups(info);
            keeps.set(server, v);
            return v;
          })
          // Unknown (offline): say nothing now and ask again next time.
          .catch(() => null)
          .finally(() => asking.delete(server))
      : Promise.resolve(null);
    asking.set(server, p);
  }
  return p;
}

/** True or false once the server has answered, null while unknown. */
export function useServerKeepsBackups(): boolean | null {
  const server = useApp((s) => s.account?.server ?? "");
  const [value, setValue] = useState<boolean | null>(() => (server ? keeps.get(server) ?? null : null));
  useEffect(() => {
    if (!server) return;
    let live = true;
    void askServer(server).then((v) => live && setValue(v));
    return () => {
      live = false;
    };
  }, [server]);
  return value;
}
