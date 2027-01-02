//! Network sync: this computer and the user's other devices keep the same
//! Shortcuts, Vocabulary, notes, Recent Dictations and Clipboard history
//! according to the settings for each pair, over any network they share (Wi-Fi, a cable, a
//! VPN such as Tailscale), with no account and no cloud. Off until the user
//! turns on Network access in Settings › Devices.
//!
//! A device is paired once, with a Pairing Code (`pairing`). Every connection
//! after is TLS to a pinned key, and carries the pairing's Device Key. Each
//! side makes its own choice of what to share; only what both share travels.
//! Desktop peers also share attached screenshots. Recordings and keys stay local.
//!
//! - The merge rules live in `talkmate-core` (`sync::peer`), shared with iOS.
//! - `config` is what this computer keeps; secrets are in the keychain.
//! - `server` answers paired devices, `client` asks them.
//! - `discovery` finds computers on the local network and lists this
//!   computer's addresses for typing in elsewhere.

pub mod client;
pub mod config;
pub mod data;
pub mod discovery;
mod local;
pub mod pairing;
pub mod server;
pub mod wire;

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, Instant};

use base64::Engine;
use serde::Serialize;
use specta::Type;
use tauri::{AppHandle, Manager};
use tauri_specta::Event;

use crate::server_pin::Fingerprint;
use config::{Choices, Config, PairedDevice, PeerKind, Vault};
use data::{Data, Local};
use talkmate_core::sync::merge::Kind;
use talkmate_core::sync::peer::{self, Ledger};
use wire::Hello;

const LEDGER_FILE: &str = "network-sync-ledger.json";
/// The port this computer answers on, when it is free.
pub const DEFAULT_PORT: u16 = 47821;
/// How soon after a local change paired computers hear of it.
const CHANGE_DELAY: Duration = Duration::from_secs(2);
/// How often an idle computer syncs with each paired computer.
const PERIOD: Duration = Duration::from_secs(5 * 60);
/// How soon to try a computer again that did not answer, at first and at most.
const RETRY: Duration = Duration::from_secs(30);
const MOST_RETRY: Duration = Duration::from_secs(5 * 60);
/// How often to save how far two devices have read each other when no item
/// changed. After a crash they exchange at most this much again.
const PROGRESS_PERIOD: Duration = Duration::from_secs(30);

static WAKE: tokio::sync::Notify = tokio::sync::Notify::const_new();
static CHANGED: AtomicBool = AtomicBool::new(false);

/// Tells network sync that a synced item changed here. Cheap, and safe to
/// call from any thread, with Network access on or off.
pub fn changed() {
    CHANGED.store(true, Ordering::Release);
    WAKE.notify_one();
}

/// `N` random bytes from the system.
pub fn random<const N: usize>() -> anyhow::Result<[u8; N]> {
    let mut bytes = [0u8; N];
    getrandom::getrandom(&mut bytes).map_err(|error| anyhow::anyhow!("no randomness: {error}"))?;
    Ok(bytes)
}

/// A random id: 128 bits as 32 hex digits.
pub fn random_id() -> String {
    random::<16>()
        .map(|bytes| bytes.iter().map(|byte| format!("{byte:02x}")).collect())
        .unwrap_or_else(|_| uuid::Uuid::new_v4().simple().to_string())
}

fn now_ms() -> i64 {
    chrono::Utc::now().timestamp_millis()
}

/// How a paired device stands, as Settings shows it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Type)]
#[serde(rename_all = "snake_case")]
pub enum DeviceState {
    /// Not synced with yet since TalkMate started.
    Waiting,
    Syncing,
    UpToDate,
    /// It did not answer.
    Offline,
    /// An older TalkMate there has sync with this computer switched off.
    OffThere,
    /// It removed this computer, or no longer knows it.
    Removed,
}

/// A paired device, as Settings › Devices lists it.
#[derive(Debug, Clone, PartialEq, Serialize, Type)]
pub struct SyncDevice {
    pub id: String,
    pub name: String,
    pub system: String,
    pub kind: PeerKind,
    pub state: DeviceState,
    pub kinds: Vec<Kind>,
    pub transcription: bool,
    pub model_device: Option<String>,
    /// When the two last synced, in milliseconds since 1970.
    pub last_synced: Option<f64>,
}

/// A Pairing Code shown here.
#[derive(Debug, Clone, PartialEq, Serialize, Type)]
pub struct SyncCode {
    /// The six digits, for a computer.
    pub code: String,
    /// What a phone scans.
    pub link: String,
    pub expires_in: u32,
}

/// Everything Settings › Devices shows about network sync.
#[derive(Debug, Clone, PartialEq, Serialize, Type, Event)]
pub struct NetworkSyncStatus {
    /// Network access: whether other devices may reach this computer.
    pub enabled: bool,
    /// Whether this computer answers now. False while it starts, and when
    /// it could not (`problem`).
    pub listening: bool,
    pub problem: Option<String>,
    /// This computer's name, as other devices show it.
    pub name: String,
    /// Where another device can reach this computer: `address:port`.
    pub addresses: Vec<String>,
    /// The kinds this computer shares.
    pub kinds: Vec<Kind>,
    pub devices: Vec<SyncDevice>,
    /// Whether a Pairing Code is shown, and whether its digits still work.
    pub pairing: bool,
    pub pairing_digits: bool,
    pub pairing_failed: bool,
}

/// A refusal to send back to the asking device.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Refused {
    pub status: u16,
    pub problem: &'static str,
    pub message: String,
}

