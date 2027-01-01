pub mod ai_models;
pub mod audio;
pub mod dictation;
pub mod history;
pub mod licensing;
pub mod microphone_check;
pub mod network_sync;
pub mod notes;
pub mod readiness;
pub mod stores;

use crate::managers::audio::AudioRecordingManager;
use crate::settings::{get_settings, write_settings, AppSettings, LogLevel};
use crate::utils::cancel_current_operation;
use std::sync::Arc;
use tauri::{AppHandle, Manager};

#[tauri::command]
#[specta::specta]
pub fn cancel_operation(app: AppHandle) {
    cancel_current_operation(&app);
}

/// Commit the active dictation from the overlay's accept (✓) button — the same
/// finish path a toggle-off or hold-release takes.
#[tauri::command]
#[specta::specta]
pub fn finish_operation(app: AppHandle) {
    if let Some(coordinator) = app.try_state::<crate::TranscriptionCoordinator>() {
        coordinator.notify_finish();
    }
}

/// Register the shortcuts the Copy Fallback Modal answers to while it shows:
/// Close (Escape by default) dismisses it, Copy (the system copy chord)
/// copies the dictation, and Save to Notes (Cmd+S / Ctrl+S) saves it. The
/// pipeline unregisters Escape when it finishes, so the modal re-arms it on
/// appear, matching the native app (Escape is live the whole time the panel
/// shows). Dismissing the modal (any path) routes through cancel_operation,
/// which releases all of them again.
#[tauri::command]
#[specta::specta]
pub fn arm_copy_fallback_shortcuts(app: AppHandle) {
    // Arm first: the cancel registration then picks the modal's Close key.
    crate::shortcut::register_copy_fallback_shortcut(&app);
    crate::shortcut::register_cancel_shortcut(&app);
}

/// Lets Escape close the failure toast on screen. The dictation that failed
/// gives Escape back as it ends, so the toast asks for it once it shows.
#[tauri::command]
#[specta::specta]
pub fn arm_failure_toast_shortcut(app: AppHandle) {
    crate::shortcut::register_failure_toast_shortcut(&app);
}

/// Match the native fallback panel's tactile close acknowledgement on macOS.
/// Other platforms have no equivalent system gesture for this control.
#[tauri::command]
#[specta::specta]
pub fn perform_alignment_haptic() {
    #[cfg(target_os = "macos")]
    {
        use objc2_app_kit::{
            NSHapticFeedbackManager, NSHapticFeedbackPattern, NSHapticFeedbackPerformanceTime,
            NSHapticFeedbackPerformer,
        };

        let performer = NSHapticFeedbackManager::defaultPerformer();
        performer.performFeedbackPattern_performanceTime(
            NSHapticFeedbackPattern::Alignment,
            NSHapticFeedbackPerformanceTime::Now,
        );
    }
}

/// Report the Copy Fallback Modal card and close-button rects (viewport CSS px,
/// relative to the overlay window). The non-activating panel needs native cursor
/// tracking for both the paused countdown and close-button hover treatment.
#[tauri::command]
#[specta::specta]
#[allow(clippy::too_many_arguments)]
pub fn set_modal_hover_rect(
    app: AppHandle,
    left: f64,
    top: f64,
    width: f64,
    height: f64,
    close_left: f64,
    close_top: f64,
    close_width: f64,
    close_height: f64,
) {
    crate::overlay::set_modal_hover_rect(
        &app,
        left,
        top,
        width,
        height,
        close_left,
        close_top,
        close_width,
        close_height,
    );
}

/// What the recording overlay should currently be showing. The overlay webview
/// pulls this on load and whenever its window becomes visible, so a
/// `show-overlay` event dropped while the hidden webview's JS was suspended
/// self-heals instead of leaving a blank capsule.
#[tauri::command]
#[specta::specta]
pub fn get_overlay_state() -> crate::overlay::OverlayHydration {
    crate::overlay::overlay_hydration()
}

/// Called by the overlay page once a presentation other than the capsule, or
/// the TalkMate Bar (`bar`), is drawn, so its window is revealed without
/// flashing the parked capsule.
#[tauri::command]
#[specta::specta]
pub fn reveal_overlay(app: AppHandle, bar: bool) {
    crate::overlay::reveal_overlay(&app, bar);
}

