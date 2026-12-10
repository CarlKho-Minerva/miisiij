//! Local persistence.
//!
//! The engine keeps its state as key-value pairs and hands the store one
//! atomic batch per operation. `LogStore` appends each batch to a single
//! file as an authenticated, encrypted record (XChaCha20-Poly1305 under a
//! storage key the host keeps in its secure storage), so nothing readable
//! sits on disk and a torn final write is detected and dropped on load.

use crate::error::{Error, Result};
use crate::util::random_bytes;
use chacha20poly1305::aead::{Aead, Payload};
use chacha20poly1305::{KeyInit, XChaCha20Poly1305};
use std::collections::{BTreeMap, HashMap};
use std::sync::{Arc, Mutex};

pub type Batch = Vec<(Vec<u8>, Option<Vec<u8>>)>;

pub trait Store: Send {
    /// Every live key-value pair. Called once at start-up.
    fn load(&mut self) -> Result<Vec<(Vec<u8>, Vec<u8>)>>;
    /// Applies the batch atomically and durably: either all of it survives a
    /// crash or none of it does.
    fn commit(&mut self, batch: &Batch) -> Result<()>;
}

/// Byte-level file access, so the same log format works on a native file
/// and on a browser's origin-private file system.
pub trait LogFile: Send {
    fn read_all(&mut self) -> Result<Vec<u8>>;
    /// Appends and flushes to stable storage before returning.
    fn append(&mut self, data: &[u8]) -> Result<()>;
    /// Replaces the whole content, atomically where the platform allows.
    fn replace(&mut self, data: &[u8]) -> Result<()>;
}

const LABEL: &[u8] = b"miisiij/store/v1";
const MAX_RECORD: usize = 4 * 1024 * 1024;

pub struct LogStore<F: LogFile> {
    file: F,
    key: [u8; 32],
    next_index: u64,
    file_bytes: usize,
    sizes: HashMap<Vec<u8>, usize>,
    live_bytes: usize,
}

impl<F: LogFile> LogStore<F> {
    pub fn new(file: F, key: [u8; 32]) -> Self {
        LogStore { file, key, next_index: 0, file_bytes: 0, sizes: HashMap::new(), live_bytes: 0 }
    }

    fn seal_record(&self, index: u64, batch_bytes: &[u8]) -> Result<Vec<u8>> {
        let nonce = random_bytes::<24>()?;
        let mut aad = LABEL.to_vec();
        aad.extend_from_slice(&index.to_be_bytes());
        let cipher = XChaCha20Poly1305::new((&self.key).into());
        let sealed = cipher
            .encrypt((&nonce).into(), Payload { msg: batch_bytes, aad: &aad })
            .map_err(|_| Error::Storage("could not seal a store record".into()))?;
        let mut out = Vec::with_capacity(4 + 24 + sealed.len());
        out.extend_from_slice(&((24 + sealed.len()) as u32).to_be_bytes());
        out.extend_from_slice(&nonce);
        out.extend_from_slice(&sealed);
        Ok(out)
    }

    /// Replays the file. Returns the live map and how many records and bytes
    /// were valid. Stops at the first record that is short or fails
    /// authentication (a torn write, or the wrong key).
    fn replay(&mut self) -> Result<(BTreeMap<Vec<u8>, Vec<u8>>, u64, usize, bool)> {
        let data = self.file.read_all()?;
        let cipher = XChaCha20Poly1305::new((&self.key).into());
        let mut live = BTreeMap::new();
        let mut pos = 0usize;
        let mut index = 0u64;
        let mut clean = true;
        while pos < data.len() {
            if data.len() - pos < 4 {
                clean = false;
                break;
            }
            let len = u32::from_be_bytes(data[pos..pos + 4].try_into().unwrap()) as usize;
            if len < 24 + 16 || data.len() - pos - 4 < len {
                clean = false;
                break;
            }
            let record = &data[pos + 4..pos + 4 + len];
            let mut aad = LABEL.to_vec();
            aad.extend_from_slice(&index.to_be_bytes());
            let Ok(plain) = cipher.decrypt((&record[..24]).into(), Payload { msg: &record[24..], aad: &aad }) else {
                if index == 0 {
                    return Err(Error::Storage("the local store could not be opened with this key".into()));
                }
                clean = false;
                break;
            };
            apply_batch_bytes(&plain, &mut live)?;
            pos += 4 + len;
            index += 1;
        }
        Ok((live, index, pos, clean))
    }

    fn compact(&mut self) -> Result<()> {
        let (live, _, _, _) = self.replay()?;
        let mut out = Vec::new();
        let mut index = 0u64;
        let mut chunk = Vec::new();
        for (k, v) in &live {
            encode_op(&mut chunk, k, Some(v));
            if chunk.len() >= MAX_RECORD {
                out.extend_from_slice(&self.seal_record(index, &chunk)?);
                index += 1;
                chunk.clear();
            }
        }
        if !chunk.is_empty() || index == 0 {
            out.extend_from_slice(&self.seal_record(index, &chunk)?);
            index += 1;
        }
        self.file.replace(&out)?;
        self.next_index = index;
        self.file_bytes = out.len();
        Ok(())
    }
}