impl Refused {
    fn new(status: u16, problem: &'static str, message: impl Into<String>) -> Self {
        Self {
            status,
            problem,
            message: message.into(),
        }
    }

    fn failed(error: impl std::fmt::Display) -> Self {
        log::warn!("Network sync could not answer: {error}");
        Self::new(500, "failed", "this device could not do that")
    }
}

impl From<pairing::Refusal> for Refused {
    fn from(refusal: pairing::Refusal) -> Self {
        let message = match refusal {
            pairing::Refusal::NoCode => "no pairing code is shown there now",
            pairing::Refusal::Used => "that code was already tried; show a new one",
            pairing::Refusal::Wrong => "that code is not the one shown",
        };
        Self::new(403, refusal.problem(), message)
    }
}

/// This computer's TLS identity: the key its paired devices pin.
pub struct Identity {
    pub fingerprint: Fingerprint,
    pub tls: Arc<rustls::ServerConfig>,
}

impl Identity {
    /// The identity kept in `vault`, made on first use.
    fn load(vault: &dyn Vault) -> anyhow::Result<Self> {
        let key = match vault.load(config::IDENTITY)? {
            Some(pem) => rcgen::KeyPair::from_pem(&pem)?,
            None => {
                let key = rcgen::KeyPair::generate()?;
                vault.store(config::IDENTITY, &key.serialize_pem())?;
                key
            }
        };
        let certificate =
            rcgen::CertificateParams::new(vec!["talkmate".to_string()])?.self_signed(&key)?;
        let fingerprint = Fingerprint::of(certificate.der())
            .ok_or_else(|| anyhow::anyhow!("the new certificate could not be read"))?;
        let tls = rustls::ServerConfig::builder_with_provider(Arc::new(
            rustls::crypto::ring::default_provider(),
        ))
        .with_safe_default_protocol_versions()?
        .with_no_client_auth()
        .with_single_cert(
            vec![certificate.der().clone()],
            rustls::pki_types::PrivateKeyDer::try_from(key.serialize_der())
                .map_err(|error| anyhow::anyhow!(error))?,
        )?;
        Ok(Self {
            fingerprint,
            tls: Arc::new(tls),
        })
    }
}

/// Network sync's state, shared by the listener, the loop and the commands.
pub struct NetworkSync {
    dir: PathBuf,
    vault: Arc<dyn Vault>,
    config: Mutex<Config>,
    /// Invalidate pending exchanges whenever a user changes consent.
    permissions: tokio::sync::watch::Sender<()>,
    ledger: tokio::sync::Mutex<Ledger>,
    ledger_saved: Mutex<Option<Instant>>,
    code: Mutex<Option<pairing::Code>>,
    pairing_failed: AtomicBool,
    identity: Mutex<Option<Arc<Identity>>>,
    /// Device Keys read from the vault, by device.
    keys: Mutex<HashMap<String, String>>,
    /// How each device stands since TalkMate started.
    states: Mutex<HashMap<String, DeviceState>>,
    /// The port answered on, or why not.
    listening: Mutex<(Option<u16>, Option<String>)>,
    /// What to do when the status changes: the app shows it.
    on_change: Mutex<Option<Arc<dyn Fn() + Send + Sync>>>,
    /// The name this computer shows.
    name: String,
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

impl NetworkSync {
    /// Loads what this computer keeps in `dir`, its app data folder.
    pub fn open(dir: &Path, vault: Arc<dyn Vault>, name: String, missing_lists: &[Kind]) -> Self {
        let config = Config::load(&Config::file(dir));
        let mut saved = crate::stores::json_file::load_or(&dir.join(LEDGER_FILE), None)
            .filter(|ledger: &Ledger| ledger.device() == config.device);
        if let Some(ledger) = &mut saved {
            for &kind in missing_lists {
                ledger.recover_missing(kind);
            }
            // An offline edit can recreate the file before the next sync.
            // A restart must still know to fetch the older items from peers.
            if ledger.must_save() {
                match crate::stores::json_file::save_compact(ledger, &dir.join(LEDGER_FILE)) {
                    Ok(()) => ledger.saved(),
                    Err(error) => {
                        log::warn!("Network sync could not save list recovery: {error:#}")
                    }
                }
            }
        }
        let ledger = saved.unwrap_or_else(|| Ledger::new(config.device.clone(), random_id()));
        let sync = Self {
            dir: dir.to_path_buf(),
            vault,
            config: Mutex::new(config),
            permissions: tokio::sync::watch::channel(()).0,
            ledger: tokio::sync::Mutex::new(ledger),
            ledger_saved: Mutex::new(None),
            code: Mutex::new(None),
            pairing_failed: AtomicBool::new(false),
            identity: Mutex::new(None),
            keys: Mutex::new(HashMap::new()),
            states: Mutex::new(HashMap::new()),
            listening: Mutex::new((None, None)),
            on_change: Mutex::new(None),
            name,
        };
        if let Err(error) = sync.save() {
            log::warn!("Network sync could not save its settings: {error:#}");
        }
        sync
    }

    pub fn on_change(&self, action: impl Fn() + Send + Sync + 'static) {
        *lock(&self.on_change) = Some(Arc::new(action));
    }

    fn notify(&self) {
        let action = lock(&self.on_change).clone();
        if let Some(action) = action {
            action();
        }
    }

    fn save(&self) -> anyhow::Result<()> {
        lock(&self.config).save(&Config::file(&self.dir))
    }

    /// Changes the config and saves it.
    fn change<T>(&self, edit: impl FnOnce(&mut Config) -> T) -> anyhow::Result<T> {
        let mut config = lock(&self.config);
        let mut next = config.clone();
        let result = edit(&mut next);
        next.save(&Config::file(&self.dir))?;
        *config = next;
        Ok(result)
    }

