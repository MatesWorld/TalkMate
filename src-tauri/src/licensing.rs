//! Licence status is informational. Dictation requires no activation.
//! Remove stored keys only after a definitive invalid or revoked response.

use std::path::{Path, PathBuf};
use std::sync::Mutex;

use chrono::Utc;
use serde::{Deserialize, Serialize};
use specta::Type;

use crate::stores::json_file;

const STATE_FILE: &str = "licensing.json";

#[derive(Serialize, Deserialize, Debug, Clone)]
#[serde(rename_all = "camelCase")]
pub struct StoredLicence {
    pub key: String,
    pub activated_at: String,
}

#[derive(Serialize, Deserialize, Debug, Clone, Default)]
#[serde(rename_all = "camelCase", default)]
struct LicensingState {
    licence: Option<StoredLicence>,
}

/// Licence status for display in Settings.
#[derive(Serialize, Debug, Clone, PartialEq, Eq, Type)]
#[serde(tag = "state", rename_all = "snake_case")]
pub enum LicensingStatus {
    Community,
    Licensed { key_masked: String },
}

/// The licence service's definitive answers. Anything else (timeouts, 5xx,
/// unparsable bodies) is inconclusive and must change nothing.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Verdict {
    Valid,
    Invalid,
    Revoked,
}

#[derive(Deserialize)]
struct ValidateResponse {
    valid: bool,
    #[serde(default)]
    reason: Option<String>,
}

pub struct LicensingStore {
    state: Mutex<LicensingState>,
    path: PathBuf,
}

impl LicensingStore {
    pub fn load(app_data_dir: &Path) -> Self {
        let path = app_data_dir.join(STATE_FILE);
        let state = json_file::load_or(&path, LicensingState::default());
        Self {
            state: Mutex::new(state),
            path,
        }
    }

    pub fn status(&self) -> LicensingStatus {
        status_for(&self.lock())
    }

    /// The stored key, for the background re-check.
    pub fn stored_key(&self) -> Option<String> {
        self.lock()
            .licence
            .as_ref()
            .map(|licence| licence.key.clone())
    }

    pub fn store_licence(&self, key: &str) {
        self.mutate(|state| {
            state.licence = Some(StoredLicence {
                key: key.to_string(),
                activated_at: now_iso8601(),
            });
        });
    }

