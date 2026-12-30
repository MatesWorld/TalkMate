//! The one-time Pairing Code that adds a device for sync, and the proofs
//! of a pairing exchange.
//!
//! A code works once, for two minutes, in one of two ways:
//!
//! - **Six digits**, which another computer types. That computer never sends
//!   them: a SPAKE2 exchange proves both sides know them, and each side
//!   confirms the TLS key it saw, so someone between them learns nothing and
//!   adds nothing. Both sides then work out the same Device Key from the
//!   exchange, so the key never travels. The digits have one try.
//! - **A QR code**, which a phone scans. It carries this computer's TLS key
//!   and a 128-bit secret, so the phone knows whom it reaches and proves it
//!   saw the code by sending the secret. This computer then makes a Device
//!   Key and gives it to the phone.

use std::time::{Duration, Instant};

use base64::Engine;
use hmac::{Hmac, Mac};
use sha2::{Digest, Sha256};

use crate::server_pin::Fingerprint;

/// How long a code works.
pub const LIFETIME: Duration = Duration::from_secs(120);
/// SPAKE2's names for the two sides. Not the model pairing's, so an exchange
/// of one can never stand in for the other.
pub const CLIENT_SIDE: &[u8] = b"talkmate sync client";
pub const SERVER_SIDE: &[u8] = b"talkmate sync server";
/// What each side's confirmation starts with, before the fingerprint.
pub const CLIENT_CONFIRMS: &[u8] = b"talkmate sync client confirms";
pub const SERVER_CONFIRMS: &[u8] = b"talkmate sync server confirms";
/// What the Device Key is worked out from, after the exchange's key.
const DEVICE_KEY: &[u8] = b"talkmate sync device key";
/// Wrong QR secrets a code takes before it stops working.
const MOST_WRONG: u32 = 3;

/// Why a pairing exchange was refused. The words are the ones the other
/// device shows.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Refusal {
    /// No code is shown now, or it ran out.
    NoCode,
    /// The digits were already tried.
    Used,
    /// The code, or the proof of it, was wrong. The code stops working.
    Wrong,
}

impl Refusal {
    pub fn problem(self) -> &'static str {
        match self {
            Refusal::NoCode => "no_code",
            Refusal::Used => "code_used",
            Refusal::Wrong => "wrong_code",
        }
    }
}

/// A Pairing Code shown on this computer.
pub struct Code {
    /// The six digits, for a computer.
    pub digits: String,
    /// The QR code's secret, for a phone: 16 random bytes as 22 characters
    /// of URL-safe base64.
    pub secret: String,
    pub model_link: Option<String>,
    expires: Instant,
    /// Whether the digits still have their try.
    digits_live: bool,
    /// The exchange in progress: its id and the key SPAKE2 gave.
    session: Option<(String, Vec<u8>)>,
    wrong: u32,
}

impl Code {
    pub fn new(now: Instant) -> anyhow::Result<Self> {
        Ok(Self {
            digits: digits()?,
            model_link: None,
            secret: base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(super::random::<16>()?),
            expires: now + LIFETIME,
            digits_live: true,
            session: None,
            wrong: 0,
        })
    }

    pub fn live(&self, now: Instant) -> bool {
        now < self.expires && self.wrong < MOST_WRONG
    }

    /// Whole seconds until the code stops working.
    pub fn expires_in(&self, now: Instant) -> u32 {
        self.expires.saturating_duration_since(now).as_secs() as u32
    }

    /// Whether the digits can still pair a computer.
    pub fn digits_live(&self, now: Instant) -> bool {
        self.live(now) && self.digits_live
    }

    /// Starts an exchange with the SPAKE2 message `theirs`. Uses up the
    /// digits' one try. Returns the session and this side's message.
    pub fn start(&mut self, theirs: &[u8], now: Instant) -> Result<(String, Vec<u8>), Refusal> {
        use spake2::{Ed25519Group, Identity, Password, Spake2};
        if !self.live(now) {
            return Err(Refusal::NoCode);
        }
        if !self.digits_live {
            return Err(Refusal::Used);
        }
        self.digits_live = false;
        let (side, message) = Spake2::<Ed25519Group>::start_b(
            &Password::new(self.digits.as_bytes()),
            &Identity::new(CLIENT_SIDE),
            &Identity::new(SERVER_SIDE),
        );
        let key = side.finish(theirs).map_err(|_| Refusal::Wrong)?;
        let session = super::random_id();
        self.session = Some((session.clone(), key));
        Ok((session, message))
    }

    /// The key of the exchange `session`, which ends it.
    pub fn finish(&mut self, session: &str, now: Instant) -> Result<Vec<u8>, Refusal> {
        if !self.live(now) {
            return Err(Refusal::NoCode);
        }
        match self.session.take() {
            Some((started, key)) if started == session => Ok(key),
            _ => Err(Refusal::NoCode),
        }
    }

    /// Whether `secret` is the QR code's, compared in constant time. A
    /// wrong one counts toward the code's end.
    pub fn check_secret(&mut self, secret: &str, now: Instant) -> Result<(), Refusal> {
        if !self.live(now) {
            return Err(Refusal::NoCode);
        }
        if same(secret.as_bytes(), self.secret.as_bytes()) {
            Ok(())
        } else {
            self.wrong += 1;
            Err(Refusal::Wrong)
        }
    }
}