    pub fn enabled(&self) -> bool {
        lock(&self.config).enabled
    }

    pub fn config(&self) -> Config {
        lock(&self.config).clone()
    }

    pub fn identity(&self) -> anyhow::Result<Arc<Identity>> {
        let mut identity = lock(&self.identity);
        if let Some(identity) = identity.as_ref() {
            return Ok(Arc::clone(identity));
        }
        let loaded = Arc::new(Identity::load(self.vault.as_ref())?);
        *identity = Some(Arc::clone(&loaded));
        Ok(loaded)
    }

    fn set_state(&self, id: &str, state: DeviceState) {
        let changed = lock(&self.states).insert(id.to_string(), state) != Some(state);
        if changed {
            self.notify();
        }
    }

    pub fn set_listening(&self, port: Option<u16>, problem: Option<String>) {
        *lock(&self.listening) = (port, problem);
        if let Some(port) = port {
            if let Err(error) = self.change(|config| config.port = port) {
                log::warn!("Network sync could not save its port: {error:#}");
            }
        }
        self.notify();
    }

    pub fn port(&self) -> Option<u16> {
        lock(&self.listening).0
    }

    /// Who this computer is, as it tells paired devices.
    pub fn hello(&self) -> Hello {
        let config = lock(&self.config);
        let port = self.port().unwrap_or(config.port);
        Hello {
            id: config.device.clone(),
            name: self.name.clone(),
            system: crate::paired_computer::this_system().to_string(),
            kind: PeerKind::Computer,
            port,
            hosts: discovery::addresses(),
            fingerprint: lock(&self.identity)
                .as_ref()
                .map(|identity| identity.fingerprint),
            api: wire::API,
        }
    }

    pub fn status(&self) -> NetworkSyncStatus {
        let config = self.config();
        let (port, problem) = lock(&self.listening).clone();
        let states = lock(&self.states).clone();
        let now = Instant::now();
        let code = lock(&self.code);
        let code = code.as_ref().filter(|code| code.live(now));
        NetworkSyncStatus {
            enabled: config.enabled,
            listening: config.enabled && port.is_some(),
            problem: if config.enabled { problem } else { None },
            name: self.name.clone(),
            addresses: match port {
                Some(port) if config.enabled => discovery::addresses()
                    .into_iter()
                    .map(|host| format!("{host}:{port}"))
                    .collect(),
                _ => Vec::new(),
            },
            kinds: config.shared(),
            devices: config
                .devices
                .iter()
                .map(|device| SyncDevice {
                    id: device.id.clone(),
                    name: device.name.clone(),
                    system: device.system.clone(),
                    kind: device.kind,
                    kinds: config
                        .choices_for(&device.id)
                        .synced()
                        .into_iter()
                        .filter(|k| k.screenshot_owner().is_none())
                        .collect(),
                    transcription: config
                        .choices_for(&device.id)
                        .enabled(config::TRANSCRIPTION),
                    model_device: config.model_devices.get(&device.id).cloned(),
                    state: if device.removed_there {
                        DeviceState::Removed
                    } else {
                        states
                            .get(&device.id)
                            .copied()
                            .unwrap_or(if device.last_synced.is_some() {
                                DeviceState::UpToDate
                            } else {
                                DeviceState::Waiting
                            })
                    },
                    last_synced: device.last_synced.map(|time| time as f64),
                })
                .collect(),
            pairing: code.is_some(),
            pairing_digits: code.is_some_and(|code| code.digits_live(now)),
            pairing_failed: self.pairing_failed.load(Ordering::Acquire),
        }
    }

    /// Turns Network access on or off. Off, nothing answers and nothing is
    /// sent; the pairings stay for when it is on again.
    pub fn set_enabled(&self, on: bool) -> anyhow::Result<()> {
        if on {
            // Made now, so a failure shows before anything listens.
            self.identity()?;
        } else {
            *lock(&self.code) = None;
        }
        self.change(|config| config.enabled = on)?;
        self.permissions.send_replace(());
        self.notify();
        WAKE.notify_one();
        Ok(())
    }

    pub fn set_choice(&self, id: &str, field: &str, on: bool) -> anyhow::Result<()> {
        self.change(|config| {
            anyhow::ensure!(config.device(id).is_some(), "device not paired");
            let mut choices = config.choices_for(id);
            choices.set(field, on)?;
            config.choices.insert(id.into(), choices);
            Ok::<_, anyhow::Error>(())
        })??;
        self.permissions.send_replace(());
        self.notify();
        changed();
        Ok(())
    }

    fn merge_choices(&self, id: &str, remote: &Choices) -> anyhow::Result<Choices> {
        let (choices, edited) = {
            let mut config = lock(&self.config);
            anyhow::ensure!(
                config.device(id).is_some_and(|d| !d.removed_there),
                "device not paired"
            );
            let mut choices = config.choices_for(id);
            choices.merge(remote);
            let edited = config.choices.get(id) != Some(&choices);
            if edited {
                let mut next = config.clone();
                next.choices.insert(id.into(), choices.clone());
                next.save(&Config::file(&self.dir))?;
                *config = next;
            }
            (choices, edited)
        };
        if edited {
            self.notify();
        }
        Ok(choices)
    }

    fn key(&self, id: &str) -> anyhow::Result<Option<String>> {
        let mut keys = lock(&self.keys);
        if let Some(key) = keys.get(id) {
            return Ok(Some(key.clone()));
        }
        let key = self.vault.load(&config::device_key(id))?;
        if let Some(key) = &key {
            keys.insert(id.to_string(), key.clone());
        }
        Ok(key)
    }

