//! Network sync with a paired computer, as the phone does it: the phone only
//! asks, and the computer answers. The steps are `talkmate_core::sync::peer`;
//! Swift carries each request (`PeerSyncDevice::send`), keeps the ledger as
//! JSON, and reads and stores the items.

use std::ops::{Deref, DerefMut};
use std::sync::{Arc, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};

use serde_json::{json, Value};
use talkmate_core::sync::engine::{self, LocalData};
use talkmate_core::sync::merge;
use talkmate_core::sync::peer::{self, Answer, Keeper, Ledger, Link, Request};

use crate::{
    SyncAppliedItems, SyncFailure, SyncIncomingItem, SyncItemKind, SyncItemVersion,
    SyncOutgoingItem,
};

/// The same six-digit exchange used by the desktop client. The caller pins
/// the discovered certificate throughout and never sends the digits.
#[derive(uniffi::Object)]
pub struct PhonePairing {
    start: String,
    side: Mutex<Option<spake2::Spake2<spake2::Ed25519Group>>>,
    server: Mutex<Option<hmac::Hmac<sha2::Sha256>>>,
}

#[uniffi::export]
impl PhonePairing {
    #[uniffi::constructor]
    pub fn new(digits: String) -> Arc<Self> {
        use base64::Engine;
        use spake2::{Identity, Password, Spake2};
        let (side, message) = Spake2::start_a(
            &Password::new(digits.as_bytes()),
            &Identity::new(b"talkmate sync client"),
            &Identity::new(b"talkmate sync server"),
        );
        Arc::new(Self {
            start: base64::engine::general_purpose::STANDARD.encode(message),
            side: Mutex::new(Some(side)),
            server: Mutex::new(None),
        })
    }

    pub fn message(&self) -> String {
        self.start.clone()
    }

    pub fn confirmation(&self, reply: String, fingerprint: String) -> Option<String> {
        use base64::Engine;
        use hmac::Mac;
        let base64 = base64::engine::general_purpose::STANDARD;
        if fingerprint.len() != 64 || !fingerprint.is_ascii() {
            return None;
        }
        let fp: Vec<u8> = (0..64)
            .step_by(2)
            .map(|i| u8::from_str_radix(&fingerprint[i..i + 2], 16).ok())
            .collect::<Option<_>>()?;
        let side = self.side.lock().ok()?.take()?;
        let key = side.finish(&base64.decode(reply).ok()?).ok()?;
        let proof = |label: &[u8]| {
            let mut mac =
                hmac::Hmac::<sha2::Sha256>::new_from_slice(&key).expect("HMAC accepts any key");
            mac.update(label);
            mac.update(&fp);
            mac
        };
        *self.server.lock().ok()? = Some(proof(b"talkmate sync server confirms"));
        Some(
            base64.encode(
                proof(b"talkmate sync client confirms")
                    .finalize()
                    .into_bytes(),
            ),
        )
    }

    pub fn verified(&self, confirm: String) -> bool {
        use base64::Engine;
        use hmac::Mac;
        let Ok(sent) = base64::engine::general_purpose::STANDARD.decode(confirm) else {
            return false;
        };
        self.server
            .lock()
            .ok()
            .and_then(|mut server| server.take())
            .is_some_and(|mac| mac.verify_slice(&sent).is_ok())
    }
}

/// What one sync with a paired computer works against, written in Swift.
#[uniffi::export(with_foreign)]
#[async_trait::async_trait]
pub trait PeerSyncDevice: Send + Sync {
    /// Posts `body` to the computer's `/peer/v1/sync` and returns its reply,
    /// both JSON.
    async fn send(&self, body: String) -> Result<String, SyncFailure>;
    /// Keeps the ledger, as JSON, for the next sync.
    async fn save_ledger(&self, ledger: String) -> Result<(), SyncFailure>;
    async fn expired_dictations(&self) -> Result<Vec<String>, SyncFailure>;

