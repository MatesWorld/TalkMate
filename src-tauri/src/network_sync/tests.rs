//! Network sync end to end on this computer: real listeners, real TLS with
//! pinned keys, the real pairing exchanges, and the shared merge rules, with
//! each device's items kept in memory.

use std::sync::{Arc, Mutex, MutexGuard};

use super::client::{self, Failure};
use super::config::{MemoryVault, PeerKind};
use super::data::memory::Memory;
use super::data::Local;
use super::wire::{self, Hello, DEVICE_HEADER};
use super::*;
use crate::server_pin::KeyPin;
use talkmate_core::sync::peer::{Keeper, Ledger};

#[derive(Default)]
struct TestVault {
    inner: MemoryVault,
    fail_read: AtomicBool,
    fail_clear: AtomicBool,
}

impl Vault for TestVault {
    fn load(&self, name: &str) -> anyhow::Result<Option<String>> {
        anyhow::ensure!(!self.fail_read.load(Ordering::Relaxed), "unavailable");
        self.inner.load(name)
    }

    fn store(&self, name: &str, value: &str) -> anyhow::Result<()> {
        self.inner.store(name, value)
    }

    fn clear(&self, name: &str) -> anyhow::Result<()> {
        anyhow::ensure!(!self.fail_clear.load(Ordering::Relaxed), "unavailable");
        self.inner.clear(name)
    }
}

fn paired_device() -> PairedDevice {
    PairedDevice {
        id: "peer".into(),
        name: "Desk".into(),
        system: "Windows".into(),
        kind: PeerKind::Computer,
        fingerprint: Some(Fingerprint([1; 32])),
        port: 1,
        hosts: Vec::new(),
        removed_there: false,
        last_synced: Some(123),
    }
}

#[tokio::test]
async fn failed_pairing_changes_keep_the_old_record_and_key_across_restart() {
    let dir = tempfile::tempdir().unwrap();
    let vault = Arc::new(TestVault::default());
    let open = || NetworkSync::open(dir.path(), vault.clone(), "Laptop".into(), &[]);
    let sync = open();
    let slot = config::device_key("peer");
    let blocked = Config::file(dir.path()).with_extension("json.tmp");
    std::fs::create_dir(&blocked).unwrap();
    assert!(sync.add(paired_device(), "first", false).await.is_err());
    assert!(sync.config().devices.is_empty());
    assert!(sync.key("peer").unwrap().is_none());
    assert!(vault.load(&slot).unwrap().is_none());
    std::fs::remove_dir(&blocked).unwrap();
    sync.add(paired_device(), "old", false).await.unwrap();

    std::fs::create_dir(&blocked).unwrap();
    let mut replacement = paired_device();
    replacement.name = "Replacement".into();
    assert!(sync.add(replacement, "new", false).await.is_err());
    assert_eq!(vault.load(&slot).unwrap().as_deref(), Some("old"));
    assert!(sync.remove("peer").await.is_err());
    std::fs::remove_dir(&blocked).unwrap();
    vault.fail_clear.store(true, Ordering::Relaxed);
    assert!(sync.remove("peer").await.is_err());
    assert_eq!(sync.config().devices, [paired_device()]);
    assert!(sync.authenticate(Some("peer"), Some("old")).is_ok());
    let restarted = open();
    assert_eq!(restarted.config().devices, [paired_device()]);
    assert!(restarted.authenticate(Some("peer"), Some("old")).is_ok());
    vault.fail_clear.store(false, Ordering::Relaxed);
    restarted.remove("peer").await.unwrap();
    assert!(open().config().devices.is_empty());
    assert!(vault.load(&slot).unwrap().is_none());
}

