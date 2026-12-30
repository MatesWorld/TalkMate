//! Shared shortcut event handling logic
//!
//! This module contains the common logic for handling shortcut events,
//! used by both the Tauri and handy-keys implementations.

use log::warn;
use tauri::{AppHandle, Manager};

use crate::actions::ACTION_MAP;
use crate::gesture_coordinator::is_transcribe_binding;
use crate::settings::{get_settings, TranscribeHotkeyKind, PUSH_TO_TALK_SLOTS};
use crate::TranscriptionCoordinator;

/// Handle a shortcut event from either implementation.
///
/// This function contains the shared logic for:
/// - Looking up the action in ACTION_MAP
/// - Handling the cancel binding (fires on press only)
/// - Handling push-to-talk mode (start on press, stop on release)
/// - Handling toggle mode (toggle state on press only)
///
/// # Arguments
/// * `app` - The Tauri app handle
/// * `binding_id` - The ID of the binding (e.g., "push_to_talk", "cancel")
/// * `hotkey_string` - The string representation of the hotkey
/// * `is_pressed` - Whether this is a key press (true) or release (false)
pub fn handle_shortcut_event(
    app: &AppHandle,
    binding_id: &str,
    hotkey_string: &str,
    is_pressed: bool,
) {
    if is_pressed
        && !crate::development::selected(app)
        && !crate::settings::is_dynamic_binding(binding_id)
    {
        return;
    }
    if let Some(generation) = binding_id.strip_prefix(super::WRITE_SWITCH_PREFIX) {
        if is_pressed {
            if let (Ok(generation), Some(coordinator)) = (
                generation.parse(),
                app.try_state::<TranscriptionCoordinator>(),
            ) {
                coordinator.switch_to_write(generation);
            }
        }
        return;
    }
    let settings = get_settings(app);
    // A second or third shortcut does what its action's first one does.
    let binding_id = crate::settings::action_of(binding_id);

    // Dictation bindings are handled by the coordinator. The slot decides the
    // mode: Push to talk records while held, Hands-free toggles.
    if is_transcribe_binding(binding_id) {
        if let Some(coordinator) = app.try_state::<TranscriptionCoordinator>() {
            let double_tap = settings
                .bindings
                .get(binding_id)
                .is_some_and(|binding| binding.double_tap);
            let kind = if double_tap {
                TranscribeHotkeyKind::DoubleTapModifier
            } else {
                TranscribeHotkeyKind::Standard
            };
            coordinator.send_input(
                binding_id,
                hotkey_string,
                is_pressed,
                // Write starts as a toggle. The coordinator also watches
                // the original Push to talk key for a held request.
                PUSH_TO_TALK_SLOTS.contains(&binding_id),
                kind,
            );
        } else {
            warn!("TranscriptionCoordinator is not initialized");
        }
        return;
    }

    let Some(action) = ACTION_MAP.get(binding_id) else {
        warn!(
            "No action defined in ACTION_MAP for shortcut ID '{}'. Shortcut: '{}', Pressed: {}",
            binding_id, hotkey_string, is_pressed
        );
        return;
    };

    // Cancel binding: fires on press. Its registration already scopes it to a
    // dictation in flight (recording through transcription and insertion) or
    // a showing Copy Fallback Modal; gating on "recording" here would make
    // Escape dead for everything after the microphone stops.
    if binding_id == "cancel" {
        if is_pressed {
            action.start(app, binding_id, hotkey_string);
        }
        return;
    }

    // Remaining bindings (e.g. the Copy Fallback Modal chords) use simple start/stop on press/release.
    if is_pressed {
        action.start(app, binding_id, hotkey_string);
    } else {
        action.stop(app, binding_id, hotkey_string);
    }
}
