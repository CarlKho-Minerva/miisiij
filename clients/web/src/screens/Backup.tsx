// The message backup screen, drawn from plain props so each of its states
// (off, on, needs a recovery kit, a server that keeps no backups, an error)
// can be rendered and tested without an engine. Settings.tsx owns the
// engine calls.
import type { ArchiveStatus } from "../core/types";
import { BROWSER_SCHEDULE, NO_BACKUPS_HERE, WHAT_IS_LEFT_OUT, lastBackupSentence } from "../lib/backup";
import { Switch } from "../ui/parts";

export type BackupBusy = "on" | "off" | "now" | null;
export type BackupNote = { text: string; tone: "info" | "bad" } | null;

export interface BackupViewProps {
  /** `archive.status`, or null while it is read. */
  status: ArchiveStatus | null;
  /** Whether the server keeps backups; null while unknown. */
  keeps: boolean | null;
  busy: BackupBusy;
  /** The engine's sentence when turning on was refused for want of a kit. */
  needsKit: string | null;
  /** What the last action on this screen did. */
  note: BackupNote;
  now?: number;
  onSwitch: (on: boolean) => void;
  onBackUpNow: () => void;
  onMakeKit: () => void;
}

export function BackupView({ status, keeps, busy, needsKit, note, now, onSwitch, onBackUpNow, onMakeKit }: BackupViewProps) {
  const on = !!status?.enabled;
  const unavailable = keeps === false;
  const hint = unavailable ? NO_BACKUPS_HERE : on ? null : "An encrypted copy on your family's server, so your recovery kit can bring your messages back on a new device.";
  return (
    <div className="stack">
      <div className="list-section">
        <div className="list-row">
          <span className="grow">
            Back up my messages
            {hint && (
              <span className="caption" style={{ display: "block" }}>
                {hint}
              </span>
            )}
          </span>
          {/* On a server that stopped keeping backups the switch can still be turned off. */}
          <Switch label="Back up my messages" checked={on} disabled={!status || busy !== null || (unavailable && !on)} onChange={onSwitch} />
        </div>
      </div>
      {needsKit && (
        <div className="card stack">
          <p style={{ margin: 0 }} role="alert">
            {needsKit}
          </p>
          <button className="btn" onClick={onMakeKit}>
            Make a recovery kit
          </button>
        </div>
      )}
      {on && status && (
        <>
          <div className="card">
            <p style={{ margin: 0 }} data-testid="backup-notice">
              {status.notice}
            </p>
          </div>
          <div className="list-section">
            <div className="list-row">
              <span className="grow" data-testid="backup-last">
                {lastBackupSentence(status, now)}
              </span>
              <button className="btn small" disabled={busy !== null} onClick={onBackUpNow}>
                {busy === "now" ? "Backing up" : "Back up now"}
              </button>
            </div>
          </div>
          {status.last_error && (
            <p className="error-text" role="alert" data-testid="backup-error">
              {status.last_error}
            </p>
          )}
        </>
      )}
      {note && (
        <p className={note.tone === "bad" ? "error-text" : "secondary"} role={note.tone === "bad" ? "alert" : "status"} data-testid="backup-note">
          {note.text}
        </p>
      )}
      <p className="caption">
        {BROWSER_SCHEDULE} {WHAT_IS_LEFT_OUT}
      </p>
    </div>
  );
}