    fn needs_fresh_pairing(old: Option<&PairedDevice>, fingerprint: Option<Fingerprint>) -> bool {
        old.is_none_or(|device| device.removed_there || device.fingerprint != fingerprint)
    }

    /// Reset progress first: replaying a page is safe, keeping a new key
    /// with an old device record is not. Serialize with incoming exchanges.
    async fn replace_pairing(
        &self,
        id: &str,
        pairing: Option<(PairedDevice, &str, Option<String>)>,
        fresh: bool,
    ) -> anyhow::Result<Option<(PairedDevice, Option<String>)>> {
        let mut ledger = self.ledger.lock().await;
        let mut config = lock(&self.config);
        let mut keys = lock(&self.keys);
        let slot = config::device_key(id);
        let previous = self.vault.load(&slot)?;
        let mut next = config.clone();
        let old = next.device(id).cloned();
        next.devices.retain(|device| device.id != id);
        if pairing.is_none() {
            next.choices.remove(id);
            next.model_devices.remove(id);
        } else if fresh
            || Self::needs_fresh_pairing(
                old.as_ref(),
                pairing.as_ref().and_then(|(new, _, _)| new.fingerprint),
            )
        {
            next.model_devices.remove(id);
            next.choices
                .insert(id.into(), Choices::from_kinds(&config::default_kinds()));
        }
        let key = pairing.map(|(device, key, model)| {
            if let Some(model) = model {
                next.model_devices.insert(id.into(), model);
            }
            next.devices.push(device);
            key
        });

        ledger.forget_peer(id);
        self.save_ledger(&mut ledger)?;
        let write_key = |key: Option<&str>| match key {
            Some(key) => self.vault.store(&slot, key),
            None => self.vault.clear(&slot),
        };
        write_key(key)?;
        if let Err(error) = next.save(&Config::file(&self.dir)) {
            if let Err(restore) = write_key(previous.as_deref()) {
                keys.remove(id);
                anyhow::bail!("{error:#}. Could not restore the device key: {restore:#}");
            }
            return Err(error);
        }
        *config = next;
        keys.remove(id);
        if let Some(key) = key {
            keys.insert(id.to_string(), key.to_string());
        }
        self.permissions.send_replace(());
        lock(&self.states).remove(id);
        Ok(old.map(|device| (device, previous)))
    }

    /// Keeps a new pairing, replacing one made before.
    async fn add(&self, device: PairedDevice, key: &str, fresh: bool) -> anyhow::Result<bool> {
        let id = device.id.clone();
        let fingerprint = device.fingerprint;
        let previous = self
            .replace_pairing(&id, Some((device, key, None)), fresh)
            .await?;
        self.notify();
        changed();
        Ok(fresh || Self::needs_fresh_pairing(previous.as_ref().map(|(old, _)| old), fingerprint))
    }

    /// Forgets a paired device here and returns it, to tell it.
    pub async fn remove(&self, id: &str) -> anyhow::Result<Option<(PairedDevice, Option<String>)>> {
        let removed = self.replace_pairing(id, None, false).await?;
        self.notify();
        Ok(removed)
    }

    /// Forgets the devices an older version kept paired but switched off,
    /// and tells each, as [`NetworkSync::remove`] and its command do. They
    /// left the list when it was read. With Network access off none is told:
    /// it finds out when it next asks.
    async fn forget_switched_off(&self) {
        let devices = std::mem::take(&mut lock(&self.config).switched_off);
        let me = self.config().device;
        for device in devices {
            let key = self.key(&device.id).ok().flatten();
            if let Err(error) = self.remove(&device.id).await {
                log::warn!("Network sync could not forget a device: {error:#}");
            }
            let Some(key) = key.filter(|_| self.enabled() && !device.removed_there) else {
                continue;
            };
            let me = me.clone();
            tokio::spawn(async move { client::forget(&device, &me, &key).await });
        }
    }

    fn save_ledger(&self, ledger: &mut Ledger) -> anyhow::Result<()> {
        let mut saved = lock(&self.ledger_saved);
        if ledger.must_save()
            || ledger.changed() && saved.is_none_or(|at| at.elapsed() >= PROGRESS_PERIOD)
        {
            crate::stores::json_file::save_compact(&*ledger, &self.dir.join(LEDGER_FILE))?;
            ledger.saved();
            *saved = Some(Instant::now());
        }
        Ok(())
    }

    #[cfg(test)]
    pub fn create_code(&self) -> anyhow::Result<SyncCode> {
        self.offer(None)
    }

    /// Shows one code and keeps its optional model ticket only until expiry.
    pub fn offer(&self, model_link: Option<String>) -> anyhow::Result<SyncCode> {
        if !self.enabled() || self.port().is_none() {
            anyhow::bail!("turn on Network access first");
        }
        self.identity()?;
        let now = Instant::now();
        let mut code = pairing::Code::new(now)?;
        code.model_link = model_link;
        let shown = SyncCode {
            code: code.digits.clone(),
            link: wire::link(&code.secret, &self.hello(), code.model_link.as_deref()),
            expires_in: code.expires_in(now),
        };
        self.pairing_failed.store(false, Ordering::Release);
        *lock(&self.code) = Some(code);
        self.notify();
        Ok(shown)
    }

    pub fn active_digits(&self) -> anyhow::Result<String> {
        lock(&self.code)
            .as_ref()
            .filter(|code| code.digits_live(Instant::now()))
            .map(|code| code.digits.clone())
            .ok_or_else(|| anyhow::anyhow!("That code has expired"))
    }

