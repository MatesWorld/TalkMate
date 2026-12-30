//! This computer asking a paired computer: pairing with its six digits, and
//! syncing. Every connection shows the other computer's pinned key
//! (`server_pin.rs`), or fails before anything is sent.

use std::sync::Mutex;
use std::time::Duration;

use base64::Engine;
use serde::de::DeserializeOwned;
use serde::Serialize;

use super::config::PairedDevice;
use super::pairing;
use super::wire::{self, Hello, DEVICE_HEADER};
use crate::paired_computer::address_at;
use crate::server_pin::{Fingerprint, KeyPin};
use talkmate_core::sync::peer::{Answer, Link, Request};

const HELLO_TIMEOUT: Duration = Duration::from_secs(4);
const PAIRING_TIMEOUT: Duration = Duration::from_secs(15);
const SYNC_TIMEOUT: Duration = Duration::from_secs(60);
const FORGET_TIMEOUT: Duration = Duration::from_secs(4);

/// Why asking a paired device failed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Failure {
    /// It did not answer, or answered with another key.
    Offline(String),
    /// It no longer knows this computer.
    Removed,
    /// An older TalkMate there has sync with this computer switched off.
    OffThere,
    /// It refused, for the reason given (`wrong_code`, `code_used`, …).
    Refused(String, String),
    Failed(String),
}

impl std::fmt::Display for Failure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Failure::Offline(error) => write!(f, "it did not answer: {error}"),
            Failure::Removed => f.write_str("it no longer knows this computer"),
            Failure::OffThere => f.write_str("sync with this computer is off there"),
            Failure::Refused(_, message) => f.write_str(message),
            Failure::Failed(error) => f.write_str(error),
        }
    }
}

impl From<anyhow::Error> for Failure {
    fn from(error: anyhow::Error) -> Self {
        Failure::Failed(format!("{error:#}"))
    }
}

impl Failure {
    /// The word the windows show for it.
    pub fn problem(&self) -> &str {
        match self {
            Failure::Offline(_) => "unreachable",
            Failure::Removed => "removed",
            Failure::OffThere => "sync_off",
            Failure::Refused(problem, _) => problem,
            Failure::Failed(_) => "failed",
        }
    }
}

/// What a pairing gave this computer.
pub struct Paired {
    pub fresh: bool,
    pub hello: Hello,
    /// The key its connections showed, which both sides confirmed.
    pub fingerprint: Fingerprint,
    pub key: String,
}

/// Sends `body` to `url` and reads the answer, or the refusal.
async fn post<B: Serialize, T: DeserializeOwned>(
    request: reqwest::RequestBuilder,
    body: &B,
) -> Result<T, Failure> {
    let response = request
        .json(body)
        .send()
        .await
        .map_err(|error| Failure::Offline(error.to_string()))?;
    read(response).await
}

async fn read<T: DeserializeOwned>(response: reqwest::Response) -> Result<T, Failure> {
    let status = response.status();
    if status.is_success() {
        return response
            .json()
            .await
            .map_err(|error| Failure::Failed(format!("an unreadable answer: {error}")));
    }
    let failure: Option<wire::Failure> = response.json().await.ok();
    let (problem, message) = failure
        .map(|failure| (failure.error.problem, failure.error.message))
        .unwrap_or_else(|| ("failed".into(), format!("it answered {status}")));
    Err(match (status.as_u16(), problem.as_str()) {
        (401, _) => Failure::Removed,
        (403, "sync_off") => Failure::OffThere,
        (503, _) => Failure::Offline(message),
        _ => Failure::Refused(problem, message),
    })
}

/// Pairs with the computer at `host` with its six `digits`, as `me`. A
/// connection that does not answer is [`Failure::Offline`]; a refusal is
/// the same at every address.
pub async fn pair(
    host: &str,
    port: u16,
    digits: &str,
    me: &Hello,
    known: &[PairedDevice],
) -> Result<Paired, Failure> {
    use spake2::{Ed25519Group, Identity, Password, Spake2};

    let base64 = base64::engine::general_purpose::STANDARD;
    let base = address_at(host, port);
    // A client of its own: it learns the key the first handshake shows, and
    // every later connection must show the same.
    let pin = KeyPin::new(None);
    let client = pin.client().map_err(Failure::Failed)?;
    let (side, message) = Spake2::<Ed25519Group>::start_a(
        &Password::new(digits.as_bytes()),
        &Identity::new(pairing::CLIENT_SIDE),
        &Identity::new(pairing::SERVER_SIDE),
    );
    let started: wire::PairStarted = post(
        client
            .post(format!("{base}/peer/v1/pair/start"))
            .timeout(PAIRING_TIMEOUT),
        &wire::PairStart {
            spake: base64.encode(&message),
        },
    )
    .await?;
    let seen = pin
        .fingerprint()
        .ok_or_else(|| Failure::Failed("that computer showed no key".into()))?;
    let reply = base64
        .decode(&started.spake)
        .map_err(|error| Failure::Failed(error.to_string()))?;
    let key = side
        .finish(&reply)
        .map_err(|error| Failure::Failed(error.to_string()))?;
    // The peer's identity is pinned before it sends its name or device ID.
    let fresh = !known
        .iter()
        .any(|peer| !peer.removed_there && peer.fingerprint == Some(seen));
    let finished: wire::PairFinished = post(
        client
            .post(format!("{base}/peer/v1/pair/finish"))
            .timeout(PAIRING_TIMEOUT),
        &wire::PairFinish {
            fresh,
            session: started.session,
            confirm: base64.encode(pairing::confirmation(&key, pairing::CLIENT_CONFIRMS, &seen)),
            device: me.clone(),
        },
    )
    .await
    .map_err(|failure| match failure {
        // Past the first step a missing answer is no reason to try elsewhere.
        Failure::Offline(error) => Failure::Failed(error),
        other => other,
    })?;
    let confirm = base64
        .decode(&finished.confirm)
        .map_err(|error| Failure::Failed(error.to_string()))?;
    // The other computer proves it knew the code and has the key seen here.
    if !pairing::confirmation_matches(&key, pairing::SERVER_CONFIRMS, &seen, &confirm) {
        return Err(Failure::Refused(
            "wrong_code".into(),
            "that computer could not prove who it is".into(),
        ));
    }
    Ok(Paired {
        fresh: fresh || finished.fresh,
        hello: finished.device,
        fingerprint: seen,
        key: pairing::device_key(&key, &seen),
    })
}