/// Six random digits.
fn digits() -> anyhow::Result<String> {
    loop {
        let value = u32::from_le_bytes(super::random::<4>()?);
        // Rejected above the last whole million, so each code is as likely.
        if value < 4_294_000_000 {
            return Ok(format!("{:06}", value % 1_000_000));
        }
    }
}

/// One side's proof in an exchange that it worked out `key` and saw the TLS
/// key `fingerprint`.
pub fn confirmation(key: &[u8], side: &[u8], fingerprint: &Fingerprint) -> Vec<u8> {
    crate::paired_computer::confirmation(key, side, fingerprint)
}

pub fn confirmation_matches(
    key: &[u8],
    side: &[u8],
    fingerprint: &Fingerprint,
    sent: &[u8],
) -> bool {
    crate::paired_computer::confirmation_matches(key, side, fingerprint, sent)
}

/// The Device Key both sides of an exchange work out: from its key and the
/// answering computer's TLS key. It never travels.
pub fn device_key(key: &[u8], fingerprint: &Fingerprint) -> String {
    let mut mac = Hmac::<Sha256>::new_from_slice(key).expect("HMAC takes a key of any length");
    mac.update(DEVICE_KEY);
    mac.update(&fingerprint.0);
    base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(mac.finalize().into_bytes())
}

/// A new random Device Key, for a phone.
pub fn new_device_key() -> anyhow::Result<String> {
    Ok(base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(super::random::<32>()?))
}

/// Whether two secrets are the same, in time that does not depend on where
/// they differ.
pub fn same(a: &[u8], b: &[u8]) -> bool {
    let (a, b) = (Sha256::digest(a), Sha256::digest(b));
    a.iter()
        .zip(b.iter())
        .fold(0u8, |diff, (x, y)| diff | (x ^ y))
        == 0
}

#[cfg(test)]
mod tests {
    use super::*;
    use spake2::{Ed25519Group, Identity, Password, Spake2};

    fn client(digits: &str) -> (spake2::Spake2<Ed25519Group>, Vec<u8>) {
        Spake2::<Ed25519Group>::start_a(
            &Password::new(digits.as_bytes()),
            &Identity::new(CLIENT_SIDE),
            &Identity::new(SERVER_SIDE),
        )
    }

    #[test]
    fn both_sides_of_a_right_code_work_out_the_same_device_key() {
        let now = Instant::now();
        let mut code = Code::new(now).unwrap();
        assert_eq!(code.digits.len(), 6);
        assert_eq!(code.secret.len(), 22);
        let (side, message) = client(&code.digits);
        let (session, reply) = code.start(&message, now).unwrap();
        let theirs = side.finish(&reply).unwrap();
        let ours = code.finish(&session, now).unwrap();
        assert_eq!(theirs, ours);
        let fingerprint = Fingerprint([9; 32]);
        assert_eq!(
            device_key(&[7; 32], &fingerprint),
            "29TC5R7ZoCBCTCNqsi8EcfpfE8wu0dTMrYIdYo_4-c4"
        );
        // A confirmation made with another key, or for another TLS key, fails.
        let proof = confirmation(&theirs, CLIENT_CONFIRMS, &fingerprint);
        assert!(confirmation_matches(
            &ours,
            CLIENT_CONFIRMS,
            &fingerprint,
            &proof
        ));
        assert!(!confirmation_matches(
            &ours,
            CLIENT_CONFIRMS,
            &Fingerprint([8; 32]),
            &proof
        ));
        assert!(!confirmation_matches(
            &ours,
            SERVER_CONFIRMS,
            &fingerprint,
            &proof
        ));
    }

    #[test]
    fn wrong_digits_give_another_key_and_the_digits_have_one_try() {
        let now = Instant::now();
        let mut code = Code::new(now).unwrap();
        let wrong = if code.digits == "000000" {
            "111111"
        } else {
            "000000"
        };
        let (side, message) = client(wrong);
        let (session, reply) = code.start(&message, now).unwrap();
        let theirs = side.finish(&reply).unwrap();
        assert_ne!(theirs, code.finish(&session, now).unwrap());
        let (_, again) = client(&code.digits);
        assert_eq!(code.start(&again, now), Err(Refusal::Used));
    }

    #[test]
    fn a_code_runs_out_and_wrong_secrets_end_it() {
        let now = Instant::now();
        let mut code = Code::new(now).unwrap();
        assert_eq!(code.expires_in(now), 120);
        let secret = code.secret.clone();
        assert!(code.check_secret(&secret, now).is_ok());
        assert!(!code.live(now + LIFETIME));
        assert_eq!(
            code.check_secret(&secret, now + LIFETIME),
            Err(Refusal::NoCode)
        );
        for _ in 0..MOST_WRONG {
            assert_eq!(code.check_secret("guess", now), Err(Refusal::Wrong));
        }
        assert_eq!(code.check_secret(&secret, now), Err(Refusal::NoCode));
    }

    #[test]
    fn digits_are_six_and_vary() {
        let codes: std::collections::HashSet<String> = (0..20).map(|_| digits().unwrap()).collect();
        assert!(codes
            .iter()
            .all(|code| code.len() == 6 && code.chars().all(|c| c.is_ascii_digit())));
        assert!(codes.len() > 15);
    }
}