    pub fn cancel_code(&self) {
        if lock(&self.code).take().is_some() {
            self.notify();
        }
    }

    // What this computer answers (`server.rs` carries it over HTTPS).

    /// `POST /peer/v1/pair/start`.
    pub fn pair_start(&self, start: wire::PairStart) -> Result<wire::PairStarted, Refused> {
        let base64 = base64::engine::general_purpose::STANDARD;
        let theirs = base64
            .decode(&start.spake)
            .map_err(|_| Refused::new(400, "bad_request", "unreadable pairing message"))?;
        let mut code = lock(&self.code);
        let Some(live) = code.as_mut() else {
            return Err(pairing::Refusal::NoCode.into());
        };
        let started = live.start(&theirs, Instant::now());
        drop(code);
        self.notify();
        let (session, message) = started?;
        Ok(wire::PairStarted {
            session,
            spake: base64.encode(message),
        })
    }

    /// A phone entering digits proves the same code as a desktop client.
    /// Give it a fresh one-use QR ticket on the confirmed TLS connection.
    /// The following /pair/link consumes that ticket just like a camera scan.
    pub fn redeem(&self, finish: wire::PairFinish) -> Result<serde_json::Value, Refused> {
        let identity = self.identity().map_err(Refused::failed)?;
        let hello = self.hello();
        let base64 = base64::engine::general_purpose::STANDARD;
        let mut slot = lock(&self.code);
        let code = slot.as_mut().ok_or(pairing::Refusal::NoCode)?;
        let key = code.finish(&finish.session, Instant::now())?;
        let confirm = base64.decode(finish.confirm).unwrap_or_default();
        if finish.device.kind != PeerKind::Phone
            || !pairing::confirmation_matches(
                &key,
                pairing::CLIENT_CONFIRMS,
                &identity.fingerprint,
                &confirm,
            )
        {
            self.pairing_failed.store(true, Ordering::Release);
            *slot = None;
            drop(slot);
            self.notify();
            return Err(pairing::Refusal::Wrong.into());
        }
        code.secret = base64::engine::general_purpose::URL_SAFE_NO_PAD
            .encode(random::<16>().map_err(Refused::failed)?);
        Ok(serde_json::json!({
            "confirm": base64.encode(pairing::confirmation(&key, pairing::SERVER_CONFIRMS, &identity.fingerprint)),
            "link": wire::link(&code.secret, &hello, code.model_link.as_deref())
        }))
    }

    /// `POST /peer/v1/pair/finish`: a computer that proves it knew the code
    /// is paired, and gets this computer's proof back.
    pub async fn pair_finish(
        &self,
        finish: wire::PairFinish,
        remote: Option<String>,
    ) -> Result<wire::PairFinished, Refused> {
        let base64 = base64::engine::general_purpose::STANDARD;
        let identity = self.identity().map_err(Refused::failed)?;
        let key = {
            let mut code = lock(&self.code);
            let live = code.as_mut().ok_or(pairing::Refusal::NoCode)?;
            let key = live.finish(&finish.session, Instant::now())?;
            *code = None;
            key
        };
        let confirm = base64
            .decode(&finish.confirm)
            .map_err(|_| Refused::new(400, "bad_request", "unreadable confirmation"))?;
        // The asking computer proves it knew the code and saw this
        // computer's key: no one sits between them.
        if !pairing::confirmation_matches(
            &key,
            pairing::CLIENT_CONFIRMS,
            &identity.fingerprint,
            &confirm,
        ) {
            self.pairing_failed.store(true, Ordering::Release);
            self.notify();
            return Err(pairing::Refusal::Wrong.into());
        }
        let hello = finish.device;
        let (Some(fingerprint), true) = (
            hello.fingerprint,
            valid_peer(&hello)
                && hello.kind == PeerKind::Computer
                && hello.id != self.config().device,
        ) else {
            return Err(Refused::new(
                400,
                "bad_request",
                "that computer did not say where it answers",
            ));
        };
        let mut device = PairedDevice {
            id: hello.id.clone(),
            name: hello.name.clone(),
            system: hello.system.clone(),
            kind: PeerKind::Computer,
            fingerprint: Some(fingerprint),
            port: hello.port,
            hosts: Vec::new(),
            removed_there: false,
            last_synced: None,
        };
        device.learn(&hello.hosts);
        device.learn(&remote.into_iter().collect::<Vec<_>>());
        let device_key = pairing::device_key(&key, &identity.fingerprint);
        let fresh = self
            .add(device, &device_key, finish.fresh)
            .await
            .map_err(Refused::failed)?;
        log::info!("{} is paired for network sync", hello.name);
        Ok(wire::PairFinished {
            fresh,
            confirm: base64.encode(pairing::confirmation(
                &key,
                pairing::SERVER_CONFIRMS,
                &identity.fingerprint,
            )),
            device: self.hello(),
        })
    }