/// Called by the overlay page before it draws a different TalkMate Bar
/// layout, so the bar's window fits what it shows.
#[tauri::command]
#[specta::specta]
pub fn set_bar_layout(app: AppHandle, layout: crate::overlay::BarLayout) {
    crate::overlay::set_bar_layout(&app, layout);
}

/// Shows the TalkMate Bar's toast window, without focus, at the bottom-right
/// corner of the screen that holds the bar, or hides it. Its page shows the
/// Undo toast for a delete in a bar menu.
#[tauri::command]
#[specta::specta]
pub fn set_bar_toast_shown(app: AppHandle, shown: bool) {
    crate::overlay::set_bar_toast_shown(&app, shown);
}

/// Opens TalkMate on its Voice Shortcuts page with the new-shortcut dialog
/// open. The TalkMate Bar's empty shortcut list.
#[tauri::command]
#[specta::specta]
pub fn open_new_voice_shortcut(app: AppHandle) {
    crate::window_presentation::main(&app, Some("shortcuts/add".into()));
}

/// Clear the overlay's cached visibility and use its native hide adapter.
/// Cards ask for this as their time runs out, so it never hides a dictation
/// that has just replaced one.
#[tauri::command]
#[specta::specta]
pub fn dismiss_overlay_presentation(app: AppHandle) {
    if crate::overlay::capsule_visible() {
        return;
    }
    if crate::overlay::overlay_hydration().state == "copy_fallback" {
        release_copy_fallback(&app);
    }
    crate::overlay::hide_recording_overlay(&app);
}

/// Gives back the Copy Fallback Modal's keys. Unlike a cancellation, this
/// leaves a paste that runs alone. With the capsule turned off a dictation can
/// run behind the modal: Escape is its own then.
fn release_copy_fallback(app: &AppHandle) {
    let dictating = app.state::<Arc<AudioRecordingManager>>().is_recording();
    if !dictating && !crate::tray::is_busy(app) {
        crate::shortcut::unregister_cancel_shortcut(app);
    }
    crate::shortcut::unregister_copy_fallback_shortcut(app);
}

/// Says a copy or a save from a card or the TalkMate Bar is done, or that the
/// copy failed: the card leaves at once and a toast takes its place. A
/// dictation that has just started keeps the screen, and so does the Write for
/// me editor, which the toast would cover.
#[tauri::command]
#[specta::specta]
pub fn show_result_toast(app: AppHandle, toast: crate::overlay::ResultToast) {
    if crate::overlay::capsule_visible() {
        return;
    }
    let current = crate::overlay::overlay_hydration();
    match current.state.as_str() {
        "copy_fallback" if current.visible => release_copy_fallback(&app),
        "write" if current.visible => {
            if !crate::write::discard_card(&app) {
                return;
            }
            crate::shortcut::unregister_cancel_shortcut(&app);
        }
        // Try again in the failure's own toast, which is replaced.
        "copy_failed" if current.visible => {}
        _ if crate::write::editor_open(&app) => return,
        _ => {}
    }
    crate::overlay::show_result_toast(&app, toast);
}

/// The OS appearance, read straight from the system.
///
/// Picking an explicit theme makes the app force its own appearance
/// (`apply_window_theme` -> `WebviewWindow::set_theme`, which on macOS sets
/// `NSApp.appearance`). That also drives the webview's `prefers-color-scheme`,
/// so the frontend cannot use that media query to learn what the *OS* is set
/// to — it has to ask here. `None` means we can't tell on this platform and
/// the caller should fall back to the media query, which is accurate there:
/// `apply_window_theme` is compiled only for macOS and Windows.
#[tauri::command]
#[specta::specta]
pub fn get_system_theme() -> Option<String> {
    #[cfg(target_os = "macos")]
    {
        use objc2_foundation::{NSString, NSUserDefaults};
        let defaults = NSUserDefaults::standardUserDefaults();
        let style = defaults.stringForKey(&NSString::from_str("AppleInterfaceStyle"));
        // The key is absent in Light mode and "Dark" in Dark mode.
        return Some(match style {
            Some(value) if value.to_string().eq_ignore_ascii_case("dark") => "dark".to_string(),
            _ => "light".to_string(),
        });
    }
    #[cfg(target_os = "windows")]
    {
        use winreg::enums::HKEY_CURRENT_USER;
        use winreg::RegKey;
        return RegKey::predef(HKEY_CURRENT_USER)
            .open_subkey("Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize")
            .ok()
            .and_then(|key| key.get_value::<u32, _>("AppsUseLightTheme").ok())
            .map(|light| if light == 1 { "light" } else { "dark" }.to_string());
    }
    #[cfg(not(any(target_os = "macos", target_os = "windows")))]
    None
}

