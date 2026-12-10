//! Miisiij delivery server.
//!
//! An untrusted-for-content store-and-forward service for MLS ciphertext,
//! encrypted attachments and device-link bundles. See PROTOCOL.md at the
//! repository root for the contract.

pub mod client_addr;
pub mod config;
pub mod db;
pub mod housekeeping;
pub mod metrics;
pub mod push;
pub mod routes;
pub mod signup;
pub mod testing;
pub mod ws;

pub use config::Config;
pub use testing::TestServer;

use routes::{AppState, Inner};
use std::future::Future;
use std::net::SocketAddr;
use std::path::Path;
use std::sync::Arc;
use tokio_util::sync::CancellationToken;

/// Serves until `shutdown` resolves, then stops gracefully: open WebSockets
/// get a close frame, in-flight requests finish, background tasks stop.
pub async fn run(
    config: Config,
    listener: tokio::net::TcpListener,
    shutdown: impl Future<Output = ()> + Send + 'static,
) -> anyhow::Result<()> {
    let metrics = Arc::new(metrics::Metrics::default());
    let conn = db::open(&config.data_dir)?;
    std::fs::create_dir_all(routes::blobs::tmp_dir(&config.data_dir))?;
    std::fs::create_dir_all(routes::archive::tmp_dir(&config.data_dir))?;
    let signup_key = signup::AddressKey::load_or_create(&config.data_dir)?;
    let db = db::Db::new(conn, metrics.clone());
    let cancel = CancellationToken::new();
    let push = match &config.apns {
        Some(a) => Some(push::start(a, db.clone(), metrics.clone(), cancel.clone())?),
        None => None,
    };
    let web = match &config.web_dir {
        Some(dir) => {
            anyhow::ensure!(dir.join("index.html").is_file(), "MIISIIJ_WEB_DIR has no index.html");
            Some(routes::web_router(dir))
        }
        None => None,
    };
    let limiter = routes::limits::Limiter::new(config.rate_public, config.rate_device);
    let state = AppState(Arc::new(Inner {
        config,
        db,
        metrics,
        hub: Arc::new(ws::Hub::default()),
        push,
        limiter,
        signup_key,
        shutdown: cancel.clone(),
        web,
    }));
    housekeeping::spawn(state.clone());
    let app = routes::router(state.clone());
    let addr = listener.local_addr()?;
    tracing::info!(
        target: "miisiij::server",
        %addr,
        calls = state.config.livekit.is_some(),
        apns = state.push.is_some(),
        web = state.web.is_some(),
        admin = state.config.admin_token.is_some(),
        open_signup = state.config.open_signup.enabled,
        "listening"
    );
    let on_shutdown = cancel.clone();
    let served = axum::serve(listener, app.into_make_service_with_connect_info::<SocketAddr>())
        .with_graceful_shutdown(async move {
            shutdown.await;
            on_shutdown.cancel();
        })
        .await;
    cancel.cancel();
    tracing::info!(target: "miisiij::server", "stopped");
    served?;
    Ok(())
}

/// Creates an invitation with no inviter and returns its code. This is how
/// the first account is bootstrapped (`miisiij-server invite`).
pub fn create_invite(data_dir: &Path, max_uses: u32, days: u32) -> anyhow::Result<String> {
    anyhow::ensure!(max_uses >= 1, "an invitation needs at least one use");
    anyhow::ensure!((1..=365).contains(&days), "days must be 1 to 365");
    let conn = db::open(data_dir)?;
    Ok(routes::accounts::insert_invite(&conn, None, max_uses, days as u64 * 86400)?.code)
}

/// Aggregate counts for `miisiij-server stats`.
pub fn stats(data_dir: &Path) -> anyhow::Result<metrics::Gauges> {
    let conn = db::open(data_dir)?;
    Ok(routes::admin::gauges(&conn, routes::now_secs())?)
}

/// One line per event on stderr, filtered by `RUST_LOG` (default `info`).
pub fn init_logging() {
    use tracing_subscriber::EnvFilter;
    let filter = EnvFilter::try_from_default_env().unwrap_or_else(|_| EnvFilter::new("info"));
    let _ = tracing_subscriber::fmt()
        .with_env_filter(filter)
        .with_writer(std::io::stderr)
        .with_ansi(std::io::IsTerminal::is_terminal(&std::io::stderr()))
        .try_init();
}
