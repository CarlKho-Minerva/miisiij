//! How the engine reaches the server. The engine is synchronous and does
//! not own sockets itself: a host hands it a `Transport`. Native builds get
//! a blocking HTTPS client; the browser build supplies one from JavaScript.

use crate::error::{Error, Result};

#[derive(Clone, Debug)]
pub struct HttpRequest {
    pub method: &'static str,
    /// Absolute URL.
    pub url: String,
    /// Bearer token, when the call is authenticated.
    pub token: Option<String>,
    pub body: Vec<u8>,
    /// `true`: JSON body. `false`: raw bytes (blobs, recovery data).
    pub json: bool,
}

#[derive(Clone, Debug)]
pub struct HttpResponse {
    pub status: u16,
    pub body: Vec<u8>,
}

pub trait Transport: Send + Sync {
    /// `Err` means the exchange did not complete (retryable). Any HTTP
    /// status, including 4xx and 5xx, is an `Ok` response.
    fn send(&self, req: &HttpRequest) -> Result<HttpResponse>;
}

#[cfg(feature = "native")]
pub struct UreqTransport {
    agent: ureq::Agent,
}

#[cfg(feature = "native")]
impl Default for UreqTransport {
    fn default() -> Self {
        Self::new()
    }
}

#[cfg(feature = "native")]
impl UreqTransport {
    pub fn new() -> Self {
        let agent = ureq::AgentBuilder::new()
            .timeout_connect(std::time::Duration::from_secs(10))
            .timeout(std::time::Duration::from_secs(120))
            .build();
        UreqTransport { agent }
    }
}

#[cfg(feature = "native")]
impl Transport for UreqTransport {
    fn send(&self, req: &HttpRequest) -> Result<HttpResponse> {
        use std::io::Read;
        let mut r = self
            .agent
            .request(req.method, &req.url)
            .set("X-Miisiij-Protocol", &miisiij_proto::PROTOCOL_VERSION.to_string());
        if let Some(t) = &req.token {
            r = r.set("Authorization", &format!("Bearer {t}"));
        }
        let result = if req.body.is_empty() && (req.method == "GET" || req.method == "DELETE") {
            r.call()
        } else {
            r.set("Content-Type", if req.json { "application/json" } else { "application/octet-stream" })
                .send_bytes(&req.body)
        };
        let resp = match result {
            Ok(resp) => resp,
            Err(ureq::Error::Status(_, resp)) => resp,
            Err(ureq::Error::Transport(t)) => return Err(Error::Network(t.to_string())),
        };
        let status = resp.status();
        let mut body = Vec::new();
        resp.into_reader()
            .take(256 * 1024 * 1024)
            .read_to_end(&mut body)
            .map_err(|e| Error::Network(format!("the response was cut off: {e}")))?;
        Ok(HttpResponse { status, body })
    }
}
