use crate::{
    audio_toolkit::AudioRecorder, managers::audio::AudioRecordingManager, settings::get_settings,
};
use cpal::traits::HostTrait;
use std::sync::{Arc, Mutex};
use tauri::{AppHandle, Emitter, Manager};

#[derive(Default)]
pub struct MicrophoneCheck(Mutex<CheckState>);

#[derive(Default)]
struct CheckState {
    session: Option<String>,
    recorder: Option<AudioRecorder>,
}

#[derive(Clone, serde::Serialize)]
struct Levels {
    session: String,
    levels: Vec<f32>,
}

fn close_recorder(recorder: Option<AudioRecorder>) {
    if let Some(mut recorder) = recorder {
        let _ = recorder.close();
    }
}

/// Invalidate pending opens immediately; native stream shutdown stays off the UI thread.
pub fn stop(app: &AppHandle, session: Option<&str>) {
    let state = app.state::<MicrophoneCheck>();
    let mut state = state.0.lock().unwrap();
    if session.is_some() && state.session.as_deref() != session {
        return;
    }
    state.session = None;
    let recorder = state.recorder.take();
    drop(state);
    tauri::async_runtime::spawn_blocking(move || close_recorder(recorder));
}

#[tauri::command]
#[specta::specta]
pub async fn start_microphone_check(app: AppHandle, session: String) -> Result<(), String> {
    if !crate::window_presentation::setup_is_active(&app) {
        return Err("Setup Assistant is closed".into());
    }
    let previous = {
        let state = app.state::<MicrophoneCheck>();
        let mut state = state.0.lock().unwrap();
        state.session = Some(session.clone());
        state.recorder.take()
    };
    tauri::async_runtime::spawn_blocking(move || {
        close_recorder(previous);
        let state = app.state::<MicrophoneCheck>();
        if state.0.lock().unwrap().session.as_ref() != Some(&session) {
            return Ok(());
        }
        let settings = get_settings(&app);
        let manager = app.state::<Arc<AudioRecordingManager>>();
        let device = manager.microphone_for_check(&settings);
        let event_app = app.clone();
        let event_session = session.clone();
        let mut recorder = AudioRecorder::new()
            .map_err(|error| error.to_string())?
            .with_selected_channel(settings.selected_channel)
            .with_level_monitoring()
            .with_level_callback(move |levels| {
                let _ = event_app.emit_to(
                    "setup",
                    "microphone-check-levels",
                    Levels {
                        session: event_session.clone(),
                        levels,
                    },
                );
            });
        if let Err(error) = recorder.open(device) {
            let message = error.to_string();
            let _ = recorder.close();
            return Err(message);
        }
        let setup_active = crate::window_presentation::setup_is_active(&app);
        let mut state = state.0.lock().unwrap();
        if setup_active && state.session.as_ref() == Some(&session) {
            state.recorder = Some(recorder);
        } else {
            drop(state);
            close_recorder(Some(recorder));
        }
        Ok(())
    })
    .await
    .map_err(|error| error.to_string())?
}

#[tauri::command]
#[specta::specta]
pub async fn stop_microphone_check(app: AppHandle, session: String) -> Result<(), String> {
    let recorder = {
        let state = app.state::<MicrophoneCheck>();
        let mut state = state.0.lock().unwrap();
        if state.session.as_ref() != Some(&session) {
            return Ok(());
        }
        state.session = None;
        state.recorder.take()
    };
    tauri::async_runtime::spawn_blocking(move || close_recorder(recorder))
        .await
        .map_err(|error| error.to_string())
}

#[derive(serde::Serialize, specta::Type)]
#[serde(rename_all = "snake_case")]
pub enum MicrophoneSetting {
    SelectedMicrophone,
    ClamshellMicrophone,
}

#[derive(serde::Serialize, specta::Type)]
pub struct MicrophoneCheckInput {
    setting: MicrophoneSetting,
    default_device: Option<String>,
}

/// The selector follows the same closed-lid override and default input as dictation.
#[tauri::command]
#[specta::specta]
pub async fn get_microphone_check_input(app: AppHandle) -> Result<MicrophoneCheckInput, String> {
    tauri::async_runtime::spawn_blocking(move || {
        let settings = get_settings(&app);
        MicrophoneCheckInput {
            setting: if AudioRecordingManager::uses_clamshell_microphone(&settings) {
                MicrophoneSetting::ClamshellMicrophone
            } else {
                MicrophoneSetting::SelectedMicrophone
            },
            default_device: crate::audio_toolkit::get_cpal_host()
                .default_input_device()
                .and_then(|device| crate::audio_toolkit::audio::device_name(&device).ok()),
        }
    })
    .await
    .map_err(|error| error.to_string())
}
