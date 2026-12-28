//! Per-stream Relay v1 authenticated key exchange and ordered duplex frames.
use chacha20poly1305::{
    ChaCha20Poly1305, KeyInit,
    aead::{Aead, Payload},
};
use ed25519_dalek::{Signature, Signer, SigningKey, VerifyingKey};
use flate2::{
    Compression,
    read::{DeflateDecoder, DeflateEncoder},
};
use hkdf::Hkdf;
use rand::{RngCore, rngs::OsRng};
use sha2::{Digest, Sha256};
use std::io::Read;
use x25519_dalek::{EphemeralSecret, PublicKey};

type Result<T> = std::result::Result<T, &'static str>;
const MAX: usize = 32 * 1024 * 1024;

fn hello(kind: u8, flags: u8, key: &EphemeralSecret, nonce: [u8; 32]) -> Vec<u8> {
    [
        &[kind, 1, flags][..],
        PublicKey::from(key).as_bytes(),
        &nonce,
    ]
    .concat()
}
fn transcript(client: &[u8], server: &[u8], host: &VerifyingKey) -> [u8; 32] {
    Sha256::new()
        .chain_update(b"santty-e2e-v1")
        .chain_update(client)
        .chain_update(server)
        .chain_update(host.as_bytes())
        .finalize()
        .into()
}
fn keys(secret: EphemeralSecret, peer: &[u8], hash: &[u8; 32]) -> Result<([u8; 32], [u8; 32])> {
    let public: [u8; 32] = peer[3..35].try_into().unwrap();
    let shared = secret.diffie_hellman(&PublicKey::from(public));
    if !shared.was_contributory() {
        return Err("invalid peer key");
    }
    let hk = Hkdf::<Sha256>::new(Some(hash), shared.as_bytes());
    let (mut c, mut s) = ([0; 32], [0; 32]);
    hk.expand(b"santty-e2e-v1-c2s-key", &mut c).unwrap();
    hk.expand(b"santty-e2e-v1-s2c-key", &mut s).unwrap();
    Ok((c, s))
}
fn nonce() -> [u8; 32] {
    let mut n = [0; 32];
    OsRng.fill_bytes(&mut n);
    n
}
pub struct ClientHandshake {
    secret: EphemeralSecret,
    hello: Vec<u8>,
}
impl ClientHandshake {
    pub fn begin(pair: bool) -> Self {
        let secret = EphemeralSecret::random_from_rng(OsRng);
        let hello = hello(1, if pair { 3 } else { 1 }, &secret, nonce());
        Self { secret, hello }
    }
    pub fn bytes(&self) -> &[u8] {
        &self.hello
    }
    pub fn finish(self, server: &[u8], host: &VerifyingKey) -> Result<Cipher> {
        if server.len() != 131 || server[..2] != [2, 1] {
            return Err("invalid server hello");
        }
        let hash = transcript(&self.hello, &server[..67], host);
        host.verify_strict(
            &hash,
            &Signature::from_slice(&server[67..]).map_err(|_| "signature")?,
        )
        .map_err(|_| "untrusted server")?;
        let (c, s) = keys(self.secret, server, &hash)?;
        Ok(Cipher::new(c, s, self.hello[2] & server[2] & 1 != 0))
    }
}
pub fn accept(client: &[u8], identity: &SigningKey) -> Result<(Vec<u8>, Cipher)> {
    respond(
        client,
        identity,
        EphemeralSecret::random_from_rng(OsRng),
        nonce(),
    )
}
fn respond(
    client: &[u8],
    identity: &SigningKey,
    secret: EphemeralSecret,
    nonce: [u8; 32],
) -> Result<(Vec<u8>, Cipher)> {
    if client.len() != 67 || client[..2] != [1, 1] {
        return Err("invalid client hello");
    }
    let mut server = hello(2, client[2] & 1, &secret, nonce);
    let hash = transcript(client, &server, &identity.verifying_key());
    let (c, s) = keys(secret, client, &hash)?;
    server.extend(identity.sign(&hash).to_bytes());
    Ok((server, Cipher::new(s, c, client[2] & 1 != 0)))
}

