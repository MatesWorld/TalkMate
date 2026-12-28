use crate::dictation_session::RecoverableDictationStore;
use crate::managers::audio::AudioRecordingManager;
use crate::shortcut;
use crate::TranscriptionCoordinator;
use log::info;
use std::sync::Arc;
use tauri::{AppHandle, Manager};

// Re-export all utility modules for easy access
// pub use crate::audio_feedback::*;
pub use crate::clipboard::*;
pub use crate::overlay::*;
pub use crate::tray::*;

/// Centralized cancellation function that can be called from anywhere in the app.
/// Serialize teardown with starts so cancellation cannot clear a newer dictation.
pub fn cancel_current_operation(app: &AppHandle) {
    if let Some(coordinator) = app.try_state::<TranscriptionCoordinator>() {
        coordinator.request_cancel();
    }
}

/// Runs only on the dictation coordinator, including cancel-then-start gestures.
pub(crate) fn cancel_current_operation_now(app: &AppHandle) {
    // Escape, a card's close button or a new dictation also ends Write for me.
    crate::write::discard(app);
    stop_current_operation_now(app);
}

/// The cancellation itself, without ending Write for me.
pub(crate) fn stop_current_operation_now(app: &AppHandle) {
    info!("Initiating operation cancellation...");

    // Unregister the cancel and copy shortcuts asynchronously
    shortcut::unregister_cancel_shortcut(app);
    shortcut::unregister_copy_fallback_shortcut(app);

    // Cancel any ongoing recording
    let audio_manager = app.state::<Arc<AudioRecordingManager>>();
    #[cfg(any(target_os = "macos", windows))]
    crate::draw::cancel(app);
    let generation = audio_manager.cancel_generation();
    audio_manager.cancel_recording();
    app.state::<Arc<crate::insertion::FocusedInsertionService>>()
        .drafts
        .cancel(generation);
    let cancelled_generation = audio_manager.cancel_generation();
    app.state::<Arc<crate::dictation_session::DictationSessionStore>>()
        .clear();

    // Failed audio is intentionally short-lived: Escape/dismissal releases it.
    if let Some(recoverable) = app.try_state::<Arc<RecoverableDictationStore>>() {
        recoverable.clear();
    }

    // Update tray icon and hide overlay
    set_tray_state(app, crate::tray::TrayIconState::Idle);
    hide_recording_overlay(app);

    // Notify coordinator so it can keep lifecycle state coherent.
    if let Some(coordinator) = app.try_state::<TranscriptionCoordinator>() {
        coordinator.notify_cancel(cancelled_generation);
    }

    info!("Operation cancellation completed - returned to idle state");
}

/// Check if using the Wayland display server protocol
#[cfg(target_os = "linux")]
pub fn is_wayland() -> bool {
    std::env::var("WAYLAND_DISPLAY").is_ok()
        || std::env::var("XDG_SESSION_TYPE")
            .map(|v| v.to_lowercase() == "wayland")
            .unwrap_or(false)
}

/// Check if running on KDE Plasma desktop environment
#[cfg(target_os = "linux")]
pub fn is_kde_plasma() -> bool {
    std::env::var("XDG_CURRENT_DESKTOP")
        .map(|v| v.to_uppercase().contains("KDE"))
        .unwrap_or(false)
        || std::env::var("KDE_SESSION_VERSION").is_ok()
}

/// Check if running on KDE Plasma with Wayland
#[cfg(target_os = "linux")]
pub fn is_kde_wayland() -> bool {
    is_wayland() && is_kde_plasma()
}
