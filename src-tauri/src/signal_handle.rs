use crate::TranscriptionCoordinator;
#[cfg(unix)]
use log::debug;
use log::warn;
use tauri::{AppHandle, Manager};

#[cfg(unix)]
use signal_hook::consts::SIGUSR2;
#[cfg(unix)]
use signal_hook::iterator::Signals;
#[cfg(unix)]
use std::thread;

/// Send a transcription input to the coordinator.
/// Used by signal handlers, CLI flags, and any other external trigger.
pub fn send_transcription_input(app: &AppHandle, binding_id: &str, source: &str) {
    if let Some(c) = app.try_state::<TranscriptionCoordinator>() {
        c.send_input(
            binding_id,
            source,
            true,
            false,
            crate::settings::TranscribeHotkeyKind::Standard,
        );
        // Tray and editor actions have no physical release. Complete the
        // press so the next Write for me shortcut can end this recording.
        if binding_id == crate::settings::WRITE_ID {
            c.send_input(
                binding_id,
                source,
                false,
                false,
                crate::settings::TranscribeHotkeyKind::Standard,
            );
        }
    } else {
        warn!("TranscriptionCoordinator not initialized");
    }
}

/// Listen for Unix signals that remotely toggle transcription.
///
/// SIGUSR2 toggles transcription on all Unix platforms. SIGUSR1 is left
/// untouched: on Linux, WebKitGTK's JavaScriptCore garbage collector sends
/// SIGUSR1 to its own threads to suspend them, so handling it caused phantom
/// recordings on every GC cycle.
#[cfg(unix)]
pub fn setup_signal_handler(app_handle: AppHandle) {
    let mut signals =
        Signals::new([SIGUSR2]).expect("failed to register transcription signal handlers");
    debug!("Signal handler registered (SIGUSR2)");
    thread::spawn(move || {
        for sig in signals.forever() {
            let (binding_id, signal_name) = match sig {
                SIGUSR2 => ("transcribe", "SIGUSR2"),
                _ => continue,
            };
            debug!("Received {signal_name}");
            send_transcription_input(&app_handle, binding_id, signal_name);
        }
    });
}
