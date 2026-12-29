//! This computer's use of another computer's models: the pairing it keeps,
//! and how it finds ServeMates on its network.
//!
//! A pairing is made once, with the six digits the other computer shows
//! (`commands/ai_models.rs`). This computer proves it knows them without
//! sending them, through SPAKE2, and both sides confirm the server key each
//! saw in the TLS handshake (see [`confirmation`]): someone between them on
//! the network learns nothing and gets no key. What the pairing keeps is no
//! secret: which server (its id) and its key's fingerprint, this computer's
//! device id there, the other computer's name, and where it was reached. The
//! Device Key is in the system's keychain.

use std::collections::HashMap;
use std::net::IpAddr;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use hmac::{Hmac, Mac};
use serde::{Deserialize, Serialize};
use sha2::Sha256;

use crate::server_pin::Fingerprint;

/// The service a computer browses for to find ServeMates.
const SERVICE: &str = "_talkmate._tcp.local.";
/// The server interface this app speaks.
const API_VERSION: &str = "2";
/// SPAKE2's names for the two sides of a pairing exchange.
pub const CLIENT_SIDE: &[u8] = b"talkmate client";
pub const SERVER_SIDE: &[u8] = b"talkmate server";
/// What each side's confirmation starts with, before the fingerprint.
pub const CLIENT_CONFIRMS: &[u8] = b"talkmate client confirms";
pub const SERVER_CONFIRMS: &[u8] = b"talkmate server confirms";
/// The most addresses kept for a computer, the likeliest first.
const MOST_HOSTS: usize = 8;
const PAIRING_FILE: &str = "paired-computer.json";

/// Removing a pairing here succeeds even if the other computer refuses
/// the notification. Report that refusal just like a network failure.
pub async fn notify_removal(request: reqwest::RequestBuilder) -> anyhow::Result<()> {
    let status = request.send().await?.status();
    anyhow::ensure!(status.is_success(), "removal refused ({status})");
    Ok(())
}

/// What this computer keeps of its pairing with another computer's server.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Pairing {
    /// The server's id, which stays the same at any address.
    pub server: String,
    /// The server's key, which every connection to it must show.
    pub fingerprint: Fingerprint,
    /// This computer's device id on that server: what it disconnects by.
    pub device: String,
    /// The other computer's name, as its owner knows it.
    pub computer: String,
    pub port: u16,
    /// Where the server was reached, the likeliest first: its addresses on
    /// each network it is on, Tailscale's included.
    pub hosts: Vec<String>,
}

impl Pairing {
    /// The file the pairing is kept in, in the app's data folder.
    pub fn file(app_data: &Path) -> PathBuf {
        app_data.join(PAIRING_FILE)
    }

    pub fn load(file: &Path) -> Option<Self> {
        serde_json::from_slice(&std::fs::read(file).ok()?).ok()
    }

    pub fn save(&self, file: &Path) -> std::io::Result<()> {
        let staged = file.with_extension("json.new");
        std::fs::write(&staged, serde_json::to_vec_pretty(self)?)?;
        std::fs::rename(&staged, file)
    }

    /// The server's address at `host`, on the port it was last reached at.
    pub fn address(&self, host: &str) -> String {
        address_at(host, self.port)
    }

    /// Adds `hosts` before the ones kept, once each. Says whether that
    /// changed them.
    pub fn learn(&mut self, hosts: &[String]) -> bool {
        let mut merged: Vec<String> = Vec::new();
        for host in hosts.iter().chain(&self.hosts) {
            if !host.is_empty() && !merged.contains(host) {
                merged.push(host.clone());
            }
        }
        merged.truncate(MOST_HOSTS);
        let changed = merged != self.hosts;
        self.hosts = merged;
        changed
    }
}

/// A server's address at `host` and `port`. Another computer's server
/// answers only over TLS.
pub fn address_at(host: &str, port: u16) -> String {
    match host.parse::<IpAddr>() {
        Ok(IpAddr::V6(ip)) => format!("https://[{ip}]:{port}"),
        _ => format!("https://{host}:{port}"),
    }
}

