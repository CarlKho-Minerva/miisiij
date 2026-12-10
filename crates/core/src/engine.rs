//! The engine: everything a Miisiij client does, behind a synchronous API.
//!
//! Rules this file keeps:
//! * State is saved before any ciphertext leaves the device, so a crash can
//!   never make the device reuse encryption state or fall behind a group.
//! * Every send carries an idempotency key and is retried unchanged, so a
//!   lost response never duplicates a message.
//! * A commit that the server may have accepted stays pending on disk until
//!   the server gives a definite answer.
//! * The state lock is never held across a network call.

use crate::archive;
use crate::blob;
use crate::content::{Attachment, Body, CallAction, ConvKind, SyncMsg};
use crate::error::{Error, Result};
use crate::identity::{self, Aik};
use crate::mls;
use crate::model::*;
use crate::state::{Clock, Inner, Todo};
use crate::store::Store;
use crate::transport::{HttpRequest, Transport};
use crate::util::{random_bytes, random_hex, sha256};
use miisiij_proto::identity::{user_id_from_aik, verify_cert, verify_revocation};
use miisiij_proto::*;
use openmls::prelude::*;
use openmls_basic_credential::SignatureKeyPair;
use openmls_traits::crypto::OpenMlsCrypto;
use openmls_traits::types::HpkeCiphertext;
use serde::de::DeserializeOwned;
use serde::Serialize;
use std::collections::{BTreeSet, HashSet};
use std::sync::{Arc, Mutex, MutexGuard};

const ONE_TIME_KEY_PACKAGES: usize = 30;
/// Each device replaces its own key material in every conversation this
/// often, so that stolen conversation keys stop working (post-compromise
/// security) even in a conversation whose membership never changes.
const REKEY_EVERY_MS: u64 = 7 * 24 * 3600 * 1000;
const LINK_PREFIX: &str = "miisiij-link:";

pub struct Engine {
    inner: Mutex<Inner>,
    /// Serialises every flow that talks to the server.
    net: Mutex<()>,
    transport: Arc<dyn Transport>,
}

type Built = Option<(MlsMessageOut, Option<MlsMessageOut>, Vec<String>, Vec<String>)>;

pub fn normalize_server(server: &str) -> String {
    let s = server.trim().trim_end_matches('/');
    if s.starts_with("http://") || s.starts_with("https://") {
        s.to_string()
    } else {
        format!("https://{s}")
    }
}

impl Engine {
    pub fn open(store: Box<dyn Store>, transport: Arc<dyn Transport>, clock: Clock) -> Result<Engine> {
        Ok(Engine { inner: Mutex::new(Inner::open(store, clock)?), net: Mutex::new(()), transport })
    }

    // ---- locking -----------------------------------------------------------

