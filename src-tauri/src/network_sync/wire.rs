//! What paired devices send each other, as JSON over HTTPS. The iOS app
//! speaks the same (`ios/TalkMateApp/Adapters/NetworkSync.swift`).
//!
//! - `GET /peer/v1/hello` names the device. Anyone may ask.
//! - `POST /peer/v1/pair/start` and `/pair/finish`: a computer's pairing,
//!   with the six digits (see `pairing.rs`).
//! - `POST /peer/v1/pair/redeem`: a phone exchanges the digits for a one-use link.
//! - `POST /peer/v1/pair/link`: a phone's pairing, with the QR code.
//! - `POST /peer/v1/settings`: reconcile this pair’s switches before moving data.
//! - `POST /peer/v1/received`: acknowledge saved changes.
//! - `POST /peer/v1/sync`: one exchange of changes (`talkmate_core::sync::peer`).
//! - `POST /peer/v1/forget`: the asking device removed this one.
//!
//! A paired device sends its id in [`DEVICE_HEADER`] and its Device Key as a
//! bearer token. A refusal is `{"error": {"problem", "message"}}`.

use serde::{Deserialize, Serialize};

use super::config::PeerKind;
use crate::server_pin::Fingerprint;
use talkmate_core::sync::peer::{Answer, Request};

/// The version of this interface.
pub const API: u32 = 1;
pub const DEVICE_HEADER: &str = "x-talkmate-device";

/// Who a device is and where it answers.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Hello {
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub system: String,
    pub kind: PeerKind,
    /// A computer's port and addresses; a phone answers nowhere.
    #[serde(default)]
    pub port: u16,
    #[serde(default)]
    pub hosts: Vec<String>,
    /// A computer's TLS key.
    #[serde(default)]
    pub fingerprint: Option<Fingerprint>,
    #[serde(default)]
    pub api: u32,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct PairStart {
    /// The SPAKE2 message, in base64.
    pub spake: String,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct PairStarted {
    pub session: String,
    pub spake: String,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct PairFinish {
    #[serde(default)]
    pub fresh: bool,
    pub session: String,
    /// The asking side's confirmation, in base64.
    pub confirm: String,
    pub device: Hello,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct PairFinished {
    #[serde(default)]
    pub fresh: bool,
    pub confirm: String,
    pub device: Hello,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct PairLink {
    /// The QR code's secret.
    pub secret: String,
    /// A phone that removed its old pairing requests fresh defaults.
    #[serde(default)]
    pub fresh: bool,
    #[serde(default)]
    pub model_device: Option<String>,
    pub device: Hello,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct PairLinked {
    #[serde(default)]
    pub fresh: bool,
    /// The Device Key for the phone to send.
    pub key: String,
    pub device: Hello,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct SyncBody {
    pub device: Hello,
    pub request: Request,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct SyncReply {
    pub device: Hello,
    pub answer: Answer,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct Failure {
    pub error: Problem,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Problem {
    pub problem: String,
    pub message: String,
}

/// What a phone scans: `talkmate://sync?v=1&code=…&fp=…&port=…&id=…&name=…&host=…`.
pub fn link(secret: &str, hello: &Hello, models: Option<&str>) -> String {
    let mut query = format!(
        "v=1&code={}&fp={}&port={}&id={}&name={}",
        encode(secret),
        hello
            .fingerprint
            .map(|fingerprint| fingerprint.to_string())
            .unwrap_or_default(),
        hello.port,
        encode(&hello.id),
        encode(&hello.name),
    );
    for host in &hello.hosts {
        query.push_str("&host=");
        query.push_str(&encode(host));
    }
    if let Some(link) = models {
        query.push_str("&models=");
        query.push_str(&encode(link));
    }
    format!("talkmate://sync?{query}")
}

/// Percent-encodes all but the unreserved characters.
fn encode(text: &str) -> String {
    text.bytes()
        .map(|byte| match byte {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                (byte as char).to_string()
            }
            _ => format!("%{byte:02X}"),
        })
        .collect()
}

/// Reads an address the user typed: a host or IP, with a port or without.
/// `None` when it cannot be one.
pub fn parse_address(text: &str, default_port: u16) -> Option<(String, u16)> {
    let text = text.trim();
    let text = text
        .strip_prefix("https://")
        .unwrap_or(text)
        .trim_end_matches('/');
    if text.is_empty() || text.contains(char::is_whitespace) || text.contains('/') {
        return None;
    }
    if let Some(rest) = text.strip_prefix('[') {
        let (host, after) = rest.split_once(']')?;
        host.parse::<std::net::Ipv6Addr>().ok()?;
        let port = match after.strip_prefix(':') {
            Some(port) => port.parse().ok().filter(|port| *port > 0)?,
            None if after.is_empty() => default_port,
            None => return None,
        };
        return Some((host.to_string(), port));
    }
    if text.parse::<std::net::Ipv6Addr>().is_ok() {
        return Some((text.to_string(), default_port));
    }
    let (host, port) = match text.rsplit_once(':') {
        Some((host, port)) => (host, port.parse().ok().filter(|port| *port > 0)?),
        None => (text, default_port),
    };
    let valid = !host.is_empty()
        && host
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '.' || c == '-');
    valid.then(|| (host.to_ascii_lowercase(), port))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_link_carries_what_a_phone_needs_and_no_device_key() {
        let hello = Hello {
            id: "pc1".into(),
            name: "Anshy's PC".into(),
            system: "Windows".into(),
            kind: PeerKind::Computer,
            port: 47821,
            hosts: vec!["192.168.1.20".into(), "100.64.0.7".into()],
            fingerprint: Some(Fingerprint([0xab; 32])),
            api: API,
        };
        let link = link("abc-_DEF", &hello, None);
        assert_eq!(
            link,
            format!(
                "talkmate://sync?v=1&code=abc-_DEF&fp={}&port=47821&id=pc1&name=Anshy%27s%20PC&host=192.168.1.20&host=100.64.0.7",
                "ab".repeat(32)
            )
        );
    }

    #[test]
    fn typed_addresses_are_read_with_or_without_a_port() {
        let read = |text| parse_address(text, 47821);
        assert_eq!(read("192.168.1.20"), Some(("192.168.1.20".into(), 47821)));
        assert_eq!(read(" 100.64.0.7:5000 "), Some(("100.64.0.7".into(), 5000)));
        assert_eq!(
            read("My-PC.tailnet.ts.net"),
            Some(("my-pc.tailnet.ts.net".into(), 47821))
        );
        assert_eq!(read("https://my-pc:47821/"), Some(("my-pc".into(), 47821)));
        assert_eq!(read("[fd7a::1]:7"), Some(("fd7a::1".into(), 7)));
        assert_eq!(read("fd7a::1"), Some(("fd7a::1".into(), 47821)));
        for bad in ["", "a b", "host:0", "host:port", "x/y", "[nope]", "a_b"] {
            assert_eq!(read(bad), None, "{bad}");
        }
    }
}
