//! Starting without an invitation: a person makes their own key, starts a
//! family alone, and brings the family in with the family code.

mod common;
use common::*;
use miisiij_server::config::OpenSignup;
use serde_json::json;

fn open_world(max_accounts: u64) -> World {
    World::with(|c| c.open_signup = OpenSignup { enabled: true, max_accounts, per_ip_per_day: 5 })
}

fn register_without_invitation(c: &mut Client, w: &World, username: &str) -> serde_json::Value {
    // No `invite` argument at all: the host asks for open sign-up.
    c.call("account.register", json!({"server": w.base, "username": username, "display_name": username, "device_name": format!("{username}-phone")}))
}

#[test]
fn a_stranger_starts_a_family_without_an_invitation_and_brings_them_in() {
    let w = open_world(300);
    let mut ana = w.blank();
    // The host asks before showing the option.
    assert_eq!(ana.ok("server.info", json!({"server": w.base}))["open_signup"], true);
    let out = register_without_invitation(&mut ana, &w, "ana");
    assert!(out.get("err").is_none(), "{}", out["err"]);
    ana.user_id = ana.ok("account.get", json!({}))["user_id"].as_str().unwrap().to_string();

    // She starts a family on her own and makes its code.
    let family = ana.ok("conv.create_group", json!({"title": "Santos", "user_ids": []}))["conv_id"].as_str().unwrap().to_string();
    ana.send(&family, "first message, nobody here yet");
    let url = ana.ok("invite.create", json!({"conv_id": family}))["url"].as_str().unwrap().to_string();
    let (path, fragment) = url.split_once('#').unwrap();
    let code = path.rsplit('/').next().unwrap();
    let (inviter, token) = fragment.split_once('.').unwrap();
    assert_eq!(inviter, ana.user_id);

    // Her brother joins with the family code, the way invitations always worked.
    let mut ben = w.blank();
    ben.ok("account.register", json!({"server": w.base, "invite": code, "username": "ben", "display_name": "Ben", "device_name": "ben-phone"}));
    ben.user_id = ben.ok("account.get", json!({}))["user_id"].as_str().unwrap().to_string();
    ben.ok("invite.join", json!({"inviter": inviter, "token": token}));
    settle(&mut [&mut ana, &mut ben]);
    settle(&mut [&mut ana, &mut ben]);
    let fam = ben.convs().into_iter().find(|c| c["id"] == family).expect("Ben must be in the family group");
    assert_eq!(fam["title"], "Santos");

    // And they talk.
    ben.send(&family, "kumusta ate");
    settle(&mut [&mut ana, &mut ben]);
    assert_eq!(ana.texts(&family).last().unwrap(), "kumusta ate");
    ana.send(&family, "mabuti, welcome");
    settle(&mut [&mut ana, &mut ben]);
    assert_eq!(ben.texts(&family).last().unwrap(), "mabuti, welcome");
}

#[test]
fn a_shut_door_reaches_the_host_as_a_code_and_a_plain_sentence() {
    // Off by default.
    let w = World::new();
    let mut c = w.blank();
    assert_eq!(c.ok("server.info", json!({"server": w.base}))["open_signup"], false);
    let out = register_without_invitation(&mut c, &w, "nobody");
    assert_eq!(out["err"]["code"], "signup_closed");
    assert_eq!(out["err"]["message"], "This server is not taking new families right now. Ask someone who uses it for an invitation.");
    assert!(c.ok("account.get", json!({})).is_null(), "nothing is kept after a refusal");
    // An explicit empty invitation means the same thing.
    let out = c.call("account.register", json!({"server": w.base, "invite": "", "username": "nobody", "display_name": "", "device_name": "x"}));
    assert_eq!(out["err"]["code"], "signup_closed");

    // Full: the cap is one account and it is taken.
    let w = open_world(1);
    let _first = w.user("first");
    let mut late = w.blank();
    assert_eq!(late.ok("server.info", json!({"server": w.base}))["open_signup"], false);
    let out = register_without_invitation(&mut late, &w, "late");
    assert_eq!(out["err"]["code"], "signup_full");
    assert_eq!(out["err"]["message"], "This server is full and is not taking new families. Ask someone who uses it for an invitation.");
    // An invitation still gets in past the cap.
    let code = w.server().invite(1);
    late.ok("account.register", json!({"server": w.base, "invite": code, "username": "late", "display_name": "Late", "device_name": "late-phone"}));
}
