//! What this computer keeps for network sync, in `network-sync.json`: whether
//! Network access is on, the kinds it shares, and its paired devices. None of
//! it is secret. The secrets (this computer's TLS key and each pairing's
//! Device Key) are in the system's keychain, through [`Vault`].

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use specta::Type;

use crate::server_pin::Fingerprint;
use crate::stores::json_file;
use talkmate_core::sync::merge::Kind;

const FILE_NAME: &str = "network-sync.json";
/// The most addresses kept for a device, the likeliest first.
const MOST_HOSTS: usize = 8;

/// What kind of device a paired device is. A computer answers too, so this
/// one can ask it; a phone only asks.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Type)]
#[serde(rename_all = "snake_case")]
pub enum PeerKind {
    Phone,
    Computer,
}

/// A device paired for sync.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PairedDevice {
    pub id: String,
    pub name: String,
    /// What it runs, as it said: "iPhone", "Windows".
    #[serde(default)]
    pub system: String,
    pub kind: PeerKind,
    /// A computer's TLS key, which every connection to it must show.
    #[serde(default)]
    pub fingerprint: Option<Fingerprint>,
    /// Where a computer answers: its port, and its addresses, the likeliest
    /// first.
    #[serde(default)]
    pub port: u16,
    #[serde(default)]
    pub hosts: Vec<String>,
    /// The device removed this one, or no longer knows it.
    #[serde(default)]
    pub removed_there: bool,
    /// When the two last finished a sync, in milliseconds since 1970.
    #[serde(default)]
    pub last_synced: Option<i64>,
}

impl PairedDevice {
    /// Adds `hosts` before the ones kept, once each. Says whether that
    /// changed them.
    pub fn learn(&mut self, hosts: &[String]) -> bool {
        let mut merged: Vec<String> = Vec::new();
        for host in hosts.iter().chain(&self.hosts) {
            let host = host.trim();
            if !host.is_empty() && !merged.iter().any(|kept| kept == host) {
                merged.push(host.to_string());
            }
        }
        merged.truncate(MOST_HOSTS);
        let changed = merged != self.hosts;
        self.hosts = merged;
        changed
    }
}

/// Each change advances just its own counter. Independent offline edits
/// survive, and an equal revision with different values resolves to off.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct Choice {
    pub revision: u64,
    pub on: bool,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(transparent)]
pub struct Choices(pub BTreeMap<String, Choice>);

pub const TRANSCRIPTION: &str = "transcription";

impl Choices {
    pub fn from_kinds(kinds: &[Kind]) -> Self {
        let mut choices = Self::default();
        for kind in default_kinds() {
            choices.0.insert(
                kind.as_str().into(),
                Choice {
                    revision: 0,
                    on: kinds.contains(&kind),
                },
            );
        }
        choices.0.insert(
            TRANSCRIPTION.into(),
            Choice {
                revision: 0,
                on: false,
            },
        );
        choices
    }

    pub fn enabled(&self, field: &str) -> bool {
        self.0.get(field).is_some_and(|choice| choice.on)
    }

    pub fn set(&mut self, field: &str, on: bool) -> anyhow::Result<()> {
        let choice = self
            .0
            .get_mut(field)
            .ok_or_else(|| anyhow::anyhow!("unknown device setting"))?;
        choice.revision = choice
            .revision
            .checked_add(1)
            .ok_or_else(|| anyhow::anyhow!("invalid revision"))?;
        choice.on = on;
        Ok(())
    }

    pub fn merge(&mut self, other: &Self) {
        for (field, ours) in &mut self.0 {
            if let Some(theirs) = other.0.get(field) {
                if theirs.revision > ours.revision
                    || (theirs.revision == ours.revision && !theirs.on)
                {
                    *ours = *theirs;
                }
            }
        }
    }

    pub fn synced(&self) -> Vec<Kind> {
        Kind::PEER
            .into_iter()
            .filter(|kind| self.enabled(kind.screenshot_owner().unwrap_or(*kind).as_str()))
            .collect()
    }
}

