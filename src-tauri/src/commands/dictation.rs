use tauri::{AppHandle, Manager};

/// Re-run the last dictation whose text could not be inserted.
#[tauri::command]
#[specta::specta]
pub async fn retry_failed_dictation(app: AppHandle) -> Result<(), String> {
    crate::actions::retry_failed_dictation(app).await
}

/// The failure toast's time is up. A recording that could not be saved stays.
#[tauri::command]
#[specta::specta]
pub fn dismiss_failed_dictation(app: AppHandle) {
    crate::actions::dismiss_failed_dictation(&app);
}

/// Select the current setup example, or clear it when leaving practice.
#[tauri::command]
#[specta::specta]
pub fn set_onboarding_practice(
    app: AppHandle,
    round: Option<talkmate_core::cleanup::practice::PracticeRound>,
    double_tap_binding: Option<String>,
) {
    let round = round.filter(|_| crate::window_presentation::setup_is_active(&app));
    let previous = std::mem::replace(
        &mut *crate::actions::ONBOARDING_PRACTICE.lock().unwrap(),
        round.map(|round| crate::actions::PracticeLesson {
            round,
            double_tap_binding,
        }),
    );
    if previous.is_some() && round.is_none() {
        app.state::<crate::TranscriptionCoordinator>()
            .cancel_practice();
    }
}
