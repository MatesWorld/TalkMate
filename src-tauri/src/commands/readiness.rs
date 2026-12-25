//! What the windows ask about whether dictation can start. ServeMate
//! runs and keeps the models (`ai_models.rs` shows them); the app only knows
//! whether a dictation can start (`model_readiness.rs`).

use std::sync::Arc;

use tauri::{AppHandle, Manager};

use crate::model_readiness::{DictationReadiness, ModelReadiness};
use crate::settings::{get_settings, write_settings};

#[tauri::command]
#[specta::specta]
pub fn get_dictation_readiness(app: AppHandle) -> DictationReadiness {
    app.state::<Arc<ModelReadiness>>().status(&app)
}

#[tauri::command]
#[specta::specta]
pub fn retry_dictation_models(app: AppHandle) {
    crate::model_readiness::retry(&app);
}

/// Ends the Setup Assistant. Setup has downloaded a speech model through the
/// server and put it in use by then, unless a paired computer's API
/// transcribes; the model may still be loading, which
/// the first dictation waits for.
#[tauri::command]
#[specta::specta]
pub fn complete_talkmate_onboarding(app: AppHandle) -> Result<(), String> {
    if !crate::model_readiness::speech_installed(&app) {
        return Err("A speech model must be downloaded before continuing".into());
    }
    let mut settings = get_settings(&app);
    settings.onboarding_completed = true;
    write_settings(&app, settings);
    // The TalkMate Bar waits for setup to finish.
    crate::overlay::refresh_capsule_layout(&app);
    Ok(())
}
