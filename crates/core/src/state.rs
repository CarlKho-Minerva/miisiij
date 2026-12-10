//! The engine's state and everything it does without touching the network:
//! loading and saving, processing incoming envelopes, applying decrypted
//! content. Kept free of I/O so it can be tested and reasoned about.

use crate::content::{Attachment, Body, CallAction, Content, ConvKind, SyncMsg, CONTENT_VERSION};
use crate::error::{Error, Result};
use crate::identity::Aik;
use crate::mls;
use crate::model::*;
use crate::store::{Batch, Store};
use crate::util::{fnv64, random_hex};
use miisiij_proto::{DeviceCert, Envelope, Kind, Notice, Notify, Revocation};
use openmls::prelude::*;
use openmls_basic_credential::SignatureKeyPair;
use openmls_rust_crypto::OpenMlsRustCrypto;
use serde::Serialize;
use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::sync::Arc;

/// Unix milliseconds.
pub type Clock = Arc<dyn Fn() -> u64 + Send + Sync>;

/// Work that needs the network, noticed while processing. Saved with the
/// rest of the state, so a crash between reading a notice and acting on it
/// does not lose the action (a revocation must still be applied).
#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize)]
pub(crate) enum Todo {
    /// Someone presented a valid group invitation: add them (group, user).
    AddToGroup(String, String),
    /// Another of this account's devices left a conversation: follow it.
    Leave(String),
    CommitProposals(String),
    Reconcile(String),
    FetchUser(String),
    ImportHistory(Attachment),
    /// Remove the message archive from the server: all of it (`None`, the
    /// switch was turned off here), or only this device's own upload if it
    /// is still the current one (`Some(version)`).
    ArchiveDelete(Option<String>),
}

const MAX_TEXT: usize = 64 * 1024;
const MAX_ATTACHMENTS: usize = 32;
/// A ring older than this is a missed call, not an incoming one.
const RING_FRESH_MS: u64 = 60_000;

pub(crate) struct Inner {
    pub provider: OpenMlsRustCrypto,
    store: Box<dyn Store>,
    mls_hashes: HashMap<Vec<u8>, u64>,
    dirty: BTreeMap<Vec<u8>, Option<Vec<u8>>>,
    pub poisoned: Option<String>,
    pub account: Option<Account>,
    pub last_seq: u64,
    pub acked_seq: u64,
    pub convs: BTreeMap<String, Conversation>,
    pub msgs: HashMap<String, Vec<Message>>,
    pub outbox: Vec<OutboxItem>,
    next_oid: u64,
    next_n: u64,
    pub contacts: HashMap<String, Contact>,
    /// username -> user id, as first seen. A change is an identity change.
    pub pins: HashMap<String, String>,
    pub revoked: HashMap<String, Revocation>,
    pub pending_commits: HashMap<String, PendingCommit>,
    pub pending_link: Option<PendingLink>,
    pub group_invites: HashMap<String, GroupInvite>,
    pub calls: HashMap<String, CallState>,
    groups: HashMap<String, MlsGroup>,
    pub events: Vec<Event>,
    pub todo: Vec<Todo>,
    /// conversation -> message ids to acknowledge as delivered
    pub receipts: BTreeMap<String, Vec<String>>,
    pub clock: Clock,
    pub undecryptable: u64,
    /// A live envelope arrived out of order (or the socket reconnected):
    /// the next flush fetches the mailbox before anything else.
    pub need_pull: bool,
    todo_saved: u64,
    pub archive: ArchiveSettings,
}

fn key(prefix: u8, rest: &str) -> Vec<u8> {
    let mut k = Vec::with_capacity(1 + rest.len());
    k.push(prefix);
    k.extend_from_slice(rest.as_bytes());
    k
}

impl Inner {
    pub fn open(mut store: Box<dyn Store>, clock: Clock) -> Result<Inner> {
        let provider = OpenMlsRustCrypto::default();
        let mut inner = Inner {
            provider,
            store: Box::new(crate::store::MemStore::new()),
            mls_hashes: HashMap::new(),
            dirty: BTreeMap::new(),
            poisoned: None,
            account: None,
            last_seq: 0,
            acked_seq: 0,
            convs: BTreeMap::new(),
            msgs: HashMap::new(),
            outbox: Vec::new(),
            next_oid: 1,
            next_n: 1,
            contacts: HashMap::new(),
            pins: HashMap::new(),
            revoked: HashMap::new(),
            pending_commits: HashMap::new(),
            pending_link: None,
            group_invites: HashMap::new(),
            calls: HashMap::new(),
            groups: HashMap::new(),
            events: Vec::new(),
            todo: Vec::new(),
            receipts: BTreeMap::new(),
            clock,
            undecryptable: 0,
            need_pull: false,
            todo_saved: fnv64(b"[]"),
            archive: ArchiveSettings::default(),
        };
        let bad = |what: &str| Error::Storage(format!("stored {what} could not be read"));
        {
            let mut mls_values = inner.provider.storage().values.write().map_err(|_| bad("keys"))?;
            for (k, v) in store.load()? {
                let Some((&prefix, rest)) = k.split_first() else { continue };
                match prefix {
                    b'M' => {
                        inner.mls_hashes.insert(rest.to_vec(), fnv64(&v));
                        mls_values.insert(rest.to_vec(), v);
                    }
                    b'A' => inner.account = Some(serde_json::from_slice(&v).map_err(|_| bad("account"))?),
                    b'S' => inner.last_seq = serde_json::from_slice(&v).map_err(|_| bad("sync position"))?,
                    b'C' => {
                        let c: Conversation = serde_json::from_slice(&v).map_err(|_| bad("conversation"))?;
                        inner.convs.insert(c.id.clone(), c);
                    }
                    b'G' => {
                        let m: Message = serde_json::from_slice(&v).map_err(|_| bad("message"))?;
                        inner.next_n = inner.next_n.max(m.n + 1);
                        inner.msgs.entry(m.conv_id.clone()).or_default().push(m);
                    }
                    b'O' => {
                        let o: OutboxItem = serde_json::from_slice(&v).map_err(|_| bad("outbox"))?;
                        inner.next_oid = inner.next_oid.max(o.oid + 1);
                        inner.outbox.push(o);
                    }
                    b'U' => {
                        let c: Contact = serde_json::from_slice(&v).map_err(|_| bad("contact"))?;
                        inner.contacts.insert(c.user_id.clone(), c);
                    }
                    b'N' => {
                        inner.pins.insert(String::from_utf8_lossy(rest).into_owned(), serde_json::from_slice(&v).map_err(|_| bad("pin"))?);
                    }
                    b'R' => {
                        let r: Revocation = serde_json::from_slice(&v).map_err(|_| bad("revocation"))?;
                        inner.revoked.insert(r.device_id.clone(), r);
                    }
                    b'P' => {
                        let p: PendingCommit = serde_json::from_slice(&v).map_err(|_| bad("pending commit"))?;
                        inner.pending_commits.insert(p.group_id.clone(), p);
                    }
                    b'L' => inner.pending_link = Some(serde_json::from_slice(&v).map_err(|_| bad("link"))?),
                    b'I' => {
                        let g: GroupInvite = serde_json::from_slice(&v).map_err(|_| bad("invitation"))?;
                        inner.group_invites.insert(g.token.clone(), g);
                    }
                    b'B' => inner.archive = serde_json::from_slice(&v).map_err(|_| bad("backup settings"))?,
                    b'T' => {
                        inner.todo = serde_json::from_slice(&v).map_err(|_| bad("pending work"))?;
                        inner.todo_saved = fnv64(&v);
                    }
                    _ => {}
                }
            }
        }
        for list in inner.msgs.values_mut() {
            list.sort_by_key(|m| (m.ts, m.n));
        }
        inner.outbox.sort_by_key(|o| o.oid);
        inner.acked_seq = inner.last_seq;
        inner.store = store;
        Ok(inner)
    }

    pub fn now(&self) -> u64 {
        (self.clock)()
    }