#[tokio::test]
async fn a_missing_or_unreadable_key_overrides_the_last_success() {
    let dir = tempfile::tempdir().unwrap();
    let vault = Arc::new(TestVault::default());
    let open = || NetworkSync::open(dir.path(), vault.clone(), "Laptop".into(), &[]);
    let sync = open();
    sync.change(|config| config.enabled = true).unwrap();
    sync.add(paired_device(), "old", false).await.unwrap();
    let restarted = open();
    let data = Memory::default();
    vault.fail_read.store(true, Ordering::Relaxed);
    assert!(matches!(
        restarted.sync_with(&data, "peer").await,
        Err(Failure::Failed(_))
    ));
    assert_eq!(restarted.status().devices[0].state, DeviceState::Offline);
    vault.fail_read.store(false, Ordering::Relaxed);
    vault.clear(&config::device_key("peer")).unwrap();
    assert!(matches!(
        restarted.sync_with(&data, "peer").await,
        Err(Failure::Removed)
    ));
    assert_eq!(restarted.status().devices[0].state, DeviceState::Removed);
    assert_eq!(restarted.config().devices[0].last_synced, Some(123));
}

/// One computer with Network access on, answering on this computer only.
struct Node {
    sync: Arc<NetworkSync>,
    data: Memory,
    port: u16,
    _listener: server::Listener,
    _dir: tempfile::TempDir,
}

impl Node {
    async fn new(name: &str) -> Self {
        let dir = tempfile::tempdir().unwrap();
        let sync = Arc::new(NetworkSync::open(
            dir.path(),
            Arc::new(MemoryVault::default()),
            name.into(),
            &[],
        ));
        sync.set_enabled(true).unwrap();
        let data = Memory::default();
        let listener = server::listen(Arc::clone(&sync), data.clone(), 0)
            .await
            .unwrap();
        sync.set_listening(Some(listener.port), None);
        Self {
            sync,
            data,
            port: listener.port,
            _listener: listener,
            _dir: dir,
        }
    }

    fn id(&self) -> String {
        self.sync.config().device
    }

    /// Pairs with `other` by typing the six digits it shows.
    async fn pair_with(&self, other: &Node) -> Result<String, Failure> {
        let code = other.sync.create_code().unwrap();
        self.sync
            .pair_with(&["127.0.0.1".into()], other.port, &code.code)
            .await
    }

    async fn sync_with(&self, other: &Node) -> Result<(), Failure> {
        self.sync.sync_with(&self.data, &other.id()).await
    }

    fn base(&self) -> String {
        format!("https://127.0.0.1:{}", self.port)
    }

