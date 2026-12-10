//! The native binding. Deliberately tiny: one object, and the single
//! `call(method, args_json)` door documented in docs/ENGINE_API.md, so the
//! Swift and Kotlin sides cannot drift from the web side.

use miisiij_core::store::{FileLog, LogStore};
use miisiij_core::transport::UreqTransport;
use std::sync::Arc;

uniffi::setup_scaffolding!();

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum EngineError {
    #[error("{message}")]
    Failed { message: String },
}

#[derive(uniffi::Object)]
pub struct MiisiijEngine {
    inner: miisiij_core::Engine,
}

#[uniffi::export]
impl MiisiijEngine {
    /// Opens (or creates) the engine's encrypted store at `store_path`.
    /// `storage_key` is 32 random bytes that the app keeps in the platform
    /// keychain; without it the store file cannot be read.
    #[uniffi::constructor]
    pub fn open(store_path: String, storage_key: Vec<u8>) -> Result<Arc<Self>, EngineError> {
        let key: [u8; 32] = storage_key.try_into().map_err(|_| EngineError::Failed { message: "the storage key must be 32 bytes".into() })?;
        let store = LogStore::new(FileLog::new(store_path), key);
        let inner = miisiij_core::Engine::open(Box::new(store), Arc::new(UreqTransport::new()), miisiij_core::system_clock())
            .map_err(|e| EngineError::Failed { message: e.to_string() })?;
        Ok(Arc::new(MiisiijEngine { inner }))
    }

    /// Blocking. Call it off the main thread.
    pub fn call(&self, method: String, args_json: String) -> String {
        self.inner.call(&method, &args_json)
    }

    /// Encrypts and uploads a file. Returns `{"ok": attachment}` or `{"err": ...}`.
    pub fn attachment_upload(&self, data: Vec<u8>, meta_json: String) -> String {
        self.inner.attachment_upload(&data, &meta_json)
    }

    /// Downloads, verifies and decrypts an attachment.
    pub fn attachment_download(&self, attachment_json: String) -> Result<Vec<u8>, EngineError> {
        self.inner.attachment_download(&attachment_json).map_err(|message| EngineError::Failed { message })
    }
}

#[uniffi::export]
pub fn engine_version() -> String {
    format!("{} (protocol {})", env!("CARGO_PKG_VERSION"), 1)
}
