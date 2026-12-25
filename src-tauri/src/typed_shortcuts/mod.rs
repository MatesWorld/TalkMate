//! The two native front ends own their caret, window and input events. They
//! read a snapshot of the same rules without touching disk on a keypress.
use std::sync::{Arc, OnceLock, RwLock};

use crate::settings::{AppSettings, Theme, TypedShortcutsMode};
use crate::tray_i18n::get_tray_translations;
use talkmate_core::{typed_shortcuts::Matcher, VoiceShortcut};
use tauri::AppHandle;

#[cfg(target_os = "macos")]
mod macos;
#[cfg(windows)]
mod popup;
#[cfg(windows)]
mod windows;

#[derive(Clone)]
struct Config {
    rules: Arc<Matcher>,
    mode: TypedShortcutsMode,
    theme: Theme,
    language: String,
    space: String,
    close: String,
}

impl Config {
    fn new(settings: &AppSettings, rules: Arc<Matcher>) -> Self {
        let language = settings.app_language.clone();
        let labels = get_tray_translations(Some(language.clone()));
        Self {
            rules,
            language,
            mode: settings.typed_shortcuts,
            theme: settings.theme,
            space: labels.space_key,
            close: labels.close_suggestion,
        }
    }
}

static CURRENT: OnceLock<RwLock<Arc<Config>>> = OnceLock::new();

fn enabled() -> Option<Arc<Config>> {
    if crate::pause::is_paused() {
        return None;
    }
    let c = CURRENT.get()?.read().ok()?;
    (c.mode != TypedShortcutsMode::Off && c.rules.limit() > 0).then(|| c.clone())
}

pub fn start(app: &AppHandle, shortcuts: Vec<VoiceShortcut>) {
    let config = Config::new(
        &crate::settings::get_settings(app),
        Arc::new(Matcher::new(shortcuts)),
    );
    if CURRENT.set(RwLock::new(Arc::new(config))).is_err() {
        return;
    }
    #[cfg(windows)]
    windows::start();
    #[cfg(target_os = "macos")]
    macos::start(app);
}

pub fn configure(settings: &AppSettings) {
    let Some(current) = CURRENT.get() else { return };
    let mut cfg = current.write().unwrap_or_else(|e| e.into_inner());
    if cfg.mode == settings.typed_shortcuts
        && cfg.theme == settings.theme
        && cfg.language == settings.app_language
    {
        return;
    }
    *cfg = Arc::new(Config::new(settings, cfg.rules.clone()));
    drop(cfg);
    refresh();
}

pub fn set_rules(shortcuts: &[VoiceShortcut]) {
    let Some(current) = CURRENT.get() else { return };
    let rules = Arc::new(Matcher::new(shortcuts.to_vec()));
    let mut cfg = current.write().unwrap_or_else(|e| e.into_inner());
    Arc::make_mut(&mut cfg).rules = rules;
    drop(cfg);
    refresh();
}

pub fn refresh() {
    #[cfg(windows)]
    windows::refresh();
    #[cfg(target_os = "macos")]
    macos::refresh();
}