    /// True when there is work that needs the network: something to send,
    /// to fetch, or to finish.
    pub fn has_network_work(&self) -> bool {
        !self.outbox.is_empty() || !self.todo.is_empty() || !self.receipts.is_empty() || !self.pending_commits.is_empty() || self.need_pull
    }

    // ---- persistence -------------------------------------------------------

    pub fn put<T: Serialize>(&mut self, k: Vec<u8>, v: &T) {
        match serde_json::to_vec(v) {
            Ok(bytes) => {
                self.dirty.insert(k, Some(bytes));
            }
            Err(e) => self.poisoned = Some(format!("could not encode state: {e}")),
        }
    }

    pub fn del(&mut self, k: Vec<u8>) {
        self.dirty.insert(k, None);
    }

    /// Writes everything that changed, including MLS key material, as one
    /// atomic batch. If this fails the engine stops: memory would be ahead
    /// of disk, and continuing could reuse encryption state after a restart.
    pub fn persist(&mut self) -> Result<()> {
        if let Some(p) = &self.poisoned {
            return Err(Error::Storage(p.clone()));
        }
        let todo = serde_json::to_vec(&self.todo).map_err(|e| Error::Storage(e.to_string()))?;
        if fnv64(&todo) != self.todo_saved {
            self.todo_saved = fnv64(&todo);
            self.dirty.insert(vec![b'T'], Some(todo));
        }
        let mut batch: Batch = std::mem::take(&mut self.dirty).into_iter().collect();
        {
            let values = self.provider.storage().values.read().map_err(|_| Error::Storage("key storage is unavailable".into()))?;
            for (k, v) in values.iter() {
                let h = fnv64(v);
                if self.mls_hashes.get(k) != Some(&h) {
                    self.mls_hashes.insert(k.clone(), h);
                    let mut full = Vec::with_capacity(k.len() + 1);
                    full.push(b'M');
                    full.extend_from_slice(k);
                    batch.push((full, Some(v.clone())));
                }
            }
            if self.mls_hashes.len() != values.len() {
                let gone: Vec<Vec<u8>> = self.mls_hashes.keys().filter(|k| !values.contains_key(*k)).cloned().collect();
                for k in gone {
                    self.mls_hashes.remove(&k);
                    let mut full = Vec::with_capacity(k.len() + 1);
                    full.push(b'M');
                    full.extend_from_slice(&k);
                    batch.push((full, None));
                }
            }
        }
        if batch.is_empty() {
            return Ok(());
        }
        if let Err(e) = self.store.commit(&batch) {
            let message = e.to_string();
            self.poisoned = Some(message.clone());
            self.events.push(Event::StorageFailed { message });
            return Err(e);
        }
        Ok(())
    }

    pub fn save_account(&mut self) {
        if let Some(a) = self.account.clone() {
            self.put(vec![b'A'], &a);
        }
    }

    pub fn save_archive(&mut self) {
        let a = self.archive.clone();
        self.put(vec![b'B'], &a);
    }

    pub fn save_conv(&mut self, id: &str) {
        if let Some(c) = self.convs.get(id).cloned() {
            self.put(key(b'C', id), &c);
        }
    }

    fn msg_key(conv: &str, id: &str) -> Vec<u8> {
        key(b'G', &format!("{conv}/{id}"))
    }

    pub fn save_msg(&mut self, conv: &str, id: &str) {
        if let Some(m) = self.find_msg(conv, id).cloned() {
            self.put(Self::msg_key(conv, id), &m);
        }
    }

    pub fn save_contact(&mut self, user_id: &str) {
        if let Some(c) = self.contacts.get(user_id).cloned() {
            self.put(key(b'U', user_id), &c);
        }
    }

    pub fn save_outbox(&mut self, oid: u64) {
        if let Some(o) = self.outbox.iter().find(|o| o.oid == oid).cloned() {
            self.put(key(b'O', &format!("{oid:016x}")), &o);
        }
    }

    pub fn record_revocation(&mut self, rev: Revocation) {
        if !self.revoked.contains_key(&rev.device_id) {
            self.put(key(b'R', &rev.device_id), &rev);
            self.revoked.insert(rev.device_id.clone(), rev);
        }
    }

    pub fn set_pending_commit(&mut self, pc: PendingCommit) {
        self.put(key(b'P', &pc.group_id), &pc);
        self.pending_commits.insert(pc.group_id.clone(), pc);
    }

    pub fn clear_pending_commit_record(&mut self, gid: &str) {
        self.pending_commits.remove(gid);
        self.del(key(b'P', gid));
    }

    pub fn set_pending_link(&mut self, link: Option<PendingLink>) {
        match &link {
            Some(l) => self.put(vec![b'L'], l),
            None => self.del(vec![b'L']),
        }
        self.pending_link = link;
    }

    pub fn save_group_invite(&mut self, invite: GroupInvite) {
        if invite.uses_left == 0 {
            self.group_invites.remove(&invite.token);
            self.del(key(b'I', &invite.token));
        } else {
            self.put(key(b'I', &invite.token), &invite);
            self.group_invites.insert(invite.token.clone(), invite);
        }
    }

    pub fn set_pin(&mut self, username: &str, user_id: &str) {
        self.pins.insert(username.to_string(), user_id.to_string());
        self.put(key(b'N', username), &user_id.to_string());
    }

    // ---- accessors ---------------------------------------------------------

    pub fn me(&self) -> Result<&Account> {
        self.account.as_ref().ok_or_else(|| Error::state("no account on this device yet"))
    }

    pub fn signer(&self) -> Result<SignatureKeyPair> {
        let a = self.me()?;
        Ok(mls::signer(&a.sig_private, &a.sig_public))
    }

    pub fn aik(&self) -> Result<Aik> {
        Aik::from_secret(&self.me()?.aik_secret)
    }

    pub fn take_group(&mut self, gid: &str) -> Result<MlsGroup> {
        if let Some(g) = self.groups.remove(gid) {
            return Ok(g);
        }
        MlsGroup::load(self.provider.storage(), &mls::group_id_bytes(gid)?)
            .map_err(Error::crypto)?
            .ok_or_else(|| Error::state("this conversation's keys are not on this device"))
    }

    pub fn put_group(&mut self, gid: &str, group: MlsGroup) {
        self.groups.insert(gid.to_string(), group);
    }

    pub fn group_epoch(&mut self, gid: &str) -> Result<u64> {
        let g = self.take_group(gid)?;
        let e = g.epoch().as_u64();
        self.put_group(gid, g);
        Ok(e)
    }

    pub fn group_roster(&mut self, gid: &str) -> Result<Vec<(LeafNodeIndex, DeviceCert)>> {
        let g = self.take_group(gid)?;
        let r = mls::roster(&g);
        self.put_group(gid, g);
        r
    }

    pub fn find_msg(&self, conv: &str, id: &str) -> Option<&Message> {
        self.msgs.get(conv)?.iter().find(|m| m.id == id)
    }

    pub fn find_msg_mut(&mut self, conv: &str, id: &str) -> Option<&mut Message> {
        self.msgs.get_mut(conv)?.iter_mut().find(|m| m.id == id)
    }

    pub fn insert_msg(&mut self, mut msg: Message) {
        let conv = msg.conv_id.clone();
        let id = msg.id.clone();
        msg.n = self.next_n;
        self.next_n += 1;
        let list = self.msgs.entry(conv.clone()).or_default();
        let pos = list.partition_point(|m| (m.ts, m.n) <= (msg.ts, msg.n));
        list.insert(pos, msg);
        self.save_msg(&conv, &id);
    }

    fn resort(&mut self, conv: &str) {
        if let Some(list) = self.msgs.get_mut(conv) {
            list.sort_by_key(|m| (m.ts, m.n));
        }
    }

    pub fn remove_msg(&mut self, conv: &str, id: &str) {
        if let Some(list) = self.msgs.get_mut(conv) {
            list.retain(|m| m.id != id);
        }
        self.del(Self::msg_key(conv, id));
        self.events.push(Event::MsgRemoved { conv_id: conv.to_string(), id: id.to_string() });
    }

