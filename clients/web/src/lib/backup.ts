// Words for the message backup (docs/ENGINE_API.md, "Message archive").
// Pure functions, so the screens and their tests agree on every sentence.
import type { ArchiveRestoreResult, ArchiveStatus, BackupResult, ServerInfo } from "../core/types";
import { clockTime, dayLabel, fileSize } from "./format";

/** The line a restored conversation shows where the composer would be. */
export const RESTORED_LINE = "You'll be back in this conversation when someone in it opens Miisiij.";

export const NO_BACKUPS_HERE = "This server does not keep message backups.";

export const TURN_OFF_BODY = "This removes the copy on the server.";

/** What the engine says when turning off had to wait for the network. */
export const REMOVAL_WAITS = "Backups are off on this device. The copy on the server will be removed when the network is back.";

export const BROWSER_SCHEDULE = "This browser backs up only while Miisiij is open in it, about once a day.";

export const WHAT_IS_LEFT_OUT = "Photos and files are not copied into the backup, and ones older than 30 days can't be opened after a restore. Messages set to disappear are never backed up.";

/** Whether this server keeps backups; an older server leaves the field out. */
export function serverKeepsBackups(info: Pick<ServerInfo, "max_archive_bytes"> | null | undefined): boolean {
  return !!info && typeof info.max_archive_bytes === "number" && info.max_archive_bytes > 0;
}

function plural(n: number, word: string): string {
  return `${n} ${word}${n === 1 ? "" : "s"}`;
}

/** "today at 3:10 AM", "yesterday at 9:05 PM", "on Monday at ...", "on 3 March at ...". */
export function whenWords(ts: number, now: number = Date.now()): string {
  const day = dayLabel(ts, now);
  const d = day === "Today" ? "today" : day === "Yesterday" ? "yesterday" : `on ${day}`;
  return `${d} at ${clockTime(ts)}`;
}

/** The subtitle under "Message backup" in the settings list. */
export function backupSubtitle(status: ArchiveStatus | null, keeps: boolean | null, now: number = Date.now()): string {
  if (keeps === false) return NO_BACKUPS_HERE;
  if (!status) return "";
  if (!status.enabled) return "Off";
  if (status.last_success) return `Last backed up ${whenWords(status.last_success, now)}`;
  return "On, not backed up yet";
}

/** The last successful backup, in a sentence, for the backup screen. */
export function lastBackupSentence(status: ArchiveStatus, now: number = Date.now()): string {
  if (!status.last_success) return "Not backed up yet.";
  const size = status.size > 0 ? ` The copy on the server is ${fileSize(status.size)}.` : "";
  return `Last backed up ${whenWords(status.last_success, now)}.${size}`;
}

/** What "Back up now" did. */
export function backupResultSentence(r: BackupResult): string {
  if (!r.uploaded) return r.message;
  return `Backed up ${plural(r.messages, "message")} in ${plural(r.conversations, "conversation")}.`;
}

/** The result of `archive.restore` after a recovery kit, as a title and a sentence. */
export function restoreWords(r: ArchiveRestoreResult): { title: string; lead: string } {
  if (!r.found) {
    return {
      title: "There was no message backup",
      lead: "Your account is back, but there was no backup of your messages on this server, so earlier messages do not come back. Your conversations return as the people in them open Miisiij.",
    };
  }
  if (r.messages === 0) {
    return {
      title: "Your messages are here",
      lead: "Your backup was found, and every message in it was already on this device.",
    };
  }
  return {
    title: "Your messages are back",
    lead: `Restored ${plural(r.messages, "message")} in ${plural(r.conversations, "conversation")}. You can read them now, and you can write again in each conversation once someone in it opens Miisiij.`,
  };
}
