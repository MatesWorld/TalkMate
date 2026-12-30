use crate::settings::SoundTheme;
use crate::settings::{self, AppSettings};
// Keep playback devices inside rodio's CPAL version; capture uses newer CPAL.
use log::{debug, error, warn};
use rodio::cpal::{
    self,
    traits::{DeviceTrait, HostTrait},
};
use rodio::DeviceSinkBuilder;
use std::fs::File;
use std::io::BufReader;
use std::path::PathBuf;
use std::thread;
use tauri::{AppHandle, Manager};

pub enum SoundType {
    Start,
    Inserted,
    Failed,
}

fn resolve_sound_path(
    app: &AppHandle,
    settings: &AppSettings,
    sound_type: SoundType,
) -> Option<PathBuf> {
    // The failure chime is not themeable; every theme shares the bundled one.
    if matches!(sound_type, SoundType::Failed) {
        return app
            .path()
            .resolve(
                "resources/native_failed.wav",
                tauri::path::BaseDirectory::Resource,
            )
            .ok();
    }
    let sound_file = get_sound_path(settings, sound_type);
    app.path()
        .resolve(&sound_file, get_sound_base_dir(settings))
        .ok()
}

fn get_sound_path(settings: &AppSettings, sound_type: SoundType) -> String {
    match (settings.sound_theme, sound_type) {
        (SoundTheme::Custom, SoundType::Start) => "custom_start.wav".to_string(),
        (SoundTheme::Custom, _) => "custom_stop.wav".to_string(),
        (_, SoundType::Start) => settings.sound_theme.to_start_path(),
        (_, _) => settings.sound_theme.to_stop_path(),
    }
}

fn get_sound_base_dir(settings: &AppSettings) -> tauri::path::BaseDirectory {
    match settings.sound_theme {
        SoundTheme::Custom => tauri::path::BaseDirectory::AppData,
        _ => tauri::path::BaseDirectory::Resource,
    }
}

pub fn play_feedback_sound(app: &AppHandle, sound_type: SoundType) {
    if let Some(play) = prepare_feedback(app, sound_type) {
        thread::spawn(play);
    }
}

pub fn play_feedback_sound_blocking(app: &AppHandle, sound_type: SoundType) {
    if let Some(play) = prepare_feedback(app, sound_type) {
        play();
    }
}

fn prepare_feedback(
    app: &AppHandle,
    sound_type: SoundType,
) -> Option<impl FnOnce() + Send + 'static> {
    let settings = settings::get_settings(app);
    if !settings.audio_feedback {
        return None;
    }
    let path = resolve_sound_path(app, &settings, sound_type)?;
    Some(move || {
        if let Err(e) = play_audio_file(
            &path,
            settings.selected_output_device,
            settings.audio_feedback_volume,
        ) {
            error!("Failed to play sound '{}': {}", path.display(), e);
        }
    })
}

fn selected_output<T>(
    mut devices: impl Iterator<Item = T>,
    name: &str,
    matches: impl Fn(&T, &str) -> Option<bool>,
) -> Option<T> {
    devices.find(|device| matches(device, name).unwrap_or(false))
}

fn play_audio_file(
    path: &std::path::Path,
    selected_device: Option<String>,
    volume: f32,
) -> Result<(), Box<dyn std::error::Error>> {
    let selected = match selected_device.as_deref() {
        None | Some("Default") => None,
        Some(name) => {
            let devices = cpal::default_host().output_devices()?;
            let found = selected_output(devices, name, |device, name| {
                Some(device.description().ok()?.name() == name)
            });
            if found.is_none() {
                warn!("Device '{name}' not found, using default device");
            }
            found
        }
    };
    let stream_builder = match selected {
        Some(device) => DeviceSinkBuilder::from_device(device)?,
        None => {
            debug!("Using default device");
            DeviceSinkBuilder::from_default_device()?
        }
    };

    let stream_handle = stream_builder.open_stream()?;
    let mixer = stream_handle.mixer();

    let file = File::open(path)?;
    let buf_reader = BufReader::new(file);

    let sink = rodio::play(mixer, buf_reader)?;
    sink.set_volume(volume);
    sink.sleep_until_end();

    Ok(())
}

#[cfg(test)]
mod tests {
    #[test]
    fn skips_unreadable_outputs_and_falls_back_when_none_match() {
        let find = |name: &str| {
            super::selected_output(
                [None, Some("Speaker"), Some("Headset")].into_iter(),
                name,
                |device, name| device.map(|actual| actual == name),
            )
        };
        assert_eq!(find("Headset"), Some(Some("Headset")));
        assert_eq!(find("Missing"), None);
    }
}