    pub fn add_system(&mut self, conv: &str, tag: &str, actor: &str, subject: &str, ts: u64) {
        let Ok(id) = random_hex(16) else { return };
        let msg = Message {
            id: id.clone(),
            conv_id: conv.to_string(),
            sender: actor.to_string(),
            sender_device: String::new(),
            ts,
            kind: MsgKind::System,
            text: subject.to_string(),
            reply_to: None,
            attachments: Vec::new(),
            reactions: BTreeMap::new(),
            edited: false,
            deleted: false,
            state: MsgState::Received,
            delivered_to: Vec::new(),
            read_by: Vec::new(),
            expire_secs: 0,
            expires_at: None,
            system: Some(tag.to_string()),
            read: true,
            n: 0,
        };
        self.insert_msg(msg);
        if let Some(c) = self.convs.get_mut(conv) {
            c.last_ts = c.last_ts.max(ts);
        }
        self.save_conv(conv);
        self.events.push(Event::MsgAdded { conv_id: conv.to_string(), id });
    }

    pub fn is_blocked(&self, user_id: &str) -> bool {
        self.contacts.get(user_id).map(|c| c.blocked).unwrap_or(false)
    }

    pub fn is_revoked(&self, device_id: &str) -> bool {
        self.revoked.contains_key(device_id)
    }

    fn check_device(&self, cert: &DeviceCert) -> Result<()> {
        if self.is_revoked(&cert.device_id) {
            return Err(Error::Untrusted(format!("device {} was revoked by its owner", cert.device_id)));
        }
        Ok(())
    }

    pub fn note_user(&mut self, user_id: &str, aik_pub: &[u8]) {
        if self.account.as_ref().map(|a| a.user_id.as_str()) == Some(user_id) {
            return;
        }
        if !self.contacts.contains_key(user_id) {
            let now = self.now();
            self.contacts.insert(
                user_id.to_string(),
                Contact { user_id: user_id.to_string(), username: String::new(), display_name: String::new(), aik_pub: aik_pub.to_vec(), verified: false, first_seen: now, blocked: false },
            );
            self.save_contact(user_id);
            if !self.todo.contains(&Todo::FetchUser(user_id.to_string())) {
                self.todo.push(Todo::FetchUser(user_id.to_string()));
            }
        }
    }

    // ---- creating conversations and content --------------------------------

    pub fn new_group(&mut self, gid: &str, kind: ConvKind, title: Option<String>, members: Vec<String>) -> Result<()> {
        let signer = self.signer()?;
        let cert = self.me()?.cert.clone();
        let group = MlsGroup::new_with_group_id(&self.provider, &signer, &mls::create_config(), mls::group_id_bytes(gid)?, mls::credential(&cert)?)
            .map_err(Error::crypto)?;
        self.put_group(gid, group);
        let now = self.now();
        let conv = Conversation {
            id: gid.to_string(),
            kind,
            title,
            created_at: now,
            last_ts: now,
            unread: 0,
            muted: false,
            disappear_secs: 0,
            left: false,
            read_up_to_ts: 0,
            blocked: None,
            members,
            rekeyed_at: now,
            leave_req: None,
            restored: false,
        };
        self.convs.insert(gid.to_string(), conv);
        self.save_conv(gid);
        self.events.push(Event::ConvUpdated { conv_id: gid.to_string() });
        Ok(())
    }

    pub fn forget_conv(&mut self, gid: &str) {
        if let Ok(mut g) = self.take_group(gid) {
            let _ = g.delete(self.provider.storage());
        }
        self.groups.remove(gid);
        self.convs.remove(gid);
        self.del(key(b'C', gid));
        if let Some(list) = self.msgs.remove(gid) {
            for m in list {
                self.del(Self::msg_key(gid, &m.id));
            }
        }
        let gone: Vec<u64> = self.outbox.iter().filter(|o| o.conv_id == gid).map(|o| o.oid).collect();
        for oid in gone {
            self.drop_outbox(oid);
        }
        self.clear_pending_commit_record(gid);
        self.events.push(Event::ConvRemoved { conv_id: gid.to_string() });
    }

    pub fn content(&self, body: Body) -> Result<Content> {
        Ok(Content { v: CONTENT_VERSION, id: random_hex(16)?, ts: self.now(), body })
    }

    pub fn enqueue(&mut self, conv: &str, content: Content, notify: Notify, local_msg: Option<String>) -> Result<u64> {
        let oid = self.next_oid;
        self.next_oid += 1;
        self.outbox.push(OutboxItem { oid, conv_id: conv.to_string(), content, msg_id: random_hex(16)?, notify, cached: None, attempts: 0, local_msg });
        self.save_outbox(oid);
        Ok(oid)
    }

    pub fn drop_outbox(&mut self, oid: u64) {
        self.outbox.retain(|o| o.oid != oid);
        self.del(key(b'O', &format!("{oid:016x}")));
    }

    /// The outbox item was accepted by the server.
    pub fn outbox_done(&mut self, oid: u64, server_ts: u64) {
        let Some(item) = self.outbox.iter().find(|o| o.oid == oid).cloned() else { return };
        self.drop_outbox(oid);
        if let Some(id) = item.local_msg {
            let conv = item.conv_id.clone();
            if let Some(m) = self.find_msg_mut(&conv, &id) {
                m.state = MsgState::Sent;
                m.ts = server_ts;
            }
            self.resort(&conv);
            self.save_msg(&conv, &id);
            if let Some(c) = self.convs.get_mut(&conv) {
                c.last_ts = c.last_ts.max(server_ts);
            }
            self.save_conv(&conv);
            self.events.push(Event::MsgUpdated { conv_id: conv, id });
        }
    }

    pub fn outbox_failed(&mut self, oid: u64) {
        let Some(item) = self.outbox.iter().find(|o| o.oid == oid).cloned() else { return };
        self.drop_outbox(oid);
        if let Some(id) = item.local_msg {
            if let Some(m) = self.find_msg_mut(&item.conv_id, &id) {
                m.state = MsgState::Failed;
            }
            self.save_msg(&item.conv_id, &id);
            self.events.push(Event::MsgUpdated { conv_id: item.conv_id, id });
        }
    }

    pub fn queue_meta(&mut self, conv: &str) -> Result<()> {
        let Some(c) = self.convs.get(conv) else { return Ok(()) };
        let body = Body::Meta { kind: c.kind, title: c.title.clone(), disappear_secs: c.disappear_secs };
        let content = self.content(body)?;
        self.enqueue(conv, content, Notify::None, None)?;
        Ok(())
    }

    /// Encrypts content for a conversation in its current epoch. The caller
    /// must persist before the ciphertext leaves the device.
    pub fn encrypt(&mut self, conv: &str, content: &Content) -> Result<(u64, Vec<u8>)> {
        let signer = self.signer()?;
        let plain = serde_json::to_vec(content).map_err(Error::crypto)?;
        let mut g = self.take_group(conv)?;
        let result = match g.create_message(&self.provider, &signer, &plain) {
            Ok(m) => m.to_bytes().map_err(Error::crypto),
            Err(e) => {
                let text = format!("{e:?}");
                if text.contains("PendingProposal") {
                    Err(Error::State("pending_proposals".into()))
                } else if text.contains("UseAfterEviction") {
                    Err(Error::State("evicted".into()))
                } else {
                    Err(Error::Crypto(text))
                }
            }
        };
        let epoch = g.epoch().as_u64();
        self.put_group(conv, g);
        Ok((epoch, result?))
    }

    pub fn flush_receipts(&mut self) -> Result<()> {
        let pending = std::mem::take(&mut self.receipts);
        for (conv, ids) in pending {
            if ids.is_empty() || self.convs.get(&conv).map(|c| c.left).unwrap_or(true) {
                continue;
            }
            let content = self.content(Body::Receipt { delivered: ids, read: Vec::new() })?;
            self.enqueue(&conv, content, Notify::None, None)?;
        }
        Ok(())
    }

    // ---- incoming ----------------------------------------------------------