    /// `POST /peer/v1/pair/link`: a phone that scanned the QR code.
    pub async fn pair_link(&self, link: wire::PairLink) -> Result<wire::PairLinked, Refused> {
        {
            let mut code = lock(&self.code);
            let live = code.as_mut().ok_or(pairing::Refusal::NoCode)?;
            let now = Instant::now();
            let checked = live.check_secret(&link.secret, now);
            if checked.is_ok() {
                *code = None;
            } else if !live.live(now) {
                self.pairing_failed.store(true, Ordering::Release);
                *code = None;
            }
            drop(code);
            if checked.is_err() {
                self.notify();
            }
            checked?;
        }
        let hello = link.device;
        if !valid_peer(&hello) || hello.kind != PeerKind::Phone || hello.id == self.config().device
        {
            return Err(Refused::new(
                400,
                "bad_request",
                "that device did not say who it is",
            ));
        }
        let key = pairing::new_device_key().map_err(Refused::failed)?;
        let device = PairedDevice {
            id: hello.id.clone(),
            name: hello.name.clone(),
            system: hello.system.clone(),
            kind: hello.kind,
            fingerprint: None,
            port: 0,
            hosts: Vec::new(),
            removed_there: false,
            last_synced: None,
        };
        let model = link.model_device.filter(|m| {
            !m.is_empty()
                && m.len() <= 128
                && m.bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
        });
        let old = self
            .replace_pairing(&hello.id, Some((device, &key, model)), link.fresh)
            .await
            .map_err(Refused::failed)?;
        self.notify();
        changed();
        log::info!("{} is paired for network sync", hello.name);
        let _ = self.identity();
        let fresh =
            link.fresh || Self::needs_fresh_pairing(old.as_ref().map(|(device, _)| device), None);
        Ok(wire::PairLinked {
            key,
            device: self.hello(),
            fresh,
        })
    }

    /// The paired device a request comes from: its id and Device Key must
    /// match a pairing kept here.
    pub fn authenticate(
        &self,
        id: Option<&str>,
        key: Option<&str>,
    ) -> Result<PairedDevice, Refused> {
        let unknown = || {
            Refused::new(
                401,
                "unknown_device",
                "this device is not paired with that one",
            )
        };
        let (Some(id), Some(key)) = (id, key) else {
            return Err(unknown());
        };
        let device = lock(&self.config)
            .device(id)
            .filter(|device| !device.removed_there)
            .cloned()
            .ok_or_else(unknown)?;
        let kept = self.key(id).map_err(Refused::failed)?.ok_or_else(unknown)?;
        if !pairing::same(kept.as_bytes(), key.as_bytes()) {
            return Err(unknown());
        }
        Ok(device)
    }

    /// `POST /peer/v1/sync`: one exchange with a paired device.
    pub async fn answer<D: Data>(
        &self,
        data: &D,
        id: &str,
        key: &str,
        body: wire::SyncBody,
        remote: Option<String>,
        receipt: Option<&str>,
    ) -> Result<wire::SyncReply, Refused> {
        let mut ledger = self.ledger.lock().await;
        let device = self.authenticate(Some(id), Some(key))?;
        if !self.enabled() {
            return Err(Refused::new(
                403,
                "sync_off",
                "sync with this device is off there",
            ));
        }
        if body.device.id != id || body.device.kind != device.kind {
            return Err(Refused::new(
                400,
                "bad_request",
                "device does not match the pairing",
            ));
        }
        let mut kinds = lock(&self.config).choices_for(id).synced();
        let keyboard = receipt == Some("keyboard");
        if keyboard {
            kinds
                .retain(|kind| matches!(kind, Kind::Shortcut | Kind::Vocabulary | Kind::Clipboard));
        }
        let offer = body.request.offer;
        let (answer, touched) = {
            let answered = ledger
                .answer(&Local(data), &device.id, body.request, &kinds, now_ms())
                .await
                .map_err(Refused::failed)?;
            self.save_ledger(&mut ledger).map_err(Refused::failed)?;
            answered
        };
        drop(ledger);
        if keyboard && touched {
            changed();
        }
        if offer || keyboard {
            return Ok(wire::SyncReply {
                device: self.hello(),
                answer,
            });
        }
        let hello = body.device;
        let saved = self.change(|config| {
            if let Some(kept) = config.device_mut(&device.id) {
                if !hello.name.trim().is_empty() {
                    kept.name = hello.name.trim().chars().take(64).collect();
                }
                if kept.kind == PeerKind::Computer {
                    kept.learn(&hello.hosts);
                    kept.learn(&remote.into_iter().collect::<Vec<_>>());
                    if hello.port != 0 {
                        kept.port = hello.port;
                    }
                }
                kept.removed_there = false;
                if receipt.is_none() {
                    kept.last_synced = Some(now_ms());
                }
            }
        });
        if let Err(error) = saved {
            log::warn!("Network sync could not save a device: {error:#}");
        }
        self.set_state(
            &device.id,
            if receipt.is_some() {
                DeviceState::Waiting
            } else {
                DeviceState::UpToDate
            },
        );
        self.notify();
        if touched {
            // Passed on to the other paired computers.
            changed();
        }
        Ok(wire::SyncReply {
            device: self.hello(),
            answer,
        })
    }

    fn received(&self, id: &str) -> Result<(), Refused> {
        self.change(|config| {
            if let Some(peer) = config.device_mut(id) {
                peer.last_synced = Some(now_ms());
            }
        })
        .map_err(Refused::failed)?;
        self.set_state(id, DeviceState::UpToDate);
        self.notify();
        Ok(())
    }

    /// `POST /peer/v1/forget`: the device removed this one.
    pub fn forgotten(&self, device: &PairedDevice) -> Result<(), Refused> {
        let removed = self.change(|config| {
            if let Some(kept) = config.device_mut(&device.id) {
                kept.removed_there = true;
            }
        });
        removed.map_err(Refused::failed)?;
        self.permissions.send_replace(());
        let _ = self.vault.clear(&config::device_key(&device.id));
        lock(&self.keys).remove(&device.id);
        self.notify();
        log::info!("{} removed this computer from its devices", device.name);
        Ok(())
    }

    // What this computer asks (`client.rs` carries it over HTTPS).

