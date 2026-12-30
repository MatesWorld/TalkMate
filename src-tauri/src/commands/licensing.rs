use std::sync::Arc;

use tauri::{AppHandle, Emitter, Manager};

use crate::licensing::{self, LicensingStatus, LicensingStore};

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