    /// Processes one envelope. Never returns an error for a bad envelope:
    /// what cannot be verified or decrypted is dropped and reported as an
    /// event, and the mailbox moves on.
    pub fn process_envelope(&mut self, env: &Envelope) {
        if env.seq != 0 && env.seq <= self.last_seq {
            return; // already processed: a redelivery or a replay
        }
        let result = match env.kind {
            Kind::Welcome => self.on_welcome(env),
            Kind::App | Kind::Commit | Kind::Proposal => self.on_group_message(env),
            Kind::Notice => self.on_notice(env),
        };
        match result {
            Ok(()) => {}
            Err(Error::Untrusted(detail)) => {
                self.events.push(Event::SecurityNotice { conv_id: env.group_id.clone(), code: "untrusted".into(), detail });
            }
            Err(_) => {
                self.undecryptable += 1;
                self.events.push(Event::Undecryptable { conv_id: env.group_id.clone() });
            }
        }
        if env.seq != 0 {
            self.last_seq = env.seq;
            let seq = self.last_seq;
            self.put(vec![b'S'], &seq);
        }
    }

    fn on_notice(&mut self, env: &Envelope) -> Result<()> {
        let notice: Notice = serde_json::from_slice(&env.payload).map_err(Error::crypto)?;
        match notice {
            Notice::DevicesChanged { user_id } => {
                if !self.todo.contains(&Todo::Reconcile(user_id.clone())) {
                    self.todo.push(Todo::Reconcile(user_id.clone()));
                }
                self.events.push(Event::DevicesChanged { user_id });
            }
        }
        Ok(())
    }

    fn on_welcome(&mut self, env: &Envelope) -> Result<()> {
        let welcome = mls::parse_welcome(&env.payload)?;
        let staged = StagedWelcome::new_from_welcome(&self.provider, &mls::join_config(), welcome, None).map_err(Error::crypto)?;
        let mut users: BTreeSet<String> = BTreeSet::new();
        let mut certs = Vec::new();
        for m in staged.members() {
            let cert = mls::cert_of(&m.credential, &m.signature_key)?;
            self.check_device(&cert)?;
            users.insert(cert.user_id.clone());
            certs.push(cert);
        }
        let group = staged.into_group(&self.provider).map_err(Error::crypto)?;
        let gid = hex::encode(group.group_id().as_slice());
        if gid != env.group_id {
            let mut group = group;
            let _ = group.delete(self.provider.storage());
            return Err(Error::Untrusted("a welcome was delivered under the wrong conversation id".into()));
        }
        self.put_group(&gid, group);
        let me = self.me()?.user_id.clone();
        let kind = if users.len() == 1 && users.contains(&me) {
            ConvKind::Own
        } else if users.len() == 2 {
            ConvKind::Direct
        } else {
            ConvKind::Group
        };
        for cert in &certs {
            self.note_user(&cert.user_id, &cert.aik_pub);
        }
        if kind == ConvKind::Own {
            let mut announce = None;
            if let Some(a) = self.account.as_mut() {
                a.own_group = gid.clone();
                announce = Some((a.device_id.clone(), a.device_name.clone()));
            }
            self.save_account();
            // Tell this account's other devices what this one is called.
            if let Some((device_id, name)) = announce {
                let content = self.content(Body::Sync(SyncMsg::DeviceName { device_id, name }))?;
                self.enqueue(&gid, content, Notify::None, None)?;
            }
        }
        let members: Vec<String> = users.into_iter().collect();
        match self.convs.get_mut(&gid) {
            Some(c) => {
                c.left = false;
                c.restored = false;
                c.blocked = None;
                c.members = members;
            }
            None => {
                self.convs.insert(
                    gid.clone(),
                    Conversation {
                        id: gid.clone(),
                        kind,
                        title: None,
                        created_at: env.ts,
                        last_ts: env.ts,
                        unread: 0,
                        muted: false,
                        disappear_secs: 0,
                        left: false,
                        read_up_to_ts: 0,
                        blocked: None,
                        members,
                        rekeyed_at: env.ts,
                        leave_req: None,
                        restored: false,
                    },
                );
            }
        }
        self.save_conv(&gid);
        self.events.push(Event::ConvUpdated { conv_id: gid });
        Ok(())
    }

    fn on_group_message(&mut self, env: &Envelope) -> Result<()> {
        let gid = env.group_id.clone();
        match self.convs.get(&gid) {
            None => return Ok(()),
            Some(c) if c.left || c.blocked.is_some() => return Ok(()),
            _ => {}
        }
        let mut group = self.take_group(&gid)?;
        let result = self.on_group_message_inner(&gid, &mut group, env);
        self.put_group(&gid, group);
        result
    }

    fn on_group_message_inner(&mut self, gid: &str, group: &mut MlsGroup, env: &Envelope) -> Result<()> {
        let msg = mls::parse_protocol_message(&env.payload)?;
        let before = mls::roster(group)?;
        let processed = group.process_message(&self.provider, msg).map_err(Error::crypto)?;
        let sender = match processed.sender() {
            Sender::Member(idx) => before.iter().find(|(i, _)| i == idx).map(|(_, c)| c.clone()),
            _ => None,
        }
        .ok_or_else(|| Error::Untrusted("a message came from outside the conversation".into()))?;
        match processed.into_content() {
            ProcessedMessageContent::ApplicationMessage(app) => {
                let Ok(content) = serde_json::from_slice::<Content>(&app.into_bytes()) else {
                    return Ok(()); // a newer client's content type; ignore
                };
                self.handle_content(gid, &sender, env.ts, content)
            }
            ProcessedMessageContent::ProposalMessage(proposal) => {
                // The only proposal a Miisiij client sends is "I am leaving":
                // a member removing its own leaf. Anything else (adding a
                // device, changing one, removing someone else) is not stored,
                // so it can never ride along, unchecked, in a commit this
                // device makes. Additions only arrive in commits, which are
                // checked leaf by leaf before they are applied.
                let own_leave = match (proposal.proposal(), proposal.sender()) {
                    (Proposal::Remove(r), Sender::Member(idx)) => r.removed() == *idx,
                    _ => false,
                };
                if !own_leave {
                    return Err(Error::Untrusted("a member sent a change request this app does not accept".into()));
                }
                group.store_pending_proposal(self.provider.storage(), *proposal).map_err(Error::crypto)?;
                if !self.todo.contains(&Todo::CommitProposals(gid.to_string())) {
                    self.todo.push(Todo::CommitProposals(gid.to_string()));
                }
                Ok(())
            }
            // External joins are not used, and this device never receives its
            // own messages back from the server.
            ProcessedMessageContent::ExternalJoinProposalMessage(_) => Ok(()),
            ProcessedMessageContent::StagedCommitMessage(staged) => {
                if let Err(e) = self.check_commit(gid, &staged, &sender, &before) {
                    if let Error::Untrusted(detail) = &e {
                        if let Some(c) = self.convs.get_mut(gid) {
                            c.blocked = Some(detail.clone());
                        }
                        self.save_conv(gid);
                        self.events.push(Event::ConvUpdated { conv_id: gid.to_string() });
                    }
                    return Err(e);
                }
                let self_removed = staged.self_removed();
                let leavers = mls::leaving_by_choice(&staged, &before);
                group.merge_staged_commit(&self.provider, *staged).map_err(Error::crypto)?;
                if self_removed {
                    if let Some(c) = self.convs.get_mut(gid) {
                        c.left = true;
                    }
                    self.save_conv(gid);
                    let me = self.me()?.user_id.clone();
                    if self.convs.get(gid).map(|c| c.kind) != Some(ConvKind::Own) {
                        self.add_system(gid, "removed", &sender.user_id, &me, env.ts);
                    }
                    self.events.push(Event::ConvUpdated { conv_id: gid.to_string() });
                    return Ok(());
                }
                let after = mls::roster(group)?;
                self.after_roster_change(gid, &before, &after, &sender.user_id, &leavers, env.ts);
                Ok(())
            }
            #[allow(unreachable_patterns)]
            _ => Ok(()),
        }
    }

