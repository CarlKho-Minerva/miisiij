//! The one door hosts use: `call(method, args_json) -> json`.
//!
//! Swift, Kotlin and JavaScript all bind this single function, so the three
//! platforms cannot drift apart. Every answer is
//! `{"ok": <result>, "events": [...]}` or
//! `{"err": {"code": "...", "message": "..."}, "events": [...]}`.
//! The list of methods is in docs/ENGINE_API.md.

use crate::content::{Attachment, ConvKind};
use crate::engine::Engine;
use crate::error::{Error, Result};
use crate::model::*;
use crate::state::Inner;
use miisiij_proto::{b64, CallJoinResp, PushRegisterReq};
use serde::Deserialize;
use serde_json::{json, Value};

fn arg<T: for<'de> Deserialize<'de>>(args: &Value, name: &str) -> Result<T> {
    serde_json::from_value(args.get(name).cloned().unwrap_or(Value::Null)).map_err(|_| Error::Input(format!("missing or invalid argument `{name}`")))
}

fn opt<T: for<'de> Deserialize<'de>>(args: &Value, name: &str) -> Option<T> {
    args.get(name).cloned().and_then(|v| serde_json::from_value(v).ok())
}

fn name_of(i: &Inner, user_id: &str) -> String {
    if let Some(a) = &i.account {
        if a.user_id == user_id {
            return a.display_name.clone();
        }
    }
    match i.contacts.get(user_id) {
        Some(c) if !c.display_name.is_empty() => c.display_name.clone(),
        Some(c) if !c.username.is_empty() => c.username.clone(),
        _ => String::new(),
    }
}

fn msg_view(i: &Inner, m: &Message) -> Value {
    let me = i.account.as_ref().map(|a| a.user_id.as_str()).unwrap_or("");
    let mut v = serde_json::to_value(m).unwrap_or(Value::Null);
    if let Some(o) = v.as_object_mut() {
        o.insert("mine".into(), json!(m.sender == me && m.kind == MsgKind::Text));
        o.insert("sender_name".into(), json!(name_of(i, &m.sender)));
        if m.kind == MsgKind::System {
            o.insert("subject_name".into(), json!(name_of(i, &m.text)));
        }
    }
    v
}

fn conv_view(i: &Inner, c: &Conversation) -> Value {
    let me = i.account.as_ref().map(|a| a.user_id.as_str()).unwrap_or("");
    let peer = if c.kind == ConvKind::Direct { c.members.iter().find(|m| m.as_str() != me).cloned() } else { None };
    let title = match c.kind {
        ConvKind::Direct => peer.as_deref().map(|p| name_of(i, p)).unwrap_or_default(),
        _ => c.title.clone().unwrap_or_default(),
    };
    let last = i.msgs.get(&c.id).and_then(|l| l.last()).map(|m| msg_view(i, m));
    let verified = peer.as_deref().and_then(|p| i.contacts.get(p)).map(|p| p.verified).unwrap_or(false);
    let blocked = peer.as_deref().map(|p| i.is_blocked(p)).unwrap_or(false);
    json!({
        "id": c.id, "kind": c.kind, "title": title, "peer": peer, "peer_verified": verified, "peer_blocked": blocked,
        "members": c.members.iter().map(|u| json!({"user_id": u, "name": name_of(i, u), "me": u == me})).collect::<Vec<_>>(),
        "last": last, "last_ts": c.last_ts, "unread": c.unread, "muted": c.muted,
        "disappear_secs": c.disappear_secs, "left": c.left, "blocked": c.blocked, "restored": c.restored,
    })
}

fn archive_due(i: &Inner) -> bool {
    i.archive.enabled && i.archive.last_success.map(|t| i.now().saturating_sub(t) > crate::archive::DUE_AFTER_MS).unwrap_or(true)
}

fn archive_view(i: &Inner) -> Value {
    let a = &i.archive;
    json!({
        "enabled": a.enabled, "last_success": a.last_success, "size": a.size,
        "last_error": a.last_error, "due": archive_due(i), "notice": crate::archive::NOTICE,
    })
}

fn contact_view(c: &Contact) -> Value {
    json!({"user_id": c.user_id, "username": c.username, "display_name": c.display_name, "verified": c.verified, "blocked": c.blocked, "first_seen": c.first_seen})
}

