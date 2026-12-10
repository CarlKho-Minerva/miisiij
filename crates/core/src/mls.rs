//! The thin layer over OpenMLS. Everything cryptographic about a
//! conversation happens inside OpenMLS; this file only configures it and
//! binds MLS leaves to Miisiij device certificates.

use crate::error::{Error, Result};
use miisiij_proto::identity::verify_cert;
use miisiij_proto::{DeviceCert, KeyPackageUpload};
use openmls::prelude::tls_codec::Deserialize as _;
use openmls::prelude::*;
use openmls_basic_credential::SignatureKeyPair;
use openmls_rust_crypto::OpenMlsRustCrypto;

pub const CIPHERSUITE: Ciphersuite = Ciphersuite::MLS_128_DHKEMX25519_CHACHA20POLY1305_SHA256_Ed25519;

/// Ciphertext is padded to a multiple of this many bytes.
const PADDING: usize = 128;
/// Key packages are valid for 180 days; clients refresh them well before.
const KEY_PACKAGE_LIFETIME: u64 = 180 * 24 * 3600;

fn ratchet() -> SenderRatchetConfiguration {
    // The server delivers in order, so little reordering tolerance is
    // needed; the forward distance covers ephemeral messages (typing) that
    // an offline device never sees.
    SenderRatchetConfiguration::new(50, 5000)
}

pub fn create_config() -> MlsGroupCreateConfig {
    MlsGroupCreateConfig::builder()
        .ciphersuite(CIPHERSUITE)
        .use_ratchet_tree_extension(true)
        .padding_size(PADDING)
        .wire_format_policy(PURE_CIPHERTEXT_WIRE_FORMAT_POLICY)
        .sender_ratchet_configuration(ratchet())
        .max_past_epochs(2)
        .build()
}

pub fn join_config() -> MlsGroupJoinConfig {
    MlsGroupJoinConfig::builder()
        .use_ratchet_tree_extension(true)
        .padding_size(PADDING)
        .wire_format_policy(PURE_CIPHERTEXT_WIRE_FORMAT_POLICY)
        .sender_ratchet_configuration(ratchet())
        .max_past_epochs(2)
        .build()
}

pub fn credential(cert: &DeviceCert) -> Result<CredentialWithKey> {
    let identity = serde_json::to_vec(cert).map_err(Error::crypto)?;
    Ok(CredentialWithKey {
        credential: BasicCredential::new(identity).into(),
        signature_key: cert.sig_pub.clone().into(),
    })
}

pub fn signer(private: &[u8], public: &[u8]) -> SignatureKeyPair {
    SignatureKeyPair::from_raw(SignatureScheme::ED25519, private.to_vec(), public.to_vec())
}

/// A fresh Ed25519 device signature key as `(seed, public)`.
pub fn new_signature_key() -> Result<(Vec<u8>, Vec<u8>)> {
    let mut seed = crate::util::random_bytes::<32>()?;
    let public = ed25519_dalek::SigningKey::from_bytes(&seed).verifying_key().to_bytes().to_vec();
    let private = seed.to_vec();
    zeroize::Zeroize::zeroize(&mut seed);
    Ok((private, public))
}

/// Parses and verifies the certificate inside an MLS credential and checks
/// that it vouches for exactly this leaf's signature key.
pub fn cert_of(credential: &Credential, signature_key: &[u8]) -> Result<DeviceCert> {
    let cert: DeviceCert = serde_json::from_slice(credential.serialized_content())
        .map_err(|_| Error::Untrusted("a member has no Miisiij device certificate".into()))?;
    if !verify_cert(&cert) {
        return Err(Error::Untrusted(format!("the certificate of device {} does not verify", cert.device_id)));
    }
    if cert.sig_pub != signature_key {
        return Err(Error::Untrusted(format!("device {} presented a key its certificate does not cover", cert.device_id)));
    }
    Ok(cert)
}

pub fn leaf_cert(leaf: &LeafNode) -> Result<DeviceCert> {
    cert_of(leaf.credential(), leaf.signature_key().as_slice())
}

/// Every member of a group with its verified certificate.
pub fn roster(group: &MlsGroup) -> Result<Vec<(LeafNodeIndex, DeviceCert)>> {
    group.members().map(|m| Ok((m.index, cert_of(&m.credential, &m.signature_key)?))).collect()
}