    /// Checks every leaf a commit introduces or changes before the commit is
    /// merged. A commit that fails here is never applied.
    fn check_commit(&mut self, gid: &str, staged: &StagedCommit, sender: &DeviceCert, before: &[(LeafNodeIndex, DeviceCert)]) -> Result<()> {
        let conv = self.convs.get(gid).cloned();
        for add in staged.add_proposals() {
            let cert = mls::leaf_cert(add.add_proposal().key_package().leaf_node())?;
            self.check_device(&cert)?;
            if let Some(c) = &conv {
                let locked = matches!(c.kind, ConvKind::Direct | ConvKind::Own);
                if locked && !c.members.is_empty() && !c.members.contains(&cert.user_id) {
                    return Err(Error::Untrusted("someone tried to add another person to a private conversation".into()));
                }
            }
            self.note_user(&cert.user_id, &cert.aik_pub);
        }
        for upd in staged.update_proposals() {
            let cert = mls::leaf_cert(upd.update_proposal().leaf_node())?;
            let who = match upd.sender() {
                Sender::Member(idx) => before.iter().find(|(i, _)| i == idx).map(|(_, c)| c),
                _ => None,
            };
            if who != Some(&cert) {
                return Err(Error::Untrusted("a device tried to change its identity".into()));
            }
        }
        if let Some(leaf) = staged.update_path_leaf_node() {
            if &mls::leaf_cert(leaf)? != sender {
                return Err(Error::Untrusted("a device tried to change its identity".into()));
            }
        }
        Ok(())
    }

    /// Records what changed in a conversation's membership as visible
    /// notices: people joining or leaving, and devices appearing or going.
    pub fn after_roster_change(&mut self, gid: &str, before: &[(LeafNodeIndex, DeviceCert)], after: &[(LeafNodeIndex, DeviceCert)], actor: &str, leavers: &[DeviceCert], ts: u64) {
        let users = |r: &[(LeafNodeIndex, DeviceCert)]| r.iter().map(|(_, c)| c.user_id.clone()).collect::<BTreeSet<_>>();
        let devices = |r: &[(LeafNodeIndex, DeviceCert)]| r.iter().map(|(_, c)| (c.device_id.clone(), c.user_id.clone())).collect::<BTreeMap<_, _>>();
        let (ub, ua) = (users(before), users(after));
        let (db, da) = (devices(before), devices(after));
        let kind = self.convs.get(gid).map(|c| c.kind).unwrap_or(ConvKind::Group);
        let me = self.account.as_ref().map(|a| a.user_id.clone()).unwrap_or_default();
        for (_, cert) in after {
            self.note_user(&cert.user_id, &cert.aik_pub);
        }
        if kind != ConvKind::Own {
            // People joining and leaving is only news in a group; a direct
            // conversation always has the same two people.
            if kind == ConvKind::Group {
                for u in ua.difference(&ub) {
                    self.add_system(gid, "member_added", actor, u, ts);
                }
                for u in ub.difference(&ua) {
                    // Whoever finished the paperwork is not the one who
                    // acted when someone left by their own choice.
                    if u == actor || leavers.iter().any(|c| &c.user_id == u) {
                        self.add_system(gid, "member_left", u, u, ts);
                    } else {
                        self.add_system(gid, "member_removed", actor, u, ts);
                    }
                }
            }
            for (device, user) in &da {
                if !db.contains_key(device) && ub.contains(user) && *user != me {
                    self.add_system(gid, "device_added", user, user, ts);
                    self.events.push(Event::SecurityNotice { conv_id: gid.to_string(), code: "device_added".into(), detail: user.clone() });
                }
            }
            for (device, user) in &db {
                if !da.contains_key(device) && ua.contains(user) && *user != me {
                    self.add_system(gid, "device_removed", user, user, ts);
                }
            }
        }
        // When one of this account's devices leaves a conversation, the
        // person has left it: this device follows.
        if kind != ConvKind::Own && leavers.iter().any(|c| c.user_id == me) && !self.todo.contains(&Todo::Leave(gid.to_string())) {
            self.todo.push(Todo::Leave(gid.to_string()));
        }
        if let Some(c) = self.convs.get_mut(gid) {
            c.members = ua.into_iter().collect();
        }
        self.save_conv(gid);
        if da.values().any(|u| *u == me) && da.len() != db.len() {
            self.events.push(Event::DevicesChanged { user_id: me });
        }
        self.events.push(Event::ConvUpdated { conv_id: gid.to_string() });
    }

    fn handle_content(&mut self, gid: &str, sender: &DeviceCert, env_ts: u64, content: Content) -> Result<()> {
        let me = self.me()?.clone();
        let mine = sender.user_id == me.user_id;
        let now = self.now();
        let conv_kind = self.convs.get(gid).map(|c| c.kind).unwrap_or(ConvKind::Group);
        // A blocked person's direct messages, calls and requests are dropped
        // on arrival. Nothing tells them. In a group they stay visible,
        // because everyone else in the group can see them too.
        if !mine && conv_kind == ConvKind::Direct && self.is_blocked(&sender.user_id) {
            return Ok(());
        }
        // In a group, a blocked person still cannot ring this device.
        if !mine && self.is_blocked(&sender.user_id) && matches!(content.body, Body::Call { .. }) {
            return Ok(());
        }
        match content.body {
            Body::Meta { kind, title, disappear_secs } => {
                if let Some(c) = self.convs.get_mut(gid) {
                    let users = c.members.len();
                    // A two-person conversation cannot be relabelled as the
                    // account's own-devices conversation, and vice versa.
                    let allowed = match kind {
                        ConvKind::Own => users == 1 && mine,
                        ConvKind::Direct => users == 2,
                        ConvKind::Group => c.kind != ConvKind::Own,
                    };
                    if allowed {
                        c.kind = kind;
                    }
                    let old_timer = c.disappear_secs;
                    if c.kind == ConvKind::Group {
                        c.title = title.map(|t| t.chars().take(120).collect());
                    }
                    c.disappear_secs = disappear_secs;
                    if old_timer != disappear_secs {
                        self.add_system(gid, "timer_changed", &sender.user_id, &disappear_secs.to_string(), env_ts);
                    }
                }
                self.save_conv(gid);
                self.events.push(Event::ConvUpdated { conv_id: gid.to_string() });
            }
            Body::Text { text, reply_to, attachments, expire_secs } => {
                if conv_kind == ConvKind::Own || text.len() > MAX_TEXT || attachments.len() > MAX_ATTACHMENTS {
                    return Ok(());
                }
                if self.find_msg(gid, &content.id).is_some() {
                    return Ok(());
                }
                let id = content.id.clone();
                self.insert_msg(Message {
                    id: id.clone(),
                    conv_id: gid.to_string(),
                    sender: sender.user_id.clone(),
                    sender_device: sender.device_id.clone(),
                    ts: env_ts,
                    kind: MsgKind::Text,
                    text,
                    reply_to,
                    attachments,
                    reactions: BTreeMap::new(),
                    edited: false,
                    deleted: false,
                    state: if mine { MsgState::Sent } else { MsgState::Received },
                    delivered_to: Vec::new(),
                    read_by: Vec::new(),
                    expire_secs,
                    expires_at: if mine && expire_secs > 0 { Some(now + expire_secs as u64 * 1000) } else { None },
                    system: None,
                    read: mine,
                    n: 0,
                });
                if let Some(c) = self.convs.get_mut(gid) {
                    c.last_ts = c.last_ts.max(env_ts);
                    if !mine && env_ts > c.read_up_to_ts {
                        c.unread += 1;
                    }
                }
                if !mine {
                    self.receipts.entry(gid.to_string()).or_default().push(id.clone());
                }
                self.save_conv(gid);
                self.events.push(Event::MsgAdded { conv_id: gid.to_string(), id });
                self.events.push(Event::ConvUpdated { conv_id: gid.to_string() });
            }
            Body::Edit { target, text } => {
                if text.len() > MAX_TEXT {
                    return Ok(());
                }
                if let Some(m) = self.find_msg_mut(gid, &target) {
                    if m.sender == sender.user_id && !m.deleted && m.kind == MsgKind::Text {
                        m.text = text;
                        m.edited = true;
                        self.save_msg(gid, &target);
                        self.events.push(Event::MsgUpdated { conv_id: gid.to_string(), id: target });
                    }
                }
            }
            Body::Delete { target } => {
                if let Some(m) = self.find_msg_mut(gid, &target) {
                    if m.sender == sender.user_id && m.kind == MsgKind::Text {
                        m.text.clear();
                        m.attachments.clear();
                        m.reactions.clear();
                        m.deleted = true;
                        self.save_msg(gid, &target);
                        self.events.push(Event::MsgUpdated { conv_id: gid.to_string(), id: target });
                    }
                }
            }
            Body::Reaction { target, emoji, remove } => {
                if emoji.is_empty() || emoji.len() > 32 {
                    return Ok(());
                }
                if let Some(m) = self.find_msg_mut(gid, &target) {
                    let list = m.reactions.entry(sender.user_id.clone()).or_default();
                    list.retain(|e| e != &emoji);
                    if !remove {
                        list.push(emoji);
                    }
                    if list.is_empty() {
                        m.reactions.remove(&sender.user_id);
                    }
                    self.save_msg(gid, &target);
                    self.events.push(Event::MsgUpdated { conv_id: gid.to_string(), id: target });
                }
            }
            Body::Receipt { delivered, read } => {
                if mine {
                    return Ok(());
                }
                for (ids, is_read) in [(delivered, false), (read, true)] {
                    for id in ids {
                        let mut changed = false;
                        if let Some(m) = self.find_msg_mut(gid, &id) {
                            if m.sender == me.user_id {
                                if !m.delivered_to.contains(&sender.user_id) {
                                    m.delivered_to.push(sender.user_id.clone());
                                    changed = true;
                                }
                                if is_read && !m.read_by.contains(&sender.user_id) {
                                    m.read_by.push(sender.user_id.clone());
                                    changed = true;
                                }
                            }
                        }
                        if changed {
                            self.save_msg(gid, &id);
                            self.events.push(Event::MsgUpdated { conv_id: gid.to_string(), id });
                        }
                    }
                }
            }
            Body::Typing { on } => {
                if !mine {
                    self.events.push(Event::Typing { conv_id: gid.to_string(), user_id: sender.user_id.clone(), on });
                }
            }
            Body::Call { call_id, action, video, key, key_index } => {
                self.handle_call(gid, sender, env_ts, &call_id, action, video, key, key_index, mine, &me);
            }
            Body::Profile { username, display_name } => {
                if !mine {
                    self.note_user(&sender.user_id, &sender.aik_pub);
                    if let Some(c) = self.contacts.get_mut(&sender.user_id) {
                        if c.username.is_empty() {
                            c.username = username.chars().take(24).collect();
                        }
                        c.display_name = display_name.chars().take(80).collect();
                    }
                    self.save_contact(&sender.user_id);
                    self.events.push(Event::ContactUpdated { user_id: sender.user_id.clone() });
                }
            }
            Body::JoinRequest { token } => {
                // Honoured only from the other person in a two-person
                // conversation, for an invitation this account made that is
                // still valid, to a group this device is still in.
                if mine || conv_kind != ConvKind::Direct {
                    return Ok(());
                }
                let Some(mut invite) = self.group_invites.get(&token).cloned() else { return Ok(()) };
                let usable = self.convs.get(&invite.conv_id).map(|c| c.kind == ConvKind::Group && !c.left && c.blocked.is_none()).unwrap_or(false);
                if invite.expires_at <= now || invite.uses_left == 0 || !usable {
                    return Ok(());
                }
                let already = self.convs.get(&invite.conv_id).map(|c| c.members.contains(&sender.user_id)).unwrap_or(false);
                if !already {
                    invite.uses_left -= 1;
                    let todo = Todo::AddToGroup(invite.conv_id.clone(), sender.user_id.clone());
                    self.save_group_invite(invite);
                    if !self.todo.contains(&todo) {
                        self.todo.push(todo);
                    }
                }
            }
            Body::Sync(sync) => {
                // Account sync is only honoured from this account's own
                // devices, inside the own-devices conversation.
                if !mine || conv_kind != ConvKind::Own {
                    return Ok(());
                }
                self.handle_sync(sync);
            }
        }
        Ok(())
    }