/// One side's proof in a pairing exchange that it derived `key` and saw the
/// server key `fingerprint`: HMAC-SHA256 with `key`, of `side` and then
/// `fingerprint`. The other side checks it against the key it has itself.
pub fn confirmation(key: &[u8], side: &[u8], fingerprint: &Fingerprint) -> Vec<u8> {
    let mut mac = Hmac::<Sha256>::new_from_slice(key).expect("HMAC takes a key of any length");
    mac.update(side);
    mac.update(&fingerprint.0);
    mac.finalize().into_bytes().to_vec()
}

/// Whether `sent` is the [`confirmation`] of `key`, `side` and
/// `fingerprint`, compared in constant time.
pub fn confirmation_matches(
    key: &[u8],
    side: &[u8],
    fingerprint: &Fingerprint,
    sent: &[u8],
) -> bool {
    let mut mac = Hmac::<Sha256>::new_from_slice(key).expect("HMAC takes a key of any length");
    mac.update(side);
    mac.update(&fingerprint.0);
    mac.verify_slice(sent).is_ok()
}

/// A ServeMate found on the network.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Found {
    pub id: String,
    pub name: String,
    pub system: String,
    pub port: u16,
    pub hosts: Vec<String>,
}

/// The ServeMates that answer on the network within `wait`, but the
/// one of id `except` (this computer's own). A server says so only while it
/// shares: while a pairing code is live or a device is added. Blocks.
pub fn browse(wait: Duration, except: Option<&str>) -> Vec<Found> {
    browse_service(SERVICE, API_VERSION, wait, except)
}

/// The devices that answer a search for `service` within `wait`, of the
/// interface version `api`, but the one of id `except`. Blocks.
pub fn browse_service(
    service: &str,
    api: &str,
    wait: Duration,
    except: Option<&str>,
) -> Vec<Found> {
    if !lan_enabled() {
        return Vec::new();
    }
    let Ok(daemon) = mdns_sd::ServiceDaemon::new() else {
        log::warn!("The network cannot be searched for computers");
        return Vec::new();
    };
    let Ok(events) = daemon.browse(service) else {
        let _ = daemon.shutdown();
        return Vec::new();
    };
    let mut found: HashMap<String, Found> = HashMap::new();
    let until = Instant::now() + wait;
    while let Ok(event) = events.recv_deadline(until) {
        let mdns_sd::ServiceEvent::ServiceResolved(service) = event else {
            continue;
        };
        let text = |key: &str| service.get_property_val_str(key).unwrap_or_default();
        let id = text("id");
        if id.is_empty() || Some(id) == except || text("api") != api {
            continue;
        }
        let mut hosts: Vec<String> = service
            .get_addresses_v4()
            .into_iter()
            .filter(|ip| !ip.is_loopback() && !ip.is_link_local())
            .map(|ip| ip.to_string())
            .collect();
        hosts.sort();
        let entry = found.entry(id.to_string()).or_insert_with(|| Found {
            id: id.to_string(),
            name: text("name").to_string(),
            system: text("system").to_string(),
            port: service.get_port(),
            hosts: Vec::new(),
        });
        for host in hosts {
            if !entry.hosts.contains(&host) {
                entry.hosts.push(host);
            }
        }
    }
    let _ = daemon.stop_browse(service);
    let _ = daemon.shutdown();
    let mut found: Vec<Found> = found
        .into_values()
        .filter(|found| !found.hosts.is_empty())
        .collect();
    found.sort_by(|a, b| a.name.cmp(&b.name).then(a.id.cmp(&b.id)));
    found
}

/// Tests use real sockets on loopback, including the offline rediscovery path.
/// Windows debug builds opt into LAN testing explicitly, without changing
/// anyone's saved pairing or Windows Firewall settings.
pub(crate) fn lan_enabled() -> bool {
    !cfg!(test)
        && (!cfg!(all(windows, debug_assertions))
            || std::env::var("TALKMATE_DEV_LAN").as_deref() == Ok("1"))
}

/// This computer's name, as its owner knows it, for the other computer's
/// list of devices.
pub fn this_computer() -> String {
    whoami::devicename()
        .ok()
        .map(|name| name.trim().chars().take(48).collect::<String>())
        .filter(|name| !name.is_empty())
        .unwrap_or_else(|| "Computer".into())
}