pub fn generate_key_packages(
    provider: &OpenMlsRustCrypto,
    signer: &SignatureKeyPair,
    cert: &DeviceCert,
    one_time: usize,
    last_resort: bool,
) -> Result<Vec<KeyPackageUpload>> {
    let cred = credential(cert)?;
    let mut out = Vec::with_capacity(one_time + 1);
    for i in 0..one_time + usize::from(last_resort) {
        let is_last_resort = last_resort && i == one_time;
        let mut builder = KeyPackage::builder().key_package_lifetime(Lifetime::new(KEY_PACKAGE_LIFETIME));
        if is_last_resort {
            builder = builder.mark_as_last_resort();
        }
        let bundle = builder.build(CIPHERSUITE, provider, signer, cred.clone()).map_err(Error::crypto)?;
        let bytes = MlsMessageOut::from(bundle.key_package().clone()).to_bytes().map_err(Error::crypto)?;
        out.push(KeyPackageUpload { kp: bytes, last_resort: is_last_resort });
    }
    Ok(out)
}

/// Validates a key package fetched from the server and checks that it
/// belongs to the device certificate we expect.
pub fn parse_key_package(provider: &OpenMlsRustCrypto, bytes: &[u8], expect: &DeviceCert) -> Result<KeyPackage> {
    let msg = MlsMessageIn::tls_deserialize_exact(bytes).map_err(|_| Error::Untrusted("a key package is malformed".into()))?;
    let MlsMessageBodyIn::KeyPackage(kp_in) = msg.extract() else {
        return Err(Error::Untrusted("the server sent something that is not a key package".into()));
    };
    let kp = kp_in
        .validate(provider.crypto(), ProtocolVersion::Mls10)
        .map_err(|e| Error::Untrusted(format!("a key package failed validation: {e:?}")))?;
    if kp.ciphersuite() != CIPHERSUITE {
        return Err(Error::Untrusted("a key package uses an unexpected ciphersuite".into()));
    }
    let cert = leaf_cert(kp.leaf_node())?;
    if &cert != expect {
        return Err(Error::Untrusted(format!("the key package for device {} belongs to someone else", expect.device_id)));
    }
    Ok(kp)
}

pub fn parse_protocol_message(bytes: &[u8]) -> Result<ProtocolMessage> {
    MlsMessageIn::tls_deserialize_exact(bytes)
        .map_err(|_| Error::Crypto("a message is malformed".into()))?
        .try_into_protocol_message()
        .map_err(|_| Error::Crypto("a message has the wrong type".into()))
}

pub fn parse_welcome(bytes: &[u8]) -> Result<Welcome> {
    let msg = MlsMessageIn::tls_deserialize_exact(bytes).map_err(|_| Error::Crypto("a welcome is malformed".into()))?;
    match msg.extract() {
        MlsMessageBodyIn::Welcome(w) => Ok(w),
        _ => Err(Error::Crypto("expected a welcome".into())),
    }
}

pub fn group_id_bytes(hex_id: &str) -> Result<GroupId> {
    Ok(GroupId::from_slice(&hex::decode(hex_id).map_err(|_| Error::Input("bad conversation id".into()))?))
}

pub fn hpke_config() -> openmls_traits::types::HpkeConfig {
    use openmls_traits::types::{HpkeAeadType, HpkeConfig, HpkeKdfType, HpkeKemType};
    HpkeConfig(HpkeKemType::DhKem25519, HpkeKdfType::HkdfSha256, HpkeAeadType::ChaCha20Poly1305)
}

/// The devices that are leaving by their own request in this commit: a
/// removal proposed by the very member it removes.
pub fn leaving_by_choice(staged: &StagedCommit, roster: &[(LeafNodeIndex, DeviceCert)]) -> Vec<DeviceCert> {
    staged
        .remove_proposals()
        .filter_map(|r| {
            let removed = r.remove_proposal().removed();
            match r.sender() {
                Sender::Member(idx) if *idx == removed => roster.iter().find(|(i, _)| *i == removed).map(|(_, c)| c.clone()),
                _ => None,
            }
        })
        .collect()
}