    #[allow(clippy::too_many_arguments)]
    fn handle_call(&mut self, gid: &str, sender: &DeviceCert, env_ts: u64, call_id: &str, action: CallAction, video: bool, key: Option<Vec<u8>>, key_index: u32, mine: bool, me: &Account) {
        let now = self.now();
        let direct = self.convs.get(gid).map(|c| c.kind == ConvKind::Direct).unwrap_or(false);
        match action {
            CallAction::Ring => {
                let Some(key) = key.filter(|k| k.len() == 32) else { return };
                if self.calls.contains_key(call_id) {
                    return;
                }
                if mine {
                    // Another of my devices is calling. Remember the key so
                    // this device could join, but do not ring.
                    return;
                }
                if now.saturating_sub(env_ts) > RING_FRESH_MS {
                    self.add_system(gid, if video { "call_missed_video" } else { "call_missed" }, &sender.user_id, "", env_ts);
                    return;
                }
                let call = CallState {
                    call_id: call_id.to_string(),
                    conv_id: gid.to_string(),
                    video,
                    key,
                    key_index,
                    from_user: sender.user_id.clone(),
                    started_ts: env_ts,
                    phase: CallPhase::Ringing,
                    ended: None,
                    joined: false,
                };
                self.calls.insert(call_id.to_string(), call.clone());
                self.events.push(Event::CallIncoming { call });
            }
            CallAction::Accept => {
                let Some(call) = self.calls.get_mut(call_id) else { return };
                if mine && sender.device_id != me.device_id && call.phase == CallPhase::Ringing {
                    call.phase = CallPhase::Ended;
                    call.ended = Some("elsewhere".into());
                } else if !mine && call.phase == CallPhase::Outgoing {
                    call.phase = CallPhase::Active;
                } else {
                    return;
                }
                let call = call.clone();
                self.events.push(Event::CallUpdated { call });
            }
            CallAction::Decline | CallAction::Hangup => {
                let Some(call) = self.calls.get_mut(call_id) else { return };
                if call.phase == CallPhase::Ended {
                    return;
                }
                let was = call.phase;
                let from_caller = sender.user_id == call.from_user;
                // In a group call one person leaving does not end the call
                // for the others, unless the caller cancels before anyone
                // picked up.
                let ends = direct || mine || (from_caller && was == CallPhase::Ringing);
                if !ends {
                    return;
                }
                call.phase = CallPhase::Ended;
                call.ended = Some(
                    match (action, was, mine) {
                        (_, CallPhase::Ringing, true) => "elsewhere",
                        (_, CallPhase::Ringing, false) => "missed",
                        (CallAction::Decline, _, _) => "declined",
                        _ => "hangup",
                    }
                    .to_string(),
                );
                let call = call.clone();
                if call.ended.as_deref() == Some("missed") {
                    self.add_system(gid, if call.video { "call_missed_video" } else { "call_missed" }, &call.from_user, "", env_ts);
                }
                // The other side pressed End on a call this device was in:
                // log it here too, as `call_end` does on the side that
                // pressed it. The phase is now Ended, so a replayed Hangup
                // returns above and cannot add a second record. A device
                // that never joined (it rang, or another of the person's
                // devices answered) logs nothing, as before.
                if action == CallAction::Hangup && was == CallPhase::Active && call.joined {
                    let tag = if call.video { "call_ended_video" } else { "call_ended" };
                    self.add_system(gid, tag, &call.from_user, &env_ts.saturating_sub(call.started_ts).to_string(), env_ts);
                }
                self.events.push(Event::CallUpdated { call });
            }
            CallAction::Key => {
                let Some(key) = key.filter(|k| k.len() == 32) else { return };
                let Some(call) = self.calls.get_mut(call_id) else { return };
                if key_index > call.key_index {
                    call.key = key;
                    call.key_index = key_index;
                    let call = call.clone();
                    self.events.push(Event::CallUpdated { call });
                }
            }
        }
    }

