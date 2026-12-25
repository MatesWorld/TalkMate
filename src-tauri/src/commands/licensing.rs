use std::sync::Arc;

use tauri::{AppHandle, Emitter, Manager};

use crate::licensing::{self, LicensingStatus, LicensingStore, Verdict};

#[tauri::command]
#[specta::specta]
pub fn get_licensing_status(app: AppHandle) -> LicensingStatus {
    app.state::<Arc<LicensingStore>>().status()
}

/// Refresh only a saved customer's key. Dictation never waits for the result.
pub fn refresh_saved_key(app: &AppHandle) {
    let store = Arc::clone(&app.state::<Arc<LicensingStore>>());
    let Some(key) = store.stored_key() else {
        return;
    };
    let app = app.clone();
    tauri::async_runtime::spawn(async move {
        match licensing::validate_remotely(&key).await {
            Ok(verdict) => {
                if store.record_validation(&key, verdict) {
                    let _ = app.emit("licensing-changed", ());
                }
            }
            Err(error) => log::debug!("Licence check skipped: {error:#}"),
        }
    });
}

/// Validates a pasted key against the site and caches it on success. The error
/// string is a code for the frontend to localise: "invalid", "revoked", or
/// "network".
#[tauri::command]
#[specta::specta]
pub async fn activate_licence(app: AppHandle, key: String) -> Result<LicensingStatus, String> {
    let key = key.trim().to_uppercase();
    if key.is_empty() {
        return Err("invalid".into());
    }
    match licensing::validate_remotely(&key).await {
        Ok(Verdict::Valid) => {
            let store = app.state::<Arc<LicensingStore>>();
            store.store_licence(&key);
            let _ = app.emit("licensing-changed", ());
            Ok(store.status())
        }
        Ok(Verdict::Revoked) => Err("revoked".into()),
        Ok(Verdict::Invalid) => Err("invalid".into()),
        Err(error) => {
            log::warn!("Licence activation could not reach the licence service: {error:#}");
            Err("network".into())
        }
    }
}
