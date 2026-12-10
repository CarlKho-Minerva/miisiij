import { describe, expect, it } from "vitest";
import type { ArchiveStatus } from "../core/types";
import { NO_BACKUPS_HERE, backupResultSentence, backupSubtitle, lastBackupSentence, restoreWords, serverKeepsBackups, whenWords } from "./backup";

const NOTICE = "Miisiij keeps an encrypted copy of your messages on your family's server.";
const at = (h: number, m: number, daysAgo = 0) => {
  const d = new Date(2026, 11, 10, h, m);
  d.setDate(d.getDate() - daysAgo);
  return d.getTime();
};
const NOW = at(15, 0);
const status = (over: Partial<ArchiveStatus> = {}): ArchiveStatus => ({ enabled: false, last_success: null, size: 0, last_error: null, due: false, notice: NOTICE, ...over });

describe("message backup words", () => {
  it("knows whether a server keeps backups", () => {
    expect(serverKeepsBackups({ max_archive_bytes: 67_108_864 })).toBe(true);
    expect(serverKeepsBackups({ max_archive_bytes: 0 })).toBe(false);
    expect(serverKeepsBackups({})).toBe(false);
    expect(serverKeepsBackups(null)).toBe(false);
  });

  it("says when, in words", () => {
    expect(whenWords(at(3, 10), NOW)).toMatch(/^today at 3:10\sAM$/);
    expect(whenWords(at(21, 5, 1), NOW)).toMatch(/^yesterday at 9:05\sPM$/);
    expect(whenWords(at(9, 0, 3), NOW)).toMatch(/^on \w+day at 9:00\sAM$/);
  });

  it("gives the settings row a state subtitle", () => {
    expect(backupSubtitle(status(), true, NOW)).toBe("Off");
    expect(backupSubtitle(status({ enabled: true, last_success: at(3, 10) }), true, NOW)).toMatch(/^Last backed up today at 3:10\sAM$/);
    expect(backupSubtitle(status({ enabled: true }), null, NOW)).toBe("On, not backed up yet");
    expect(backupSubtitle(status({ enabled: true }), false, NOW)).toBe(NO_BACKUPS_HERE);
    expect(backupSubtitle(null, null, NOW)).toBe("");
  });

  it("puts the last backup and its size in a sentence", () => {
    expect(lastBackupSentence(status({ enabled: true }), NOW)).toBe("Not backed up yet.");
    expect(lastBackupSentence(status({ enabled: true, last_success: at(3, 10), size: 65_571 }), NOW)).toMatch(/^Last backed up today at 3:10\sAM\. The copy on the server is 64 KB\.$/);
  });

  it("says what Back up now did", () => {
    expect(backupResultSentence({ uploaded: true, message: "Backed up.", size: 1, conversations: 2, messages: 4 })).toBe("Backed up 4 messages in 2 conversations.");
    expect(backupResultSentence({ uploaded: true, message: "Backed up.", size: 1, conversations: 1, messages: 1 })).toBe("Backed up 1 message in 1 conversation.");
    expect(backupResultSentence({ uploaded: false, message: "Nothing has changed since the last backup.", size: 1, conversations: 2, messages: 4 })).toBe("Nothing has changed since the last backup.");
  });

  it("says what a restore brought back", () => {
    expect(restoreWords({ found: true, conversations: 3, messages: 120, already_present: 0 }).lead).toMatch(/^Restored 120 messages in 3 conversations\./);
    expect(restoreWords({ found: false, conversations: 0, messages: 0, already_present: 0 }).title).toBe("There was no message backup");
    expect(restoreWords({ found: true, conversations: 2, messages: 0, already_present: 4 }).title).toBe("Your messages are here");
  });
});
