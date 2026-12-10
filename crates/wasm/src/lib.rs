//! The browser binding. It must run inside a dedicated Web Worker, because
//! the engine is synchronous: it calls back into JavaScript for storage and
//! HTTP and waits for the answer. A worker may block; a page may not.
//!
//! The worker hands the engine one `host` object:
//!
//! ```js
//! {
//!   // Whole store file as bytes (empty Uint8Array if none). Synchronous:
//!   // back it with an OPFS FileSystemSyncAccessHandle.
//!   storeRead(): Uint8Array,
//!   // Append and flush before returning.
//!   storeAppend(bytes: Uint8Array): void,
//!   // Replace the whole file (truncate, write, flush).
//!   storeReplace(bytes: Uint8Array): void,
//!   // Synchronous HTTP (XMLHttpRequest with async = false). `token` is
//!   // null or the bearer token; `body` may be empty; `json` says which
//!   // content type to send. Return { status, body: Uint8Array }, or throw
//!   // if the request could not complete.
//!   http(method: string, url: string, token: string | null, body: Uint8Array, json: boolean): { status: number, body: Uint8Array },
//!   // Unix milliseconds.
//!   now(): number,
//! }
//! ```

use miisiij_core::store::{LogFile, LogStore};
use miisiij_core::transport::{HttpRequest, HttpResponse, Transport};
use miisiij_core::{Engine, Error};
use js_sys::{Function, Reflect, Uint8Array};
use std::sync::Arc;
use wasm_bindgen::prelude::*;

/// A JavaScript host object. The worker is single-threaded, so handing it
/// to the engine's `Send + Sync` slots is sound: it never leaves this thread.
struct Host(JsValue);
unsafe impl Send for Host {}
unsafe impl Sync for Host {}

impl Host {
    fn method(&self, name: &str) -> Result<Function, Error> {
        Reflect::get(&self.0, &JsValue::from_str(name))
            .ok()
            .and_then(|v| v.dyn_into::<Function>().ok())
            .ok_or_else(|| Error::Storage(format!("the host object has no `{name}` function")))
    }
}

fn js_err(e: JsValue) -> String {
    e.as_string().or_else(|| js_sys::Error::from(e).message().as_string()).unwrap_or_else(|| "unknown JavaScript error".into())
}

struct HostFile(Arc<Host>);

impl LogFile for HostFile {
    fn read_all(&mut self) -> Result<Vec<u8>, Error> {
        let out = self.0.method("storeRead")?.call0(&self.0 .0).map_err(|e| Error::Storage(js_err(e)))?;
        Ok(Uint8Array::new(&out).to_vec())
    }
    fn append(&mut self, data: &[u8]) -> Result<(), Error> {
        self.0.method("storeAppend")?.call1(&self.0 .0, &Uint8Array::from(data)).map(|_| ()).map_err(|e| Error::Storage(js_err(e)))
    }
    fn replace(&mut self, data: &[u8]) -> Result<(), Error> {
        self.0.method("storeReplace")?.call1(&self.0 .0, &Uint8Array::from(data)).map(|_| ()).map_err(|e| Error::Storage(js_err(e)))
    }
}

struct HostHttp(Arc<Host>);

impl Transport for HostHttp {
    fn send(&self, req: &HttpRequest) -> Result<HttpResponse, Error> {
        let f = self.0.method("http").map_err(|e| Error::Network(e.to_string()))?;
        let args = js_sys::Array::new();
        args.push(&JsValue::from_str(req.method));
        args.push(&JsValue::from_str(&req.url));
        args.push(&req.token.as_deref().map(JsValue::from_str).unwrap_or(JsValue::NULL));
        args.push(&Uint8Array::from(req.body.as_slice()));
        args.push(&JsValue::from_bool(req.json));
        let out = f.apply(&self.0 .0, &args).map_err(|e| Error::Network(js_err(e)))?;
        let status = Reflect::get(&out, &JsValue::from_str("status")).ok().and_then(|v| v.as_f64()).unwrap_or(0.0) as u16;
        if status == 0 {
            return Err(Error::Network("the request did not complete".into()));
        }
        let body = Reflect::get(&out, &JsValue::from_str("body")).map(|b| Uint8Array::new(&b).to_vec()).unwrap_or_default();
        Ok(HttpResponse { status, body })
    }
}

#[wasm_bindgen]
pub struct MiisiijEngine {
    inner: Engine,
}

#[wasm_bindgen]
impl MiisiijEngine {
    /// `storage_key` is 32 bytes. See docs/SECURITY.md for how the web
    /// client keeps it and why that is weaker than a native keychain.
    #[wasm_bindgen(constructor)]
    pub fn new(host: JsValue, storage_key: &[u8]) -> Result<MiisiijEngine, JsError> {
        console_error_panic_hook::set_once();
        let key: [u8; 32] = storage_key.try_into().map_err(|_| JsError::new("the storage key must be 32 bytes"))?;
        let host = Arc::new(Host(host));
        let clock_host = host.clone();
        let clock: miisiij_core::Clock = Arc::new(move || {
            clock_host.method("now").ok().and_then(|f| f.call0(&clock_host.0).ok()).and_then(|v| v.as_f64()).unwrap_or_else(js_sys::Date::now) as u64
        });
        let store = LogStore::new(HostFile(host.clone()), key);
        let inner = Engine::open(Box::new(store), Arc::new(HostHttp(host)), clock).map_err(|e| JsError::new(&e.to_string()))?;
        Ok(MiisiijEngine { inner })
    }

    /// The single door described in docs/ENGINE_API.md. Returns JSON text.
    pub fn call(&self, method: &str, args_json: &str) -> String {
        self.inner.call(method, args_json)
    }

    #[wasm_bindgen(js_name = attachmentUpload)]
    pub fn attachment_upload(&self, data: &[u8], meta_json: &str) -> String {
        self.inner.attachment_upload(data, meta_json)
    }

    #[wasm_bindgen(js_name = attachmentDownload)]
    pub fn attachment_download(&self, attachment_json: &str) -> Result<Vec<u8>, JsError> {
        self.inner.attachment_download(attachment_json).map_err(|e| JsError::new(&e))
    }
}

#[wasm_bindgen(js_name = engineVersion)]
pub fn engine_version() -> String {
    format!("{} (protocol {})", env!("CARGO_PKG_VERSION"), 1)
}