pub struct Cipher {
    tx: ChaCha20Poly1305,
    rx: ChaCha20Poly1305,
    sent: u64,
    received: u64,
    deflate: bool,
}
fn header(counter: u64) -> ([u8; 9], [u8; 12]) {
    let mut header = [3; 9];
    header[1..].copy_from_slice(&counter.to_le_bytes());
    let mut nonce = [0; 12];
    nonce[4..].copy_from_slice(&header[1..]);
    (header, nonce)
}
impl Cipher {
    fn new(tx: [u8; 32], rx: [u8; 32], deflate: bool) -> Self {
        Self {
            tx: ChaCha20Poly1305::new(&tx.into()),
            rx: ChaCha20Poly1305::new(&rx.into()),
            sent: 0,
            received: 0,
            deflate,
        }
    }
    pub fn seal(&mut self, kind: u8, data: &[u8]) -> Result<Vec<u8>> {
        if data.len() > MAX || !matches!(kind,1..=6|16..=19) {
            return Err("invalid inner frame");
        }
        let mut body = vec![kind, 0];
        if self.deflate && data.len() >= 256 {
            // zlib-rs level 7 matches the frozen Apple Compression vector.
            DeflateEncoder::new(data, Compression::new(7))
                .read_to_end(&mut body)
                .map_err(|_| "compression")?;
            if body.len() + 6 < data.len() {
                body[1] = 1
            } else {
                body.truncate(2)
            }
        }
        if body[1] == 0 {
            body.extend_from_slice(data)
        }
        let (h, n) = header(self.sent);
        let sealed = self
            .tx
            .encrypt(
                &n.into(),
                Payload {
                    msg: &body,
                    aad: &h,
                },
            )
            .map_err(|_| "encryption")?;
        self.sent = self.sent.checked_add(1).ok_or("counter overflow")?;
        Ok([h.as_slice(), &sealed].concat())
    }
    pub fn open(&mut self, data: &[u8]) -> Result<(u8, Vec<u8>)> {
        let (h, n) = header(self.received);
        if !data.starts_with(&h) || data.len() > MAX + 27 {
            return Err("invalid header");
        }
        let body = self
            .rx
            .decrypt(
                &n.into(),
                Payload {
                    msg: &data[9..],
                    aad: &h,
                },
            )
            .map_err(|_| "authentication")?;
        if body.len() < 2 || !matches!(body[0],1..=6|16..=19) {
            return Err("invalid inner frame");
        }
        let payload = match body[1] {
            0 => body[2..].to_vec(),
            1 if self.deflate => {
                let mut decoded = Vec::new();
                DeflateDecoder::new(&body[2..])
                    .take(MAX as u64 + 1)
                    .read_to_end(&mut decoded)
                    .map_err(|_| "deflate")?;
                if decoded.len() > MAX {
                    return Err("oversized frame");
                }
                decoded
            }
            _ => return Err("invalid flags"),
        };
        self.received = self.received.checked_add(1).ok_or("counter overflow")?;
        Ok((body[0], payload))
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    use crate::{derive_relay_host_id, encode_base64url, host_auth_signing_message};
    fn fixed(seed: [u8; 32]) -> EphemeralSecret {
        struct Fixed([u8; 32]);
        impl rand::CryptoRng for Fixed {}
        impl RngCore for Fixed {
            fn next_u32(&mut self) -> u32 {
                unreachable!()
            }
            fn next_u64(&mut self) -> u64 {
                unreachable!()
            }
            fn fill_bytes(&mut self, d: &mut [u8]) {
                d.copy_from_slice(&self.0)
            }
            fn try_fill_bytes(&mut self, d: &mut [u8]) -> std::result::Result<(), rand::Error> {
                self.fill_bytes(d);
                Ok(())
            }
        }
        EphemeralSecret::random_from_rng(Fixed(seed))
    }
    #[test]
    fn swift_vectors() {
        let v: serde_json::Value = serde_json::from_str(include_str!(
            "../../../contracts/corpus/binary/relay_e2e_vectors.json"
        ))
        .unwrap();
        let bytes = |k: &str| hex::decode(v[k].as_str().unwrap()).unwrap();
        let key = |k: &str| <[u8; 32]>::try_from(bytes(k)).unwrap();
        let host = SigningKey::from_bytes(&key("hostSeedHex"));
        let pk = host.verifying_key();
        assert_eq!(pk.to_bytes(), key("hostPubKeyHex"));
        assert_eq!(derive_relay_host_id(pk.as_bytes()), v["relayHostID"]);
        let msg = host_auth_signing_message(
            &key("hostAuthNonceHex"),
            pk.as_bytes(),
            v["hostAuthServerTimeMs"].as_u64().unwrap(),
        );
        assert_eq!(msg, bytes("hostAuthSigningMessageHex"));
        assert_eq!(
            encode_base64url(&bytes("hostAuthSignatureHex")),
            v["hostAuthSignatureBase64URL"]
        );
        // CryptoKit and dalek can produce different valid Ed25519 signatures.
        pk.verify_strict(
            &msg,
            &Signature::from_slice(&bytes("hostAuthSignatureHex")).unwrap(),
        )
        .unwrap();
        pk.verify_strict(&msg, &host.sign(&msg)).unwrap();
        let secret = fixed(key("clientEphPrivHex"));
        let ch = hello(1, 1, &secret, key("clientNonceHex"));
        assert_eq!(ch, bytes("clientHelloHex"));
        let (sh, mut server) = respond(
            &ch,
            &host,
            fixed(key("serverEphPrivHex")),
            key("serverNonceHex"),
        )
        .unwrap();
        if let Some(dir) = std::env::var_os("SANTTY_VERIFY_RUST_ROUNDTRIP_DIR") {
            let signatures = [
                hex::encode(host.sign(&msg).to_bytes()),
                hex::encode(&sh[67..]),
            ];
            let file =
                std::fs::File::create_new(std::path::Path::new(&dir).join("signatures.json"))
                    .unwrap();
            serde_json::to_writer(file, &signatures).unwrap();
        }
        let swift = bytes("serverHelloHex");
        assert_eq!(sh[..67], swift[..67]);
        assert_eq!(swift[67..], bytes("transcriptSignatureHex"));
        let hash = transcript(&ch, &sh[..67], &pk);
        assert_eq!(hash, key("transcriptHashHex"));
        pk.verify_strict(&hash, &Signature::from_slice(&swift[67..]).unwrap())
            .unwrap();
        assert_eq!(
            keys(fixed(key("clientEphPrivHex")), &sh, &hash).unwrap(),
            (key("c2sKeyHex"), key("s2cKeyHex"))
        );
        let mut client = ClientHandshake { secret, hello: ch }
            .finish(&sh, &pk)
            .unwrap();
        for prefix in ["c2sFrame0", "s2cFrame0", "s2cFrame1Deflate"] {
            let (tx, rx) = if prefix.starts_with('c') {
                (&mut client, &mut server)
            } else {
                (&mut server, &mut client)
            };
            let plain = bytes(&format!("{prefix}PlaintextHex"));
            let kind = v[format!("{prefix}Kind")].as_u64().unwrap() as u8;
            let sealed = bytes(&format!("{prefix}SealedHex"));
            let rust_frame = tx.seal(kind, &plain).unwrap();
            assert_eq!(rust_frame, sealed);
            if prefix.ends_with("Deflate") {
                let mut mirror = Cipher::new(key("c2sKeyHex"), key("s2cKeyHex"), true);
                mirror.received = 1;
                assert_eq!(mirror.open(&rust_frame).unwrap(), (kind, plain.clone()));
            }
            let mut bad = sealed.clone();
            bad[9] ^= 1;
            assert!(rx.open(&bad).is_err());
            assert_eq!(rx.open(&sealed).unwrap(), (kind, plain));
            assert!(rx.open(&sealed).is_err());
        }
    }
}