    /// Pairs with the computer at one of `hosts` with the six digits it shows.
    pub async fn pair_with(
        &self,
        hosts: &[String],
        port: u16,
        digits: &str,
    ) -> Result<String, client::Failure> {
        if !self.enabled() || self.port().is_none() {
            return Err(client::Failure::Failed(
                "turn on Network access first".into(),
            ));
        }
        self.identity()
            .map_err(|error| client::Failure::Failed(error.to_string()))?;
        let me = self.hello();
        let digits: String = digits.chars().filter(char::is_ascii_digit).collect();
        let mut last = client::Failure::Offline("no address to try".into());
        for host in hosts {
            match client::pair(host, port, &digits, &me, &self.config().devices).await {
                Ok(paired) => {
                    if paired.hello.id == me.id
                        || !valid_peer(&paired.hello)
                        || paired.hello.kind != PeerKind::Computer
                        || paired.hello.fingerprint != Some(paired.fingerprint)
                    {
                        return Err(client::Failure::Failed("invalid pairing identity".into()));
                    }
                    let mut device = PairedDevice {
                        id: paired.hello.id.clone(),
                        name: paired.hello.name.clone(),
                        system: paired.hello.system.clone(),
                        kind: PeerKind::Computer,
                        fingerprint: Some(paired.fingerprint),
                        port: paired.hello.port,
                        hosts: Vec::new(),
                        removed_there: false,
                        last_synced: None,
                    };
                    device.learn(&paired.hello.hosts);
                    device.learn(std::slice::from_ref(host));
                    let name = device.name.clone();
                    self.add(device, &paired.key, paired.fresh)
                        .await
                        .map_err(|error| client::Failure::Failed(error.to_string()))?;
                    log::info!("Paired with {name} for network sync");
                    return Ok(name);
                }
                Err(client::Failure::Offline(error)) => {
                    log::debug!("No answer at {host}: {error}");
                    last = client::Failure::Offline(error);
                }
                Err(failure) => return Err(failure),
            }
        }
        Err(last)
    }

    /// Syncs with one paired computer. Returns whether it answered.
    pub async fn sync_with<D: Data>(&self, data: &D, id: &str) -> Result<(), client::Failure> {
        let mut permissions = self.permissions.subscribe();
        if !self.enabled() {
            return Ok(());
        }
        let Some(device) = lock(&self.config).device(id).cloned() else {
            return Ok(());
        };
        let Some(fingerprint) = device.fingerprint else {
            return Ok(());
        };
        if device.removed_there || device.kind != PeerKind::Computer {
            return Ok(());
        }
        let key = match self.key(id) {
            Ok(Some(key)) => key,
            Ok(None) => {
                self.set_state(id, DeviceState::Removed);
                return Err(client::Failure::Removed);
            }
            Err(error) => {
                self.set_state(id, DeviceState::Offline);
                return Err(client::Failure::Failed(error.to_string()));
            }
        };
        self.set_state(id, DeviceState::Syncing);
        let me = self.hello();
        let choices = lock(&self.config).choices_for(id);
        let exchange = async {
            let found = match client::reach(&device, fingerprint).await {
                Ok(found) => found,
                Err(client::Failure::Offline(error)) => {
                    // Addresses and even ports can change while a peer is
                    // asleep. A discovery result is only a hint: still pin TLS.
                    let own_id = me.id.clone();
                    let candidates =
                        tokio::task::spawn_blocking(move || discovery::browse(&own_id))
                            .await
                            .map_err(|join| client::Failure::Failed(join.to_string()))?;
                    let Some(candidate) = candidates.into_iter().find(|found| found.id == id)
                    else {
                        return Err(client::Failure::Offline(error));
                    };
                    let mut moved = device.clone();
                    moved.hosts = candidate.hosts;
                    moved.port = candidate.port;
                    client::reach(&moved, fingerprint).await?
                }
                Err(error) => return Err(error),
            };
            let link = client::PeerLink::new(found.client, found.base, me, key);
            let kinds = if let Some(remote) = link.settings(&choices).await? {
                self.merge_choices(id, &remote)?.synced()
            } else {
                choices.synced()
            };
            let keeper = Keeper(self);
            let local = Local(data);
            let synced =
                peer::sync::<client::Failure, _, _, _>(&keeper, &link, &local, id, &kinds, now_ms)
                    .await?;
            if synced.done {
                link.received().await;
            }
            Ok::<_, client::Failure>((found.host, link.theirs(), synced))
        };
        let result = tokio::select! {
            biased;
            _ = permissions.changed() => {
                self.set_state(id, DeviceState::Waiting);
                return Ok(());
            }
            result = exchange => result,
        };
        match result {
            Ok((host, theirs, synced)) => {
                let saved = self.change(|config| {
                    if let Some(kept) = config.device_mut(id) {
                        if let Some(theirs) = &theirs {
                            kept.learn(&theirs.hosts);
                            if theirs.port != 0 {
                                kept.port = theirs.port;
                            }
                            if !theirs.name.trim().is_empty() {
                                kept.name = theirs.name.trim().chars().take(64).collect();
                            }
                        }
                        kept.learn(&[host]);
                        if synced.done {
                            kept.last_synced = Some(now_ms());
                        }
                    }
                });
                if let Err(error) = saved {
                    log::warn!("Network sync could not save a device: {error:#}");
                }
                self.set_state(
                    id,
                    if synced.done {
                        DeviceState::UpToDate
                    } else {
                        DeviceState::Waiting
                    },
                );
                Ok(())
            }
            Err(failure) => {
                let state = match &failure {
                    client::Failure::Removed => {
                        let _ = self.change(|config| {
                            if let Some(kept) = config.device_mut(id) {
                                kept.removed_there = true;
                            }
                        });
                        DeviceState::Removed
                    }
                    client::Failure::OffThere => DeviceState::OffThere,
                    _ => DeviceState::Offline,
                };
                self.set_state(id, state);
                self.notify();
                Err(failure)
            }
        }
    }

