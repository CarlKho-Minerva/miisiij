//! With `MIISIIJ_USER_LOOKUP=shared`, finding someone by username needs a
//! conversation in common, and everything that works by user id, by
//! invitation or by family code is unchanged: joining by invitation, joining
//! by family code, linking a device and recovering an account.

mod common;
use common::*;
use miisiij_server::config::UserLookup;
use serde_json::json;

fn link_parts(url: &str) -> (String, String) {
    let (path, fragment) = url.split_once('#').unwrap();
    (path.rsplit('/').next().unwrap().to_string(), fragment.to_string())
}

#[test]
fn with_shared_lookup_invitations_family_codes_linking_and_recovery_still_work() {
    let w = World::with(|c| c.user_lookup = UserLookup::Shared);
    let mut nico = w.user("nico");

    // An invitation connects the two people, by the user id in the link.
    let url = nico.ok("invite.create", json!({}))["url"].as_str().unwrap().to_string();
    let (code, inviter) = link_parts(&url);
    let mut mama = w.blank();
    mama.ok("account.register", json!({"server": w.base, "invite": code, "username": "mama", "display_name": "Mama", "device_name": "mama-phone"}));
    mama.user_id = mama.ok("account.get", json!({}))["user_id"].as_str().unwrap().to_string();
    let direct = mama.ok("invite.join", json!({"inviter": inviter}))["conv_id"].as_str().unwrap().to_string();
    settle(&mut [&mut nico, &mut mama]);
    mama.send(&direct, "hello anak");
    settle(&mut [&mut nico, &mut mama]);
    assert_eq!(nico.texts(&direct).last().unwrap(), "hello anak");

    // Now that they share a conversation, each can find the other by name.
    assert_eq!(mama.ok("users.lookup", json!({"username": "nico"}))["user_id"], nico.user_id);
    // A stranger cannot, and cannot tell a taken name from a free one.
    let mut stranger = w.user("stranger");
    assert_eq!(stranger.err("users.lookup", json!({"username": "mama"})), "not_found");
    assert_eq!(stranger.err("users.lookup", json!({"username": "nobody_here"})), "not_found");

    // A family code brings Papa into the group.
    let family = nico.ok("conv.create_group", json!({"title": "Family", "user_ids": [mama.user_id]}))["conv_id"].as_str().unwrap().to_string();
    let url = nico.ok("invite.create", json!({"conv_id": family}))["url"].as_str().unwrap().to_string();
    let (code, fragment) = link_parts(&url);
    let (inviter, token) = fragment.split_once('.').unwrap();
    let mut papa = w.blank();
    papa.ok("account.register", json!({"server": w.base, "invite": code, "username": "papa", "display_name": "Papa", "device_name": "papa-phone"}));
    papa.user_id = papa.ok("account.get", json!({}))["user_id"].as_str().unwrap().to_string();
    papa.ok("invite.join", json!({"inviter": inviter, "token": token}));
    settle(&mut [&mut nico, &mut mama, &mut papa]);
    settle(&mut [&mut nico, &mut mama, &mut papa]);
    papa.send(&family, "nandito na ako");
    settle(&mut [&mut nico, &mut mama, &mut papa]);
    assert_eq!(mama.texts(&family).last().unwrap(), "nandito na ako");

    // Nico links a laptop; it gets his conversations.
    let mut laptop = w.blank();
    let payload = laptop.ok("link.start", json!({"server": w.base, "device_name": "nico-laptop"}))["payload"].as_str().unwrap().to_string();
    nico.ok("link.approve", json!({"payload": payload}));
    assert_eq!(laptop.ok("link.poll", json!({}))["done"], true);
    settle(&mut [&mut nico, &mut laptop, &mut mama, &mut papa]);
    settle(&mut [&mut nico, &mut laptop, &mut mama, &mut papa]);
    assert!(laptop.convs().iter().any(|c| c["id"] == family));

    // Mama loses her phone and recovers with her kit.
    let kit = mama.ok("recovery.create", json!({}))["kit"].as_str().unwrap().to_string();
    let mut phone2 = w.blank();
    phone2.ok("recovery.restore", json!({"server": w.base, "kit": kit, "device_name": "mama-new", "revoke_others": true}));
    assert_eq!(phone2.ok("account.get", json!({}))["user_id"], mama.user_id);
    settle(&mut [&mut nico, &mut laptop, &mut papa, &mut phone2]);
    settle(&mut [&mut nico, &mut laptop, &mut papa, &mut phone2]);
    nico.send(&direct, "welcome back");
    settle(&mut [&mut nico, &mut laptop, &mut papa, &mut phone2]);
    assert_eq!(phone2.texts(&direct).last().unwrap(), "welcome back");
}