/// A paired computer reached at one of its addresses.
pub struct Reached {
    pub client: reqwest::Client,
    pub base: String,
    pub host: String,
}

/// The first of `device`'s addresses where it answers with its pinned key
/// and its own id.
pub async fn reach(device: &PairedDevice, fingerprint: Fingerprint) -> Result<Reached, Failure> {
    #[derive(serde::Deserialize)]
    struct Identity {
        id: String,
    }
    let client = KeyPin::new(Some(fingerprint))
        .client()
        .map_err(Failure::Failed)?;
    let mut last = Failure::Offline("it has no address".into());
    for host in &device.hosts {
        let base = address_at(host, device.port);
        let answer = client
            .get(format!("{base}/peer/v1/hello"))
            .timeout(HELLO_TIMEOUT)
            .send()
            .await;
        match answer {
            Ok(response) => match read::<Identity>(response).await {
                Ok(hello) if hello.id == device.id => {
                    return Ok(Reached {
                        client,
                        base,
                        host: host.clone(),
                    })
                }
                Ok(_) => last = Failure::Offline(format!("another device answers at {host}")),
                Err(failure) => last = failure,
            },
            Err(error) => last = Failure::Offline(error.to_string()),
        }
    }
    Err(last)
}

/// Tells a paired computer that this one removed it. Best effort.
pub async fn forget(device: &PairedDevice, me: &str, key: &str) {
    let Some(fingerprint) = device.fingerprint else {
        return;
    };
    let Ok(reached) = reach(device, fingerprint).await else {
        log::debug!("{} was not told it was removed", device.name);
        return;
    };
    let told = crate::paired_computer::notify_removal(
        reached
            .client
            .post(format!("{}/peer/v1/forget", reached.base))
            .bearer_auth(key)
            .header(DEVICE_HEADER, me)
            .timeout(FORGET_TIMEOUT),
    )
    .await;
    if let Err(error) = told {
        log::warn!("{} was not told it was removed: {error}", device.name);
    }
}

/// The line to one paired computer, as `talkmate_core` sends on it.
pub struct PeerLink {
    client: reqwest::Client,
    base: String,
    me: Hello,
    key: String,
    /// What the other computer last said of itself.
    theirs: Mutex<Option<Hello>>,
    receipt: &'static str,
}

impl PeerLink {
    pub fn new(client: reqwest::Client, base: String, me: Hello, key: String) -> Self {
        Self {
            client,
            base,
            me,
            key,
            theirs: Mutex::new(None),
            receipt: "1",
        }
    }

    #[cfg(test)]
    pub fn as_keyboard(&mut self) {
        self.receipt = "keyboard";
    }

    pub async fn settings(
        &self,
        choices: &super::config::Choices,
    ) -> Result<Option<super::config::Choices>, Failure> {
        let response = self
            .client
            .post(format!("{}/peer/v1/settings", self.base))
            .bearer_auth(&self.key)
            .header(DEVICE_HEADER, &self.me.id)
            .timeout(SYNC_TIMEOUT)
            .json(choices)
            .send()
            .await
            .map_err(|e| Failure::Offline(e.to_string()))?;
        if response.status().as_u16() == 404 {
            return Ok(None);
        }
        read(response).await.map(Some)
    }

    pub async fn received(&self) {
        let _ = self
            .client
            .post(format!("{}/peer/v1/received", self.base))
            .header(DEVICE_HEADER, &self.me.id)
            .bearer_auth(&self.key)
            .timeout(FORGET_TIMEOUT)
            .send()
            .await;
    }

    pub fn theirs(&self) -> Option<Hello> {
        self.theirs
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
    }
}

impl Link for PeerLink {
    type Error = Failure;

    async fn send(&self, request: &Request) -> Result<Answer, Failure> {
        #[derive(Serialize)]
        struct Body<'a> {
            device: &'a Hello,
            request: &'a Request,
        }
        let reply: wire::SyncReply = post(
            self.client
                .post(format!("{}/peer/v1/sync", self.base))
                .header("x-talkmate-receipt", self.receipt)
                .bearer_auth(&self.key)
                .header(DEVICE_HEADER, &self.me.id)
                .timeout(SYNC_TIMEOUT),
            &Body {
                device: &self.me,
                request,
            },
        )
        .await?;
        *self.theirs.lock().unwrap_or_else(|e| e.into_inner()) = Some(reply.device);
        Ok(reply.answer)
    }
}