/// What this computer runs, as a person names it.
pub fn this_system() -> &'static str {
    match std::env::consts::OS {
        "windows" => "Windows",
        "macos" => "macOS",
        "linux" => "Linux",
        other => other,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn removal_requires_an_acknowledgement() {
        for (reply, delivered) in [
            ("HTTP/1.1 204 No Content\r\n\r\n", true),
            ("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n", false),
            (
                "HTTP/1.1 500 Server Error\r\nContent-Length: 0\r\n\r\n",
                false,
            ),
        ] {
            let (address, key, mut heard) = crate::server_pin::tests::tls_server(reply).await;
            let client = crate::server_pin::KeyPin::new(Some(key)).client().unwrap();
            let result = notify_removal(client.delete(format!("{address}/v1/devices/test"))).await;
            assert!(heard
                .try_recv()
                .unwrap()
                .starts_with(b"DELETE /v1/devices/test "));
            assert_eq!(result.is_ok(), delivered);
        }
    }

    fn pairing() -> Pairing {
        Pairing {
            server: "9f2c41d07ab3e658".into(),
            fingerprint: Fingerprint([7; 32]),
            device: "QhyBynGld72i".into(),
            computer: "Anshy's PC".into(),
            port: 47800,
            hosts: vec!["192.168.1.20".into()],
        }
    }

    #[test]
    fn a_pairing_is_kept_and_read_back() {
        let folder = tempfile::tempdir().unwrap();
        let file = Pairing::file(folder.path());
        assert_eq!(Pairing::load(&file), None);
        pairing().save(&file).unwrap();
        assert_eq!(Pairing::load(&file), Some(pairing()));
        // The Device Key is not in it.
        assert!(!std::fs::read_to_string(&file).unwrap().contains("key"));
    }

    #[test]
    fn new_addresses_come_first_and_each_is_kept_once() {
        let mut kept = pairing();
        assert!(!kept.learn(&["192.168.1.20".into()]));
        assert!(kept.learn(&["10.0.0.5".into(), "100.101.102.103".into()]));
        assert_eq!(kept.hosts, ["10.0.0.5", "100.101.102.103", "192.168.1.20"]);
        let many: Vec<String> = (0..20).map(|n| format!("10.0.0.{n}")).collect();
        kept.learn(&many);
        assert_eq!(kept.hosts.len(), MOST_HOSTS);
    }

    #[test]
    fn an_address_is_written_as_a_url_takes_it() {
        let kept = pairing();
        assert_eq!(kept.address("192.168.1.20"), "https://192.168.1.20:47800");
        assert_eq!(kept.address("fd7a::1"), "https://[fd7a::1]:47800");
        assert_eq!(
            kept.address("anshys-pc.local"),
            "https://anshys-pc.local:47800"
        );
    }

    #[test]
    fn a_pairing_kept_before_keys_were_pinned_is_not_read() {
        let folder = tempfile::tempdir().unwrap();
        let file = Pairing::file(folder.path());
        let old = r#"{"server":"9f2c","device":"QhyB","computer":"PC","port":47800,"hosts":[]}"#;
        std::fs::write(&file, old).unwrap();
        assert_eq!(Pairing::load(&file), None);
    }

    #[test]
    fn a_confirmation_matches_the_servers() {
        // The same example as the server's test and its README.
        let confirm = confirmation(&[1; 32], CLIENT_CONFIRMS, &Fingerprint([2; 32]));
        let hex: String = confirm.iter().map(|byte| format!("{byte:02x}")).collect();
        assert_eq!(
            hex,
            "cf75f7f79c9e5c55c81fc069d40b6dc4138bab36b2c4f4c8460d86cf2a470cab"
        );
        assert!(confirmation_matches(
            &[1; 32],
            CLIENT_CONFIRMS,
            &Fingerprint([2; 32]),
            &confirm
        ));
        assert!(!confirmation_matches(
            &[1; 32],
            SERVER_CONFIRMS,
            &Fingerprint([2; 32]),
            &confirm
        ));
    }
}