    /// The paired computers to sync with now.
    fn computers(&self) -> Vec<String> {
        lock(&self.config)
            .devices
            .iter()
            .filter(|device| {
                device.kind == PeerKind::Computer
                    && !device.removed_there
                    && device.fingerprint.is_some()
            })
            .map(|device| device.id.clone())
            .collect()
    }
}

/// Whether a device's hello can be kept.
fn valid_peer(hello: &Hello) -> bool {
    let id_ok = (8..=64).contains(&hello.id.len())
        && hello
            .id
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '-');
    let computer_ok =
        hello.kind != PeerKind::Computer || (hello.port != 0 && hello.fingerprint.is_some());
    id_ok
        && !hello.name.trim().is_empty()
        && hello.name.len() <= 512
        && hello.system.len() <= 512
        && computer_ok
}

/// The ledger as `talkmate_core` keeps it: held only between requests.
struct Keeper<'a>(&'a NetworkSync);

impl<'a> peer::Keeper for Keeper<'a> {
    type Error = anyhow::Error;
    type Guard = tokio::sync::MutexGuard<'a, Ledger>;

    async fn lock(&self) -> tokio::sync::MutexGuard<'a, Ledger> {
        self.0.ledger.lock().await
    }

    async fn save(&self, ledger: &mut Ledger) -> anyhow::Result<()> {
        self.0.save_ledger(ledger)
    }
}

/// Starts network sync: the listener while Network access is on, and the
/// loop that syncs with each paired computer at launch, a moment after a
/// change, and on a slow timer.
pub fn start(app: &AppHandle) {
    let sync = Arc::clone(&app.state::<Arc<NetworkSync>>());
    {
        let app = app.clone();
        sync.on_change(move || {
            let status = app.state::<Arc<NetworkSync>>().status();
            if let Err(error) = status.emit(&app) {
                log::debug!("Network sync's status did not reach the windows: {error}");
            }
        });
    }
    tauri::async_runtime::spawn(run(sync, local::AppData(app.clone())));
}

/// The loop, for any [`Data`]: the app's stores, or a test's.
pub async fn run<D: Data>(sync: Arc<NetworkSync>, data: D) {
    // Before anything can pair again.
    sync.forget_switched_off().await;
    let mut listener: Option<server::Listener> = None;
    let mut advert: Option<discovery::Advert> = None;
    let mut listen_again = Instant::now();
    let mut due: HashMap<String, (Instant, Duration)> = HashMap::new();
    loop {
        let enabled = sync.enabled();
        if enabled && listener.is_none() && Instant::now() >= listen_again {
            let port = match sync.config().port {
                0 => DEFAULT_PORT,
                port => port,
            };
            match server::listen(Arc::clone(&sync), data.clone(), port).await {
                Ok(started) => {
                    sync.set_listening(Some(started.port), None);
                    advert = sync.identity().ok().and_then(|identity| {
                        discovery::Advert::start(
                            &sync.config().device,
                            &sync.name,
                            started.port,
                            &identity.fingerprint.to_string(),
                        )
                    });
                    listener = Some(started);
                }
                Err(error) => {
                    log::warn!("Network sync could not listen: {error:#}");
                    sync.set_listening(None, Some("cannot_listen".into()));
                    listen_again = Instant::now() + RETRY;
                }
            }
        }
        if !enabled && listener.is_some() {
            listener = None;
            advert = None;
            sync.set_listening(None, None);
        }
        let _ = &advert;

        let computers = if enabled {
            sync.computers()
        } else {
            Vec::new()
        };
        due.retain(|id, _| computers.contains(id));
        if CHANGED.swap(false, Ordering::AcqRel) {
            // Record edits even if the only peer is a phone, or every
            // paired computer is currently unreachable.
            if enabled && !sync.config().devices.is_empty() {
                let mut ledger = sync.ledger.lock().await;
                let update = ledger
                    .refresh(&Local(&data), now_ms())
                    .await
                    .and_then(|()| sync.save_ledger(&mut ledger));
                if let Err(error) = update {
                    log::warn!("Network sync could not record changes: {error:#}");
                }
            }
            let soon = Instant::now() + CHANGE_DELAY;
            for (next, _) in due.values_mut() {
                *next = (*next).min(soon);
            }
        }
        for id in &computers {
            let (next, backoff) = *due.entry(id.clone()).or_insert((Instant::now(), RETRY));
            if Instant::now() < next {
                continue;
            }
            let entry = match sync.sync_with(&data, id).await {
                Ok(()) => (Instant::now() + PERIOD, RETRY),
                Err(failure) => {
                    log::debug!("Network sync will try again later: {failure}");
                    (Instant::now() + backoff, (backoff * 2).min(MOST_RETRY))
                }
            };
            due.insert(id.clone(), entry);
        }

        let mut wake_at = Instant::now() + PERIOD;
        if enabled && listener.is_none() {
            wake_at = wake_at.min(listen_again);
        }
        for (next, _) in due.values() {
            wake_at = wake_at.min(*next);
        }
        let _ = tokio::time::timeout_at(wake_at.into(), WAKE.notified()).await;
    }
}

#[cfg(test)]
mod tests;