    /// Returns true when the verdict removed the stored licence.
    pub fn record_validation(&self, key: &str, verdict: Verdict) -> bool {
        if verdict == Verdict::Valid {
            return false;
        }
        let mut cleared = false;
        self.mutate(|state| {
            // A verdict only counts against the key it was issued for: the
            // user may have activated a replacement while the check for the
            // old key was still in flight.
            let matches = state
                .licence
                .as_ref()
                .is_some_and(|licence| licence.key == key);
            if !matches {
                return;
            }
            state.licence = None;
            cleared = true;
        });
        cleared
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, LicensingState> {
        self.state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    fn mutate(&self, apply: impl FnOnce(&mut LicensingState)) {
        let mut state = self.lock();
        apply(&mut state);
        if let Err(error) = json_file::save(&*state, &self.path) {
            log::warn!("Failed to persist licensing state: {error:#}");
        }
    }
}

/// Asks the site whether `key` is genuine. `Err` means "could not find out".
pub async fn validate_remotely(key: &str) -> anyhow::Result<Verdict> {
    validate_url(&format!("{}/api/licence/validate", crate::site_url()), key).await
}

async fn validate_url(url: &str, key: &str) -> anyhow::Result<Verdict> {
    let response = reqwest::Client::new()
        .post(url)
        .json(&serde_json::json!({ "key": key }))
        .timeout(std::time::Duration::from_secs(15))
        .send()
        .await?;
    // Only a well-formed 200 is a definitive answer; other statuses are
    // treated as an unreachable service, not an invalid key.
    if response.status() != reqwest::StatusCode::OK {
        anyhow::bail!("licence service answered {}", response.status());
    }
    let body: ValidateResponse = response.json().await?;
    Ok(match (body.valid, body.reason.as_deref()) {
        (true, _) => Verdict::Valid,
        (false, Some("revoked")) => Verdict::Revoked,
        (false, Some("not_found")) => Verdict::Invalid,
        (false, _) => anyhow::bail!("licence service gave no definitive reason"),
    })
}

fn now_iso8601() -> String {
    Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Millis, true)
}

fn status_for(state: &LicensingState) -> LicensingStatus {
    if let Some(licence) = &state.licence {
        return LicensingStatus::Licensed {
            key_masked: mask_key(&licence.key),
        };
    }
    LicensingStatus::Community
}

/// Enough of the key to recognise it, not enough to share it.
fn mask_key(key: &str) -> String {
    match key.rsplit_once('-') {
        Some((_, tail)) => format!("TALK-····-{tail}"),
        None => "TALK-····".to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn expired_beta_upgrades_to_community_offline() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join(STATE_FILE), r#"{"beta":{"active":false}}"#).unwrap();
        assert_eq!(
            LicensingStore::load(dir.path()).status(),
            LicensingStatus::Community
        );
    }

    #[test]
    fn first_launch_uses_community_licence_offline() {
        let dir = tempfile::tempdir().unwrap();
        let store = LicensingStore::load(dir.path());
        assert_eq!(store.status(), LicensingStatus::Community);
    }

    #[test]
    fn existing_paid_install_stays_licensed_offline() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(
            dir.path().join(STATE_FILE),
            r#"{
            "trialStartedAt": "2026-01-01T00:00:00Z",
            "licence": {"key": "TALK-AAAAA-BBBBB", "activatedAt": "2026-01-02T00:00:00Z"}
        }"#,
        )
        .unwrap();
        let store = LicensingStore::load(dir.path());
        assert_eq!(
            store.status(),
            LicensingStatus::Licensed {
                key_masked: "TALK-····-BBBBB".into()
            }
        );
    }

    #[test]
    fn revoked_key_returns_to_community_licence() {
        let dir = tempfile::tempdir().unwrap();
        let store = LicensingStore::load(dir.path());
        store.store_licence("TALK-AAAAA-BBBBB");
        store.record_validation("TALK-AAAAA-BBBBB", Verdict::Revoked);
        assert_eq!(store.status(), LicensingStatus::Community);
    }

    #[test]
    fn valid_verdict_keeps_licence() {
        let dir = tempfile::tempdir().unwrap();
        let store = LicensingStore::load(dir.path());
        store.store_licence("TALK-AAAAA-BBBBB");
        store.record_validation("TALK-AAAAA-BBBBB", Verdict::Valid);
        assert!(matches!(store.status(), LicensingStatus::Licensed { .. }));
    }

    #[test]
    fn verdict_for_a_replaced_key_changes_nothing() {
        let dir = tempfile::tempdir().unwrap();
        let store = LicensingStore::load(dir.path());
        store.store_licence("TALK-NEWWW-BBBBB");
        store.record_validation("TALK-OLDDD-AAAAA", Verdict::Revoked);
        assert!(matches!(store.status(), LicensingStatus::Licensed { .. }));
    }

    #[tokio::test]
    async fn licence_check_omits_installation_id_and_only_accepts_definitive_answers() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        use tokio::net::TcpListener;

        for (status, body, expected) in [
            (200, r#"{"valid":true}"#, Some(Verdict::Valid)),
            (
                200,
                r#"{"valid":false,"reason":"revoked"}"#,
                Some(Verdict::Revoked),
            ),
            (
                200,
                r#"{"valid":false,"reason":"not_found"}"#,
                Some(Verdict::Invalid),
            ),
            (503, r#"{"valid":false}"#, None),
            (200, r#"{"valid":false}"#, None),
            (200, r#"{"valid":false,"reason":"unavailable"}"#, None),
            (200, r#"{"valid":null}"#, None),
        ] {
            let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let url = format!(
                "http://{}/api/licence/validate",
                listener.local_addr().unwrap()
            );
            let server = tokio::spawn(async move {
                let (mut socket, _) = listener.accept().await.unwrap();
                let mut request = Vec::new();
                loop {
                    let mut chunk = [0; 4096];
                    let size = socket.read(&mut chunk).await.unwrap();
                    assert!(size > 0);
                    request.extend_from_slice(&chunk[..size]);
                    let text = String::from_utf8_lossy(&request).to_lowercase();
                    if let Some((headers, body)) = text.split_once("\r\n\r\n") {
                        let length: usize = headers
                            .lines()
                            .find_map(|line| line.strip_prefix("content-length: "))
                            .unwrap()
                            .parse()
                            .unwrap();
                        if body.len() >= length {
                            assert!(!headers.contains("x-talkmate-installation-id"));
                            assert!(body.contains("talk-aaaaa-bbbbb"));
                            break;
                        }
                    }
                }
                let response = format!("HTTP/1.1 {status} Test\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
                socket.write_all(response.as_bytes()).await.unwrap();
            });
            let verdict = validate_url(&url, "TALK-AAAAA-BBBBB").await;
            assert_eq!(verdict.ok(), expected);
            server.await.unwrap();
        }
    }
}
