//! `POST /v1/calls/join`: mints a LiveKit access token for a group member.

use super::delivery::require_member;
use super::{now_secs, read_json, sha256, ApiErr, ApiResult, AppState, Auth, KIB};
use axum::body::Body;
use axum::extract::State;
use axum::Json;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine;
use hmac::{Hmac, Mac};
use miisiij_proto::identity::is_hex_id;
use miisiij_proto::{CallJoinReq, CallJoinResp};
use sha2::Sha256;

pub const TOKEN_TTL_SECS: u64 = 6 * 3600;

/// First 32 hex characters of `SHA-256(group_id || "/" || call_id)`.
pub fn room_name(group_id: &str, call_id: &str) -> String {
    let digest = sha256(format!("{group_id}/{call_id}").as_bytes());
    hex::encode(digest)[..32].to_string()
}

/// A LiveKit access token: JWT, HS256, signed with the API secret.
pub fn livekit_token(api_key: &str, api_secret: &str, identity: &str, room: &str, now: u64) -> String {
    let header = serde_json::json!({ "alg": "HS256", "typ": "JWT" });
    let claims = serde_json::json!({
        "iss": api_key,
        "sub": identity,
        "nbf": now,
        "exp": now + TOKEN_TTL_SECS,
        "video": {
            "room": room,
            "roomJoin": true,
            "canPublish": true,
            "canSubscribe": true,
            "canPublishData": true
        }
    });
    let input = format!(
        "{}.{}",
        URL_SAFE_NO_PAD.encode(header.to_string()),
        URL_SAFE_NO_PAD.encode(claims.to_string())
    );
    let mut mac = Hmac::<Sha256>::new_from_slice(api_secret.as_bytes()).expect("HMAC takes any key length");
    mac.update(input.as_bytes());
    format!("{input}.{}", URL_SAFE_NO_PAD.encode(mac.finalize().into_bytes()))
}

pub async fn join(State(state): State<AppState>, auth: Auth, body: Body) -> ApiResult<Json<CallJoinResp>> {
    let Some(lk) = state.config.livekit.clone() else { return Err(ApiErr::not_found()) };
    let req: CallJoinReq = read_json(body, KIB).await?;
    if !is_hex_id(&req.group_id) || !is_hex_id(&req.call_id) {
        return Err(ApiErr::bad_request("group_id and call_id must be 32 lowercase hex characters"));
    }
    let (g, d) = (req.group_id.clone(), auth.device_id.clone());
    state.db.call(move |c| require_member(c, &g, &d)).await?;
    let room = room_name(&req.group_id, &req.call_id);
    let identity = format!("{}:{}", auth.user_id, auth.device_id);
    let token = livekit_token(&lk.api_key, &lk.api_secret, &identity, &room, now_secs());
    Ok(Json(CallJoinResp { url: lk.url, token, room, identity }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn room_is_32_hex_of_sha256() {
        let g = "00112233445566778899aabbccddeeff";
        let c = "ffeeddccbbaa99887766554433221100";
        let r = room_name(g, c);
        assert_eq!(r.len(), 32);
        assert_eq!(r, hex::encode(sha256(format!("{g}/{c}").as_bytes()))[..32]);
    }

    #[test]
    fn token_verifies_with_secret() {
        let t = livekit_token("APIkey", "secret", "u:d", "room1", 1000);
        let (input, sig) = t.rsplit_once('.').unwrap();
        let mut mac = Hmac::<Sha256>::new_from_slice(b"secret").unwrap();
        mac.update(input.as_bytes());
        mac.verify_slice(&URL_SAFE_NO_PAD.decode(sig).unwrap()).unwrap();
        let claims: serde_json::Value =
            serde_json::from_slice(&URL_SAFE_NO_PAD.decode(input.split('.').nth(1).unwrap()).unwrap()).unwrap();
        assert_eq!(claims["exp"], 1000 + 6 * 3600);
        assert_eq!(claims["video"]["room"], "room1");
    }
}