    fn lock(&self) -> MutexGuard<'_, Inner> {
        self.inner.lock().unwrap_or_else(|p| p.into_inner())
    }

    fn net(&self) -> MutexGuard<'_, ()> {
        self.net.lock().unwrap_or_else(|p| p.into_inner())
    }

    pub(crate) fn read<R>(&self, f: impl FnOnce(&mut Inner) -> Result<R>) -> Result<R> {
        let mut g = self.lock();
        if let Some(p) = &g.poisoned {
            return Err(Error::Storage(p.clone()));
        }
        f(&mut g)
    }

    /// Runs `f`, then saves. Nothing leaves the device until this returns.
    pub(crate) fn write<R>(&self, f: impl FnOnce(&mut Inner) -> Result<R>) -> Result<R> {
        let mut g = self.lock();
        if let Some(p) = &g.poisoned {
            return Err(Error::Storage(p.clone()));
        }
        let r = f(&mut g);
        g.persist()?;
        r
    }

    pub fn drain_events(&self) -> Vec<Event> {
        std::mem::take(&mut self.lock().events)
    }

    // ---- HTTP --------------------------------------------------------------

    fn creds(&self) -> Result<(String, String)> {
        self.read(|i| {
            let a = i.me()?;
            Ok((a.server.clone(), a.token.clone()))
        })
    }

    fn raw(&self, method: &'static str, server: &str, path: &str, token: Option<&str>, body: Vec<u8>, json: bool) -> Result<Vec<u8>> {
        let req = HttpRequest { method, url: format!("{server}{path}"), token: token.map(str::to_string), body, json };
        let resp = self.transport.send(&req)?;
        if (200..300).contains(&resp.status) {
            return Ok(resp.body);
        }
        let err = serde_json::from_slice::<ApiError>(&resp.body).unwrap_or(ApiError {
            code: format!("http_{}", resp.status),
            message: String::from_utf8_lossy(&resp.body).chars().take(200).collect(),
            current_epoch: None,
        });
        if resp.status == 401 && token.is_some() {
            self.lock().events.push(Event::SignedOut);
        }
        Err(Error::Server { status: resp.status, code: err.code, message: err.message, current_epoch: err.current_epoch })
    }

    fn api<B: Serialize, T: DeserializeOwned>(&self, method: &'static str, path: &str, body: Option<&B>) -> Result<T> {
        let (server, token) = self.creds()?;
        let bytes = match body {
            Some(b) => serde_json::to_vec(b).map_err(Error::crypto)?,
            None => Vec::new(),
        };
        let out = self.raw(method, &server, path, Some(&token), bytes, true)?;
        parse(&out)
    }

    fn get<T: DeserializeOwned>(&self, path: &str) -> Result<T> {
        self.api::<(), T>("GET", path, None)
    }

    fn post<B: Serialize, T: DeserializeOwned>(&self, path: &str, body: &B) -> Result<T> {
        self.api("POST", path, Some(body))
    }

    /// For endpoints whose response body does not matter.
    fn send_only<B: Serialize>(&self, method: &'static str, path: &str, body: &B) -> Result<()> {
        let (server, token) = self.creds()?;
        self.raw(method, &server, path, Some(&token), serde_json::to_vec(body).map_err(Error::crypto)?, true).map(|_| ())
    }

    // ---- account -----------------------------------------------------------

    pub fn has_account(&self) -> bool {
        self.lock().account.is_some()
    }

    pub fn invite_info(&self, server: &str, code: &str) -> Result<InviteInfo> {
        let server = normalize_server(server);
        parse(&self.raw("GET", &server, &format!("/v1/invites/{code}"), None, Vec::new(), true)?)
    }

    pub fn server_info(&self, server: &str) -> Result<ServerInfo> {
        let server = normalize_server(server);
        parse(&self.raw("GET", &server, "/v1/info", None, Vec::new(), true)?)
    }

    /// Creates the account on this device. An empty `invite` asks the
    /// server to let this person start without an invitation; whether it
    /// will is in `server_info(..).open_signup`.
    pub fn register(&self, server: &str, invite: &str, username: &str, display_name: &str, device_name: &str) -> Result<()> {
        let _n = self.net();
        let server = normalize_server(server);
        let username = username.trim().to_lowercase();
        if !miisiij_proto::identity::is_username(&username) {
            return Err(Error::Input("usernames are 3 to 24 lowercase letters, digits or underscores".into()));
        }
        if self.has_account() {
            return Err(Error::state("this device already has an account"));
        }
        let aik = Aik::generate()?;
        let (sig_private, sig_public) = mls::new_signature_key()?;
        let sig = mls::signer(&sig_private, &sig_public);
        let device_id = identity::new_device_id()?;
        let now = self.read(|i| Ok(i.now()))?;
        let cert = aik.certify(&device_id, &sig_public, now / 1000);
        let key_packages = self.read(|i| mls::generate_key_packages(&i.provider, &sig, &cert, ONE_TIME_KEY_PACKAGES, true))?;
        let req = RegisterReq { invite: invite.trim().to_string(), username: username.clone(), display_name: display_name.trim().to_string(), cert: cert.clone(), key_packages };
        let resp: RegisterResp = parse(&self.raw("POST", &server, "/v1/register", None, serde_json::to_vec(&req).map_err(Error::crypto)?, true)?)?;
        self.install_account(server, &aik, &sig_private, &sig_public, cert, resp.token, username, display_name.trim().to_string(), device_name, None)?;
        self.create_own_group()
    }

    #[allow(clippy::too_many_arguments)]
    fn install_account(&self, server: String, aik: &Aik, sig_private: &[u8], sig_public: &[u8], cert: DeviceCert, token: String, username: String, display_name: String, device_name: &str, own_group: Option<String>) -> Result<()> {
        self.write(|i| {
            let now = i.now();
            let mut account = Account {
                server,
                user_id: cert.user_id.clone(),
                username,
                display_name,
                device_id: cert.device_id.clone(),
                device_name: device_name.trim().to_string(),
                aik_secret: aik.secret().to_vec(),
                sig_private: sig_private.to_vec(),
                sig_public: sig_public.to_vec(),
                token,
                cert: cert.clone(),
                own_group: own_group.unwrap_or_default(),
                created_at: now,
                read_receipts: true,
                kp_checked_at: now,
                device_names: Default::default(),
            };
            account.device_names.insert(cert.device_id.clone(), device_name.trim().to_string());
            i.account = Some(account);
            i.save_account();
            i.set_pending_link(None);
            Ok(())
        })
    }

    fn create_own_group(&self) -> Result<()> {
        let gid = random_hex(16)?;
        self.write(|i| {
            let me = i.me()?.user_id.clone();
            i.new_group(&gid, ConvKind::Own, None, vec![me])?;
            if let Some(a) = i.account.as_mut() {
                a.own_group = gid.clone();
            }
            i.save_account();
            Ok(())
        })?;
        self.send_only("POST", "/v1/groups", &CreateGroupReq { group_id: gid })
    }

    pub fn set_profile(&self, display_name: &str) -> Result<()> {
        let _n = self.net();
        let name = display_name.trim().to_string();
        self.send_only("PUT", "/v1/profile", &UpdateProfileReq { display_name: name.clone() })?;
        let convs = self.write(|i| {
            if let Some(a) = i.account.as_mut() {
                a.display_name = name.clone();
            }
            i.save_account();
            Ok(i.convs.values().filter(|c| !c.left && c.kind != ConvKind::Own).map(|c| c.id.clone()).collect::<Vec<_>>())
        })?;
        for conv in convs {
            self.write(|i| {
                let a = i.me()?.clone();
                let content = i.content(Body::Profile { username: a.username, display_name: a.display_name })?;
                i.enqueue(&conv, content, Notify::None, None).map(|_| ())
            })?;
        }
        self.flush()
    }

    /// Leaves every group first, so the others see the usual "left" line
    /// and their rosters shrink, then deletes the account on the server and
    /// wipes this device. A leave that cannot be delivered (offline, or the
    /// server refuses it) does not stop the deletion: the others then remove
    /// this person when they learn the account is gone (see `reconcile`).
    /// If the deletion itself fails, nothing is wiped and the person can try
    /// again; groups already left stay left.
    pub fn delete_account(&self) -> Result<()> {
        let _n = self.net();
        let (server, token) = self.creds()?;
        let _ = self.resume_commits();
        let groups: Vec<String> =
            self.read(|i| Ok(i.convs.values().filter(|c| c.kind == ConvKind::Group && !c.left).map(|c| c.id.clone()).collect()))?;
        for g in groups {
            let _ = self.leave_inner(&g, false);
        }
        self.raw("DELETE", &server, "/v1/account", Some(&token), Vec::new(), true)?;
        self.wipe()
    }

    /// Removes everything from this device.
    pub fn wipe(&self) -> Result<()> {
        self.write(|i| {
            let convs: Vec<String> = i.convs.keys().cloned().collect();
            for c in convs {
                i.forget_conv(&c);
            }
            i.account = None;
            i.del(vec![b'A']);
            i.del(vec![b'S']);
            i.last_seq = 0;
            let contacts: Vec<String> = i.contacts.keys().cloned().collect();
            for c in contacts {
                i.del([b"U".as_slice(), c.as_bytes()].concat());
            }
            i.contacts.clear();
            let pins: Vec<String> = i.pins.keys().cloned().collect();
            for p in pins {
                i.del([b"N".as_slice(), p.as_bytes()].concat());
            }
            i.pins.clear();
            if let Ok(mut values) = i.provider.storage().values.write() {
                values.clear();
            }
            i.calls.clear();
            i.todo.clear();
            Ok(())
        })
    }

    // ---- directory ---------------------------------------------------------

    /// Checks everything the server says about a user that can be checked:
    /// the user id is derived from the identity key, every certificate is
    /// signed by it, every revocation is signed by it.
    fn verify_user(&self, info: &UserInfo, expect_user: Option<&str>) -> Result<Vec<DeviceCert>> {
        if info.user_id != user_id_from_aik(&info.aik_pub) || expect_user.map(|u| u != info.user_id).unwrap_or(false) {
            return Err(Error::Untrusted("the server returned an identity that does not match the user id".into()));
        }
        let revocations: Vec<Revocation> = info.revoked.iter().filter(|r| r.user_id == info.user_id && verify_revocation(r, &info.aik_pub)).cloned().collect();
        let revoked: HashSet<&str> = revocations.iter().map(|r| r.device_id.as_str()).collect();
        let live: Vec<DeviceCert> = info
            .devices
            .iter()
            .filter(|c| c.user_id == info.user_id && c.aik_pub == info.aik_pub && verify_cert(c) && !revoked.contains(c.device_id.as_str()))
            .cloned()
            .collect();
        self.write(|i| {
            for r in revocations {
                i.record_revocation(r);
            }
            let me = i.account.as_ref().map(|a| a.user_id.clone());
            if me.as_deref() != Some(&info.user_id) {
                let now = i.now();
                let c = i.contacts.entry(info.user_id.clone()).or_insert_with(|| Contact {
                    user_id: info.user_id.clone(),
                    username: String::new(),
                    display_name: String::new(),
                    aik_pub: info.aik_pub.clone(),
                    verified: false,
                    first_seen: now,
                    blocked: false,
                });
                c.username = info.username.clone();
                c.display_name = info.display_name.clone();
                c.aik_pub = info.aik_pub.clone();
                i.save_contact(&info.user_id);
                i.events.push(Event::ContactUpdated { user_id: info.user_id.clone() });
            }
            Ok(live.into_iter().filter(|c| !i.is_revoked(&c.device_id)).collect())
        })
    }

    fn fetch_user(&self, user_id: &str) -> Result<(UserInfo, Vec<DeviceCert>)> {
        let info: UserInfo = self.get(&format!("/v1/users/{user_id}"))?;
        let live = self.verify_user(&info, Some(user_id))?;
        Ok((info, live))
    }

    fn fetch_own(&self) -> Result<(UserInfo, Vec<DeviceCert>)> {
        let me = self.read(|i| Ok(i.me()?.user_id.clone()))?;
        let info: UserInfo = self.get("/v1/devices")?;
        let live = self.verify_user(&info, Some(&me))?;
        Ok((info, live))
    }

    /// Looks a person up by username. Returns the user and whether this
    /// username used to point at a different identity.
    pub fn lookup(&self, username: &str) -> Result<(UserInfo, bool)> {
        let username = username.trim().trim_start_matches('@').to_lowercase();
        let info: UserInfo = self.get(&format!("/v1/users/lookup?username={username}"))?;
        self.verify_user(&info, None)?;
        if info.username != username {
            return Err(Error::Untrusted("the server answered for a different username".into()));
        }
        self.write(|i| {
            let changed = match i.pins.get(&username).cloned() {
                Some(old) if old != info.user_id => {
                    i.events.push(Event::IdentityChanged { username: username.clone(), old_user_id: old, new_user_id: info.user_id.clone() });
                    true
                }
                Some(_) => false,
                None => {
                    i.set_pin(&username, &info.user_id);
                    false
                }
            };
            Ok((info.clone(), changed))
        })
    }

    /// The person has seen the warning and accepts the new identity.
    pub fn accept_identity_change(&self, username: &str, user_id: &str) -> Result<()> {
        self.write(|i| {
            i.set_pin(username, user_id);
            Ok(())
        })
    }

    pub fn safety_number(&self, user_id: &str) -> Result<String> {
        self.read(|i| {
            let me = i.me()?;
            let aik = i.aik()?;
            let contact = i.contacts.get(user_id).ok_or_else(|| Error::state("unknown person"))?;
            if contact.aik_pub.is_empty() || user_id_from_aik(&contact.aik_pub) != user_id {
                return Err(Error::state("this person's identity key is not known yet"));
            }
            Ok(identity::safety_number(&me.user_id, &aik.public(), user_id, &contact.aik_pub))
        })
    }

    pub fn set_verified(&self, user_id: &str, verified: bool) -> Result<()> {
        self.write(|i| {
            let c = i.contacts.get_mut(user_id).ok_or_else(|| Error::state("unknown person"))?;
            c.verified = verified;
            i.save_contact(user_id);
            i.events.push(Event::ContactUpdated { user_id: user_id.to_string() });
            let own = i.me()?.own_group.clone();
            let content = i.content(Body::Sync(SyncMsg::Verified { user_id: user_id.to_string(), verified }))?;
            i.enqueue(&own, content, Notify::None, None).map(|_| ())
        })
    }

    /// Makes an invitation link. With `group`, the link also lets whoever
    /// opens it into that group: its fragment carries a random token that
    /// this account's devices honour (see `Body::JoinRequest`).
    /// Blocks or unblocks a person, on all of this account's devices. A
    /// blocked person's direct messages and calls are dropped when they
    /// arrive, and the conversation with them is hidden. They are not told.
    pub fn set_blocked(&self, user_id: &str, blocked: bool) -> Result<()> {
        self.write(|i| {
            if i.me()?.user_id == user_id {
                return Err(Error::Input("that is you".into()));
            }
            i.apply_block(user_id, blocked);
            let own = i.me()?.own_group.clone();
            let content = i.content(Body::Sync(SyncMsg::Blocked { user_id: user_id.to_string(), blocked }))?;
            i.enqueue(&own, content, Notify::None, None).map(|_| ())
        })
    }

    pub fn create_invite(&self, max_uses: Option<u32>, days: Option<u32>, group: Option<&str>) -> Result<(String, String)> {
        let (server, me) = self.read(|i| {
            if let Some(g) = group {
                usable_conv(i, g)?;
                if i.convs.get(g).map(|c| c.kind) != Some(ConvKind::Group) {
                    return Err(Error::state("only a group can be joined by invitation"));
                }
            }
            Ok((i.me()?.server.clone(), i.me()?.user_id.clone()))
        })?;
        let uses = max_uses.unwrap_or(if group.is_some() { 10 } else { 1 });
        let days = days.unwrap_or(7);
        let resp: CreateInviteResp = self.post("/v1/invites", &CreateInviteReq { max_uses: Some(uses), expires_in: Some(days as u64 * 86_400) })?;
        // The fragment is never sent to the server. It lets the invited
        // person's app pin the inviter's identity straight from the link.
        let mut url = format!("{server}/i/{}#{me}", resp.code);
        if let Some(g) = group {
            let token = random_hex(16)?;
            self.write(|i| {
                let invite = GroupInvite { token: token.clone(), conv_id: g.to_string(), expires_at: i.now() + days as u64 * 86_400_000, uses_left: uses };
                i.save_group_invite(invite.clone());
                let own = i.me()?.own_group.clone();
                let content = i.content(Body::Sync(SyncMsg::GroupInvite { token: invite.token, conv_id: invite.conv_id, expires_at: invite.expires_at, uses_left: invite.uses_left }))?;
                i.enqueue(&own, content, Notify::None, None).map(|_| ())
            })?;
            url.push('.');
            url.push_str(&token);
        }
        Ok((resp.code, url))
    }

    /// The invited person's side: connects to the inviter and, when the
    /// link carried a group token, asks to be let into that group. Returns
    /// the direct conversation with the inviter.
    pub fn join_by_invite(&self, inviter: &str, token: Option<&str>) -> Result<String> {
        let conv = self.create_direct(inviter)?;
        if let Some(token) = token.filter(|t| miisiij_proto::identity::is_hex_id(t)) {
            self.write(|i| {
                let content = i.content(Body::JoinRequest { token: token.to_string() })?;
                i.enqueue(&conv, content, Notify::Message, None).map(|_| ())
            })?;
            let _n = self.net();
            self.flush()?;
        }
        Ok(conv)
    }

    // ---- the mailbox -------------------------------------------------------

    fn pull(&self) -> Result<usize> {
        let mut total = 0;
        loop {
            let after = self.read(|i| Ok(i.last_seq))?;
            let page: MailboxResp = self.get(&format!("/v1/mailbox?after={after}&limit=200"))?;
            if page.items.is_empty() {
                break;
            }
            let last = self.write(|i| {
                for env in &page.items {
                    i.process_envelope(env);
                }
                Ok(i.last_seq)
            })?;
            total += page.items.len();
            // Only acknowledged after the state above is on disk.
            if self.send_only("POST", "/v1/mailbox/ack", &AckReq { up_to: last }).is_ok() {
                self.lock().acked_seq = last;
            }
            if !page.more {
                break;
            }
        }
        Ok(total)
    }

    fn ack_if_needed(&self) {
        let (last, acked) = {
            let g = self.lock();
            (g.last_seq, g.acked_seq)
        };
        if last > acked && self.send_only("POST", "/v1/mailbox/ack", &AckReq { up_to: last }).is_ok() {
            self.lock().acked_seq = last;
        }
    }

    /// Fetches and processes everything waiting on the server, then sends
    /// everything waiting here. Returns how many envelopes arrived.
    pub fn sync(&self) -> Result<usize> {
        let _n = self.net();
        self.resume_commits()?;
        self.lock().need_pull = false;
        let n = self.pull()?;
        self.run_todo()?;
        self.flush()?;
        Ok(n)
    }

    /// Handles one frame from the server's WebSocket. Never touches the
    /// network, so showing an incoming message never waits on a round trip:
    /// receipts and any follow-up work are left for `flush_now`.
    pub fn on_push(&self, frame: &str) -> Result<()> {
        let frame: ServerFrame = serde_json::from_str(frame).map_err(|_| Error::Input("not a server frame".into()))?;
        match frame {
            ServerFrame::Pong => Ok(()),
            ServerFrame::Hello { .. } => self.read(|i| {
                i.need_pull = true; // (re)connected: catch up on what was missed
                Ok(())
            }),
            ServerFrame::Env { e } => self.write(|i| {
                let next = i.last_seq + 1;
                if i.pending_commits.contains_key(&e.group_id) {
                    // This device has sent a change to that conversation and
                    // does not know yet whether the server took it. Until
                    // that is settled it cannot tell which epoch this
                    // envelope belongs to, and reading it in the wrong one
                    // would lose it. Leave it on the server; the next flush
                    // settles the change and then fetches in order.
                    i.need_pull = true;
                } else if e.seq == 0 || e.seq == next {
                    i.process_envelope(&e);
                } else if e.seq > next {
                    i.need_pull = true; // something was missed; fetch in order
                }
                Ok(())
            }),
        }
    }

    /// Does everything that is waiting on the network: settles commits,
    /// fetches missed envelopes, sends queued messages and receipts.
    pub fn flush_now(&self) -> Result<()> {
        if !self.has_account() {
            return Ok(());
        }
        let _n = self.net();
        self.resume_commits()?;
        if self.read(|i| Ok(std::mem::take(&mut i.need_pull)))? {
            if let Err(e) = self.pull() {
                self.lock().need_pull = true;
                return Err(e);
            }
        }
        self.run_todo()?;
        self.flush()?;
        self.ack_if_needed();
        Ok(())
    }

    pub fn has_network_work(&self) -> bool {
        self.lock().has_network_work()
    }

    /// Periodic housekeeping: disappearing messages, retries, key packages.
    pub fn tick(&self) -> Result<()> {
        self.write(|i| {
            i.expire_messages();
            Ok(())
        })?;
        if !self.has_account() {
            return Ok(());
        }
        self.flush_now()?;
        let _n = self.net();
        self.refresh_keys_if_due()?;
        self.top_up_key_packages()
    }

    fn refresh_keys_if_due(&self) -> Result<()> {
        let due: Vec<String> = self.read(|i| {
            let now = i.now();
            Ok(i.convs
                .values()
                .filter(|c| !c.left && c.blocked.is_none() && now.saturating_sub(c.rekeyed_at.max(c.created_at)) > REKEY_EVERY_MS)
                .map(|c| c.id.clone())
                .take(4)
                .collect())
        })?;
        for gid in due {
            let result = self.commit(&gid, &|i, g, signer| {
                let bundle = g.self_update(&i.provider, signer, openmls::treesync::LeafNodeParameters::default()).map_err(Error::crypto)?;
                let (commit, welcome, _) = bundle.into_messages();
                Ok(Some((commit, welcome, Vec::new(), Vec::new())))
            });
            match result {
                Ok(()) => {}
                Err(e) if e.is_network() => return Ok(()),
                Err(e) if e.is_unauthorized() => return Err(e),
                Err(_) => {
                    // Do not retry a failing conversation on every tick.
                    self.write(|i| {
                        let now = i.now();
                        if let Some(c) = i.convs.get_mut(&gid) {
                            c.rekeyed_at = now - REKEY_EVERY_MS + 3600 * 1000;
                        }
                        i.save_conv(&gid);
                        Ok(())
                    })?;
                }
            }
        }
        Ok(())
    }

    fn top_up_key_packages(&self) -> Result<()> {
        let due = self.read(|i| Ok(i.now().saturating_sub(i.me()?.kp_checked_at) > 12 * 3600 * 1000))?;
        if !due {
            return Ok(());
        }
        let count: KeyPackageCount = self.get("/v1/keypackages/count")?;
        if count.one_time < 10 || !count.last_resort {
            let kps = self.write(|i| {
                let signer = i.signer()?;
                let cert = i.me()?.cert.clone();
                mls::generate_key_packages(&i.provider, &signer, &cert, ONE_TIME_KEY_PACKAGES, !count.last_resort)
            })?;
            let _: KeyPackageCount = self.post("/v1/keypackages", &UploadKeyPackagesReq { key_packages: kps })?;
        }
        self.write(|i| {
            let now = i.now();
            if let Some(a) = i.account.as_mut() {
                a.kp_checked_at = now;
            }
            i.save_account();
            Ok(())
        })
    }

    fn run_todo(&self) -> Result<()> {
        for _ in 0..64 {
            let Some(todo) = self.read(|i| Ok(if i.todo.is_empty() { None } else { Some(i.todo.remove(0)) }))? else {
                return Ok(());
            };
            let result = match &todo {
                Todo::AddToGroup(gid, user) => self.add_members_inner(gid, std::slice::from_ref(user)),
                Todo::Leave(gid) => self.leave_inner(gid, false),
                Todo::CommitProposals(gid) => self.commit_pending_proposals(gid),
                Todo::Reconcile(user_id) => self.reconcile(user_id),
                Todo::FetchUser(user_id) => self.fetch_user(user_id).map(|_| ()),
                Todo::ImportHistory(att) => self.import_history(att),
                Todo::ArchiveDelete(version) => self.archive_delete_remote(version.as_deref()),
            };
            match result {
                Ok(()) => {}
                Err(e) if e.is_network() => {
                    self.lock().todo.insert(0, todo); // try again later
                    return Ok(());
                }
                Err(e) if e.is_unauthorized() => return Err(e),
                Err(_) => {} // not retryable; drop it
            }
        }
        Ok(())
    }

    // ---- sending -----------------------------------------------------------

    /// Sends what is in the outbox, oldest first. A network failure leaves
    /// the rest queued and is not an error: `tick` and `sync` try again.
    fn flush(&self) -> Result<()> {
        self.write(|i| i.flush_receipts())?;
        let mut skip: BTreeSet<String> = BTreeSet::new();
        let mut conflicts = 0u32;
        loop {
            enum Job {
                Send(u64, SendReq),
                Proposals(String),
                Again,
            }
            let job = self.write(|i| {
                let Some(item) = i.outbox.iter().find(|o| !skip.contains(&o.conv_id)).cloned() else { return Ok(None) };
                let usable = i.convs.get(&item.conv_id).map(|c| !c.left && c.blocked.is_none()).unwrap_or(false);
                if !usable {
                    i.outbox_failed(item.oid);
                    return Ok(Some(Job::Again));
                }
                if i.pending_commits.contains_key(&item.conv_id) {
                    skip.insert(item.conv_id.clone());
                    return Ok(Some(Job::Again));
                }
                let epoch = i.group_epoch(&item.conv_id)?;
                let cached = match &item.cached {
                    Some(c) if c.epoch == epoch => c.clone(),
                    _ => match i.encrypt(&item.conv_id, &item.content) {
                        Ok((epoch, payload)) => {
                            let c = CachedCipher { epoch, payload };
                            if let Some(o) = i.outbox.iter_mut().find(|o| o.oid == item.oid) {
                                o.cached = Some(c.clone());
                            }
                            i.save_outbox(item.oid);
                            c
                        }
                        Err(Error::State(s)) if s == "pending_proposals" => return Ok(Some(Job::Proposals(item.conv_id.clone()))),
                        Err(_) => {
                            i.outbox_failed(item.oid);
                            return Ok(Some(Job::Again));
                        }
                    },
                };
                Ok(Some(Job::Send(
                    item.oid,
                    SendReq { msg_id: item.msg_id.clone(), group_id: item.conv_id.clone(), epoch: cached.epoch, kind: Kind::App, payload: cached.payload, ephemeral: false, commit: None, notify: item.notify },
                )))
            })?;
            match job {
                None => return Ok(()),
                Some(Job::Again) => continue,
                Some(Job::Proposals(gid)) => match self.commit_pending_proposals(&gid) {
                    Ok(()) => continue,
                    Err(e) if e.is_network() => return Ok(()),
                    Err(_) => {
                        skip.insert(gid);
                        continue;
                    }
                },
                Some(Job::Send(oid, req)) => match self.post::<_, SendResp>("/v1/send", &req) {
                    Ok(resp) => self.write(|i| {
                        i.outbox_done(oid, resp.ts);
                        Ok(())
                    })?,
                    Err(e) if e.is_network() => return Ok(()),
                    Err(e) if e.is_unauthorized() => return Err(e),
                    Err(e) if e.is_epoch_conflict() => {
                        conflicts += 1;
                        if conflicts > 12 {
                            return Ok(());
                        }
                        // Someone changed the group first. Take their change
                        // in, then encrypt again for the new epoch.
                        self.write(|i| {
                            if let Some(o) = i.outbox.iter_mut().find(|o| o.oid == oid) {
                                o.cached = None;
                            }
                            i.save_outbox(oid);
                            Ok(())
                        })?;
                        self.pull()?;
                    }
                    Err(Error::Server { status, .. }) if status == 403 || status == 404 => self.write(|i| {
                        i.outbox_failed(oid);
                        Ok(())
                    })?,
                    Err(_) => {
                        let give_up = self.write(|i| {
                            let mut attempts = 0;
                            if let Some(o) = i.outbox.iter_mut().find(|o| o.oid == oid) {
                                o.attempts += 1;
                                attempts = o.attempts;
                            }
                            i.save_outbox(oid);
                            if attempts >= 4 {
                                i.outbox_failed(oid);
                            }
                            Ok(attempts >= 4)
                        })?;
                        if !give_up {
                            return Ok(());
                        }
                    }
                },
            }
        }
    }

    /// Queues content for a conversation. It leaves the device on the next
    /// `flush_now`, so the caller never waits on the network.
    fn queue(&self, conv: &str, body: Body, notify: Notify) -> Result<()> {
        self.write(|i| {
            usable_conv(i, conv)?;
            let content = i.content(body)?;
            i.enqueue(conv, content, notify, None).map(|_| ())
        })
    }

    pub fn send_text(&self, conv: &str, text: &str, reply_to: Option<String>, attachments: Vec<Attachment>) -> Result<String> {
        if text.trim().is_empty() && attachments.is_empty() {
            return Err(Error::Input("there is nothing to send".into()));
        }
        self.write(|i| {
            usable_conv(i, conv)?;
            let c = i.convs.get(conv).cloned().ok_or_else(|| Error::state("unknown conversation"))?;
            if c.kind == ConvKind::Own {
                return Err(Error::state("unknown conversation"));
            }
            let me = i.me()?.clone();
            if c.kind == ConvKind::Direct && c.members.iter().any(|m| *m != me.user_id && i.is_blocked(m)) {
                return Err(Error::state("you have blocked this person; unblock them to write to them"));
            }
            let content = i.content(Body::Text { text: text.to_string(), reply_to: reply_to.clone(), attachments: attachments.clone(), expire_secs: c.disappear_secs })?;
            let now = i.now();
            let id = content.id.clone();
            i.insert_msg(Message {
                id: id.clone(),
                conv_id: conv.to_string(),
                sender: me.user_id,
                sender_device: me.device_id,
                ts: now.max(c.last_ts + 1),
                kind: MsgKind::Text,
                text: text.to_string(),
                reply_to,
                attachments,
                reactions: Default::default(),
                edited: false,
                deleted: false,
                state: MsgState::Sending,
                delivered_to: Vec::new(),
                read_by: Vec::new(),
                expire_secs: c.disappear_secs,
                expires_at: if c.disappear_secs > 0 { Some(now + c.disappear_secs as u64 * 1000) } else { None },
                system: None,
                read: true,
                n: 0,
            });
            if let Some(c) = i.convs.get_mut(conv) {
                c.last_ts = c.last_ts.max(now);
            }
            i.save_conv(conv);
            i.enqueue(conv, content, Notify::Message, Some(id.clone()))?;
            i.events.push(Event::MsgAdded { conv_id: conv.to_string(), id: id.clone() });
            Ok(id)
        })
    }

    pub fn edit(&self, conv: &str, id: &str, text: &str) -> Result<()> {
        self.write(|i| {
            let me = i.me()?.user_id.clone();
            let m = i.find_msg_mut(conv, id).ok_or_else(|| Error::state("unknown message"))?;
            if m.sender != me || m.deleted || m.kind != MsgKind::Text {
                return Err(Error::state("only your own messages can be edited"));
            }
            m.text = text.to_string();
            m.edited = true;
            i.save_msg(conv, id);
            i.events.push(Event::MsgUpdated { conv_id: conv.to_string(), id: id.to_string() });
            Ok(())
        })?;
        self.queue(conv, Body::Edit { target: id.to_string(), text: text.to_string() }, Notify::None)
    }

    pub fn delete_message(&self, conv: &str, id: &str, for_everyone: bool) -> Result<()> {
        let mine = self.write(|i| {
            let me = i.me()?.user_id.clone();
            let m = i.find_msg(conv, id).ok_or_else(|| Error::state("unknown message"))?;
            let mine = m.sender == me && m.kind == MsgKind::Text;
            if for_everyone && mine {
                if let Some(m) = i.find_msg_mut(conv, id) {
                    m.text.clear();
                    m.attachments.clear();
                    m.reactions.clear();
                    m.deleted = true;
                }
                i.save_msg(conv, id);
                i.events.push(Event::MsgUpdated { conv_id: conv.to_string(), id: id.to_string() });
            } else {
                i.remove_msg(conv, id);
            }
            Ok(mine)
        })?;
        if for_everyone && mine {
            self.queue(conv, Body::Delete { target: id.to_string() }, Notify::None)?;
        }
        Ok(())
    }

    pub fn react(&self, conv: &str, id: &str, emoji: &str, remove: bool) -> Result<()> {
        self.write(|i| {
            let me = i.me()?.user_id.clone();
            let m = i.find_msg_mut(conv, id).ok_or_else(|| Error::state("unknown message"))?;
            let list = m.reactions.entry(me.clone()).or_default();
            list.retain(|e| e != emoji);
            if !remove {
                list.push(emoji.to_string());
            }
            if list.is_empty() {
                m.reactions.remove(&me);
            }
            i.save_msg(conv, id);
            i.events.push(Event::MsgUpdated { conv_id: conv.to_string(), id: id.to_string() });
            Ok(())
        })?;
        self.queue(conv, Body::Reaction { target: id.to_string(), emoji: emoji.to_string(), remove }, Notify::None)
    }

    pub fn mark_read(&self, conv: &str) -> Result<()> {
        let queued = self.write(|i| {
            let me = i.me()?.clone();
            let Some(c) = i.convs.get(conv).cloned() else { return Ok(false) };
            let unread: Vec<String> = i
                .msgs
                .get(conv)
                .map(|l| l.iter().filter(|m| !m.read && m.kind == MsgKind::Text && m.sender != me.user_id).map(|m| m.id.clone()).collect())
                .unwrap_or_default();
            let up_to = i.msgs.get(conv).and_then(|l| l.last()).map(|m| m.ts).unwrap_or(c.last_ts);
            if unread.is_empty() && up_to <= c.read_up_to_ts {
                return Ok(false);
            }
            i.apply_read(conv, up_to);
            if !c.left && c.blocked.is_none() {
                if me.read_receipts && !unread.is_empty() {
                    let content = i.content(Body::Receipt { delivered: Vec::new(), read: unread })?;
                    i.enqueue(conv, content, Notify::None, None)?;
                }
                let content = i.content(Body::Sync(SyncMsg::Read { conv_id: conv.to_string(), up_to_ts: up_to }))?;
                i.enqueue(&me.own_group, content, Notify::None, None)?;
            }
            Ok(true)
        })?;
        let _ = queued;
        Ok(())
    }

    /// Typing indicators are sent only to devices that are online right now
    /// and are never stored by the server.
    pub fn typing(&self, conv: &str, on: bool) -> Result<()> {
        // Best effort: if another network flow is running, skip this one.
        let Ok(_n) = self.net.try_lock() else { return Ok(()) };
        let req = self.write(|i| {
            usable_conv(i, conv)?;
            if i.pending_commits.contains_key(conv) {
                return Ok(None);
            }
            let content = i.content(Body::Typing { on })?;
            let (epoch, payload) = i.encrypt(conv, &content)?;
            Ok(Some(SendReq { msg_id: random_hex(16)?, group_id: conv.to_string(), epoch, kind: Kind::App, payload, ephemeral: true, commit: None, notify: Notify::None }))
        })?;
        if let Some(req) = req {
            let _ = self.post::<_, SendResp>("/v1/send", &req);
        }
        Ok(())
    }

    pub fn set_muted(&self, conv: &str, muted: bool) -> Result<()> {
        self.write(|i| {
            let c = i.convs.get_mut(conv).ok_or_else(|| Error::state("unknown conversation"))?;
            c.muted = muted;
            i.save_conv(conv);
            i.events.push(Event::ConvUpdated { conv_id: conv.to_string() });
            let own = i.me()?.own_group.clone();
            let content = i.content(Body::Sync(SyncMsg::Muted { conv_id: conv.to_string(), muted }))?;
            i.enqueue(&own, content, Notify::None, None).map(|_| ())
        })
    }

    pub fn set_read_receipts(&self, on: bool) -> Result<()> {
        self.write(|i| {
            if let Some(a) = i.account.as_mut() {
                a.read_receipts = on;
            }
            i.save_account();
            Ok(())
        })
    }

    pub fn set_disappearing(&self, conv: &str, secs: u32) -> Result<()> {
        self.write(|i| {
            usable_conv(i, conv)?;
            let me = i.me()?.user_id.clone();
            let now = i.now();
            if let Some(c) = i.convs.get_mut(conv) {
                c.disappear_secs = secs;
            }
            i.save_conv(conv);
            i.add_system(conv, "timer_changed", &me, &secs.to_string(), now);
            i.queue_meta(conv)
        })
    }

    pub fn rename(&self, conv: &str, title: &str) -> Result<()> {
        self.write(|i| {
            usable_conv(i, conv)?;
            let c = i.convs.get_mut(conv).ok_or_else(|| Error::state("unknown conversation"))?;
            if c.kind != ConvKind::Group {
                return Err(Error::state("only groups have names"));
            }
            c.title = Some(title.trim().chars().take(120).collect());
            i.save_conv(conv);
            i.events.push(Event::ConvUpdated { conv_id: conv.to_string() });
            i.queue_meta(conv)
        })
    }

    // ---- commits -----------------------------------------------------------

    fn send_commit(&self, pc: &PendingCommit) -> Result<()> {
        let req = SendReq {
            msg_id: pc.msg_id.clone(),
            group_id: pc.group_id.clone(),
            epoch: pc.epoch,
            kind: Kind::Commit,
            payload: pc.payload.clone(),
            ephemeral: false,
            commit: Some(pc.meta.clone()),
            notify: Notify::None,
        };
        match self.post::<_, SendResp>("/v1/send", &req) {
            Ok(resp) => self.write(|i| {
                let gid = &pc.group_id;
                let mut g = i.take_group(gid)?;
                let before = mls::roster(&g);
                let leavers = match (&before, g.pending_commit()) {
                    (Ok(roster), Some(staged)) => mls::leaving_by_choice(staged, roster),
                    _ => Vec::new(),
                };
                let merged = g.merge_pending_commit(&i.provider).map_err(Error::crypto);
                let after = mls::roster(&g);
                i.put_group(gid, g);
                i.clear_pending_commit_record(gid);
                if let Err(e) = merged {
                    // The server took this device's change but it cannot be
                    // applied here, so this device is out of step with the
                    // others. Stop using the conversation rather than go on
                    // with keys nobody else has.
                    let detail = "this device fell out of step with the conversation; link it again or ask to be added again".to_string();
                    if let Some(c) = i.convs.get_mut(gid) {
                        c.blocked = Some(detail.clone());
                    }
                    i.save_conv(gid);
                    i.events.push(Event::SecurityNotice { conv_id: gid.to_string(), code: "out_of_step".into(), detail });
                    i.events.push(Event::ConvUpdated { conv_id: gid.to_string() });
                    return Err(e);
                }
                let me = i.me()?.user_id.clone();
                let now = i.now();
                if let Some(c) = i.convs.get_mut(gid) {
                    c.rekeyed_at = now; // any commit of ours carries fresh keys for our leaf
                }
                i.after_roster_change(gid, &before?, &after?, &me, &leavers, resp.ts);
                Ok(())
            }),
            Err(e) if e.is_network() => Err(e), // unknown outcome: stays pending
            Err(e) => {
                // A definite no (someone else's commit won, or the server
                // refused it). Roll the staged commit back.
                self.write(|i| {
                    let gid = &pc.group_id;
                    if let Ok(mut g) = i.take_group(gid) {
                        let _ = g.clear_pending_commit(i.provider.storage());
                        i.put_group(gid, g);
                    }
                    i.clear_pending_commit_record(gid);
                    Ok(())
                })?;
                Err(e)
            }
        }
    }

    /// Settles commits whose outcome is unknown (a crash or a lost response)
    /// by repeating the identical, idempotent request.
    fn resume_commits(&self) -> Result<()> {
        let pending: Vec<PendingCommit> = self.read(|i| Ok(i.pending_commits.values().cloned().collect()))?;
        for pc in pending {
            match self.send_commit(&pc) {
                Ok(()) => {}
                Err(e) if e.is_network() || e.is_unauthorized() => return Err(e),
                Err(e) if e.is_epoch_conflict() => {
                    self.pull()?;
                }
                Err(_) => {}
            }
        }
        Ok(())
    }

    /// Builds a commit with `build`, sends it, and merges it once the server
    /// accepts it. If another member's commit got there first, takes that
    /// in and builds again.
    fn commit(&self, gid: &str, build: &dyn Fn(&mut Inner, &mut MlsGroup, &SignatureKeyPair) -> Result<Built>) -> Result<()> {
        self.resume_commits()?;
        for _ in 0..8 {
            let staged = self.write(|i| {
                if i.pending_commits.contains_key(gid) {
                    return Err(Error::state("this conversation is still finishing an earlier change"));
                }
                let signer = i.signer()?;
                let mut g = i.take_group(gid)?;
                let built = build(i, &mut g, &signer);
                let out = match built {
                    Ok(Some(out)) => out,
                    Ok(None) => {
                        i.put_group(gid, g);
                        return Ok(None);
                    }
                    Err(e) => {
                        let _ = g.clear_pending_commit(i.provider.storage());
                        i.put_group(gid, g);
                        return Err(e);
                    }
                };
                let (commit, welcome, add_ids, remove_ids) = out;
                let epoch = g.epoch().as_u64();
                let encoded = (|| -> Result<(Vec<u8>, Vec<u8>)> {
                    let payload = commit.to_bytes().map_err(Error::crypto)?;
                    let welcome = match welcome {
                        Some(w) => w.to_bytes().map_err(Error::crypto)?,
                        None => Vec::new(),
                    };
                    Ok((payload, welcome))
                })();
                let (payload, welcome) = match encoded {
                    Ok(x) => x,
                    Err(e) => {
                        let _ = g.clear_pending_commit(i.provider.storage());
                        i.put_group(gid, g);
                        return Err(e);
                    }
                };
                i.put_group(gid, g);
                let meta = CommitMeta { add: add_ids.into_iter().map(|device_id| AddedDevice { device_id, welcome: welcome.clone() }).collect(), remove: remove_ids };
                let pc = PendingCommit { group_id: gid.to_string(), msg_id: random_hex(16)?, epoch, payload, meta };
                i.set_pending_commit(pc.clone());
                Ok(Some(pc))
            })?;
            let Some(pc) = staged else { return Ok(()) };
            match self.send_commit(&pc) {
                Ok(()) => return Ok(()),
                Err(e) if e.is_epoch_conflict() => {
                    self.pull()?;
                }
                Err(e) => return Err(e),
            }
        }
        Err(Error::state("the conversation kept changing; please try again"))
    }

    fn commit_pending_proposals(&self, gid: &str) -> Result<()> {
        self.commit(gid, &|i, g, signer| {
            if !g.has_pending_proposals() {
                return Ok(None);
            }
            let roster = mls::roster(g)?;
            let mut removed = Vec::new();
            let mut only_leaves = true;
            for p in g.pending_proposals() {
                match (p.proposal(), p.sender()) {
                    (Proposal::Remove(r), Sender::Member(idx)) if r.removed() == *idx => {
                        if let Some((_, cert)) = roster.iter().find(|(i, _)| *i == r.removed()) {
                            removed.push(cert.device_id.clone());
                        }
                    }
                    _ => only_leaves = false,
                }
            }
            if !only_leaves || g.pending_proposals().any(|p| matches!(p.proposal(), Proposal::Remove(r) if r.removed() == g.own_leaf_index())) {
                // Nothing but other members' own departures is ever
                // committed from the proposal store.
                g.clear_pending_proposals(i.provider.storage()).map_err(Error::crypto)?;
                return Ok(None);
            }
            let (commit, welcome, _) = g.commit_to_pending_proposals(&i.provider, signer).map_err(Error::crypto)?;
            Ok(Some((commit, welcome, Vec::new(), removed)))
        })
    }

    fn add_devices(&self, gid: &str, certs: Vec<DeviceCert>) -> Result<()> {
        if certs.is_empty() {
            return Ok(());
        }
        let ids: Vec<String> = certs.iter().map(|c| c.device_id.clone()).collect();
        let claimed: ClaimKeyPackagesResp = self.post("/v1/keypackages/claim", &ClaimKeyPackagesReq { device_ids: ids })?;
        let packages: Vec<(String, KeyPackage)> = self.read(|i| {
            let mut out = Vec::new();
            for c in &claimed.key_packages {
                let Some(cert) = certs.iter().find(|k| k.device_id == c.device_id) else { continue };
                // A key package that does not match the certificate is
                // skipped: that device is simply not added.
                if let Ok(kp) = mls::parse_key_package(&i.provider, &c.kp, cert) {
                    out.push((c.device_id.clone(), kp));
                }
            }
            Ok(out)
        })?;
        if packages.is_empty() {
            return Ok(());
        }
        self.commit(gid, &|i, g, signer| {
            let present: HashSet<String> = mls::roster(g)?.into_iter().map(|(_, c)| c.device_id).collect();
            let fresh: Vec<&(String, KeyPackage)> = packages.iter().filter(|(d, _)| !present.contains(d)).collect();
            if fresh.is_empty() {
                return Ok(None);
            }
            let kps: Vec<KeyPackage> = fresh.iter().map(|(_, kp)| kp.clone()).collect();
            let (commit, welcome, _) = g.add_members(&i.provider, signer, &kps).map_err(Error::crypto)?;
            Ok(Some((commit, Some(welcome), fresh.iter().map(|(d, _)| d.clone()).collect(), Vec::new())))
        })
    }

    fn remove_devices(&self, gid: &str, device_ids: &[String]) -> Result<()> {
        if device_ids.is_empty() {
            return Ok(());
        }
        self.commit(gid, &|i, g, signer| {
            let own = g.own_leaf_index();
            let targets: Vec<(LeafNodeIndex, String)> =
                mls::roster(g)?.into_iter().filter(|(idx, c)| device_ids.contains(&c.device_id) && *idx != own).map(|(idx, c)| (idx, c.device_id)).collect();
            if targets.is_empty() {
                return Ok(None);
            }
            let indices: Vec<LeafNodeIndex> = targets.iter().map(|(i, _)| *i).collect();
            let (commit, welcome, _) = g.remove_members(&i.provider, signer, &indices).map_err(Error::crypto)?;
            Ok(Some((commit, welcome, Vec::new(), targets.into_iter().map(|(_, d)| d).collect())))
        })
    }

    // ---- conversations -----------------------------------------------------

    fn create_conv(&self, kind: ConvKind, title: Option<String>, user_ids: &[String]) -> Result<String> {
        let (me, my_device) = self.read(|i| Ok((i.me()?.user_id.clone(), i.me()?.device_id.clone())))?;
        let mut certs = Vec::new();
        let mut members = vec![me.clone()];
        for user in user_ids {
            if *user == me || members.contains(user) {
                continue;
            }
            let (info, live) = self.fetch_user(user)?;
            if live.is_empty() {
                return Err(Error::state(format!("{} has no device that can receive messages yet", info.username)));
            }
            members.push(user.clone());
            certs.extend(live);
        }
        // A group may start with only its creator: that is how a family
        // group begins, before anyone has scanned its code.
        if members.len() < 2 && kind != ConvKind::Group {
            return Err(Error::Input("choose at least one other person".into()));
        }
        let (_, mine) = self.fetch_own()?;
        certs.extend(mine.into_iter().filter(|c| c.device_id != my_device));
        let gid = random_hex(16)?;
        self.write(|i| i.new_group(&gid, kind, title.clone(), members.clone()))?;
        if let Err(e) = self.send_only("POST", "/v1/groups", &CreateGroupReq { group_id: gid.clone() }) {
            self.write(|i| {
                i.forget_conv(&gid);
                Ok(())
            })?;
            return Err(e);
        }
        // Queued first so it is sent right after the members are in, even if
        // the add has to be finished after a restart.
        self.write(|i| {
            i.queue_meta(&gid)?;
            let a = i.me()?.clone();
            let content = i.content(Body::Profile { username: a.username, display_name: a.display_name })?;
            i.enqueue(&gid, content, Notify::None, None).map(|_| ())
        })?;
        match self.add_devices(&gid, certs) {
            Ok(()) => {}
            Err(e) if e.is_network() => {} // pending; finishes on the next sync
            Err(e) => {
                self.write(|i| {
                    i.forget_conv(&gid);
                    Ok(())
                })?;
                return Err(e);
            }
        }
        self.flush()?;
        Ok(gid)
    }

    pub fn create_direct(&self, user_id: &str) -> Result<String> {
        let _n = self.net();
        let existing = self.read(|i| {
            let me = i.me()?.user_id.clone();
            if user_id == me {
                return Err(Error::Input("that is you".into()));
            }
            Ok(i.convs
                .values()
                .find(|c| c.kind == ConvKind::Direct && !c.left && c.blocked.is_none() && c.members.len() == 2 && c.members.iter().any(|m| m == user_id))
                .map(|c| c.id.clone()))
        })?;
        if let Some(id) = existing {
            return Ok(id);
        }
        self.create_conv(ConvKind::Direct, None, &[user_id.to_string()])
    }

    pub fn create_group(&self, title: &str, user_ids: &[String]) -> Result<String> {
        let _n = self.net();
        self.create_conv(ConvKind::Group, Some(title.trim().chars().take(120).collect()), user_ids)
    }

    pub fn add_members(&self, conv: &str, user_ids: &[String]) -> Result<()> {
        let _n = self.net();
        self.add_members_inner(conv, user_ids)
    }

    fn add_members_inner(&self, conv: &str, user_ids: &[String]) -> Result<()> {
        self.read(|i| {
            usable_conv(i, conv)?;
            if i.convs.get(conv).map(|c| c.kind) != Some(ConvKind::Group) {
                return Err(Error::state("people can only be added to a group"));
            }
            Ok(())
        })?;
        let mut certs = Vec::new();
        for user in user_ids {
            let (info, live) = self.fetch_user(user)?;
            if live.is_empty() {
                return Err(Error::state(format!("{} has no device that can receive messages yet", info.username)));
            }
            certs.extend(live);
        }
        self.add_devices(conv, certs)?;
        self.write(|i| i.queue_meta(conv))?;
        self.flush()
    }

    pub fn remove_members(&self, conv: &str, user_ids: &[String]) -> Result<()> {
        let _n = self.net();
        let devices: Vec<String> = self.read(|i| {
            usable_conv(i, conv)?;
            if i.convs.get(conv).map(|c| c.kind) != Some(ConvKind::Group) {
                return Err(Error::state("people can only be removed from a group"));
            }
            Ok(i.group_roster(conv)?.into_iter().filter(|(_, c)| user_ids.contains(&c.user_id)).map(|(_, c)| c.device_id).collect())
        })?;
        self.remove_devices(conv, &devices)
    }

    /// Leaves a conversation. The request is only applied here once the
    /// server has taken it, and a retry after a network failure repeats the
    /// identical request, so the others cannot be left believing this device
    /// is still a member. Their apps then complete the removal, which
    /// rotates the keys.
    pub fn leave(&self, conv: &str, delete_history: bool) -> Result<()> {
        let _n = self.net();
        self.resume_commits()?;
        self.leave_inner(conv, delete_history)
    }

    fn leave_inner(&self, conv: &str, delete_history: bool) -> Result<()> {
        for _ in 0..6 {
            let req = self.write(|i| {
                let c = i.convs.get(conv).cloned().ok_or_else(|| Error::state("unknown conversation"))?;
                if c.kind == ConvKind::Own {
                    return Err(Error::state("unknown conversation"));
                }
                if c.left || c.blocked.is_some() {
                    return Ok(None);
                }
                let epoch = i.group_epoch(conv)?;
                let saved = match c.leave_req {
                    Some(s) if s.epoch == epoch => s,
                    _ => {
                        let signer = i.signer()?;
                        let mut g = i.take_group(conv)?;
                        let out = g.leave_group(&i.provider, &signer).map_err(Error::crypto).and_then(|m| m.to_bytes().map_err(Error::crypto));
                        // The proposal is only for the others; this device
                        // keeps working normally until the server takes it.
                        let _ = g.clear_pending_proposals(i.provider.storage());
                        i.put_group(conv, g);
                        let s = SavedSend { msg_id: random_hex(16)?, epoch, payload: out? };
                        if let Some(c) = i.convs.get_mut(conv) {
                            c.leave_req = Some(s.clone());
                        }
                        i.save_conv(conv);
                        s
                    }
                };
                Ok(Some(SendReq { msg_id: saved.msg_id, group_id: conv.to_string(), epoch: saved.epoch, kind: Kind::Proposal, payload: saved.payload, ephemeral: false, commit: None, notify: Notify::None }))
            })?;
            let Some(req) = req else { break };
            match self.post::<_, SendResp>("/v1/send", &req) {
                Ok(_) => break,
                Err(Error::Server { status: 403, .. }) => break, // already out
                Err(e) if e.is_epoch_conflict() => {
                    self.write(|i| {
                        if let Some(c) = i.convs.get_mut(conv) {
                            c.leave_req = None;
                        }
                        i.save_conv(conv);
                        Ok(())
                    })?;
                    self.pull()?;
                }
                // Network failure: the saved request stays, nothing changes
                // here, and the person can try again.
                Err(e) => return Err(e),
            }
        }
        self.write(|i| {
            let Some(c) = i.convs.get_mut(conv) else { return Ok(()) };
            if c.left {
                return Ok(());
            }
            c.left = true;
            c.leave_req = None;
            i.save_conv(conv);
            if delete_history {
                i.forget_conv(conv);
            } else {
                let me = i.me()?.user_id.clone();
                let now = i.now();
                i.add_system(conv, "member_left", &me, &me, now);
                i.events.push(Event::ConvUpdated { conv_id: conv.to_string() });
            }
            Ok(())
        })
    }

    // ---- devices -----------------------------------------------------------

    /// Brings every conversation in line with a user's current device list:
    /// revoked devices are removed, and this account's own new devices are
    /// added. For other people, a device is only added when they have no
    /// working device left in the conversation (account recovery).
    fn reconcile(&self, user_id: &str) -> Result<()> {
        let (me, my_device, own_group) = self.read(|i| {
            let a = i.me()?;
            Ok((a.user_id.clone(), a.device_id.clone(), a.own_group.clone()))
        })?;
        let is_me = user_id == me;
        let (_, live) = if is_me {
            self.fetch_own()?
        } else {
            match self.fetch_user(user_id) {
                Ok(found) => found,
                // The account no longer exists on the server.
                Err(Error::Server { status: 404, .. }) => return self.remove_gone_user(user_id),
                Err(e) => return Err(e),
            }
        };
        let convs: Vec<String> = self.read(|i| Ok(i.convs.values().filter(|c| !c.left && c.blocked.is_none()).map(|c| c.id.clone()).collect()))?;
        let mut added_to_own = false;
        for conv in convs {
            let Ok(roster) = self.read(|i| i.group_roster(&conv)) else { continue };
            let theirs: Vec<&DeviceCert> = roster.iter().map(|(_, c)| c).filter(|c| c.user_id == user_id).collect();
            if theirs.is_empty() && !(is_me && conv == own_group) {
                continue;
            }
            let revoked: Vec<String> = self.read(|i| Ok(theirs.iter().filter(|c| i.is_revoked(&c.device_id)).map(|c| c.device_id.clone()).collect()))?;
            let alive = theirs.len() - revoked.len();
            let missing: Vec<DeviceCert> = live.iter().filter(|c| c.device_id != my_device && !theirs.iter().any(|t| t.device_id == c.device_id)).cloned().collect();
            if !revoked.is_empty() {
                self.remove_devices(&conv, &revoked)?;
            }
            if !missing.is_empty() && (is_me || alive == 0) {
                self.add_devices(&conv, missing)?;
                self.write(|i| i.queue_meta(&conv))?;
                if conv == own_group {
                    added_to_own = true;
                }
            }
        }
        if added_to_own {
            self.send_snapshot()?;
        }
        self.write(|i| {
            i.events.push(Event::DevicesChanged { user_id: user_id.to_string() });
            Ok(())
        })?;
        self.flush()
    }

    /// Removes every device of a person whose account the server says is
    /// gone from each group they were in, so a deleted account does not
    /// linger in rosters when its own leave never arrived. Direct
    /// conversations are left as they are. Another member may get there
    /// first; then there is nothing left to remove.
    fn remove_gone_user(&self, user_id: &str) -> Result<()> {
        let groups: Vec<String> = self.read(|i| {
            Ok(i.convs.values().filter(|c| c.kind == ConvKind::Group && !c.left && c.blocked.is_none()).map(|c| c.id.clone()).collect())
        })?;
        for conv in groups {
            let Ok(roster) = self.read(|i| i.group_roster(&conv)) else { continue };
            let theirs: Vec<String> = roster.iter().map(|(_, c)| c).filter(|c| c.user_id == user_id).map(|c| c.device_id.clone()).collect();
            if !theirs.is_empty() {
                self.remove_devices(&conv, &theirs)?;
            }
        }
        self.write(|i| {
            i.events.push(Event::DevicesChanged { user_id: user_id.to_string() });
            Ok(())
        })?;
        self.flush()
    }

    /// Gives a newly linked device the account's settings and history.
    fn send_snapshot(&self) -> Result<()> {
        let (own, history) = self.write(|i| {
            let own = i.me()?.own_group.clone();
            let content = i.content(Body::Sync(SyncMsg::Snapshot { json: i.snapshot_json() }))?;
            i.enqueue(&own, content, Notify::None, None)?;
            let mut all: Vec<&Message> = i.msgs.values().flatten().filter(|m| m.kind == MsgKind::Text && !m.deleted && m.expire_secs == 0).collect();
            all.sort_by_key(|m| (m.ts, m.n));
            Ok((own, serde_json::to_vec(&all).map_err(Error::crypto)?))
        })?;
        if history.len() > 2 {
            match self.upload_attachment(&history, "application/json", "history") {
                Ok(att) => self.write(|i| {
                    let content = i.content(Body::Sync(SyncMsg::History { blob: att }))?;
                    i.enqueue(&own, content, Notify::None, None).map(|_| ())
                })?,
                Err(e) if e.is_network() => {}
                Err(e) => return Err(e),
            }
        }
        Ok(())
    }

    fn import_history(&self, att: &Attachment) -> Result<()> {
        let plain = self.download_attachment(att)?;
        let messages: Vec<Message> = serde_json::from_slice(&plain).map_err(Error::crypto)?;
        self.write(|i| {
            i.import_history(messages);
            Ok(())
        })
    }

    pub fn rename_device(&self, name: &str) -> Result<()> {
        self.write(|i| {
            let a = i.account.as_mut().ok_or_else(|| Error::state("no account"))?;
            a.device_name = name.trim().chars().take(60).collect();
            let (device, own, name) = (a.device_id.clone(), a.own_group.clone(), a.device_name.clone());
            a.device_names.insert(device.clone(), name.clone());
            i.save_account();
            let content = i.content(Body::Sync(SyncMsg::DeviceName { device_id: device, name }))?;
            i.enqueue(&own, content, Notify::None, None).map(|_| ())
        })
    }

    /// This account's devices, as the server lists them and as verified here.
    pub fn devices(&self) -> Result<Vec<DeviceCert>> {
        self.fetch_own().map(|(_, live)| live)
    }

    /// Revokes one of this account's devices: the server drops it, and it is
    /// removed from every conversation, which rotates their keys.
    pub fn revoke_device(&self, device_id: &str) -> Result<()> {
        let _n = self.net();
        let rev = self.read(|i| {
            if i.me()?.device_id == device_id {
                return Err(Error::Input("to remove this device, sign out on it instead".into()));
            }
            Ok(i.aik()?.revoke(device_id, i.now() / 1000))
        })?;
        self.send_only("DELETE", &format!("/v1/devices/{device_id}"), &rev)?;
        let convs: Vec<String> = self.write(|i| {
            i.record_revocation(rev.clone());
            Ok(i.convs.values().filter(|c| !c.left && c.blocked.is_none()).map(|c| c.id.clone()).collect())
        })?;
        let mut first_error = None;
        for conv in convs {
            if let Err(e) = self.remove_devices(&conv, &[device_id.to_string()]) {
                if e.is_network() {
                    // The removal is finished by `reconcile` on the next sync.
                    self.lock().todo.push(Todo::Reconcile(rev.user_id.clone()));
                    break;
                }
                first_error.get_or_insert(e);
            }
        }
        self.write(|i| {
            i.events.push(Event::DevicesChanged { user_id: rev.user_id.clone() });
            Ok(())
        })?;
        first_error.map(Err).unwrap_or(Ok(()))
    }

    // ---- linking a new device ---------------------------------------------

    /// On the new device: returns the text to show as a QR code.
    pub fn link_start(&self, server: &str, device_name: &str) -> Result<String> {
        if self.has_account() {
            return Err(Error::state("this device already has an account"));
        }
        let server = normalize_server(server);
        let (sig_private, sig_public) = mls::new_signature_key()?;
        let ikm = random_bytes::<32>()?;
        let link = self.write(|i| {
            let kp = i.provider.crypto().derive_hpke_keypair(mls::hpke_config(), &ikm).map_err(Error::crypto)?;
            let link = PendingLink {
                server: server.clone(),
                link_id: random_hex(16)?,
                device_id: identity::new_device_id()?,
                device_name: device_name.trim().to_string(),
                sig_private: sig_private.clone(),
                sig_public: sig_public.clone(),
                hpke_private: kp.private.to_vec(),
                hpke_public: kp.public,
            };
            i.set_pending_link(Some(link.clone()));
            Ok(link)
        })?;
        let offer = LinkOffer { server, link_id: link.link_id, device_id: link.device_id, sig_public: link.sig_public, hpke_public: link.hpke_public };
        Ok(format!("{LINK_PREFIX}{}", b64::encode(&serde_json::to_vec(&offer).map_err(Error::crypto)?)))
    }

    /// On an existing device: approves the new device shown in the QR code.
    pub fn link_approve(&self, payload: &str) -> Result<String> {
        let _n = self.net();
        let bad = || Error::Input("that is not a Miisiij device link".into());
        let raw = b64::decode(payload.trim().strip_prefix(LINK_PREFIX).ok_or_else(bad)?).map_err(|_| bad())?;
        let offer: LinkOffer = serde_json::from_slice(&raw).map_err(|_| bad())?;
        if !miisiij_proto::identity::is_device_id(&offer.device_id) || !miisiij_proto::identity::is_hex_id(&offer.link_id) || offer.sig_public.len() != 32 {
            return Err(bad());
        }
        let sealed = self.read(|i| {
            let a = i.me()?;
            if normalize_server(&offer.server) != a.server {
                return Err(Error::Input("that device is set up for a different server".into()));
            }
            let aik = i.aik()?;
            let cert = aik.certify(&offer.device_id, &offer.sig_public, i.now() / 1000);
            let bundle = LinkBundle { cert, aik_secret: a.aik_secret.clone(), username: a.username.clone(), display_name: a.display_name.clone(), own_group: a.own_group.clone() };
            let info = signing_input(labels::LINK, &[offer.link_id.as_bytes()]);
            let ct = i
                .provider
                .crypto()
                .hpke_seal(mls::hpke_config(), &offer.hpke_public, &info, offer.device_id.as_bytes(), &serde_json::to_vec(&bundle).map_err(Error::crypto)?)
                .map_err(Error::crypto)?;
            let kem = ct.kem_output.as_slice();
            let mut out = (kem.len() as u16).to_be_bytes().to_vec();
            out.extend_from_slice(kem);
            out.extend_from_slice(ct.ciphertext.as_slice());
            Ok(out)
        })?;
        self.send_only("PUT", &format!("/v1/link/{}", offer.link_id), &LinkBlob { sealed })?;
        Ok(offer.device_id)
    }

    /// On the new device: returns `true` once the link is complete.
    pub fn link_poll(&self) -> Result<bool> {
        let _n = self.net();
        let link = self.read(|i| i.pending_link.clone().ok_or_else(|| Error::state("no device link is in progress")))?;
        let blob: LinkBlob = match self.raw("GET", &link.server, &format!("/v1/link/{}", link.link_id), None, Vec::new(), true) {
            Ok(body) => parse(&body)?,
            Err(Error::Server { status: 404, .. }) => return Ok(false),
            Err(e) => return Err(e),
        };
        let bundle: LinkBundle = self.read(|i| {
            let s = &blob.sealed;
            let klen = if s.len() >= 2 { u16::from_be_bytes([s[0], s[1]]) as usize } else { usize::MAX };
            if s.len() < 2 || s.len() - 2 < klen {
                return Err(Error::Crypto("the link data is malformed".into()));
            }
            let ct = HpkeCiphertext { kem_output: s[2..2 + klen].to_vec().into(), ciphertext: s[2 + klen..].to_vec().into() };
            let info = signing_input(labels::LINK, &[link.link_id.as_bytes()]);
            let plain = i
                .provider
                .crypto()
                .hpke_open(mls::hpke_config(), &ct, &link.hpke_private, &info, link.device_id.as_bytes())
                .map_err(|_| Error::Crypto("the link data could not be opened by this device".into()))?;
            serde_json::from_slice(&plain).map_err(Error::crypto)
        })?;
        let aik = Aik::from_secret(&bundle.aik_secret)?;
        let cert = bundle.cert.clone();
        if !verify_cert(&cert) || cert.device_id != link.device_id || cert.sig_pub != link.sig_public || cert.user_id != aik.user_id() {
            return Err(Error::Untrusted("the approving device sent a certificate that does not match this device".into()));
        }
        let sig = mls::signer(&link.sig_private, &link.sig_public);
        let key_packages = self.read(|i| mls::generate_key_packages(&i.provider, &sig, &cert, ONE_TIME_KEY_PACKAGES, true))?;
        let req = AddDeviceReq { cert: cert.clone(), key_packages };
        let resp: RegisterResp = parse(&self.raw("POST", &link.server, "/v1/devices", None, serde_json::to_vec(&req).map_err(Error::crypto)?, true)?)?;
        self.install_account(link.server.clone(), &aik, &link.sig_private, &link.sig_public, cert, resp.token, bundle.username, bundle.display_name, &link.device_name, Some(bundle.own_group))?;
        Ok(true)
    }

    pub fn link_cancel(&self) -> Result<()> {
        self.write(|i| {
            i.set_pending_link(None);
            Ok(())
        })
    }

    // ---- recovery ----------------------------------------------------------

    /// Creates a recovery kit and stores its encrypted half on the server.
    /// The returned text is the only way back into the account if every
    /// device is lost; the server cannot produce it.
    pub fn recovery_create(&self) -> Result<String> {
        let _n = self.net();
        let (kit, blob) = self.read(|i| {
            let a = i.me()?;
            let payload = RecoveryPayload { aik_secret: a.aik_secret.clone(), username: a.username.clone(), display_name: a.display_name.clone() };
            identity::make_recovery(&i.aik()?, &serde_json::to_vec(&payload).map_err(Error::crypto)?)
        })?;
        let (server, token) = self.creds()?;
        self.raw("PUT", &server, "/v1/backup", Some(&token), blob, false)?;
        Ok(kit)
    }

    /// On a fresh device: restores the account identity from a recovery kit.
    /// Conversations come back as contacts' devices let this device in;
    /// earlier messages do not.
    pub fn recovery_restore(&self, server: &str, kit: &str, device_name: &str, revoke_others: bool) -> Result<()> {
        let _n = self.net();
        if self.has_account() {
            return Err(Error::state("this device already has an account"));
        }
        let server = normalize_server(server);
        let (user_id, key) = identity::parse_kit(kit)?;
        let blob = self.raw("GET", &server, &format!("/v1/backup/{user_id}"), None, Vec::new(), false)?;
        let payload: RecoveryPayload = serde_json::from_slice(&identity::open_recovery(&key, &user_id, &blob)?).map_err(Error::crypto)?;
        let aik = Aik::from_secret(&payload.aik_secret)?;
        if aik.user_id() != user_id {
            return Err(Error::Untrusted("the recovery data belongs to a different account".into()));
        }
        let (sig_private, sig_public) = mls::new_signature_key()?;
        let sig = mls::signer(&sig_private, &sig_public);
        let device_id = identity::new_device_id()?;
        let now = self.read(|i| Ok(i.now()))?;
        let cert = aik.certify(&device_id, &sig_public, now / 1000);
        let key_packages = self.read(|i| mls::generate_key_packages(&i.provider, &sig, &cert, ONE_TIME_KEY_PACKAGES, true))?;
        let req = AddDeviceReq { cert: cert.clone(), key_packages };
        let resp: RegisterResp = parse(&self.raw("POST", &server, "/v1/devices", None, serde_json::to_vec(&req).map_err(Error::crypto)?, true)?)?;
        self.install_account(server, &aik, &sig_private, &sig_public, cert, resp.token, payload.username, payload.display_name, device_name, None)?;
        self.create_own_group()?;
        if revoke_others {
            let (_, live) = self.fetch_own()?;
            for other in live.into_iter().filter(|c| c.device_id != device_id) {
                let rev = aik.revoke(&other.device_id, now / 1000);
                self.send_only("DELETE", &format!("/v1/devices/{}", other.device_id), &rev)?;
                self.write(|i| {
                    i.record_revocation(rev.clone());
                    Ok(())
                })?;
            }
        }
        Ok(())
    }

    // ---- message archive ---------------------------------------------------

    /// The server's archive cap, or a refusal when it keeps no archives.
    fn archive_cap(&self) -> Result<u64> {
        let server = self.creds()?.0;
        let info = self.server_info(&server)?;
        if info.max_archive_bytes == 0 {
            return Err(Error::refused(archive::codes::UNAVAILABLE, archive::UNAVAILABLE_SENTENCE));
        }
        Ok(info.max_archive_bytes)
    }

    /// Turns the message archive on or off for this device and, through
    /// their own conversation, for the account's other devices.
    ///
    /// On: refused until the account has a recovery record on the server,
    /// because without a kit nobody who loses every device could open it.
    /// Off: this device stops at once; the server copy is removed now, or,
    /// when the network is down, on the next flush (the answer is then a
    /// `network` error with `pending: true`).
    pub fn archive_set_enabled(&self, on: bool) -> Result<()> {
        if on {
            {
                let _n = self.net();
                if self.read(|i| Ok(i.archive.enabled))? {
                    return Ok(());
                }
                self.archive_cap()?;
                let info: ArchiveInfo = self.get("/v1/archive/info")?;
                if !info.recovery {
                    return Err(Error::refused(archive::codes::NEEDS_KIT, archive::NEEDS_KIT_SENTENCE));
                }
                self.write(|i| {
                    let now = i.now();
                    i.set_archive_switch(true, now)
                })?;
            }
            // Tells the other devices; a network failure leaves it queued.
            return self.flush_now();
        }
        self.write(|i| {
            let now = i.now();
            i.set_archive_switch(false, now)
        })?;
        self.flush_now()?;
        if self.read(|i| Ok(i.todo.contains(&Todo::ArchiveDelete(None))))? {
            return Err(Error::Network("Backups are off on this device. The copy on the server will be removed when the network is back.".into()));
        }
        Ok(())
    }

    /// Removes the server copy: all of it, or only `version` if that is
    /// still the current one.
    fn archive_delete_remote(&self, version: Option<&str>) -> Result<()> {
        let path = match version {
            Some(v) if miisiij_proto::identity::is_hex_id(v) => format!("/v1/archive?version={v}"),
            Some(_) => return Ok(()),
            None => "/v1/archive".to_string(),
        };
        let (server, token) = self.creds()?;
        self.raw("DELETE", &server, &path, Some(&token), Vec::new(), true)?;
        self.write(|i| {
            if version.is_none() || i.archive.version.as_deref() == version {
                i.archive.version = None;
                i.archive.digest = None;
                i.archive.size = 0;
                i.archive.last_success = None;
                i.save_archive();
            }
            Ok(())
        })
    }

    fn archive_failed(&self, e: Error) -> Error {
        let message = e.host_message();
        let _ = self.write(|i| {
            i.archive.last_error = Some(message);
            i.save_archive();
            Ok(())
        });
        e
    }

    /// Builds, encrypts and uploads this device's archive. When the content
    /// is unchanged and the server still holds this device's last upload,
    /// it uploads nothing and says so; that still counts as a success for
    /// `archive.due`.
    pub fn archive_backup_now(&self) -> Result<BackupOutcome> {
        let _n = self.net();
        let (enabled, doc, key, now) = self.read(|i| {
            let key = archive::key_for(&i.me()?.aik_secret);
            Ok((i.archive.enabled, i.archive_doc()?, key, i.now()))
        })?;
        if !enabled {
            return Err(Error::refused(archive::codes::OFF, archive::OFF_SENTENCE));
        }
        let (conversations, messages) = (doc.convs.len() as u64, doc.messages.len() as u64);
        // Serialising and compressing happen outside the state lock.
        let encoded = archive::encode(&doc, now)?;
        drop(doc);
        let digest = hex::encode(encoded.digest);
        let cap = self.archive_cap().map_err(|e| self.archive_failed(e))?;
        let remote: ArchiveInfo = self.get("/v1/archive/info").map_err(|e| self.archive_failed(e))?;
        let (last_digest, last_version) = self.read(|i| Ok((i.archive.digest.clone(), i.archive.version.clone())))?;
        if last_digest.as_deref() == Some(digest.as_str()) && remote.version.is_some() && remote.version == last_version {
            self.write(|i| {
                i.archive.last_success = Some(i.now());
                i.archive.last_error = None;
                i.save_archive();
                Ok(())
            })?;
            return Ok(BackupOutcome { uploaded: false, message: "Nothing has changed since the last backup.", size: remote.size, conversations, messages });
        }
        let sealed = archive::seal(&key, &encoded, cap).map_err(|e| self.archive_failed(e))?;
        drop(encoded);
        self.write(|i| {
            i.archive.last_attempt = Some(i.now());
            i.save_archive();
            Ok(())
        })?;
        let (server, token) = self.creds()?;
        let resp: ArchivePutResp = self
            .raw("PUT", &server, "/v1/archive", Some(&token), sealed, false)
            .and_then(|body| parse(&body))
            .map_err(|e| self.archive_failed(e))?;
        self.write(|i| {
            i.archive.last_success = Some(i.now());
            i.archive.last_error = None;
            i.archive.size = resp.size;
            i.archive.digest = Some(digest);
            i.archive.version = Some(resp.version.clone());
            // Turned off while this upload was on its way: take it back.
            if !i.archive.enabled {
                let t = Todo::ArchiveDelete(Some(resp.version.clone()));
                if !i.todo.contains(&t) {
                    i.todo.push(t);
                }
            }
            i.save_archive();
            Ok(())
        })?;
        Ok(BackupOutcome { uploaded: true, message: "Backed up.", size: resp.size, conversations, messages })
    }

    /// Fetches this account's archive, opens it, and merges it in. Nothing
    /// is written unless the whole archive opened and checked out. Turns
    /// backups back on here, since the person had them on.
    pub fn archive_restore(&self) -> Result<Option<crate::state::ArchiveImport>> {
        let _n = self.net();
        let (key, me) = self.read(|i| Ok((archive::key_for(&i.me()?.aik_secret), i.me()?.user_id.clone())))?;
        let (server, token) = self.creds()?;
        let sealed = match self.raw("GET", &server, "/v1/archive", Some(&token), Vec::new(), false) {
            Ok(body) => body,
            Err(Error::Server { status: 404, .. }) => return Ok(None),
            Err(e) => return Err(e),
        };
        let doc = archive::open(&key, &sealed)?;
        if doc.user_id != me {
            return Err(Error::Untrusted("This backup belongs to a different account. Nothing was imported.".into()));
        }
        let out = self.write(|i| {
            let out = i.import_archive(doc)?;
            if !i.archive.enabled {
                let now = i.now();
                i.set_archive_switch(true, now)?;
            }
            Ok(out)
        })?;
        Ok(Some(out))
    }

    // ---- attachments -------------------------------------------------------

    /// Encrypts and uploads a file. The returned descriptor, which holds the
    /// key, only ever travels inside an encrypted message.
    pub fn upload_attachment(&self, plain: &[u8], mime: &str, name: &str) -> Result<Attachment> {
        let (key, sealed) = blob::seal(plain)?;
        let digest = sha256(&sealed);
        let (server, token) = self.creds()?;
        let resp: BlobResp = parse(&self.raw("POST", &server, "/v1/blobs", Some(&token), sealed, false)?)?;
        Ok(Attachment {
            blob_id: resp.blob_id,
            key: key.to_vec(),
            sha256: digest.to_vec(),
            size: plain.len() as u64,
            mime: mime.to_string(),
            name: name.to_string(),
            width: 0,
            height: 0,
            duration_ms: 0,
            voice: false,
            waveform: Vec::new(),
            thumb: Vec::new(),
        })
    }

    pub fn download_attachment(&self, att: &Attachment) -> Result<Vec<u8>> {
        if !att.blob_id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_') {
            return Err(Error::Input("bad attachment id".into()));
        }
        let (server, token) = self.creds()?;
        let sealed = self.raw("GET", &server, &format!("/v1/blobs/{}", att.blob_id), Some(&token), Vec::new(), false)?;
        if sha256(&sealed).as_slice() != att.sha256.as_slice() {
            return Err(Error::Crypto("the attachment was altered on the server".into()));
        }
        blob::open(&att.key, &sealed)
    }

    // ---- calls -------------------------------------------------------------

    fn call_join(&self, conv: &str, call_id: &str) -> Result<CallJoinResp> {
        self.post("/v1/calls/join", &CallJoinReq { group_id: conv.to_string(), call_id: call_id.to_string() })
    }

    /// Starts a call: makes the media key, rings the conversation through
    /// the encrypted channel, and returns what is needed to join the media.
    pub fn call_start(&self, conv: &str, video: bool) -> Result<(CallState, CallJoinResp)> {
        let _n = self.net();
        let call = self.write(|i| {
            usable_conv(i, conv)?;
            let call = CallState {
                call_id: random_hex(16)?,
                conv_id: conv.to_string(),
                video,
                key: random_bytes::<32>()?.to_vec(),
                key_index: 0,
                from_user: i.me()?.user_id.clone(),
                started_ts: i.now(),
                phase: CallPhase::Outgoing,
                ended: None,
                joined: true,
            };
            Ok(call)
        })?;
        // Ask for the room first: if calls are not available, nobody rings.
        let join = self.call_join(conv, &call.call_id)?;
        self.write(|i| {
            i.calls.insert(call.call_id.clone(), call.clone());
            let content = i.content(Body::Call { call_id: call.call_id.clone(), action: CallAction::Ring, video, key: Some(call.key.clone()), key_index: 0 })?;
            i.enqueue(conv, content, Notify::Call, None).map(|_| ())
        })?;
        self.flush()?;
        Ok((call, join))
    }

    /// While a call is still ringing, gets this device's room ticket without
    /// answering. The host uses it to connect to the call server ahead of
    /// time (publishing nothing), so that pressing Accept is instant even
    /// on a slow link. It sends nothing to the other people.
    pub fn call_prepare(&self, call_id: &str) -> Result<(CallState, CallJoinResp)> {
        let _n = self.net();
        let call = self.read(|i| i.calls.get(call_id).cloned().ok_or_else(|| Error::state("that call is over")))?;
        if call.phase == CallPhase::Ended {
            return Err(Error::state("that call is over"));
        }
        let join = self.call_join(&call.conv_id, call_id)?;
        Ok((call, join))
    }

    /// Answers a call the host has already prepared. Instant: the answer is
    /// queued and goes out on the next flush.
    pub fn call_accept_prepared(&self, call_id: &str) -> Result<CallState> {
        self.write(|i| {
            let c = i.calls.get_mut(call_id).ok_or_else(|| Error::state("that call is over"))?;
            if c.phase == CallPhase::Ended {
                return Err(Error::state("that call is over"));
            }
            c.phase = CallPhase::Active;
            c.joined = true;
            let c = c.clone();
            let content = i.content(Body::Call { call_id: call_id.to_string(), action: CallAction::Accept, video: c.video, key: None, key_index: 0 })?;
            i.enqueue(&c.conv_id, content, Notify::None, None)?;
            i.events.push(Event::CallUpdated { call: c.clone() });
            Ok(c)
        })
    }

    pub fn call_accept(&self, call_id: &str) -> Result<(CallState, CallJoinResp)> {
        let _n = self.net();
        let call = self.read(|i| i.calls.get(call_id).cloned().ok_or_else(|| Error::state("that call is over")))?;
        if call.phase == CallPhase::Ended {
            return Err(Error::state("that call is over"));
        }
        let join = self.call_join(&call.conv_id, call_id)?;
        let call = self.write(|i| {
            let c = i.calls.get_mut(call_id).ok_or_else(|| Error::state("that call is over"))?;
            c.phase = CallPhase::Active;
            c.joined = true;
            let c = c.clone();
            let content = i.content(Body::Call { call_id: call_id.to_string(), action: CallAction::Accept, video: c.video, key: None, key_index: 0 })?;
            i.enqueue(&c.conv_id, content, Notify::None, None)?;
            i.events.push(Event::CallUpdated { call: c.clone() });
            Ok(c)
        })?;
        self.flush()?;
        Ok((call, join))
    }

    /// Declines a ringing call or hangs up one in progress. `connected`
    /// says whether media ever flowed, so the call log does not claim a call
    /// took place when it never connected.
    pub fn call_end(&self, call_id: &str, connected: bool) -> Result<()> {
        let _n = self.net();
        let done = self.write(|i| {
            let Some(c) = i.calls.get_mut(call_id) else { return Ok(false) };
            if c.phase == CallPhase::Ended {
                return Ok(false);
            }
            let action = if c.phase == CallPhase::Ringing { CallAction::Decline } else { CallAction::Hangup };
            let was_active = c.phase == CallPhase::Active;
            c.phase = CallPhase::Ended;
            c.ended = Some(if action == CallAction::Decline { "declined" } else { "hangup" }.to_string());
            let c = c.clone();
            let content = i.content(Body::Call { call_id: call_id.to_string(), action, video: c.video, key: None, key_index: 0 })?;
            i.enqueue(&c.conv_id, content, Notify::None, None)?;
            let me = i.me()?.user_id.clone();
            let now = i.now();
            let tag = match (was_active, connected, c.video) {
                (true, true, true) => "call_ended_video",
                (true, true, false) => "call_ended",
                (true, false, true) => "call_failed_video",
                (true, false, false) => "call_failed",
                (false, _, true) => "call_unanswered_video",
                (false, _, false) => "call_unanswered",
            };
            if c.from_user == me || was_active {
                i.add_system(&c.conv_id, tag, &c.from_user, &now.saturating_sub(c.started_ts).to_string(), now);
            }
            i.events.push(Event::CallUpdated { call: c });
            Ok(true)
        })?;
        if done {
            self.flush()?;
        }
        Ok(())
    }

    /// Replaces the media key of a call in progress, for example after a
    /// participant has left. Everyone still in the conversation receives it
    /// through the encrypted channel.
    pub fn call_rotate_key(&self, call_id: &str) -> Result<CallState> {
        let _n = self.net();
        let call = self.write(|i| {
            let c = i.calls.get_mut(call_id).ok_or_else(|| Error::state("that call is over"))?;
            c.key = random_bytes::<32>()?.to_vec();
            c.key_index += 1;
            let c = c.clone();
            let content = i.content(Body::Call { call_id: call_id.to_string(), action: CallAction::Key, video: c.video, key: Some(c.key.clone()), key_index: c.key_index })?;
            i.enqueue(&c.conv_id, content, Notify::None, None)?;
            Ok(c)
        })?;
        self.flush()?;
        Ok(call)
    }

    pub fn push_register(&self, req: &PushRegisterReq) -> Result<()> {
        self.send_only("PUT", "/v1/push", req)
    }

    /// Where the host should open its WebSocket, and the token to present.
    pub fn ws_info(&self) -> Result<(String, String)> {
        let (server, token) = self.creds()?;
        let ws = if let Some(rest) = server.strip_prefix("https://") { format!("wss://{rest}/v1/ws") } else { format!("ws://{}/v1/ws", server.trim_start_matches("http://")) };
        Ok((ws, token))
    }
}

/// What `archive.backup_now` did.
pub struct BackupOutcome {
    pub uploaded: bool,
    pub message: &'static str,
    /// Bytes stored on the server.
    pub size: u64,
    pub conversations: u64,
    pub messages: u64,
}

fn usable_conv(i: &Inner, conv: &str) -> Result<()> {
    match i.convs.get(conv) {
        None => Err(Error::state("unknown conversation")),
        Some(c) if c.left => Err(Error::state("you are no longer in this conversation")),
        Some(c) if c.blocked.is_some() => Err(Error::Untrusted("this conversation is paused because a device in it could not be verified".into())),
        Some(_) => Ok(()),
    }
}

fn parse<T: DeserializeOwned>(body: &[u8]) -> Result<T> {
    let body: &[u8] = if body.is_empty() { b"null" } else { body };
    serde_json::from_slice(body).map_err(|e| Error::Network(format!("the server sent an answer this app does not understand: {e}")))
}