    async fn versions(&self, kind: SyncItemKind) -> Result<Vec<SyncItemVersion>, SyncFailure>;
    async fn payloads(
        &self,
        kind: SyncItemKind,
        ids: Vec<String>,
    ) -> Result<Vec<SyncOutgoingItem>, SyncFailure>;
    async fn apply(
        &self,
        kind: SyncItemKind,
        incoming: Vec<SyncIncomingItem>,
        removed: Vec<String>,
    ) -> Result<SyncAppliedItems, SyncFailure>;
}

/// What one sync did.
#[derive(uniffi::Record)]
pub struct PeerSyncOutcome {
    /// Items were stored or removed on this phone.
    pub applied: bool,
    /// Both devices have read everything.
    pub done: bool,
    /// How the computer last described itself, as JSON: its name and the
    /// addresses it answers at may change.
    pub computer: Option<String>,
}

/// A new, empty ledger for this phone, as JSON. `epoch` is random: it tells
/// paired computers that this ledger is not the one they read before.
#[uniffi::export]
pub fn peer_sync_new_ledger(device: String, epoch: String) -> String {
    serde_json::to_string(&Ledger::new(device, epoch)).unwrap_or_default()
}

/// The ledger without what it knew of `computer`, after the phone removed
/// it. `None` when `ledger` is not a ledger.
#[uniffi::export]
pub fn peer_sync_forget(ledger: String, computer: String) -> Option<String> {
    let mut ledger: Ledger = serde_json::from_str(&ledger).ok()?;
    ledger.forget_peer(&computer);
    serde_json::to_string(&ledger).ok()
}

/// Capture offline edits even when every paired computer is asleep. A
/// damaged or foreign ledger starts over with a fresh epoch.
#[uniffi::export]
pub async fn peer_sync_refresh(
    device: Arc<dyn PeerSyncDevice>,
    ledger: String,
    id: String,
    epoch: String,
) -> Result<(), SyncFailure> {
    let mut ledger = serde_json::from_str::<Ledger>(&ledger)
        .ok()
        .filter(|saved| saved.device() == id)
        .unwrap_or_else(|| Ledger::new(id, epoch));
    let phone = Phone {
        device,
        ledger: Mutex::new(None),
        hello: Value::Null,
        computer: Mutex::new(None),
    };
    ledger.refresh(&phone, now_ms()).await?;
    (&phone).save(&mut ledger).await
}

/// Syncs with one paired computer until both have read everything, or a
/// step fails. `phone` is this phone's hello, as JSON; `kinds` the kinds it
/// shares. The ledger is saved through `device` as it changes.
#[uniffi::export]
pub async fn peer_sync_run(
    device: Arc<dyn PeerSyncDevice>,
    ledger: String,
    computer: String,
    phone: String,
    kinds: Vec<SyncItemKind>,
) -> Result<PeerSyncOutcome, SyncFailure> {
    let ledger: Ledger = serde_json::from_str(&ledger).map_err(|_| SyncFailure::Failed)?;
    let phone: Value = serde_json::from_str(&phone).map_err(|_| SyncFailure::Failed)?;
    let kinds: Vec<merge::Kind> = kinds.into_iter().map(merge::Kind::from).collect();
    let phone_device = Phone {
        device,
        ledger: Mutex::new(Some(ledger)),
        hello: phone,
        computer: Mutex::new(None),
    };
    let synced = peer::sync::<SyncFailure, _, _, _>(
        &&phone_device,
        &phone_device,
        &phone_device,
        &computer,
        &kinds,
        now_ms,
    )
    .await?;
    let computer = phone_device
        .computer
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .take()
        .map(|hello| hello.to_string());
    Ok(PeerSyncOutcome {
        applied: synced.applied,
        done: synced.done,
        computer,
    })
}

fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |since| since.as_millis() as i64)
}

/// The Swift phone as core's parts.
struct Phone {
    device: Arc<dyn PeerSyncDevice>,
    /// The ledger, out of here while a step holds it.
    ledger: Mutex<Option<Ledger>>,
    hello: Value,
    computer: Mutex<Option<Value>>,
}