fn call_view(call: &CallState, join: Option<&CallJoinResp>) -> Value {
    let mut v = serde_json::to_value(call).unwrap_or(Value::Null);
    if let (Some(o), Some(j)) = (v.as_object_mut(), join) {
        o.insert("url".into(), json!(j.url));
        o.insert("token".into(), json!(j.token));
        o.insert("room".into(), json!(j.room));
        o.insert("identity".into(), json!(j.identity));
    }
    v
}

impl Engine {
    /// See the module documentation.
    pub fn call(&self, method: &str, args_json: &str) -> String {
        let args: Value = serde_json::from_str(if args_json.trim().is_empty() { "{}" } else { args_json }).unwrap_or(Value::Null);
        let result = self.dispatch(method, &args);
        let events = self.drain_events();
        // `pending` tells the host there is work waiting on the network.
        let pending = self.has_network_work();
        match result {
            Ok(v) => json!({"ok": v, "events": events, "pending": pending}),
            Err(e) => json!({"err": {"code": e.code(), "message": e.host_message()}, "events": events, "pending": pending}),
        }
        .to_string()
    }

    fn dispatch(&self, method: &str, a: &Value) -> Result<Value> {
        Ok(match method {
            // ---- account
            "account.get" => self.read(|i| {
                Ok(match &i.account {
                    None => Value::Null,
                    Some(acc) => json!({
                        "user_id": acc.user_id, "username": acc.username, "display_name": acc.display_name,
                        "device_id": acc.device_id, "device_name": acc.device_name, "server": acc.server,
                        "read_receipts": acc.read_receipts,
                    }),
                })
            })?,
            "account.register" => {
                // `invite` may be empty or left out: that asks the server to
                // let this person start without an invitation.
                self.register(&arg::<String>(a, "server")?, &opt::<String>(a, "invite").unwrap_or_default(), &arg::<String>(a, "username")?, &arg::<String>(a, "display_name")?, &arg::<String>(a, "device_name")?)?;
                Value::Null
            }
            "account.set_profile" => {
                self.set_profile(&arg::<String>(a, "display_name")?)?;
                Value::Null
            }
            "account.set_read_receipts" => {
                self.set_read_receipts(arg(a, "on")?)?;
                Value::Null
            }
            "account.delete" => {
                self.delete_account()?;
                Value::Null
            }
            "account.sign_out" => {
                self.wipe()?;
                Value::Null
            }
            "server.info" => serde_json::to_value(self.server_info(&arg::<String>(a, "server")?)?).unwrap_or(Value::Null),
            "invite.info" => serde_json::to_value(self.invite_info(&arg::<String>(a, "server")?, &arg::<String>(a, "code")?)?).unwrap_or(Value::Null),
            "invite.create" => {
                let (code, url) = self.create_invite(opt(a, "max_uses"), opt(a, "days"), opt::<String>(a, "conv_id").as_deref())?;
                json!({"code": code, "url": url})
            }
            "invite.join" => json!({"conv_id": self.join_by_invite(&arg::<String>(a, "inviter")?, opt::<String>(a, "token").as_deref())?}),
            // ---- devices
            "link.start" => json!({"payload": self.link_start(&arg::<String>(a, "server")?, &arg::<String>(a, "device_name")?)?}),
            "link.poll" => json!({"done": self.link_poll()?}),
            "link.cancel" => {
                self.link_cancel()?;
                Value::Null
            }
            "link.approve" => json!({"device_id": self.link_approve(&arg::<String>(a, "payload")?)?}),
            "devices.list" => {
                let live = self.devices()?;
                self.read(|i| {
                    let acc = i.me()?;
                    Ok(Value::Array(
                        live.iter()
                            .map(|c| json!({"device_id": c.device_id, "name": acc.device_names.get(&c.device_id).cloned().unwrap_or_default(), "created_at": c.created_at, "current": c.device_id == acc.device_id}))
                            .collect(),
                    ))
                })?
            }
            "devices.revoke" => {
                self.revoke_device(&arg::<String>(a, "device_id")?)?;
                Value::Null
            }
            "devices.rename" => {
                self.rename_device(&arg::<String>(a, "name")?)?;
                Value::Null
            }
            "recovery.create" => json!({"kit": self.recovery_create()?}),
            "recovery.restore" => {
                self.recovery_restore(&arg::<String>(a, "server")?, &arg::<String>(a, "kit")?, &arg::<String>(a, "device_name")?, opt(a, "revoke_others").unwrap_or(false))?;
                Value::Null
            }
            // ---- message archive
            "archive.status" => self.read(|i| Ok(archive_view(i)))?,
            "archive.due" => self.read(|i| Ok(json!({"due": archive_due(i)})))?,
            "archive.set_enabled" => {
                self.archive_set_enabled(arg(a, "on")?)?;
                self.read(|i| Ok(archive_view(i)))?
            }
            "archive.backup_now" => {
                let o = self.archive_backup_now()?;
                json!({"uploaded": o.uploaded, "message": o.message, "size": o.size, "conversations": o.conversations, "messages": o.messages})
            }
            "archive.restore" => match self.archive_restore()? {
                None => json!({"found": false, "conversations": 0, "messages": 0, "already_present": 0}),
                Some(o) => json!({"found": true, "conversations": o.conversations, "messages": o.messages, "already_present": o.already_present}),
            },
            // ---- people
            "users.lookup" => {
                let (info, changed) = self.lookup(&arg::<String>(a, "username")?)?;
                let verified = self.read(|i| Ok(i.contacts.get(&info.user_id).map(|c| c.verified).unwrap_or(false)))?;
                json!({"user_id": info.user_id, "username": info.username, "display_name": info.display_name, "identity_changed": changed, "verified": verified, "devices": info.devices.len()})
            }
            "contacts.list" => self.read(|i| {
                let mut list: Vec<&Contact> = i.contacts.values().collect();
                list.sort_by(|x, y| x.display_name.to_lowercase().cmp(&y.display_name.to_lowercase()));
                Ok(Value::Array(list.into_iter().map(contact_view).collect()))
            })?,
            "contacts.get" => {
                let id: String = arg(a, "user_id")?;
                self.read(|i| Ok(i.contacts.get(&id).map(contact_view).unwrap_or(Value::Null)))?
            }
            "security.safety_number" => json!({"digits": self.safety_number(&arg::<String>(a, "user_id")?)?}),
            "security.set_verified" => {
                self.set_verified(&arg::<String>(a, "user_id")?, arg(a, "verified")?)?;
                Value::Null
            }
            "contacts.block" => {
                self.set_blocked(&arg::<String>(a, "user_id")?, arg(a, "blocked")?)?;
                Value::Null
            }
            "security.accept_identity_change" => {
                self.accept_identity_change(&arg::<String>(a, "username")?, &arg::<String>(a, "user_id")?)?;
                Value::Null
            }
            // ---- conversations
            "conv.list" => self.read(|i| {
                let me = i.account.as_ref().map(|a| a.user_id.clone()).unwrap_or_default();
                let show_blocked = opt::<bool>(a, "include_blocked").unwrap_or(false);
                let hidden = |c: &Conversation| c.kind == ConvKind::Direct && c.members.iter().any(|m| *m != me && i.is_blocked(m));
                let mut list: Vec<&Conversation> = i.convs.values().filter(|c| c.kind != ConvKind::Own && (show_blocked || !hidden(c))).collect();
                list.sort_by(|x, y| y.last_ts.cmp(&x.last_ts));
                Ok(Value::Array(list.into_iter().map(|c| conv_view(i, c)).collect()))
            })?,
            "conv.get" => {
                let id: String = arg(a, "conv_id")?;
                self.read(|i| Ok(i.convs.get(&id).map(|c| conv_view(i, c)).unwrap_or(Value::Null)))?
            }
            "conv.devices" => {
                let id: String = arg(a, "conv_id")?;
                self.read(|i| {
                    let roster = i.group_roster(&id)?;
                    let epoch = i.group_epoch(&id)?;
                    Ok(json!({"epoch": epoch, "devices": roster.iter().map(|(_, c)| json!({"user_id": c.user_id, "device_id": c.device_id, "name": name_of(i, &c.user_id)})).collect::<Vec<_>>()}))
                })?
            }
            "conv.create_direct" => json!({"conv_id": self.create_direct(&arg::<String>(a, "user_id")?)?}),
            "conv.create_group" => json!({"conv_id": self.create_group(&arg::<String>(a, "title")?, &arg::<Vec<String>>(a, "user_ids")?)?}),
            "conv.add_members" => {
                self.add_members(&arg::<String>(a, "conv_id")?, &arg::<Vec<String>>(a, "user_ids")?)?;
                Value::Null
            }
            "conv.remove_members" => {
                self.remove_members(&arg::<String>(a, "conv_id")?, &arg::<Vec<String>>(a, "user_ids")?)?;
                Value::Null
            }
            "conv.leave" => {
                self.leave(&arg::<String>(a, "conv_id")?, opt(a, "delete_history").unwrap_or(false))?;
                Value::Null
            }
            "conv.rename" => {
                self.rename(&arg::<String>(a, "conv_id")?, &arg::<String>(a, "title")?)?;
                Value::Null
            }
            "conv.set_disappearing" => {
                self.set_disappearing(&arg::<String>(a, "conv_id")?, arg(a, "secs")?)?;
                Value::Null
            }
            "conv.set_muted" => {
                self.set_muted(&arg::<String>(a, "conv_id")?, arg(a, "muted")?)?;
                Value::Null
            }
            "conv.mark_read" => {
                self.mark_read(&arg::<String>(a, "conv_id")?)?;
                Value::Null
            }
            "conv.typing" => {
                self.typing(&arg::<String>(a, "conv_id")?, arg(a, "on")?)?;
                Value::Null
            }
            // ---- messages
            "msg.list" => {
                let conv: String = arg(a, "conv_id")?;
                let before: u64 = opt(a, "before_ts").unwrap_or(u64::MAX);
                let limit: usize = opt(a, "limit").unwrap_or(60);
                self.read(|i| {
                    let list = i.msgs.get(&conv).map(|l| l.as_slice()).unwrap_or(&[]);
                    let end = list.partition_point(|m| m.ts < before);
                    let start = end.saturating_sub(limit);
                    Ok(json!({"messages": list[start..end].iter().map(|m| msg_view(i, m)).collect::<Vec<_>>(), "more": start > 0}))
                })?
            }
            "msg.get" => {
                let (conv, id): (String, String) = (arg(a, "conv_id")?, arg(a, "id")?);
                self.read(|i| Ok(i.find_msg(&conv, &id).map(|m| msg_view(i, m)).unwrap_or(Value::Null)))?
            }
            "msg.send" => {
                let attachments: Vec<Attachment> = opt(a, "attachments").unwrap_or_default();
                json!({"id": self.send_text(&arg::<String>(a, "conv_id")?, &opt::<String>(a, "text").unwrap_or_default(), opt(a, "reply_to"), attachments)?})
            }
            "msg.edit" => {
                self.edit(&arg::<String>(a, "conv_id")?, &arg::<String>(a, "id")?, &arg::<String>(a, "text")?)?;
                Value::Null
            }
            "msg.delete" => {
                self.delete_message(&arg::<String>(a, "conv_id")?, &arg::<String>(a, "id")?, opt(a, "for_everyone").unwrap_or(false))?;
                Value::Null
            }
            "msg.react" => {
                self.react(&arg::<String>(a, "conv_id")?, &arg::<String>(a, "id")?, &arg::<String>(a, "emoji")?, opt(a, "remove").unwrap_or(false))?;
                Value::Null
            }
            // Search runs over messages already decrypted on this device.
            // Nothing about the query or the results leaves it.
            "msg.search" => {
                let query = arg::<String>(a, "query")?.to_lowercase();
                let limit: usize = opt(a, "limit").unwrap_or(50);
                self.read(|i| {
                    let mut hits: Vec<&Message> = Vec::new();
                    if !query.trim().is_empty() {
                        for list in i.msgs.values() {
                            hits.extend(list.iter().filter(|m| m.kind == MsgKind::Text && !m.deleted && (m.text.to_lowercase().contains(&query) || m.attachments.iter().any(|x| x.name.to_lowercase().contains(&query)))));
                        }
                    }
                    hits.sort_by(|x, y| y.ts.cmp(&x.ts));
                    hits.truncate(limit);
                    Ok(Value::Array(hits.into_iter().map(|m| msg_view(i, m)).collect()))
                })?
            }
            // ---- attachments (small payloads; large files use the byte API)
            "blob.upload" => {
                let data = b64::decode(&arg::<String>(a, "data")?).map_err(|_| Error::Input("`data` must be base64url".into()))?;
                let mut att = self.upload_attachment(&data, &opt::<String>(a, "mime").unwrap_or_else(|| "application/octet-stream".into()), &opt::<String>(a, "name").unwrap_or_default())?;
                decorate(&mut att, a);
                serde_json::to_value(att).unwrap_or(Value::Null)
            }
            "blob.download" => json!({"data": b64::encode(&self.download_attachment(&arg::<Attachment>(a, "attachment")?)?)}),
            // ---- sync
            "sync.run" => json!({"received": self.sync()?}),
            "sync.push" => {
                self.on_push(&arg::<String>(a, "frame")?)?;
                Value::Null
            }
            "sync.tick" => {
                self.tick()?;
                Value::Null
            }
            "sync.flush" => {
                self.flush_now()?;
                Value::Null
            }
            "sync.ws" => {
                let (url, token) = self.ws_info()?;
                json!({"url": url, "token": token})
            }
            "push.register" => {
                self.push_register(&serde_json::from_value::<PushRegisterReq>(a.clone()).map_err(|_| Error::Input("invalid push registration".into()))?)?;
                Value::Null
            }
            // ---- calls
            "call.start" => {
                let (call, join) = self.call_start(&arg::<String>(a, "conv_id")?, opt(a, "video").unwrap_or(false))?;
                call_view(&call, Some(&join))
            }
            "call.prepare" => {
                let (call, join) = self.call_prepare(&arg::<String>(a, "call_id")?)?;
                call_view(&call, Some(&join))
            }
            "call.accept" => {
                if opt::<bool>(a, "prepared").unwrap_or(false) {
                    call_view(&self.call_accept_prepared(&arg::<String>(a, "call_id")?)?, None)
                } else {
                    let (call, join) = self.call_accept(&arg::<String>(a, "call_id")?)?;
                    call_view(&call, Some(&join))
                }
            }
            "call.end" => {
                self.call_end(&arg::<String>(a, "call_id")?, opt(a, "connected").unwrap_or(true))?;
                Value::Null
            }
            "call.rotate_key" => call_view(&self.call_rotate_key(&arg::<String>(a, "call_id")?)?, None),
            "call.get" => {
                let id: String = arg(a, "call_id")?;
                self.read(|i| Ok(i.calls.get(&id).map(|c| call_view(c, None)).unwrap_or(Value::Null)))?
            }
            "call.list" => self.read(|i| Ok(Value::Array(i.calls.values().filter(|c| c.phase != CallPhase::Ended).map(|c| call_view(c, None)).collect())))?,
            // ---- diagnostics: counts only, never content
            "diag.info" => self.read(|i| {
                Ok(json!({
                    "engine": env!("CARGO_PKG_VERSION"), "protocol": miisiij_proto::PROTOCOL_VERSION,
                    "conversations": i.convs.len(), "messages": i.msgs.values().map(|l| l.len()).sum::<usize>(),
                    "outbox": i.outbox.len(), "pending_commits": i.pending_commits.len(), "undecryptable": i.undecryptable,
                    "last_seq": i.last_seq, "acked_seq": i.acked_seq,
                }))
            })?,
            other => return Err(Error::Input(format!("unknown method `{other}`"))),
        })
    }