pub fn default_kinds() -> Vec<Kind> {
    vec![
        Kind::Shortcut,
        Kind::Vocabulary,
        Kind::Note,
        Kind::Dictation,
        Kind::Clipboard,
    ]
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct Config {
    /// Network access: off until the user turns it on.
    pub enabled: bool,
    /// This computer's id among its paired devices.
    pub device: String,
    /// The port this computer answers on, once it has listened.
    pub port: u16,
    pub kinds: Vec<Kind>,
    pub devices: Vec<PairedDevice>,
    pub choices: BTreeMap<String, Choices>,
    pub model_devices: BTreeMap<String, String>,
    /// Devices the user had switched off, when a device could be: taken off
    /// the list as the file is read, and forgotten once sync starts.
    #[serde(skip)]
    pub switched_off: Vec<PairedDevice>,
}

impl Default for Config {
    fn default() -> Self {
        Self {
            enabled: false,
            device: String::new(),
            port: 0,
            kinds: default_kinds(),
            devices: Vec::new(),
            choices: BTreeMap::new(),
            model_devices: BTreeMap::new(),
            switched_off: Vec::new(),
        }
    }
}

/// The ids in `file` of devices an older version kept paired with their sync
/// switched off.
fn switched_off(file: &Path) -> Vec<String> {
    let saved = json_file::load_or(file, serde_json::Value::Null);
    let devices = saved["devices"].as_array().into_iter().flatten();
    devices
        .filter(|device| device["sync"] == false)
        .filter_map(|device| device["id"].as_str().map(str::to_string))
        .collect()
}

impl Config {
    pub fn file(app_data: &Path) -> PathBuf {
        app_data.join(FILE_NAME)
    }

    /// Reads the file; a missing or unreadable one is a new config. A config
    /// without an id gets one.
    pub fn load(file: &Path) -> Self {
        let mut config: Config = json_file::load_or(file, Config::default());
        if config.device.is_empty() {
            config.device = super::random_id();
        }
        config.kinds.retain(|kind| Kind::PEER.contains(kind));
        let off = switched_off(file);
        (config.switched_off, config.devices) = config
            .devices
            .into_iter()
            .partition(|device| off.contains(&device.id));
        config
    }

    pub fn save(&self, file: &Path) -> anyhow::Result<()> {
        json_file::save(self, file)
    }

    pub fn device(&self, id: &str) -> Option<&PairedDevice> {
        self.devices.iter().find(|device| device.id == id)
    }

    pub fn device_mut(&mut self, id: &str) -> Option<&mut PairedDevice> {
        self.devices.iter_mut().find(|device| device.id == id)
    }

    /// The kinds this computer shares, in sending order.
    pub fn shared(&self) -> Vec<Kind> {
        Kind::PEER
            .into_iter()
            .filter(|kind| self.kinds.contains(kind))
            .collect()
    }

    pub fn choices_for(&self, id: &str) -> Choices {
        self.choices
            .get(id)
            .cloned()
            .unwrap_or_else(|| Choices::from_kinds(&self.kinds))
    }
}

/// Where the secrets are kept: the system's keychain, by name.
pub trait Vault: Send + Sync {
    fn load(&self, name: &str) -> anyhow::Result<Option<String>>;
    fn store(&self, name: &str, value: &str) -> anyhow::Result<()>;
    fn clear(&self, name: &str) -> anyhow::Result<()>;
}

/// Only the old account metadata and refresh token. The peer ledger,
/// pairing keys and installation ID are independent of that sign-in.
pub fn forget_legacy_sign_in(dir: &Path, vault: &dyn Vault) {
    let files = [
        "account.json",
        "account.json.tmp",
        "sync.db",
        "sync.db-journal",
        "sync.db-wal",
        "sync.db-shm",
    ];
    if !files.iter().any(|name| dir.join(name).exists()) {
        return;
    }
    if let Err(error) = vault.clear("account") {
        log::warn!("Could not remove the old TalkMate sign-in: {error}");
        return;
    }
    for name in files {
        if let Err(error) = std::fs::remove_file(dir.join(name)) {
            if error.kind() != std::io::ErrorKind::NotFound {
                log::warn!("Could not remove old sign-in details: {error}");
            }
        }
    }
}

/// The keychain entry of this computer's TLS key.
pub const IDENTITY: &str = "network-sync-identity";

/// The keychain entry of the Device Key of the pairing with `device`.
pub fn device_key(device: &str) -> String {
    format!("network-sync-device-{device}")
}

/// The system's credential store, under the app's identifier: Keychain on
/// macOS, Credential Manager on Windows, Secret Service on Linux.
pub struct SystemVault {
    service: String,
}

impl SystemVault {
    pub fn new(identifier: &str) -> Self {
        Self {
            service: identifier.to_string(),
        }
    }

    fn entry(&self, name: &str) -> anyhow::Result<keyring::v1::Entry> {
        Ok(keyring::v1::Entry::new(&self.service, name)?)
    }
}

impl Vault for SystemVault {
    fn load(&self, name: &str) -> anyhow::Result<Option<String>> {
        match self.entry(name)?.get_password() {
            Ok(value) => Ok(Some(value)),
            Err(keyring::v1::Error::NoEntry) => Ok(None),
            Err(error) => Err(error.into()),
        }
    }

    fn store(&self, name: &str, value: &str) -> anyhow::Result<()> {
        Ok(self.entry(name)?.set_password(value)?)
    }

    fn clear(&self, name: &str) -> anyhow::Result<()> {
        match self.entry(name)?.delete_credential() {
            Ok(()) | Err(keyring::v1::Error::NoEntry) => Ok(()),
            Err(error) => Err(error.into()),
        }
    }
}

/// Secrets kept in memory, for tests.
#[cfg(test)]
#[derive(Default)]
pub struct MemoryVault(std::sync::Mutex<std::collections::HashMap<String, String>>);

#[cfg(test)]
impl Vault for MemoryVault {
    fn load(&self, name: &str) -> anyhow::Result<Option<String>> {
        Ok(self.0.lock().unwrap().get(name).cloned())
    }

    fn store(&self, name: &str, value: &str) -> anyhow::Result<()> {
        self.0
            .lock()
            .unwrap()
            .insert(name.to_string(), value.to_string());
        Ok(())
    }

    fn clear(&self, name: &str) -> anyhow::Result<()> {
        self.0.lock().unwrap().remove(name);
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn upgrading_preserves_data_and_pairings_even_after_an_interrupted_sign_in() {
        let dir = tempfile::tempdir().unwrap();
        let dir = dir.path();
        let vault = MemoryVault::default();
        let key = device_key("phone");
        vault.store(&key, "paired").unwrap();
        vault.store(IDENTITY, "identity").unwrap();
        let saved = [
            FILE_NAME,
            super::super::LEDGER_FILE,
            "history.db",
            "notes/draft.json",
            "recordings/sample.wav",
            "screenshots/sample.png",
            "personal-vocabulary.json",
            "voice-shortcuts.json",
            "licensing.json",
            "installation.json",
        ];
        for name in saved {
            let path = dir.join(name);
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(path, "saved").unwrap();
        }
        for name in ["account.json", "account.json.tmp", "sync.db"] {
            std::fs::write(dir.join(name), "incomplete").unwrap();
            vault.store("account", "old").unwrap();
            forget_legacy_sign_in(dir, &vault);
            assert!(vault.load("account").unwrap().is_none());
            assert!(!dir.join(name).exists());
        }
        forget_legacy_sign_in(dir, &vault);
        assert_eq!(vault.load(&key).unwrap().as_deref(), Some("paired"));
        assert_eq!(vault.load(IDENTITY).unwrap().as_deref(), Some("identity"));
        for name in saved {
            assert_eq!(std::fs::read_to_string(dir.join(name)).unwrap(), "saved");
        }
    }

    #[test]
    fn a_config_is_kept_without_secrets_and_read_back() {
        let folder = tempfile::tempdir().unwrap();
        let file = Config::file(folder.path());
        let mut config = Config::load(&file);
        assert!(!config.enabled);
        assert_eq!(config.kinds, default_kinds());
        assert!(config.kinds.contains(&Kind::Clipboard));
        // Screenshots go with dictations; they have no switch of their own.
        assert!(!config.shared().contains(&Kind::Screenshot));
        assert!(config
            .choices_for("old")
            .synced()
            .contains(&Kind::Screenshot));
        let mut without = config.clone();
        without.kinds.retain(|kind| *kind != Kind::Dictation);
        assert!(!without
            .choices_for("old")
            .synced()
            .contains(&Kind::Screenshot));
        assert!(without
            .choices_for("old")
            .synced()
            .contains(&Kind::NoteScreenshot));
        without.kinds.retain(|kind| *kind != Kind::Note);
        assert!(!without
            .choices_for("old")
            .synced()
            .contains(&Kind::NoteScreenshot));
        assert_eq!(config.device.len(), 32);
        config.devices.push(PairedDevice {
            id: "phone-1".into(),
            name: "Anshy's iPhone".into(),
            system: "iPhone".into(),
            kind: PeerKind::Phone,
            fingerprint: None,
            port: 0,
            hosts: Vec::new(),
            removed_there: false,
            last_synced: None,
        });
        config.save(&file).unwrap();
        assert_eq!(Config::load(&file), config);
        let text = std::fs::read_to_string(&file).unwrap();
        assert!(!text.contains("secret") && !text.contains("key"));
    }

    #[test]
    fn new_addresses_come_first_and_each_is_kept_once() {
        let mut device: PairedDevice = serde_json::from_value(serde_json::json!({
            "id": "pc", "name": "PC", "kind": "computer", "hosts": ["192.168.1.20"]
        }))
        .unwrap();
        assert!(!device.learn(&["192.168.1.20".into()]));
        assert!(device.learn(&["100.64.0.7".into(), " 192.168.1.20 ".into()]));
        assert_eq!(device.hosts, ["100.64.0.7", "192.168.1.20"]);
    }
}