    /// A client that trusts only this node's key.
    fn pinned(&self) -> reqwest::Client {
        let fingerprint = self.sync.identity().unwrap().fingerprint;
        KeyPin::new(Some(fingerprint)).client().unwrap()
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn two_computers_pair_with_the_digits_and_sync_both_ways() {
    let (desk, laptop) = (Node::new("Desk").await, Node::new("Laptop").await);
    assert_eq!(laptop.pair_with(&desk).await.unwrap(), "Desk");
    // Both now list each other, as computers with each other's key.
    let on_desk = desk.sync.config().devices;
    let on_laptop = laptop.sync.config().devices;
    assert_eq!((on_desk.len(), on_laptop.len()), (1, 1));
    assert_eq!(on_desk[0].name, "Laptop");
    assert_eq!(on_desk[0].kind, PeerKind::Computer);
    assert_eq!(
        on_desk[0].fingerprint,
        Some(laptop.sync.identity().unwrap().fingerprint)
    );
    assert_eq!(
        on_laptop[0].fingerprint,
        Some(desk.sync.identity().unwrap().fingerprint)
    );
    // The code is used up.
    assert!(!desk.sync.status().pairing);

    desk.data.set(Kind::Shortcut, "s1", "from the desk");
    laptop.data.set(Kind::Note, "n1", "from the laptop");
    laptop.data.set(Kind::Dictation, "d1", "dictated");
    laptop.sync_with(&desk).await.unwrap();
    for node in [&desk, &laptop] {
        assert_eq!(node.data.all(Kind::Shortcut), ["s1=from the desk"]);
        assert_eq!(node.data.all(Kind::Note), ["n1=from the laptop"]);
        assert_eq!(node.data.all(Kind::Dictation), ["d1=dictated"]);
    }

    // Either computer can ask: edits and deletes travel the other way too.
    desk.data.set(Kind::Note, "n1", "edited on the desk");
    desk.data.delete(Kind::Shortcut, "s1");
    desk.sync_with(&laptop).await.unwrap();
    assert_eq!(laptop.data.all(Kind::Note), ["n1=edited on the desk"]);
    assert!(laptop.data.all(Kind::Shortcut).is_empty());
    let status = laptop.sync.status();
    assert_eq!(status.devices[0].state, DeviceState::UpToDate);
    assert!(status.devices[0].last_synced.is_some());
}

#[tokio::test(flavor = "multi_thread")]
async fn offline_list_recovery_survives_an_edit_and_another_restart() {
    let (desk, laptop) = (Node::new("Desk").await, Node::new("Laptop").await);
    laptop.pair_with(&desk).await.unwrap();
    desk.data.set(Kind::Shortcut, "a", "original");
    laptop.sync_with(&desk).await.unwrap();
    assert_eq!(laptop.data.all(Kind::Shortcut), ["a=original"]);
    laptop.sync.set_enabled(false).unwrap();

    let open = |missing: &[Kind]| {
        NetworkSync::open(
            laptop._dir.path(),
            Arc::clone(&laptop.sync.vault),
            "Laptop".into(),
            missing,
        )
    };
    laptop.data.delete(Kind::Shortcut, "a");
    let offline = open(&[Kind::Shortcut]);
    assert!(!offline.enabled());
    // The new item recreates the missing file. No exchange or refresh
    // takes place before the next launch.
    laptop.data.set(Kind::Shortcut, "b", "offline");
    drop(offline);
    let restarted = open(&[]);
    restarted.set_enabled(true).unwrap();
    restarted.sync_with(&laptop.data, &desk.id()).await.unwrap();
    for node in [&desk, &laptop] {
        assert_eq!(node.data.all(Kind::Shortcut), ["a=original", "b=offline"]);
    }
}

/// The ledger is written for every changed item, not for every exchange, and
/// a stop at any moment neither loses an edit nor brings back a deleted item.
#[tokio::test(flavor = "multi_thread")]
async fn a_restart_from_the_saved_ledger_keeps_every_edit_and_delete() {
    let (desk, laptop) = (Node::new("Desk").await, Node::new("Laptop").await);
    laptop.pair_with(&desk).await.unwrap();
    let file = laptop._dir.path().join(super::LEDGER_FILE);
    for id in ["a", "b"] {
        laptop.data.set(Kind::Note, id, "original");
    }
    laptop.sync_with(&desk).await.unwrap();
    let saved = std::fs::read(&file).unwrap();
    laptop.sync_with(&desk).await.unwrap();
    assert_eq!(std::fs::read(&file).unwrap(), saved);

    laptop.data.set(Kind::Note, "a", "edited");
    laptop.data.delete(Kind::Note, "b");
    laptop.sync_with(&desk).await.unwrap();
    assert_ne!(std::fs::read(&file).unwrap(), saved);
    laptop.sync.set_enabled(false).unwrap();

    // A save that never finished is not read.
    std::fs::write(file.with_extension("json.tmp"), "{\"device").unwrap();
    let restarted = NetworkSync::open(
        laptop._dir.path(),
        Arc::clone(&laptop.sync.vault),
        "Laptop".into(),
        &[],
    );
    restarted.set_enabled(true).unwrap();
    laptop.data.set(Kind::Note, "c", "new");
    restarted.sync_with(&laptop.data, &desk.id()).await.unwrap();
    for node in [&desk, &laptop] {
        assert_eq!(node.data.all(Kind::Note), ["a=edited", "c=new"]);
    }

    // The next save replaces what the last one left, in the shape every
    // version reads, and the older pretty-printed file still loads.
    assert!(!file.with_extension("json.tmp").exists());
    let ledger: Ledger = serde_json::from_slice(&std::fs::read(&file).unwrap()).unwrap();
    crate::stores::json_file::save(&ledger, &file).unwrap();
    let older: Ledger = serde_json::from_slice(&std::fs::read(&file).unwrap()).unwrap();
    assert_eq!(older, ledger);
}

#[tokio::test(flavor = "multi_thread")]
async fn a_ledger_that_cannot_be_saved_is_kept_and_saved_later() {
    let (desk, laptop) = (Node::new("Desk").await, Node::new("Laptop").await);
    laptop.pair_with(&desk).await.unwrap();
    let blocked = laptop
        ._dir
        .path()
        .join(super::LEDGER_FILE)
        .with_extension("json.tmp");
    std::fs::create_dir(&blocked).unwrap();
    laptop.data.set(Kind::Note, "a", "text");
    // Nothing is sent before it is recorded.
    assert!(laptop.sync_with(&desk).await.is_err());
    assert!(desk.data.all(Kind::Note).is_empty());
    std::fs::remove_dir(&blocked).unwrap();
    laptop.sync_with(&desk).await.unwrap();
    assert_eq!(desk.data.all(Kind::Note), ["a=text"]);
}

#[tokio::test(flavor = "multi_thread")]
async fn choices_mirror_in_both_directions_per_pair_even_after_offline_edits() {
    let (desk, laptop, other) = (
        Node::new("Desk").await,
        Node::new("Laptop").await,
        Node::new("Other").await,
    );
    laptop.pair_with(&desk).await.unwrap();
    other.pair_with(&desk).await.unwrap();
    desk.sync
        .set_choice(&laptop.id(), "clipboard", false)
        .unwrap();
    laptop.sync.set_choice(&desk.id(), "note", false).unwrap();
    desk.data.set(Kind::Clipboard, "c1", "copied");
    desk.data.set(Kind::Note, "n1", "private");
    laptop.sync_with(&desk).await.unwrap();
    for (a, b) in [(&desk, &laptop), (&laptop, &desk)] {
        let choices = a.sync.config().choices_for(&b.id());
        assert!(!choices.enabled("clipboard") && !choices.enabled("note"));
        assert!(choices.enabled("vocabulary"));
    }
    assert!(laptop.data.all(Kind::Clipboard).is_empty());
    assert!(laptop.data.all(Kind::Note).is_empty());
    other.sync_with(&desk).await.unwrap();
    assert_eq!(other.data.all(Kind::Clipboard), ["c1=copied"]);
    laptop
        .sync
        .set_choice(&desk.id(), "clipboard", true)
        .unwrap();
    laptop.sync_with(&desk).await.unwrap();
    assert_eq!(laptop.data.all(Kind::Clipboard), ["c1=copied"]);
    assert!(desk
        .sync
        .config()
        .choices_for(&laptop.id())
        .enabled("clipboard"));
}

#[tokio::test(flavor = "multi_thread")]
async fn a_wrong_code_pairs_nothing_and_ends_the_code() {
    let (desk, laptop) = (Node::new("Desk").await, Node::new("Laptop").await);
    let code = desk.sync.create_code().unwrap();
    let wrong = if code.code == "123456" {
        "654321"
    } else {
        "123456"
    };
    let failure = laptop
        .sync
        .pair_with(&["127.0.0.1".into()], desk.port, wrong)
        .await
        .unwrap_err();
    assert_eq!(failure.problem(), "wrong_code");
    assert!(desk.sync.config().devices.is_empty());
    assert!(laptop.sync.config().devices.is_empty());
    // The digits had one try: the right ones no longer work either.
    let again = laptop
        .sync
        .pair_with(&["127.0.0.1".into()], desk.port, &code.code)
        .await
        .unwrap_err();
    assert_eq!(again.problem(), "no_code");
    assert!(desk.sync.config().devices.is_empty());
}

#[tokio::test(flavor = "multi_thread")]
async fn requests_without_a_pairing_are_refused() {
    let (desk, laptop) = (Node::new("Desk").await, Node::new("Laptop").await);
    laptop.pair_with(&desk).await.unwrap();
    let client = desk.pinned();
    let public: serde_json::Value = client
        .get(format!("{}/peer/v1/hello", desk.base()))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(public, serde_json::json!({"id": desk.id()}));
    let body = serde_json::json!({
        "device": desk.sync.hello(),
        "request": { "kinds": ["note"], "epoch": "e", "since": 0, "after": 0, "upto": 0, "changes": [] }
    });
    let sync_url = format!("{}/peer/v1/sync", desk.base());
    // No key, a made-up device, and the right device with a wrong key.
    let attempts = [
        client.post(&sync_url).json(&body),
        client
            .post(&sync_url)
            .bearer_auth("guess")
            .header(DEVICE_HEADER, "someone")
            .json(&body),
        client
            .post(&sync_url)
            .bearer_auth("guess")
            .header(DEVICE_HEADER, laptop.id())
            .json(&body),
    ];
    for attempt in attempts {
        let response = attempt.send().await.unwrap();
        assert_eq!(response.status(), 401);
    }
    // Pairing with no code shown is refused too.
    let response = client
        .post(format!("{}/peer/v1/pair/link", desk.base()))
        .json(&serde_json::json!({ "secret": "x", "device": laptop.sync.hello() }))
        .send()
        .await
        .unwrap();
    assert_eq!(response.status(), 403);

    // A connection that does not show the pinned key fails before any request.
    let stranger = KeyPin::new(Some(laptop.sync.identity().unwrap().fingerprint))
        .client()
        .unwrap();
    assert!(stranger
        .get(format!("{}/peer/v1/hello", desk.base()))
        .send()
        .await
        .is_err());
}

/// An older version could keep a device paired with its sync switched off.
/// Such a device leaves the list for good at the first start, and is told.
#[tokio::test(flavor = "multi_thread")]
async fn a_device_an_older_version_switched_off_is_removed_on_both_sides() {
    let (desk, laptop, other) = (
        Node::new("Desk").await,
        Node::new("Laptop").await,
        Node::new("Other").await,
    );
    laptop.pair_with(&desk).await.unwrap();
    other.pair_with(&desk).await.unwrap();
    let file = config::Config::file(desk._dir.path());
    let mut saved: serde_json::Value = crate::stores::json_file::load_or(&file, "".into());
    saved["devices"][0]["sync"] = false.into();
    saved["devices"][1]["sync"] = true.into();
    crate::stores::json_file::save(&saved, &file).unwrap();

    let start = || {
        NetworkSync::open(
            desk._dir.path(),
            Arc::clone(&desk.sync.vault),
            "Desk".into(),
            &[],
        )
    };
    let updated = start();
    let listed = || start().config().devices;
    assert_eq!(updated.config().devices.len(), 1);
    assert_eq!(updated.config().devices[0].id, other.id());
    updated.forget_switched_off().await;
    let key = |node: &Node| desk.sync.vault.load(&config::device_key(&node.id()));
    assert_eq!(key(&laptop).unwrap(), None);
    assert!(key(&other).unwrap().is_some());

    // The laptop hears of it, and keeps nothing to sync with.
    for _ in 0..100 {
        if laptop.sync.config().devices[0].removed_there {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    }
    assert_eq!(laptop.sync.status().devices[0].state, DeviceState::Removed);
    assert!(!other.sync.config().devices[0].removed_there);
    // Once: the next start has nothing left to do.
    assert_eq!(listed().len(), 1);
    assert!(start().config().switched_off.is_empty());
}

#[tokio::test(flavor = "multi_thread")]
async fn removing_a_device_ends_its_access_on_both_sides() {
    let (desk, laptop) = (Node::new("Desk").await, Node::new("Laptop").await);
    laptop.pair_with(&desk).await.unwrap();
    laptop.sync_with(&desk).await.unwrap();
    let (device, key) = desk.sync.remove(&laptop.id()).await.unwrap().unwrap();
    client::forget(&device, &desk.id(), &key.unwrap()).await;
    assert!(desk.sync.config().devices.is_empty());
    // The laptop was told, and stops.
    assert!(laptop.sync.config().devices[0].removed_there);
    assert_eq!(laptop.sync.status().devices[0].state, DeviceState::Removed);
    laptop.sync_with(&desk).await.unwrap();

    // Not told (it was away): its next sync finds it was removed.
    let other = Node::new("Other").await;
    other.pair_with(&desk).await.unwrap();
    desk.sync.remove(&other.id()).await.unwrap();
    assert_eq!(other.sync_with(&desk).await, Err(Failure::Removed));
    assert!(other.sync.config().devices[0].removed_there);
}

#[tokio::test(flavor = "multi_thread")]
async fn with_network_access_off_nothing_answers() {
    let (desk, laptop) = (Node::new("Desk").await, Node::new("Laptop").await);
    laptop.pair_with(&desk).await.unwrap();
    desk.sync.set_enabled(false).unwrap();
    assert_eq!(laptop.sync.config().devices[0].hosts, ["127.0.0.1"]);
    assert!(matches!(
        laptop.sync_with(&desk).await,
        Err(Failure::Offline(_))
    ));
    assert!(desk.sync.create_code().is_err());
    desk.sync.set_enabled(true).unwrap();
    laptop.sync_with(&desk).await.unwrap();
}

/// The ledger of a phone, held as the iOS app holds it.
struct PhoneLedger(Mutex<Ledger>);

impl<'a> Keeper for &'a PhoneLedger {
    type Error = anyhow::Error;
    type Guard = MutexGuard<'a, Ledger>;

    async fn lock(&self) -> MutexGuard<'a, Ledger> {
        self.0.lock().unwrap()
    }

    async fn save(&self, ledger: &mut Ledger) -> anyhow::Result<()> {
        ledger.saved();
        Ok(())
    }
}

/// A phone pairs as the iOS app does: it scans the QR code, trusts only the
/// key in it, trades the code's secret for a Device Key, and syncs.
#[tokio::test(flavor = "multi_thread")]
async fn a_phone_pairs_with_the_qr_code_and_syncs() {
    let desk = Node::new("Desk").await;
    let code = desk.sync.create_code().unwrap();
    let link = code.link.strip_prefix("talkmate://sync?").unwrap();
    let field = |name: &str| {
        link.split('&')
            .find_map(|pair| pair.strip_prefix(&format!("{name}=")))
            .unwrap()
            .to_string()
    };
    let fingerprint: crate::server_pin::Fingerprint = field("fp").parse().unwrap();
    assert_eq!(fingerprint, desk.sync.identity().unwrap().fingerprint);
    assert_eq!(field("port"), desk.port.to_string());
    let client = KeyPin::new(Some(fingerprint)).client().unwrap();
    let phone = Hello {
        id: "phone-0123456789".into(),
        name: "Anshy's iPhone".into(),
        system: "iPhone".into(),
        kind: PeerKind::Phone,
        port: 0,
        hosts: Vec::new(),
        fingerprint: None,
        api: wire::API,
    };
    let pair = |secret: String| {
        client
            .post(format!("{}/peer/v1/pair/link", desk.base()))
            .json(&wire::PairLink {
                secret,
                fresh: false,
                model_device: Some("mobile-model-1".into()),
                device: phone.clone(),
            })
            .send()
    };
    assert_eq!(pair("wrong-secret".into()).await.unwrap().status(), 403);
    let linked: wire::PairLinked = pair(field("code")).await.unwrap().json().await.unwrap();
    assert!(linked.fresh);
    assert_eq!(linked.device.id, desk.id());
    let listed = desk.sync.config().devices;
    assert_eq!((listed.len(), listed[0].kind), (1, PeerKind::Phone));
    let shown = desk.sync.status().devices.remove(0);
    assert_eq!(shown.model_device.as_deref(), Some("mobile-model-1"));
    assert!(!shown.transcription);
    assert_eq!(shown.kinds, config::default_kinds());
    // The secret worked once.
    assert_eq!(pair(field("code")).await.unwrap().status(), 403);

    desk.data.set(Kind::Vocabulary, "v1", "Kubernetes");
    let items = Memory::default();
    items.set(Kind::Shortcut, "s1", "from the phone");
    let ledger = PhoneLedger(Mutex::new(Ledger::new(phone.id.clone(), "phone-epoch")));
    let line = client::PeerLink::new(
        client.clone(),
        desk.base(),
        phone.clone(),
        linked.key.clone(),
    );
    let mut keyboard = client::PeerLink::new(
        client.clone(),
        desk.base(),
        phone.clone(),
        linked.key.clone(),
    );
    keyboard.as_keyboard();
    desk.data.set(Kind::Dictation, "d1", "only in the app");
    items.set(Kind::Clipboard, "c1", "copied on iPad");
    desk.data.set(Kind::Clipboard, "c2", "copied on desktop");
    let typed = talkmate_core::sync::peer::sync::<Failure, _, _, _>(
        &&ledger,
        &keyboard,
        &Local(&items),
        &desk.id(),
        &config::default_kinds(),
        now_ms,
    )
    .await
    .unwrap();
    assert!(typed.done && typed.applied);
    assert!(items.all(Kind::Dictation).is_empty());
    for device in [&items, &desk.data] {
        assert_eq!(
            device.all(Kind::Clipboard),
            ["c1=copied on iPad", "c2=copied on desktop"]
        );
    }
    assert_eq!(items.all(Kind::Vocabulary), ["v1=Kubernetes"]);
    assert!(desk.sync.status().devices[0].last_synced.is_none());
    desk.sync.set_choice(&phone.id, "clipboard", false).unwrap();
    items.set(Kind::Clipboard, "c3", "private copy");
    // A keyboard whose cached settings are stale must respect the desktop's switch.
    talkmate_core::sync::peer::sync::<Failure, _, _, _>(
        &&ledger,
        &keyboard,
        &Local(&items),
        &desk.id(),
        &[Kind::Clipboard],
        now_ms,
    )
    .await
    .unwrap();
    assert_eq!(desk.data.all(Kind::Clipboard).len(), 2);
    let mut choices = config::Choices::from_kinds(&config::default_kinds());
    desk.sync
        .set_choice(&phone.id, "transcription", true)
        .unwrap();
    choices.set("note", false).unwrap();
    let agreed = line.settings(&choices).await.unwrap().unwrap();
    assert!(agreed.enabled("transcription"));
    assert!(!agreed.enabled("note"));
    assert!(!desk.sync.status().devices[0].kinds.contains(&Kind::Note));
    let kinds = agreed.synced();
    let synced = talkmate_core::sync::peer::sync::<Failure, _, _, _>(
        &&ledger,
        &line,
        &Local(&items),
        &desk.id(),
        &kinds,
        now_ms,
    )
    .await
    .unwrap();
    assert!(synced.done && synced.applied);
    assert!(desk.sync.config().devices[0].last_synced.is_none());
    assert_eq!(items.all(Kind::Dictation), ["d1=only in the app"]);
    line.received().await;
    assert!(desk.sync.config().devices[0].last_synced.is_some());
    assert_eq!(items.all(Kind::Vocabulary), ["v1=Kubernetes"]);
    assert_eq!(desk.data.all(Kind::Shortcut), ["s1=from the phone"]);

    // The Device Key is the phone's alone: another device id cannot use it.
    let borrowed = client
        .post(format!("{}/peer/v1/sync", desk.base()))
        .bearer_auth(&linked.key)
        .header(DEVICE_HEADER, "someone-else-123")
        .json(&serde_json::json!({}))
        .send()
        .await
        .unwrap();
    assert_eq!(borrowed.status(), 401);
}

#[tokio::test(flavor = "multi_thread")]
async fn a_phone_can_redeem_digits_once_and_receive_the_same_pairing_options() {
    use spake2::{Ed25519Group, Identity as Side, Password, Spake2};
    let desk = Node::new("Desk").await;
    let code = desk.sync.offer(Some("talkmate://pair?v=2".into())).unwrap();
    assert_eq!(desk.sync.active_digits().unwrap(), code.code);
    let fp = desk.sync.identity().unwrap().fingerprint;
    let (side, message) = Spake2::<Ed25519Group>::start_a(
        &Password::new(code.code.as_bytes()),
        &Side::new(pairing::CLIENT_SIDE),
        &Side::new(pairing::SERVER_SIDE),
    );
    let base64 = base64::engine::general_purpose::STANDARD;
    let start = desk
        .sync
        .pair_start(wire::PairStart {
            spake: base64.encode(message),
        })
        .unwrap();
    assert!(desk.sync.active_digits().is_err());
    let key = side.finish(&base64.decode(start.spake).unwrap()).unwrap();
    let mut phone = desk.sync.hello();
    phone.id = "phone-1234".into();
    phone.kind = PeerKind::Phone;
    phone.fingerprint = None;
    let finish = wire::PairFinish {
        fresh: false,
        session: start.session,
        confirm: base64.encode(pairing::confirmation(&key, pairing::CLIENT_CONFIRMS, &fp)),
        device: phone,
    };
    let url = format!("{}/peer/v1/pair/redeem", desk.base());
    let client = desk.pinned();
    let ticket: serde_json::Value = client
        .post(&url)
        .json(&finish)
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert!(pairing::confirmation_matches(
        &key,
        pairing::SERVER_CONFIRMS,
        &fp,
        &base64.decode(ticket["confirm"].as_str().unwrap()).unwrap()
    ));
    let link = ticket["link"].as_str().unwrap();
    assert_ne!(link, code.link);
    assert!(link.contains("&models=talkmate%3A%2F%2Fpair"));
    assert!(!client
        .post(url)
        .json(&finish)
        .send()
        .await
        .unwrap()
        .status()
        .is_success());
}

#[tokio::test]
async fn migrating_existing_devices_preserves_opt_outs_and_removal_clears_pair_settings() {
    let dir = tempfile::tempdir().unwrap();
    let vault = Arc::new(MemoryVault::default());
    let file = config::Config::file(dir.path());
    let mut saved = Config::default();
    saved.device = "desktop-local".into();
    saved.devices.push(paired_device());
    saved.kinds.retain(|k| *k != Kind::Clipboard);
    saved.save(&file).unwrap();
    let open = || NetworkSync::open(dir.path(), vault.clone(), "Desk".into(), &[]);
    let desk = open();
    let fresh = Choices::from_kinds(&config::default_kinds());
    assert!(!desk
        .merge_choices("peer", &fresh)
        .unwrap()
        .enabled("clipboard"));
    desk.set_choice("peer", "clipboard", true).unwrap();
    desk.set_choice("peer", "shortcut", false).unwrap();
    assert!(open().config().choices_for("peer").enabled("clipboard"));
    let mut conflicting = fresh;
    conflicting.set("clipboard", false).unwrap();
    let result = desk.merge_choices("peer", &conflicting).unwrap();
    assert!(!result.enabled("clipboard"));
    assert!(!result.enabled("shortcut"));
    desk.remove("peer").await.unwrap();
    assert!(!open().config().choices.contains_key("peer"));
    assert!(desk.merge_choices("peer", &result).is_err());
}

#[tokio::test]
async fn repairing_after_removal_on_either_side_starts_with_fresh_choices() {
    let desk = Node::new("Desk").await;
    for removed_here in [false, true] {
        desk.sync
            .replace_pairing(
                "peer",
                Some((paired_device(), "old", Some("old-model".into()))),
                false,
            )
            .await
            .unwrap();
        desk.sync.set_choice("peer", "transcription", true).unwrap();
        desk.sync.set_choice("peer", "note", false).unwrap();
        if !removed_here {
            desk.sync.forgotten(&paired_device()).unwrap();
        }
        desk.sync
            .replace_pairing("peer", Some((paired_device(), "new", None)), removed_here)
            .await
            .unwrap();
        let status = desk.sync.status().devices.remove(0);
        assert!(!status.transcription);
        assert_eq!(status.kinds, config::default_kinds());
        assert!(status.model_device.is_none());
    }
}

#[tokio::test]
async fn an_offline_removal_resets_both_computers_whichever_one_enters_the_code() {
    let (a, b) = (Node::new("A").await, Node::new("B").await);
    a.pair_with(&b).await.unwrap();
    for initiator_removed in [true, false] {
        a.sync.set_choice(&b.id(), "clipboard", false).unwrap();
        a.sync_with(&b).await.unwrap();
        assert!(!b.sync.config().choices_for(&a.id()).enabled("clipboard"));
        // Removing locally without sending the notification simulates an offline peer.
        a.sync.remove(&b.id()).await.unwrap();
        if initiator_removed {
            a.pair_with(&b).await.unwrap();
        } else {
            b.pair_with(&a).await.unwrap();
        }
        b.sync_with(&a).await.unwrap();
        assert!(a.sync.config().choices_for(&b.id()).enabled("clipboard"));
        assert!(b.sync.config().choices_for(&a.id()).enabled("clipboard"));
    }
}

#[tokio::test]
async fn exhausted_qr_attempts_report_failure_instead_of_success() {
    let desk = Node::new("Desk").await;
    desk.sync.create_code().unwrap();
    for _ in 0..3 {
        assert!(desk
            .sync
            .pair_link(wire::PairLink {
                fresh: true,
                secret: "wrong".into(),
                model_device: None,
                device: desk.sync.hello(),
            })
            .await
            .is_err());
    }
    assert!(!desk.sync.status().pairing);
    assert!(desk.sync.status().pairing_failed);
    assert!(desk.sync.status().devices.is_empty());
}