/// The ledger, lent to one step and put back when the step ends. A phone
/// runs one sync at a time, so no step waits for another.
struct Held<'a> {
    slot: &'a Mutex<Option<Ledger>>,
    ledger: Option<Ledger>,
}

impl Deref for Held<'_> {
    type Target = Ledger;
    fn deref(&self) -> &Ledger {
        self.ledger.as_ref().expect("held until dropped")
    }
}

impl DerefMut for Held<'_> {
    fn deref_mut(&mut self) -> &mut Ledger {
        self.ledger.as_mut().expect("held until dropped")
    }
}

impl Drop for Held<'_> {
    fn drop(&mut self) {
        *self
            .slot
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner()) = self.ledger.take();
    }
}

impl<'a> Keeper for &'a Phone {
    type Error = SyncFailure;
    type Guard = Held<'a>;

    async fn lock(&self) -> Held<'a> {
        let ledger = self
            .ledger
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .take();
        Held {
            slot: &self.ledger,
            // Only when a step that held it panicked: start again.
            ledger: Some(ledger.unwrap_or_else(|| Ledger::new("", ""))),
        }
    }

    async fn save(&self, ledger: &mut Ledger) -> Result<(), SyncFailure> {
        if !ledger.changed() {
            return Ok(());
        }
        let json = serde_json::to_string(&*ledger).map_err(|_| SyncFailure::Failed)?;
        self.device.save_ledger(json).await?;
        ledger.saved();
        Ok(())
    }
}

impl Link for Phone {
    type Error = SyncFailure;

    async fn send(&self, request: &Request) -> Result<Answer, SyncFailure> {
        let body = json!({ "device": self.hello, "request": request }).to_string();
        let reply = self.device.send(body).await?;
        let mut reply: Value = serde_json::from_str(&reply).map_err(|_| SyncFailure::Failed)?;
        if let Some(computer) = reply.get("device").cloned() {
            *self
                .computer
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner()) = Some(computer);
        }
        serde_json::from_value(reply["answer"].take()).map_err(|_| SyncFailure::Failed)
    }
}

impl LocalData for Phone {
    type Error = SyncFailure;

    async fn expired_dictations(&self) -> Result<Vec<String>, SyncFailure> {
        self.device.expired_dictations().await
    }

    async fn versions(&self, kind: merge::Kind) -> Result<Vec<(String, String)>, SyncFailure> {
        let Some(kind) = SyncItemKind::of(kind) else {
            return Ok(Vec::new());
        };
        let versions = self.device.versions(kind).await?;
        Ok(versions
            .into_iter()
            .map(|item| (item.id, item.version))
            .collect())
    }

    async fn payloads(
        &self,
        kind: merge::Kind,
        ids: &[String],
    ) -> Result<Vec<engine::Outgoing>, SyncFailure> {
        let Some(kind) = SyncItemKind::of(kind) else {
            return Ok(Vec::new());
        };
        let payloads = self.device.payloads(kind, ids.to_vec()).await?;
        Ok(payloads
            .into_iter()
            .map(|item| engine::Outgoing {
                id: item.id,
                version: item.version,
                payload: serde_json::from_str(&item.payload).unwrap_or_default(),
            })
            .collect())
    }

    async fn apply(
        &self,
        kind: merge::Kind,
        incoming: Vec<(String, Value)>,
        removed: &[String],
    ) -> Result<engine::Applied, SyncFailure> {
        let Some(kind) = SyncItemKind::of(kind) else {
            return Ok(engine::Applied::default());
        };
        if incoming.is_empty() && removed.is_empty() {
            return Ok(engine::Applied::default());
        }
        let incoming = incoming
            .into_iter()
            .map(|(id, payload)| SyncIncomingItem {
                id,
                payload: payload.to_string(),
            })
            .collect();
        let applied = self.device.apply(kind, incoming, removed.to_vec()).await?;
        Ok(engine::Applied {
            stored: applied
                .stored
                .into_iter()
                .map(|item| (item.id, item.version))
                .collect(),
            losers: applied.losers,
        })
    }
}