    fn handle_sync(&mut self, sync: SyncMsg) {
        match sync {
            SyncMsg::Read { conv_id, up_to_ts } => self.apply_read(&conv_id, up_to_ts),
            SyncMsg::Verified { user_id, verified } => {
                if let Some(c) = self.contacts.get_mut(&user_id) {
                    c.verified = verified;
                    self.save_contact(&user_id);
                    self.events.push(Event::ContactUpdated { user_id });
                }
            }
            SyncMsg::Blocked { user_id, blocked } => self.apply_block(&user_id, blocked),
            SyncMsg::Muted { conv_id, muted } => {
                if let Some(c) = self.convs.get_mut(&conv_id) {
                    c.muted = muted;
                    self.save_conv(&conv_id);
                    self.events.push(Event::ConvUpdated { conv_id });
                }
            }
            SyncMsg::DeviceName { device_id, name } => {
                if let Some(a) = self.account.as_mut() {
                    a.device_names.insert(device_id, name.chars().take(60).collect());
                    let me = a.user_id.clone();
                    self.save_account();
                    self.events.push(Event::DevicesChanged { user_id: me });
                }
            }
            SyncMsg::Contact { user_id, username, display_name } => {
                let c = self.contacts.entry(user_id.clone()).or_insert_with(|| Contact {
                    user_id: user_id.clone(),
                    username: String::new(),
                    display_name: String::new(),
                    aik_pub: Vec::new(),
                    verified: false,
                    first_seen: 0,
                    blocked: false,
                });
                c.username = username.clone();
                c.display_name = display_name;
                self.save_contact(&user_id);
                if !username.is_empty() && !self.pins.contains_key(&username) {
                    self.set_pin(&username, &user_id);
                }
                self.events.push(Event::ContactUpdated { user_id });
            }
            SyncMsg::GroupInvite { token, conv_id, expires_at, uses_left } => {
                if !self.group_invites.contains_key(&token) {
                    self.save_group_invite(GroupInvite { token, conv_id, expires_at, uses_left });
                }
            }
            SyncMsg::Snapshot { json } => self.apply_snapshot(&json),
            SyncMsg::Archive { on, at } => self.apply_archive_switch(on, at),
            SyncMsg::History { blob } => {
                if !self.todo.contains(&Todo::ImportHistory(blob.clone())) {
                    self.todo.push(Todo::ImportHistory(blob));
                }
            }
        }
    }

    pub fn apply_block(&mut self, user_id: &str, blocked: bool) {
        let now = self.now();
        let c = self.contacts.entry(user_id.to_string()).or_insert_with(|| Contact {
            user_id: user_id.to_string(),
            username: String::new(),
            display_name: String::new(),
            aik_pub: Vec::new(),
            verified: false,
            first_seen: now,
            blocked: false,
        });
        c.blocked = blocked;
        self.save_contact(user_id);
        self.events.push(Event::ContactUpdated { user_id: user_id.to_string() });
        // Any call from them that is ringing stops.
        if blocked {
            let ringing: Vec<String> = self.calls.values().filter(|c| c.from_user == user_id && c.phase == CallPhase::Ringing).map(|c| c.call_id.clone()).collect();
            for id in ringing {
                if let Some(call) = self.calls.get_mut(&id) {
                    call.phase = CallPhase::Ended;
                    call.ended = Some("declined".into());
                    let call = call.clone();
                    self.events.push(Event::CallUpdated { call });
                }
            }
        }
        let convs: Vec<String> = self.convs.values().filter(|c| c.kind == ConvKind::Direct && c.members.iter().any(|m| m == user_id)).map(|c| c.id.clone()).collect();
        for conv_id in convs {
            self.events.push(Event::ConvUpdated { conv_id });
        }
    }

    /// Marks everything up to `up_to_ts` as read on this device.
    pub fn apply_read(&mut self, conv_id: &str, up_to_ts: u64) {
        let now = self.now();
        let me = self.account.as_ref().map(|a| a.user_id.clone()).unwrap_or_default();
        let mut touched = Vec::new();
        if let Some(list) = self.msgs.get_mut(conv_id) {
            for m in list.iter_mut().filter(|m| !m.read && m.ts <= up_to_ts) {
                m.read = true;
                if m.sender != me && m.expire_secs > 0 && m.expires_at.is_none() {
                    m.expires_at = Some(now + m.expire_secs as u64 * 1000);
                }
                touched.push(m.id.clone());
            }
        }
        for id in touched {
            self.save_msg(conv_id, &id);
        }
        let unread = self
            .msgs
            .get(conv_id)
            .map(|l| l.iter().filter(|m| !m.read && m.kind == MsgKind::Text && m.sender != me).count() as u32)
            .unwrap_or(0);
        if let Some(c) = self.convs.get_mut(conv_id) {
            c.read_up_to_ts = c.read_up_to_ts.max(up_to_ts);
            c.unread = unread;
        }
        self.save_conv(conv_id);
        self.events.push(Event::ConvUpdated { conv_id: conv_id.to_string() });
    }

    pub fn snapshot_json(&self) -> String {
        let convs: Vec<_> = self.convs.values().filter(|c| !c.left).collect();
        let contacts: Vec<_> = self.contacts.values().collect();
        let names = self.account.as_ref().map(|a| a.device_names.clone()).unwrap_or_default();
        let archive = serde_json::json!({ "on": self.archive.enabled, "at": self.archive.changed_at });
        serde_json::json!({ "convs": convs, "contacts": contacts, "pins": self.pins, "device_names": names, "archive": archive }).to_string()
    }

    fn apply_snapshot(&mut self, json: &str) {
        #[derive(serde::Deserialize)]
        struct Snap {
            #[serde(default)]
            convs: Vec<Conversation>,
            #[serde(default)]
            contacts: Vec<Contact>,
            #[serde(default)]
            pins: HashMap<String, String>,
            #[serde(default)]
            device_names: BTreeMap<String, String>,
            #[serde(default)]
            archive: Option<SnapArchive>,
        }
        #[derive(serde::Deserialize)]
        struct SnapArchive {
            on: bool,
            at: u64,
        }
        let Ok(snap) = serde_json::from_str::<Snap>(json) else { return };
        if let Some(a) = &snap.archive {
            self.apply_archive_switch(a.on, a.at);
        }
        for sc in snap.convs {
            // Only decorate conversations this device has really joined.
            if let Some(c) = self.convs.get_mut(&sc.id) {
                if sc.kind != ConvKind::Own && c.kind != ConvKind::Own {
                    c.kind = sc.kind;
                }
                c.title = sc.title;
                c.muted = sc.muted;
                c.disappear_secs = sc.disappear_secs;
                c.read_up_to_ts = c.read_up_to_ts.max(sc.read_up_to_ts);
                self.save_conv(&sc.id);
                self.events.push(Event::ConvUpdated { conv_id: sc.id });
            }
        }
        for sc in snap.contacts {
            let id = sc.user_id.clone();
            let entry = self.contacts.entry(id.clone()).or_insert_with(|| sc.clone());
            entry.username = sc.username;
            entry.display_name = sc.display_name;
            entry.verified = sc.verified;
            entry.blocked = sc.blocked;
            if entry.aik_pub.is_empty() {
                entry.aik_pub = sc.aik_pub;
            }
            self.save_contact(&id);
        }
        for (username, user_id) in snap.pins {
            if !self.pins.contains_key(&username) {
                self.set_pin(&username, &user_id);
            }
        }
        if let Some(a) = self.account.as_mut() {
            for (k, v) in snap.device_names {
                a.device_names.entry(k).or_insert(v);
            }
        }
        self.save_account();
    }

    /// Imports history sent by another of this account's devices. Only
    /// conversations this device belongs to are filled in.
    pub fn import_history(&mut self, messages: Vec<Message>) {
        let mut convs = BTreeSet::new();
        for m in messages {
            if !self.convs.contains_key(&m.conv_id) || self.find_msg(&m.conv_id, &m.id).is_some() {
                continue;
            }
            convs.insert(m.conv_id.clone());
            let mut m = m;
            m.read = true;
            if m.state == MsgState::Sending {
                m.state = MsgState::Sent;
            }
            self.insert_msg(m);
        }
        for conv in convs {
            let last = self.msgs.get(&conv).and_then(|l| l.last()).map(|m| m.ts).unwrap_or(0);
            if let Some(c) = self.convs.get_mut(&conv) {
                c.last_ts = c.last_ts.max(last);
            }
            self.save_conv(&conv);
            self.events.push(Event::ConvUpdated { conv_id: conv });
        }
    }