fn encode_op(out: &mut Vec<u8>, key: &[u8], value: Option<&Vec<u8>>) {
    out.push(if value.is_some() { 1 } else { 0 });
    out.extend_from_slice(&(key.len() as u32).to_be_bytes());
    out.extend_from_slice(key);
    if let Some(v) = value {
        out.extend_from_slice(&(v.len() as u32).to_be_bytes());
        out.extend_from_slice(v);
    }
}

fn apply_batch_bytes(mut data: &[u8], live: &mut BTreeMap<Vec<u8>, Vec<u8>>) -> Result<()> {
    let bad = || Error::Storage("a store record is malformed".into());
    fn take<'a>(data: &mut &'a [u8], n: usize) -> Option<&'a [u8]> {
        if data.len() < n {
            return None;
        }
        let (a, b) = data.split_at(n);
        *data = b;
        Some(a)
    }
    while !data.is_empty() {
        let op = take(&mut data, 1).ok_or_else(bad)?[0];
        let klen = u32::from_be_bytes(take(&mut data, 4).ok_or_else(bad)?.try_into().unwrap()) as usize;
        let key = take(&mut data, klen).ok_or_else(bad)?.to_vec();
        if op == 1 {
            let vlen = u32::from_be_bytes(take(&mut data, 4).ok_or_else(bad)?.try_into().unwrap()) as usize;
            let value = take(&mut data, vlen).ok_or_else(bad)?.to_vec();
            live.insert(key, value);
        } else {
            live.remove(&key);
        }
    }
    Ok(())
}

impl<F: LogFile> Store for LogStore<F> {
    fn load(&mut self) -> Result<Vec<(Vec<u8>, Vec<u8>)>> {
        let (live, records, valid_bytes, clean) = self.replay()?;
        self.next_index = records;
        self.file_bytes = valid_bytes;
        self.sizes = live.iter().map(|(k, v)| (k.clone(), k.len() + v.len())).collect();
        self.live_bytes = self.sizes.values().sum();
        if !clean {
            // Drop the torn tail so later appends line up with the index.
            self.compact()?;
        }
        Ok(live.into_iter().collect())
    }

    fn commit(&mut self, batch: &Batch) -> Result<()> {
        if batch.is_empty() {
            return Ok(());
        }
        let mut bytes = Vec::new();
        for (k, v) in batch {
            encode_op(&mut bytes, k, v.as_ref());
        }
        let record = self.seal_record(self.next_index, &bytes)?;
        self.file.append(&record)?;
        self.next_index += 1;
        self.file_bytes += record.len();
        for (k, v) in batch {
            let old = match v {
                Some(v) => self.sizes.insert(k.clone(), k.len() + v.len()),
                None => self.sizes.remove(k),
            };
            self.live_bytes = self.live_bytes + v.as_ref().map(|v| k.len() + v.len()).unwrap_or(0) - old.unwrap_or(0);
        }
        if self.file_bytes > 512 * 1024 && self.file_bytes > 3 * self.live_bytes {
            self.compact()?;
        }
        Ok(())
    }
}

/// In-memory store for tests. Clones share the same data, so a test can
/// "restart" a client by building a new engine on a clone.
#[derive(Clone, Default)]
pub struct MemStore {
    pub data: Arc<Mutex<BTreeMap<Vec<u8>, Vec<u8>>>>,
    /// When set, `commit` fails without writing: a crash before persistence.
    pub fail: Arc<Mutex<bool>>,
}

impl MemStore {
    pub fn new() -> Self {
        Self::default()
    }
    /// A deep copy: the state as it was at this instant.
    pub fn snapshot(&self) -> MemStore {
        MemStore { data: Arc::new(Mutex::new(self.data.lock().unwrap().clone())), fail: Arc::default() }
    }
    pub fn set_fail(&self, fail: bool) {
        *self.fail.lock().unwrap() = fail;
    }
}

impl Store for MemStore {
    fn load(&mut self) -> Result<Vec<(Vec<u8>, Vec<u8>)>> {
        Ok(self.data.lock().unwrap().iter().map(|(k, v)| (k.clone(), v.clone())).collect())
    }
    fn commit(&mut self, batch: &Batch) -> Result<()> {
        if *self.fail.lock().unwrap() {
            return Err(Error::Storage("simulated storage failure".into()));
        }
        let mut data = self.data.lock().unwrap();
        for (k, v) in batch {
            match v {
                Some(v) => {
                    data.insert(k.clone(), v.clone());
                }
                None => {
                    data.remove(k);
                }
            }
        }
        Ok(())
    }
}

/// A log file held in memory, for tests of the log format itself.
#[derive(Clone, Default)]
pub struct MemLog(pub Arc<Mutex<Vec<u8>>>);