#[cfg(test)]
mod tests {
    //! A phone syncs with a computer whose ledger answers in memory, as the
    //! desktop's server answers it.

    use std::collections::BTreeMap;
    use std::future::Future;
    use std::task::{Context, Poll, Waker};

    use super::*;

    /// Runs a future whose steps never wait.
    fn run<T>(future: impl Future<Output = T>) -> T {
        let mut future = std::pin::pin!(future);
        let mut context = Context::from_waker(Waker::noop());
        loop {
            if let Poll::Ready(value) = future.as_mut().poll(&mut context) {
                return value;
            }
        }
    }

    type Items = Mutex<BTreeMap<(String, String), Value>>;

    fn key(kind: merge::Kind) -> String {
        kind.as_str().to_string()
    }

    fn versions(items: &Items, kind: merge::Kind) -> Vec<(String, String)> {
        let items = items.lock().unwrap();
        items
            .iter()
            .filter(|((item_kind, _), _)| *item_kind == key(kind))
            .map(|((_, id), payload)| (id.clone(), payload.to_string()))
            .collect()
    }

    fn store(
        items: &Items,
        kind: merge::Kind,
        incoming: Vec<(String, Value)>,
        removed: &[String],
    ) -> Vec<(String, String)> {
        let mut items = items.lock().unwrap();
        for id in removed {
            items.remove(&(key(kind), id.clone()));
        }
        incoming
            .into_iter()
            .map(|(id, payload)| {
                let version = payload.to_string();
                items.insert((key(kind), id.clone()), payload);
                (id, version)
            })
            .collect()
    }

    /// The computer: its items and its ledger.
    struct Computer {
        items: Items,
        ledger: Mutex<Option<Ledger>>,
    }

    impl LocalData for Computer {
        type Error = SyncFailure;

        async fn versions(&self, kind: merge::Kind) -> Result<Vec<(String, String)>, SyncFailure> {
            Ok(versions(&self.items, kind))
        }

        async fn payloads(
            &self,
            kind: merge::Kind,
            ids: &[String],
        ) -> Result<Vec<engine::Outgoing>, SyncFailure> {
            let items = self.items.lock().unwrap();
            Ok(ids
                .iter()
                .filter_map(|id| {
                    let payload = items.get(&(key(kind), id.clone()))?.clone();
                    Some(engine::Outgoing {
                        id: id.clone(),
                        version: payload.to_string(),
                        payload,
                    })
                })
                .collect())
        }

        async fn apply(
            &self,
            kind: merge::Kind,
            incoming: Vec<(String, Value)>,
            removed: &[String],
        ) -> Result<engine::Applied, SyncFailure> {
            Ok(engine::Applied {
                stored: store(&self.items, kind, incoming, removed),
                losers: Vec::new(),
            })
        }
    }

    /// The phone as Swift is to the bridge, sending to `computer`.
    struct Swift {
        expired: Mutex<Vec<String>>,
        items: Items,
        saved: Mutex<Option<String>>,
        computer: Arc<Computer>,
        /// The kinds the computer shares.
        shared: Vec<merge::Kind>,
    }

    #[async_trait::async_trait]
    impl PeerSyncDevice for Swift {
        async fn expired_dictations(&self) -> Result<Vec<String>, SyncFailure> {
            Ok(self.expired.lock().unwrap().clone())
        }

        async fn send(&self, body: String) -> Result<String, SyncFailure> {
            let body: Value = serde_json::from_str(&body).unwrap();
            assert_eq!(body["device"]["id"], "phone");
            let request: Request = serde_json::from_value(body["request"].clone()).unwrap();
            let mut ledger = self.computer.ledger.lock().unwrap().take().unwrap();
            let (answer, _) = ledger
                .answer(&*self.computer, "phone", request, &self.shared, now_ms())
                .await?;
            *self.computer.ledger.lock().unwrap() = Some(ledger);
            Ok(json!({ "device": { "id": "desk", "name": "Desk" }, "answer": answer }).to_string())
        }

