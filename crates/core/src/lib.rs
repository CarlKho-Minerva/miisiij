//! Miisiij client engine.
//!
//! One synchronous `Engine` that every platform embeds. It owns identity,
//! the MLS sessions (via OpenMLS), message state, attachment encryption and
//! the local encrypted store. It has no UI, no async runtime and no socket
//! code of its own: a host gives it a `Transport` and a `Store`.

mod api;
pub mod archive;
pub mod blob;
pub mod content;
mod engine;
pub mod error;
pub mod identity;
pub mod mls;
pub mod model;
mod state;
pub mod store;
pub mod transport;
pub mod util;

pub use engine::{normalize_server, Engine};
pub use error::{Error, Result};
pub use state::Clock;

/// A clock for native hosts.
#[cfg(feature = "native")]
pub fn system_clock() -> Clock {
    std::sync::Arc::new(|| std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_millis() as u64).unwrap_or(0))
}