#[tauri::command]
#[specta::specta]
pub fn get_app_settings(app: AppHandle) -> Result<AppSettings, String> {
    Ok(get_settings(&app))
}

#[specta::specta]
#[tauri::command]
pub fn set_log_level(app: AppHandle, level: LogLevel) -> Result<(), String> {
    let tauri_log_level: tauri_plugin_log::LogLevel = level.into();
    let log_level: log::Level = tauri_log_level.into();
    // Update the file log level atomic so the filter picks up the new level
    crate::FILE_LOG_LEVEL.store(
        log_level.to_level_filter() as u8,
        std::sync::atomic::Ordering::Relaxed,
    );

    let mut settings = get_settings(&app);
    settings.log_level = level;
    write_settings(&app, settings);

    Ok(())
}

/// Try to initialize Enigo (keyboard/mouse simulation).
/// On macOS, this will return an error if accessibility permissions are not granted.
#[specta::specta]
#[tauri::command]
pub fn initialize_enigo(app: AppHandle) -> Result<(), String> {
    use crate::input::EnigoState;

    if app.try_state::<EnigoState>().is_some() {
        log::debug!("Enigo already initialized");
        return Ok(());
    }

    match EnigoState::new() {
        Ok(enigo_state) => {
            app.manage(enigo_state);
            log::info!("Enigo initialized successfully after permission grant");
            Ok(())
        }
        Err(e) => {
            if cfg!(target_os = "macos") {
                log::warn!(
                    "Failed to initialize Enigo: {} (accessibility permissions may not be granted)",
                    e
                );
            } else {
                log::warn!("Failed to initialize Enigo: {}", e);
            }
            Err(format!("Failed to initialize input system: {}", e))
        }
    }
}

/// Marker state to track if shortcuts have been initialized.
pub struct ShortcutsInitialized;

/// Initialize keyboard shortcuts.
/// On macOS, this should be called after accessibility permissions are granted.
/// This is idempotent - calling it multiple times is safe.
#[specta::specta]
#[tauri::command]
pub fn initialize_shortcuts(app: AppHandle) -> Result<(), String> {
    if app.try_state::<ShortcutsInitialized>().is_some() {
        log::debug!("Shortcuts already initialized");
        return Ok(());
    }

    crate::shortcut::init_shortcuts(&app);

    // Mark as initialized before reconciling the macOS Secure Input fallback.
    app.manage(ShortcutsInitialized);
    crate::secure_input::reconcile_fallback(&app);

    // Permission onboarding is complete at this boundary, so focused-insertion
    // prewarming can start announcing assistive access as apps activate.
    app.state::<std::sync::Arc<crate::insertion::FocusedInsertionService>>()
        .start_prewarm();

    // Prepare the selected device now so the first dictation does not pay
    // discovery and stream-build costs; on-demand capture remains paused until
    // the hotkey is pressed. While TalkMate is paused, a resume prepares it.
    if crate::pause::is_paused() {
        log::info!("Shortcuts initialized while paused");
        return Ok(());
    }
    let recording = Arc::clone(&app.state::<Arc<crate::managers::audio::AudioRecordingManager>>());
    std::thread::spawn(move || {
        if let Err(error) = recording.start_microphone_stream() {
            log::debug!("Microphone launch preparation skipped: {error:#}");
        }
    });

    log::info!("Shortcuts initialized successfully");
    Ok(())
}
