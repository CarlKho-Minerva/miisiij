// Recent calls' technical records, kept only on this device. The person
// sees the exact JSON before saving, sharing or sending it.
import { useEffect, useState } from "react";
import { engine, errorWords } from "../app/services";
import { clearRecords, deleteRecord, listRecords } from "../calls/diagStore";
import { sanitizeRecord, verdictSentence, type CallRecord } from "../lib/diagnostics";
import { notify } from "../state/store";
import { Confirm, Sheet } from "../ui/parts";

function reportJson(rec: CallRecord): string {
  return JSON.stringify({ kind: "miisiij-call-diagnostics", app: `web ${__APP_VERSION__}`, record: sanitizeRecord(rec) }, null, 2);
}

export function Diagnostics() {
  const [records, setRecords] = useState<CallRecord[] | null>(null);
  const [open, setOpen] = useState<CallRecord | null>(null);
  const [clear, setClear] = useState(false);
  const load = () =>
    listRecords()
      .then(setRecords)
      .catch(() => setRecords([]));
  useEffect(() => {
    void load();
  }, []);
  return (
    <div className="stack">
      <p className="secondary">
        After each call, Miisiij keeps a technical record on this device: connection numbers every two seconds, device and network changes, reconnects, how long setup took, and errors. It never includes what was said or written, names, ids of people, sound or video. Nothing is collected about how you use the app. Records leave this device only if you send one.
      </p>
      <div className="list-section" data-testid="diag-list">
        {records?.map((r) => (
          <button key={r.id} className="list-row" onClick={() => setOpen(r)}>
            <span className="grow">
              <span style={{ display: "block" }}>{new Date(r.started).toLocaleString(undefined, { dateStyle: "medium", timeStyle: "short" })}</span>
              <span className={`caption ${r.verdict === "good" ? "good-text" : r.verdict === "poor" || r.verdict === "failed" ? "bad-text" : ""}`}>{verdictSentence(r)}</span>
            </span>
          </button>
        ))}
        {records && !records.length && <p className="secondary" style={{ padding: 12, margin: 0 }}>No calls recorded on this device yet.</p>}
      </div>
      {records && records.length > 0 && (
        <button className="btn danger" onClick={() => setClear(true)}>
          Delete all records
        </button>
      )}
      {open && <Report rec={open} onClose={() => setOpen(null)} onDeleted={() => (setOpen(null), void load())} />}
      {clear && (
        <Confirm
          title="Delete all call records?"
          body={<p>They are deleted from this device. Reports you already sent stay on the server for 14 days.</p>}
          confirm="Delete all"
          danger
          onClose={() => setClear(false)}
          onConfirm={async () => {
            await clearRecords();
            setClear(false);
            void load();
          }}
        />
      )}
    </div>
  );
}

function Report({ rec, onClose, onDeleted }: { rec: CallRecord; onClose: () => void; onDeleted: () => void }) {
  const json = reportJson(rec);
  const [sending, setSending] = useState(false);
  const [sent, setSent] = useState<string | null>(null);
  const file = () => new File([json], `miisiij-call-${rec.id}.json`, { type: "application/json" });
  const save = () => {
    const url = URL.createObjectURL(file());
    const a = document.createElement("a");
    a.href = url;
    a.download = `miisiij-call-${rec.id}.json`;
    document.body.appendChild(a);
    a.click();
    a.remove();
    setTimeout(() => URL.revokeObjectURL(url), 1000);
  };
  const canShare = typeof navigator.canShare === "function" && navigator.canShare({ files: [file()] });
  return (
    <Sheet title="Call report" onClose={onClose}>
      <div className="stack">
        <p>{verdictSentence(rec)}</p>
        <p className="caption">This is everything in the report, exactly as it would be saved or sent:</p>
        <pre className="json" data-testid="diag-json">
          {json}
        </pre>
        <div className="row" style={{ flexWrap: "wrap" }}>
          <button className="btn" onClick={save}>
            Save as a file
          </button>
          {canShare && (
            <button className="btn" onClick={() => void navigator.share({ files: [file()], title: "Miisiij call report" }).catch(() => undefined)}>
              Share
            </button>
          )}
          <button
            className="btn primary"
            disabled={sending || !!sent}
            onClick={async () => {
              setSending(true);
              try {
                const r = await engine().uploadDiagnostics(json);
                setSent(new Date(r.expires_at > 1e12 ? r.expires_at : r.expires_at * 1000).toLocaleDateString(undefined, { day: "numeric", month: "long" }));
              } catch (e) {
                notify(`The report could not be sent. ${errorWords(e)}`, "bad");
              }
              setSending(false);
            }}
          >
            {sent ? "Sent" : sending ? "Sending" : "Send this report"}
          </button>
        </div>
        {sent && <p className="good-text" role="status">Sent to your server. It keeps the report until {sent}, then deletes it.</p>}
        <p className="caption">Sending puts this report on your Miisiij server, where its administrator can read it.</p>
        <button
          className="btn link danger"
          onClick={async () => {
            await deleteRecord(rec.id);
            onDeleted();
          }}
        >
          Delete this record
        </button>
      </div>
    </Sheet>
  );
}