impl LogFile for MemLog {
    fn read_all(&mut self) -> Result<Vec<u8>> {
        Ok(self.0.lock().unwrap().clone())
    }
    fn append(&mut self, data: &[u8]) -> Result<()> {
        self.0.lock().unwrap().extend_from_slice(data);
        Ok(())
    }
    fn replace(&mut self, data: &[u8]) -> Result<()> {
        *self.0.lock().unwrap() = data.to_vec();
        Ok(())
    }
}

#[cfg(feature = "native")]
pub struct FileLog {
    path: std::path::PathBuf,
}

#[cfg(feature = "native")]
impl FileLog {
    pub fn new(path: impl Into<std::path::PathBuf>) -> Self {
        FileLog { path: path.into() }
    }
}

#[cfg(feature = "native")]
impl LogFile for FileLog {
    fn read_all(&mut self) -> Result<Vec<u8>> {
        match std::fs::read(&self.path) {
            Ok(d) => Ok(d),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Vec::new()),
            Err(e) => Err(Error::Storage(format!("read failed: {e}"))),
        }
    }
    fn append(&mut self, data: &[u8]) -> Result<()> {
        use std::io::Write;
        let io = |e: std::io::Error| Error::Storage(format!("write failed: {e}"));
        let mut f = std::fs::OpenOptions::new().create(true).append(true).open(&self.path).map_err(io)?;
        f.write_all(data).map_err(io)?;
        f.sync_data().map_err(io)
    }
    fn replace(&mut self, data: &[u8]) -> Result<()> {
        use std::io::Write;
        let io = |e: std::io::Error| Error::Storage(format!("write failed: {e}"));
        let tmp = self.path.with_extension("tmp");
        let mut f = std::fs::File::create(&tmp).map_err(io)?;
        f.write_all(data).map_err(io)?;
        f.sync_all().map_err(io)?;
        std::fs::rename(&tmp, &self.path).map_err(io)?;
        if let Some(dir) = self.path.parent() {
            if let Ok(d) = std::fs::File::open(dir) {
                let _ = d.sync_all();
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn put(k: &str, v: &str) -> (Vec<u8>, Option<Vec<u8>>) {
        (k.as_bytes().to_vec(), Some(v.as_bytes().to_vec()))
    }

    #[test]
    fn log_round_trip_and_reopen() {
        let log = MemLog::default();
        let mut s = LogStore::new(log.clone(), [1; 32]);
        assert!(s.load().unwrap().is_empty());
        s.commit(&vec![put("a", "1"), put("b", "2")]).unwrap();
        s.commit(&vec![put("a", "3"), (b"b".to_vec(), None)]).unwrap();
        let mut again = LogStore::new(log.clone(), [1; 32]);
        assert_eq!(again.load().unwrap(), vec![(b"a".to_vec(), b"3".to_vec())]);
    }

    #[test]
    fn nothing_readable_on_disk_and_wrong_key_fails() {
        let log = MemLog::default();
        let mut s = LogStore::new(log.clone(), [1; 32]);
        s.load().unwrap();
        s.commit(&vec![put("secret-key-name", "PLAINTEXT-MARKER-12345")]).unwrap();
        let raw = log.0.lock().unwrap().clone();
        assert!(!raw.windows(22).any(|w| w == b"PLAINTEXT-MARKER-12345"));
        assert!(!raw.windows(15).any(|w| w == b"secret-key-name"));
        let mut wrong = LogStore::new(log.clone(), [2; 32]);
        assert!(wrong.load().is_err());
    }

    #[test]
    fn torn_tail_is_dropped() {
        let log = MemLog::default();
        let mut s = LogStore::new(log.clone(), [1; 32]);
        s.load().unwrap();
        s.commit(&vec![put("a", "1")]).unwrap();
        s.commit(&vec![put("b", "2")]).unwrap();
        // Simulate a crash half way through the second record.
        let len = log.0.lock().unwrap().len();
        log.0.lock().unwrap().truncate(len - 5);
        let mut again = LogStore::new(log.clone(), [1; 32]);
        assert_eq!(again.load().unwrap(), vec![(b"a".to_vec(), b"1".to_vec())]);
        // And the store keeps working afterwards.
        again.commit(&vec![put("c", "3")]).unwrap();
        let mut third = LogStore::new(log.clone(), [1; 32]);
        assert_eq!(third.load().unwrap().len(), 2);
    }

    #[test]
    fn compaction_keeps_live_data() {
        let log = MemLog::default();
        let mut s = LogStore::new(log.clone(), [9; 32]);
        s.load().unwrap();
        let big = "x".repeat(50_000);
        for i in 0..60 {
            s.commit(&vec![put("same-key", &format!("{big}{i}"))]).unwrap();
        }
        s.commit(&vec![put("other", "v")]).unwrap();
        assert!(log.0.lock().unwrap().len() < 1_000_000, "log should have been compacted");
        let mut again = LogStore::new(log, [9; 32]);
        let live = again.load().unwrap();
        assert_eq!(live.len(), 2);
        assert!(live.iter().any(|(k, v)| k == b"same-key" && v.ends_with(b"59")));
    }
}
