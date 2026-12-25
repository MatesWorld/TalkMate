//! The same local identity survives upgrades.
use std::path::Path;
use std::time::Duration;

use crate::stores::json_file;

pub struct Installation(Option<String>);

impl Installation {
    pub fn load(app_data_dir: &Path) -> Self {
        Self(load_installation_id(app_data_dir))
    }

    pub fn id(&self) -> Option<&str> {
        self.0.as_deref()
    }

    pub fn report_activity(&self) {
        let production = !cfg!(debug_assertions) && !tauri::is_dev();
        let Some(request) = self.activity_request(production) else {
            return;
        };
        tauri::async_runtime::spawn(async move {
            if let Err(error) = request
                .send()
                .await
                .and_then(reqwest::Response::error_for_status)
            {
                log::debug!("Activity check-in skipped: {error:#}");
            }
        });
    }

    fn activity_request(&self, production: bool) -> Option<reqwest::RequestBuilder> {
        if !production {
            return None;
        }
        let id = self.id()?;
        Some(
            reqwest::Client::new()
                .get(format!("{}/api/activity", crate::site_url()))
                .header("X-TalkMate-Installation-ID", id)
                .header(reqwest::header::CACHE_CONTROL, "no-cache")
                .timeout(Duration::from_secs(15)),
        )
    }
}

/// Keep identity separate from access state. Never report an ID that could not
/// be saved: otherwise each restart could count as a new installation.
fn load_installation_id(app_data_dir: &Path) -> Option<String> {
    let path = app_data_dir.join("installation.json");
    if let Some(id) = json_file::load_or::<Option<String>>(&path, None) {
        if uuid::Uuid::parse_str(&id).is_ok_and(|id| id.get_version_num() == 4) {
            return Some(id);
        }
    }
    let id = uuid::Uuid::new_v4().to_string();
    match json_file::save(&id, &path) {
        Ok(()) => Some(id),
        Err(error) => {
            log::warn!("Installation counting unavailable: could not save ID: {error:#}");
            None
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn each_installation_keeps_one_random_id_across_upgrades() {
        let dir = tempfile::tempdir().unwrap();
        let other = tempfile::tempdir().unwrap();
        let fresh = Installation::load(dir.path());
        let id = fresh.id().unwrap();
        assert_eq!(uuid::Uuid::parse_str(id).unwrap().get_version_num(), 4);
        assert_eq!(Installation::load(dir.path()).id(), Some(id));
        assert_ne!(Installation::load(other.path()).id(), Some(id));
    }

    #[test]
    fn only_production_reports_and_sends_just_the_saved_id() {
        let dir = tempfile::tempdir().unwrap();
        let id = "9e1b0d6c-2222-4333-8444-555555555555";
        json_file::save(&id, &dir.path().join("installation.json")).unwrap();
        let installation = Installation::load(dir.path());
        assert!(installation.activity_request(false).is_none());
        let request = installation
            .activity_request(true)
            .unwrap()
            .build()
            .unwrap();
        assert_eq!(request.method(), reqwest::Method::GET);
        assert_eq!(request.url().path(), "/api/activity");
        assert_eq!(request.url().query(), None);
        assert_eq!(request.headers()["X-TalkMate-Installation-ID"], id);
        assert!(request.body().is_none());
    }

    #[test]
    fn failed_persistence_never_reports_a_temporary_id() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::create_dir(dir.path().join("installation.json")).unwrap();
        assert!(Installation::load(dir.path())
            .activity_request(true)
            .is_none());
    }
}