    /// Byte-oriented attachment upload for hosts, avoiding base64 for large
    /// files. `meta_json` may carry `mime`, `name`, `width`, `height`,
    /// `duration_ms`, `voice`, `waveform` (base64url) and `thumb` (base64url).
    /// Returns the attachment descriptor as JSON, or `{"err": ...}`.
    pub fn attachment_upload(&self, plain: &[u8], meta_json: &str) -> String {
        let meta: Value = serde_json::from_str(meta_json).unwrap_or(Value::Null);
        let mime = opt::<String>(&meta, "mime").unwrap_or_else(|| "application/octet-stream".into());
        match self.upload_attachment(plain, &mime, &opt::<String>(&meta, "name").unwrap_or_default()) {
            Ok(mut att) => {
                decorate(&mut att, &meta);
                json!({"ok": att}).to_string()
            }
            Err(e) => json!({"err": {"code": e.code(), "message": e.host_message()}}).to_string(),
        }
    }

    /// Downloads, verifies and decrypts an attachment.
    pub fn attachment_download(&self, attachment_json: &str) -> std::result::Result<Vec<u8>, String> {
        let att: Attachment = serde_json::from_str(attachment_json).map_err(|_| "invalid attachment".to_string())?;
        self.download_attachment(&att).map_err(|e| e.to_string())
    }
}

fn decorate(att: &mut Attachment, meta: &Value) {
    att.width = opt(meta, "width").unwrap_or(0);
    att.height = opt(meta, "height").unwrap_or(0);
    att.duration_ms = opt(meta, "duration_ms").unwrap_or(0);
    att.voice = opt(meta, "voice").unwrap_or(false);
    att.waveform = opt::<String>(meta, "waveform").and_then(|s| b64::decode(&s).ok()).unwrap_or_default();
    att.thumb = opt::<String>(meta, "thumb").and_then(|s| b64::decode(&s).ok()).filter(|t| t.len() <= 32 * 1024).unwrap_or_default();
}
