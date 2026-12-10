// Local storage for per-call technical records (IndexedDB). Every record is
// passed through sanitizeRecord before it is written and after it is read.
import { sanitizeRecord, type CallRecord } from "../lib/diagnostics";

const DB = "miisiij-diagnostics";
const STORE = "calls";
const KEEP = 30;

function open(): Promise<IDBDatabase> {
  return new Promise((resolve, reject) => {
    const req = indexedDB.open(DB, 1);
    req.onupgradeneeded = () => req.result.createObjectStore(STORE, { keyPath: "id" });
    req.onsuccess = () => resolve(req.result);
    req.onerror = () => reject(req.error);
  });
}

function run<T>(mode: IDBTransactionMode, fn: (s: IDBObjectStore) => IDBRequest<T> | void): Promise<T | undefined> {
  return open().then(
    (db) =>
      new Promise<T | undefined>((resolve, reject) => {
        const tx = db.transaction(STORE, mode);
        const req = fn(tx.objectStore(STORE));
        tx.oncomplete = () => {
          db.close();
          resolve(req ? req.result : undefined);
        };
        tx.onerror = () => {
          db.close();
          reject(tx.error);
        };
      }),
  );
}

export async function saveRecord(rec: CallRecord): Promise<void> {
  const clean = sanitizeRecord(rec);
  await run("readwrite", (s) => s.put(clean));
  const all = await listRecords();
  const extra = all.slice(KEEP);
  if (extra.length) await run("readwrite", (s) => void extra.forEach((r) => s.delete(r.id)));
}

export async function listRecords(): Promise<CallRecord[]> {
  const rows = ((await run<unknown[]>("readonly", (s) => s.getAll())) ?? []).map(sanitizeRecord);
  return rows.sort((a, b) => b.started - a.started);
}

export async function deleteRecord(id: string): Promise<void> {
  await run("readwrite", (s) => s.delete(id));
}

export async function clearRecords(): Promise<void> {
  await run("readwrite", (s) => s.clear());
}