        async fn save_ledger(&self, ledger: String) -> Result<(), SyncFailure> {
            *self.saved.lock().unwrap() = Some(ledger);
            Ok(())
        }

        async fn versions(&self, kind: SyncItemKind) -> Result<Vec<SyncItemVersion>, SyncFailure> {
            Ok(versions(&self.items, kind.into())
                .into_iter()
                .map(|(id, version)| SyncItemVersion { id, version })
                .collect())
        }

        async fn payloads(
            &self,
            kind: SyncItemKind,
            ids: Vec<String>,
        ) -> Result<Vec<SyncOutgoingItem>, SyncFailure> {
            let items = self.items.lock().unwrap();
            let kind = key(kind.into());
            Ok(ids
                .into_iter()
                .filter_map(|id| {
                    let payload = items.get(&(kind.clone(), id.clone()))?.to_string();
                    Some(SyncOutgoingItem {
                        id,
                        version: payload.clone(),
                        payload,
                    })
                })
                .collect())
        }

        async fn apply(
            &self,
            kind: SyncItemKind,
            incoming: Vec<SyncIncomingItem>,
            removed: Vec<String>,
        ) -> Result<SyncAppliedItems, SyncFailure> {
            let incoming = incoming
                .into_iter()
                .map(|item| (item.id, serde_json::from_str(&item.payload).unwrap()))
                .collect();
            let stored = store(&self.items, kind.into(), incoming, &removed);
            Ok(SyncAppliedItems {
                stored: stored
                    .into_iter()
                    .map(|(id, version)| SyncItemVersion { id, version })
                    .collect(),
                losers: Vec::new(),
            })
        }
    }

    fn item(kind: merge::Kind, id: &str, text: &str) -> ((String, String), Value) {
        ((key(kind), id.to_string()), json!({ "text": text }))
    }