    /// Deletes messages whose disappearing timer has run out.
    pub fn expire_messages(&mut self) {
        let now = self.now();
        let mut gone = Vec::new();
        for (conv, list) in &self.msgs {
            for m in list {
                if m.expires_at.map(|t| t <= now).unwrap_or(false) {
                    gone.push((conv.clone(), m.id.clone()));
                }
            }
        }
        for (conv, id) in gone {
            self.remove_msg(&conv, &id);
            self.events.push(Event::ConvUpdated { conv_id: conv });
        }
        // Calls that rang and were never answered.
        let stale: Vec<String> = self
            .calls
            .values()
            .filter(|c| c.phase == CallPhase::Ringing && now.saturating_sub(c.started_ts) > RING_FRESH_MS)
            .map(|c| c.call_id.clone())
            .collect();
        for id in stale {
            if let Some(call) = self.calls.get_mut(&id) {
                call.phase = CallPhase::Ended;
                call.ended = Some("missed".into());
                let call = call.clone();
                self.add_system(&call.conv_id, if call.video { "call_missed_video" } else { "call_missed" }, &call.from_user, "", call.started_ts);
                self.events.push(Event::CallUpdated { call });
            }
        }
    }
}

// ---- message archive -----------------------------------------------------

/// What `archive.restore` did.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct ArchiveImport {
    pub conversations: u64,
    pub messages: u64,
    pub already_present: u64,
}

impl Inner {
    /// Turns the archive switch on or off on this device at `at` and tells
    /// the account's other devices. Turning it off queues the removal of the
    /// server copy, which `run_todo` carries out.
    pub fn set_archive_switch(&mut self, on: bool, at: u64) -> Result<()> {
        let at = at.max(self.archive.changed_at + 1);
        self.archive.enabled = on;
        self.archive.changed_at = at;
        if on {
            self.archive.last_error = None;
            self.todo.retain(|t| *t != Todo::ArchiveDelete(None));
        } else if !self.todo.contains(&Todo::ArchiveDelete(None)) {
            self.todo.push(Todo::ArchiveDelete(None));
        }
        self.save_archive();
        let own = self.me()?.own_group.clone();
        if self.convs.contains_key(&own) {
            let content = self.content(Body::Sync(SyncMsg::Archive { on, at }))?;
            self.enqueue(&own, content, Notify::None, None)?;
        }
        Ok(())
    }

    /// Another device changed the switch. The later change wins. When it
    /// was turned off there, an upload this device made is taken back too,
    /// in case it landed after that device removed the copy.
    fn apply_archive_switch(&mut self, on: bool, at: u64) {
        if at <= self.archive.changed_at {
            return;
        }
        self.archive.enabled = on;
        self.archive.changed_at = at;
        if on {
            self.archive.last_error = None;
            self.todo.retain(|t| *t != Todo::ArchiveDelete(None));
        } else if let Some(v) = self.archive.version.clone() {
            let t = Todo::ArchiveDelete(Some(v));
            if !self.todo.contains(&t) {
                self.todo.push(t);
            }
        }
        self.save_archive();
    }

    /// Everything that goes into an archive, copied out so that
    /// serialising, compressing and encrypting happen without the lock.
    pub fn archive_doc(&self) -> Result<crate::archive::ArchiveDoc> {
        use crate::archive::{keep, ArchiveContact, ArchiveConv, ArchiveDoc, FORMAT_MAJOR};
        let me = self.me()?;
        let convs: Vec<ArchiveConv> = self
            .convs
            .values()
            .filter(|c| c.kind != ConvKind::Own && c.id != me.own_group)
            .map(|c| ArchiveConv { id: c.id.clone(), kind: c.kind, title: c.title.clone(), members: c.members.clone(), created_at: c.created_at, last_ts: c.last_ts, left: c.left && !c.restored })
            .collect();
        let mut messages: Vec<Message> = Vec::new();
        for c in &convs {
            if let Some(list) = self.msgs.get(&c.id) {
                messages.extend(list.iter().filter(|m| keep(m)).cloned());
            }
        }
        let mut contacts: Vec<ArchiveContact> = self
            .contacts
            .values()
            .map(|c| ArchiveContact { user_id: c.user_id.clone(), username: c.username.clone(), display_name: c.display_name.clone() })
            .collect();
        contacts.sort_by(|a, b| a.user_id.cmp(&b.user_id));
        Ok(ArchiveDoc { v: FORMAT_MAJOR, user_id: me.user_id.clone(), convs, contacts, messages })
    }

    /// Merges an opened archive into this device. Messages are matched by
    /// id, so nothing is duplicated; each one goes where its time puts it,
    /// so what is already here keeps its order. A conversation this device
    /// is not in yet comes back read-only (`left` and `restored`) until the
    /// people in it let this device back in.
    pub fn import_archive(&mut self, doc: crate::archive::ArchiveDoc) -> Result<ArchiveImport> {
        let me = self.me()?.user_id.clone();
        let own = self.me()?.own_group.clone();
        let now = self.now();
        let mut out = ArchiveImport::default();
        let mut known: BTreeSet<String> = BTreeSet::new();
        for c in doc.convs {
            if c.kind == ConvKind::Own || c.id == own || c.id.is_empty() {
                continue;
            }
            known.insert(c.id.clone());
            match self.convs.get_mut(&c.id) {
                Some(existing) => {
                    if existing.kind == ConvKind::Own {
                        known.remove(&c.id);
                        continue;
                    }
                    if existing.title.is_none() && c.title.is_some() {
                        existing.title = c.title;
                        self.save_conv(&c.id);
                    }
                }
                None => {
                    self.convs.insert(
                        c.id.clone(),
                        Conversation {
                            id: c.id.clone(),
                            kind: c.kind,
                            title: c.title,
                            created_at: c.created_at,
                            last_ts: c.last_ts,
                            unread: 0,
                            muted: false,
                            disappear_secs: 0,
                            left: true,
                            read_up_to_ts: c.last_ts,
                            blocked: None,
                            members: c.members,
                            rekeyed_at: now,
                            leave_req: None,
                            restored: !c.left,
                        },
                    );
                    self.save_conv(&c.id);
                    out.conversations += 1;
                }
            }
        }
        for c in doc.contacts {
            if c.user_id == me || c.user_id.is_empty() {
                continue;
            }
            let new = !self.contacts.contains_key(&c.user_id);
            let entry = self.contacts.entry(c.user_id.clone()).or_insert_with(|| Contact {
                user_id: c.user_id.clone(),
                username: String::new(),
                display_name: String::new(),
                aik_pub: Vec::new(),
                verified: false,
                first_seen: now,
                blocked: false,
            });
            if entry.username.is_empty() {
                entry.username = c.username;
            }
            if entry.display_name.is_empty() {
                entry.display_name = c.display_name;
            }
            self.save_contact(&c.user_id);
            // The identity key comes from the server, checked as usual.
            if new && !self.todo.contains(&Todo::FetchUser(c.user_id.clone())) {
                self.todo.push(Todo::FetchUser(c.user_id.clone()));
            }
        }
        let mut touched: BTreeSet<String> = BTreeSet::new();
        for mut m in doc.messages {
            if !crate::archive::keep(&m) || !known.contains(&m.conv_id) {
                continue;
            }
            if self.find_msg(&m.conv_id, &m.id).is_some() {
                out.already_present += 1;
                continue;
            }
            m.read = true;
            touched.insert(m.conv_id.clone());
            self.insert_msg(m);
            out.messages += 1;
        }
        for conv in known {
            if touched.contains(&conv) {
                let last = self.msgs.get(&conv).and_then(|l| l.last()).map(|m| m.ts).unwrap_or(0);
                if let Some(c) = self.convs.get_mut(&conv) {
                    c.last_ts = c.last_ts.max(last);
                }
                self.save_conv(&conv);
            }
            self.events.push(Event::ConvUpdated { conv_id: conv });
        }
        Ok(out)
    }
}
