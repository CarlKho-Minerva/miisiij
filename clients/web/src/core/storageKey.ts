// The 32-byte key that encrypts the engine's store on disk.
//
// It is kept in IndexedDB, encrypted (wrapped) with an AES-GCM key that
// WebCrypto created as non-extractable: script can ask the browser to use
// that key but can never read its bytes. This protects the store file from
// being read on its own (copied out of the profile folder, for example). It
// does not protect against code running in this page, which is why the
// Privacy screen says a web page is only as trustworthy as its server.

const DB = "miisiij-keys";
const STORE = "keys";
const RECORD = "storage";

interface Wrapped {
  wrap: CryptoKey;
  iv: Uint8Array;
  data: ArrayBuffer;
}

function openDb(): Promise<IDBDatabase> {
  return new Promise((resolve, reject) => {
    const req = indexedDB.open(DB, 1);
    req.onupgradeneeded = () => req.result.createObjectStore(STORE);
    req.onsuccess = () => resolve(req.result);
    req.onerror = () => reject(req.error);
  });
}

function tx<T>(db: IDBDatabase, mode: IDBTransactionMode, run: (s: IDBObjectStore) => IDBRequest<T>): Promise<T> {
  return new Promise((resolve, reject) => {
    const t = db.transaction(STORE, mode);
    const req = run(t.objectStore(STORE));
    t.oncomplete = () => resolve(req.result);
    t.onerror = () => reject(t.error);
    t.onabort = () => reject(t.error);
  });
}

/** Returns the existing storage key, or null if none was ever made. */
export async function loadStorageKey(): Promise<Uint8Array | null> {
  const db = await openDb();
  try {
    const rec = (await tx(db, "readonly", (s) => s.get(RECORD))) as Wrapped | undefined;
    if (!rec) return null;
    const raw = await crypto.subtle.decrypt({ name: "AES-GCM", iv: rec.iv as BufferSource }, rec.wrap, rec.data);
    return new Uint8Array(raw);
  } finally {
    db.close();
  }
}

/** Makes a new random storage key and keeps it wrapped. */
export async function createStorageKey(): Promise<Uint8Array> {
  const key = crypto.getRandomValues(new Uint8Array(32));
  const wrap = await crypto.subtle.generateKey({ name: "AES-GCM", length: 256 }, false, ["encrypt", "decrypt"]);
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const data = await crypto.subtle.encrypt({ name: "AES-GCM", iv }, wrap, key);
  const db = await openDb();
  try {
    await tx(db, "readwrite", (s) => s.put({ wrap, iv, data } satisfies Wrapped, RECORD));
  } finally {
    db.close();
  }
  return key;
}

export async function deleteStorageKey(): Promise<void> {
  const db = await openDb();
  try {
    await tx(db, "readwrite", (s) => s.delete(RECORD));
  } finally {
    db.close();
  }
}