    #[test]
    fn a_phone_and_a_computer_trade_changes_and_deletes_through_the_bridge() {
        let computer = Arc::new(Computer {
            items: Mutex::new(BTreeMap::from([
                item(merge::Kind::Note, "n1", "from the computer"),
                item(merge::Kind::Dictation, "d1", "keep on computer"),
                item(merge::Kind::Clipboard, "c1", "copied on the computer"),
            ])),
            ledger: Mutex::new(Some(Ledger::new("desk", "desk-epoch"))),
        });
        let phone = Arc::new(Swift {
            expired: Mutex::new(Vec::new()),
            items: Mutex::new(BTreeMap::from([item(
                merge::Kind::Shortcut,
                "s1",
                "from the phone",
            )])),
            saved: Mutex::new(None),
            computer: Arc::clone(&computer),
            shared: merge::Kind::PEER.to_vec(),
        });
        let hello = json!({ "id": "phone", "name": "iPhone", "kind": "phone" }).to_string();
        // The phone starts with Clipboard sharing off.
        let kinds = vec![
            SyncItemKind::Shortcut,
            SyncItemKind::Vocabulary,
            SyncItemKind::Note,
            SyncItemKind::Dictation,
        ];
        let sync = |ledger: String| {
            run(peer_sync_run(
                phone.clone(),
                ledger,
                "desk".into(),
                hello.clone(),
                kinds.clone(),
            ))
            .unwrap()
        };

        let outcome = sync(peer_sync_new_ledger("phone".into(), "phone-epoch".into()));
        assert!(outcome.applied && outcome.done);
        assert!(outcome.computer.unwrap().contains("Desk"));
        let phone_items = phone.items.lock().unwrap().clone();
        assert!(phone_items.contains_key(&(key(merge::Kind::Note), "n1".into())));
        assert!(!phone_items.contains_key(&(key(merge::Kind::Clipboard), "c1".into())));
        assert!(computer
            .items
            .lock()
            .unwrap()
            .contains_key(&(key(merge::Kind::Shortcut), "s1".into())));

        // A delete on the phone reaches the computer in the next sync, from
        // the ledger Swift kept.
        phone
            .items
            .lock()
            .unwrap()
            .remove(&(key(merge::Kind::Shortcut), "s1".into()));
        let saved = phone.saved.lock().unwrap().clone().unwrap();
        let outcome = sync(saved);
        assert!(outcome.done && !outcome.applied);
        assert!(!computer
            .items
            .lock()
            .unwrap()
            .contains_key(&(key(merge::Kind::Shortcut), "s1".into())));

        // Local expiry must never remove a computer's dictation or audio.
        let dictation = (key(merge::Kind::Dictation), "d1".into());
        assert!(phone.items.lock().unwrap().remove(&dictation).is_some());
        phone.expired.lock().unwrap().push("d1".into());
        let saved = phone.saved.lock().unwrap().clone().unwrap();
        sync(saved);
        assert!(computer.items.lock().unwrap().contains_key(&dictation));

        // Opting in picks up even copies made before the last sync.
        let saved = phone.saved.lock().unwrap().clone().unwrap();
        let mut opted_in = kinds.clone();
        opted_in.push(SyncItemKind::Clipboard);
        run(peer_sync_run(
            phone.clone(),
            saved,
            "desk".into(),
            hello,
            opted_in,
        ))
        .unwrap();
        assert!(phone
            .items
            .lock()
            .unwrap()
            .contains_key(&(key(merge::Kind::Clipboard), "c1".into())));

        // Forgetting the computer leaves a ledger that knows nothing of it.
        let saved = phone.saved.lock().unwrap().clone().unwrap();
        let forgotten = peer_sync_forget(saved, "desk".into()).unwrap();
        assert!(!forgotten.contains("desk-epoch"));
        assert_eq!(peer_sync_forget("not a ledger".into(), "desk".into()), None);
        run(peer_sync_refresh(
            phone.clone(),
            "broken".into(),
            "phone".into(),
            "fresh".into(),
        ))
        .unwrap();
        assert!(phone
            .saved
            .lock()
            .unwrap()
            .as_ref()
            .unwrap()
            .contains("fresh"));
    }
}

#[cfg(test)]
mod pairing_tests {
    use super::PhonePairing;
    use base64::Engine;
    use hmac::{Hmac, Mac};
    use sha2::Sha256;
    use spake2::{Ed25519Group, Identity, Password, Spake2};

    #[test]
    fn digits_and_certificate_must_both_match_the_desktop() {
        for (digits, fp, works) in [
            ("012345", 2, true),
            ("012346", 2, false),
            ("012345", 3, false),
        ] {
            let base64 = base64::engine::general_purpose::STANDARD;
            let phone = PhonePairing::new(digits.into());
            let (side, msg) = Spake2::<Ed25519Group>::start_b(
                &Password::new(b"012345"),
                &Identity::new(b"talkmate sync client"),
                &Identity::new(b"talkmate sync server"),
            );
            let key = side
                .finish(&base64.decode(phone.message()).unwrap())
                .unwrap();
            let proof = |side: &[u8]| {
                let mut mac = Hmac::<Sha256>::new_from_slice(&key).unwrap();
                mac.update(side);
                mac.update(&[2; 32]);
                base64.encode(mac.finalize().into_bytes())
            };
            let ours = phone
                .confirmation(base64.encode(msg), format!("{fp:02x}").repeat(32))
                .unwrap();
            assert_eq!(ours == proof(b"talkmate sync client confirms"), works);
            assert_eq!(
                phone.verified(proof(b"talkmate sync server confirms")),
                works
            );
            assert!(!phone.verified(proof(b"talkmate sync server confirms")));
        }
    }
}
