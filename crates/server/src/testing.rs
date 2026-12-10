//! An in-process server for integration tests, in this crate and in others.

use crate::Config;
use std::io::{Read, Write};
use std::path::PathBuf;
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

/// A server on `127.0.0.1:<ephemeral port>`, running on its own tokio
/// runtime in a background thread. Dropping it stops it, like `stop`.
pub struct TestServer {
    pub base_url: String,
    pub data_dir: PathBuf,
    stop_tx: Option<tokio::sync::oneshot::Sender<()>>,
    thread: Option<JoinHandle<anyhow::Result<()>>>,
}

impl TestServer {
    /// Fresh temporary data directory (kept after `stop`, under the OS temp dir).
    pub fn start() -> Self {
        let dir = tempfile::Builder::new()
            .prefix("miisiij-test-")
            .tempdir()
            .expect("creating a temporary data directory")
            .keep();
        Self::start_in(dir)
    }

    /// Reuses a data directory, for restart tests.
    pub fn start_in(data_dir: PathBuf) -> Self {
        Self::start_with(Config::for_data_dir(data_dir))
    }

    /// Any configuration; `listen` is replaced by an ephemeral port.
    pub fn start_with(mut config: Config) -> Self {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("binding an ephemeral port");
        listener.set_nonblocking(true).expect("non-blocking listener");
        let addr = listener.local_addr().expect("local address");
        config.listen = addr;
        let data_dir = config.data_dir.clone();
        let (stop_tx, stop_rx) = tokio::sync::oneshot::channel::<()>();
        let thread = std::thread::Builder::new()
            .name("miisiij-test-server".into())
            .spawn(move || -> anyhow::Result<()> {
                let rt = tokio::runtime::Builder::new_multi_thread().worker_threads(4).enable_all().build()?;
                let out = rt.block_on(async move {
                    let listener = tokio::net::TcpListener::from_std(listener)?;
                    crate::run(config, listener, async move {
                        let _ = stop_rx.await;
                    })
                    .await
                });
                rt.shutdown_timeout(Duration::from_secs(5));
                out
            })
            .expect("spawning the server thread");
        let mut server =
            TestServer { base_url: format!("http://{addr}"), data_dir, stop_tx: Some(stop_tx), thread: Some(thread) };
        server.wait_ready(addr);
        server
    }

    fn wait_ready(&mut self, addr: std::net::SocketAddr) {
        let deadline = Instant::now() + Duration::from_secs(10);
        loop {
            if self.thread.as_ref().is_some_and(|t| t.is_finished()) {
                let res = self.thread.take().expect("thread").join();
                panic!("test server exited during startup: {res:?}");
            }
            if healthz(addr) {
                return;
            }
            assert!(Instant::now() < deadline, "test server did not become ready");
            std::thread::sleep(Duration::from_millis(20));
        }
    }

    /// Creates an invitation with no inviter, valid 7 days.
    pub fn invite(&self, max_uses: u32) -> String {
        crate::create_invite(&self.data_dir, max_uses, 7).expect("creating an invitation")
    }

    /// `ws://` URL of the WebSocket endpoint.
    pub fn ws_url(&self) -> String {
        format!("{}/v1/ws", self.base_url.replacen("http://", "ws://", 1))
    }

    /// Graceful stop; the data directory is kept.
    pub fn stop(mut self) {
        self.shutdown();
    }

    fn shutdown(&mut self) {
        if let Some(tx) = self.stop_tx.take() {
            let _ = tx.send(());
        }
        if let Some(t) = self.thread.take() {
            match t.join() {
                Ok(Ok(())) => {}
                Ok(Err(e)) => eprintln!("test server stopped with an error: {e:#}"),
                Err(_) => eprintln!("test server thread panicked"),
            }
        }
    }
}

impl Drop for TestServer {
    fn drop(&mut self) {
        self.shutdown();
    }
}

fn healthz(addr: std::net::SocketAddr) -> bool {
    let Ok(mut s) = std::net::TcpStream::connect_timeout(&addr, Duration::from_millis(200)) else { return false };
    let _ = s.set_read_timeout(Some(Duration::from_secs(1)));
    if s.write_all(b"GET /healthz HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n").is_err() {
        return false;
    }
    let mut buf = Vec::new();
    let _ = s.read_to_end(&mut buf);
    buf.starts_with(b"HTTP/1.1 200")
}
