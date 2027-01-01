//! Shared shortcut event handling logic
//!
//! This module contains the common logic for handling shortcut events,
//! used by both the Tauri and handy-keys implementations.

use log::warn;
use tauri::{AppHandle, Manager};

use super::gesture::GestureInput;
use crate::actions::ACTION_MAP;
use crate::gesture_coordinator::is_transcribe_binding;
use crate::settings::{
    get_settings, AppSettings, TranscribeHotkeyKind, PUSH_TO_TALK_SLOTS, TOGGLE_BAR_ID,
};
use crate::TranscriptionCoordinator;

/// A modifier that could start the bar chord isn't a standalone tap until
/// it comes up. Respect left/right variants and custom bar shortcuts.
fn dictation_input(settings: &AppSettings, hotkey: &str, pressed: bool) -> GestureInput {
    if !pressed {
        return GestureInput::BindingReleased;
    }
    let Ok(hold) = hotkey.parse::<handy_keys::Hotkey>() else {
        return GestureInput::BindingPressed;
    };
    if hold.key.is_some() || !settings.is_idle_binding(TOGGLE_BAR_ID) {
        return GestureInput::BindingPressed;
    }
    for id in crate::settings::slots_of(TOGGLE_BAR_ID) {
        let Some(binding) = settings.shortcut(&id).filter(|binding| binding.is_set()) else {
            continue;
        };
        // More modifiers may follow before the final key.
        if binding
            .current_binding
            .parse::<handy_keys::Hotkey>()
            .is_ok_and(|bar| hold.modifiers.matches(bar.modifiers & hold.modifiers))
        {
            return GestureInput::ChordPrefixPressed;
        }
    }
    GestureInput::BindingPressed
}

/// Handle a shortcut event from either implementation.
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
                dictation_input(&settings, hotkey_string, is_pressed),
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

#[cfg(test)]
mod tests {
    use super::super::gesture::{GestureAction, GestureMachine, HotkeyShape, TriggerMode};
    use super::*;
    use crate::settings::{get_default_settings, OverlayStyle};
    use std::time::{Duration, Instant};

    #[test]
    fn the_bar_chord_keeps_hands_free_running_and_a_lone_tap_still_stops_it() {
        for hold in ["alt_left", "option"] {
            let mut settings = get_default_settings();
            settings
                .shortcut_mut(TOGGLE_BAR_ID)
                .unwrap()
                .current_binding = format!("{hold}+b");
            let mut machine = GestureMachine::new(HotkeyShape::HoldModifiers, TriggerMode::Hold);
            let start = Instant::now();
            let at = |ms| start + Duration::from_millis(ms);
            let down = dictation_input(&settings, hold, true);
            let up = dictation_input(&settings, hold, false);
            assert_eq!(machine.handle(down, at(0)), [GestureAction::StartDictation]);
            assert!(machine.handle(up, at(70)).is_empty());
            assert!(machine.handle(down, at(150)).is_empty());
            assert!(machine.handle(up, at(220)).is_empty());
            assert!(machine.is_latched());

            assert!(machine.handle(down, at(1200)).is_empty());
            assert!(machine
                .handle(GestureInput::OtherKeyDown, at(1260))
                .is_empty());
            assert!(machine.handle(up, at(1300)).is_empty());
            assert!(machine.is_latched() && machine.is_dictating());
            assert!(machine.handle(down, at(1600)).is_empty());
            assert_eq!(machine.handle(up, at(1670)), [GestureAction::StopDictation]);
        }
    }

    #[test]
    fn only_an_enabled_bar_chord_with_matching_modifiers_defers_a_toggle() {
        use GestureInput::{BindingPressed, ChordPrefixPressed};
        let mut settings = get_default_settings();
        settings
            .shortcut_mut(TOGGLE_BAR_ID)
            .unwrap()
            .current_binding
            .clear();
        assert_eq!(dictation_input(&settings, "option", true), BindingPressed);
        settings
            .shortcut_mut("toggle_talkmate_bar_2")
            .unwrap()
            .current_binding = "alt_left+shift+b".into();
        assert_eq!(
            dictation_input(&settings, "alt_left", true),
            ChordPrefixPressed
        );
        assert_eq!(
            dictation_input(&settings, "option", true),
            ChordPrefixPressed
        );
        assert_eq!(
            dictation_input(&settings, "alt_right", true),
            BindingPressed
        );
        assert_eq!(
            dictation_input(&settings, "alt_left+space", true),
            BindingPressed
        );
        settings.overlay_style = OverlayStyle::None;
        assert_eq!(dictation_input(&settings, "alt_left", true), BindingPressed);
    }
}
