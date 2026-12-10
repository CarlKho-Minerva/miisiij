//! One error type for the whole engine, with a stable `code` for hosts.

#[derive(thiserror::Error, Debug, Clone)]
pub enum Error {
    /// The request did not reach the server or no answer came back. Safe to
    /// retry: every send carries an idempotency key.
    #[error("network: {0}")]
    Network(String),
    #[error("server said {status} {code}: {message}")]
    Server { status: u16, code: String, message: String, current_epoch: Option<u64> },
    #[error("encryption: {0}")]
    Crypto(String),
    #[error("storage: {0}")]
    Storage(String),
    #[error("{0}")]
    State(String),
    /// A certificate, device or identity failed verification. Never ignored.
    #[error("not trusted: {0}")]
    Untrusted(String),
    #[error("bad input: {0}")]
    Input(String),
    /// The engine will not do this, for a reason the person can act on.
    /// `message` is a plain sentence a host may show as it is.
    #[error("{message}")]
    Refused { code: &'static str, message: String },
}

impl Error {
    pub fn code(&self) -> &str {
        match self {
            Error::Network(_) => "network",
            Error::Server { code, .. } => code,
            Error::Crypto(_) => "crypto",
            Error::Storage(_) => "storage",
            Error::State(_) => "state",
            Error::Untrusted(_) => "untrusted",
            Error::Input(_) => "bad_input",
            Error::Refused { code, .. } => code,
        }
    }
    pub fn is_network(&self) -> bool {
        matches!(self, Error::Network(_))
    }
    pub fn is_epoch_conflict(&self) -> bool {
        matches!(self, Error::Server { code, .. } if code == "epoch_conflict")
    }
    pub fn is_unauthorized(&self) -> bool {
        matches!(self, Error::Server { status: 401, .. })
    }
    /// The sentence a host shows. For the codes below it is a fixed plain
    /// sentence from the engine, whatever the server's own text says; for
    /// everything else it is the error as before.
    pub fn host_message(&self) -> String {
        use miisiij_proto::codes;
        let fixed = match self.code() {
            c if c == codes::SIGNUP_CLOSED => "This server is not taking new families right now. Ask someone who uses it for an invitation.",
            c if c == codes::SIGNUP_FULL => "This server is full and is not taking new families. Ask someone who uses it for an invitation.",
            c if c == codes::SIGNUP_LIMITED => "Too many new accounts were made from this network today. Try again tomorrow, or ask someone who uses this server for an invitation.",
            c if c == codes::ACCOUNT_STORAGE_FULL => "Your attachment storage on this server is full. Attachments are removed 30 days after they are sent, which makes room again.",
            _ => return self.to_string(),
        };
        fixed.to_string()
    }
    pub(crate) fn crypto(e: impl std::fmt::Debug) -> Self {
        Error::Crypto(format!("{e:?}"))
    }
    pub(crate) fn refused(code: &'static str, message: impl Into<String>) -> Self {
        Error::Refused { code, message: message.into() }
    }
    pub(crate) fn state(s: impl Into<String>) -> Self {
        Error::State(s.into())
    }
}

pub type Result<T> = std::result::Result<T, Error>;
