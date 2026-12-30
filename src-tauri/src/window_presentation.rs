//! Owns which primary window is shown. Setup and the main app never share a webview.
use std::sync::Mutex;

use serde::Serialize;
use specta::Type;
use tauri::{AppHandle, Emitter, Manager, WebviewWindow};

#[derive(Clone, Debug, Serialize, Type)]
pub struct WindowPresentation {
    pub id: u32,
    pub setup_step: Option<u32>,
    pub section: Option<String>,
    pub reveal: bool,
    /// Setup has just finished its practice: the main window greets the user
    /// once, over Home.
    pub all_set: bool,
}

impl WindowPresentation {
    fn label(&self) -> &'static str {
        if self.setup_step.is_some() {
            "setup"
        } else {
            "main"
        }
    }
}

#[derive(Default)]
pub struct PresentationState(Mutex<Presentation>);

#[derive(Default)]
struct Presentation {
    request: WindowPresentation,
    ready: bool,
    setup_window: SetupWindowState,
}

#[derive(Clone, Copy, Default, PartialEq, Eq)]
enum SetupWindowState {
    #[default]
    Absent,
    Creating,
    Live,
    Destroying,
}

#[derive(Debug, PartialEq, Eq)]
enum SetupWindowAction {
    Create,
    Destroy,
}

impl Default for WindowPresentation {
    fn default() -> Self {
        Self {
            id: 0,
            setup_step: None,
            section: None,
            reveal: false,
            all_set: false,
        }
    }
}

impl Presentation {
    /// Native creation and destruction finish asynchronously. Keep the latest
    /// request, but never reuse a dying window or create the same label twice.
    fn next_setup_action(&mut self) -> Option<SetupWindowAction> {
        match (self.request.setup_step.is_some(), self.setup_window) {
            (true, SetupWindowState::Absent) => {
                self.setup_window = SetupWindowState::Creating;
                Some(SetupWindowAction::Create)
            }
            (false, SetupWindowState::Live) => {
                self.setup_window = SetupWindowState::Destroying;
                Some(SetupWindowAction::Destroy)
            }
            _ => None,
        }
    }

    fn select(&mut self, step: Option<u32>, section: Option<String>, reveal: bool) {
        self.request = WindowPresentation {
            id: self.request.id + 1,
            setup_step: step,
            section,
            reveal,
            all_set: false,
        };
        self.ready = false;
    }

    /// Raising shows the window as the user left it: it carries no section, so
    /// an old navigation (e.g. opening Settings) is not replayed.
    fn raise(&mut self) -> bool {
        if self.request.id == 0 || (self.request.setup_step.is_none() && !self.request.reveal) {
            self.select(None, None, true);
            true
        } else {
            self.request.reveal = true;
            false
        }
    }

    fn acknowledge(&mut self, id: u32, label: &str) -> bool {
        if self.request.id != id
            || self.request.label() != label
            || (label == "setup"
                && matches!(
                    self.setup_window,
                    SetupWindowState::Absent | SetupWindowState::Destroying
                ))
        {
            return false;
        }
        // Home has rendered this request. A reloaded webview must not replay
        // the greeting when it reads the same request again.
        self.request.all_set = false;
        self.ready = true;
        self.can_reveal()
    }

    fn can_reveal(&self) -> bool {
        self.ready
            && self.request.reveal
            && (self.request.setup_step.is_none() || self.setup_window == SetupWindowState::Live)
    }

    fn setup_destroyed(&mut self) -> Option<WindowPresentation> {
        self.setup_window = SetupWindowState::Absent;
        if self.request.setup_step.is_some() {
            // The replacement must not accept messages from the retiring webview.
            self.request.id += 1;
            self.ready = false;
            Some(self.request.clone())
        } else {
            None
        }
    }
}

/// Setup's fixed frame, and the main window's size on its first launch: the
/// size the screens are designed for, shrunk to fit smaller displays.
pub fn default_size(app: &AppHandle) -> tauri::LogicalSize<f64> {
    let (mut width, mut height) = (1280.0, 800.0);
    if let Ok(Some(monitor)) = app.primary_monitor() {
        let scale = monitor.scale_factor();
        let area = monitor.work_area().size;
        width = f64::min(width, area.width as f64 / scale * 0.95);
        height = f64::min(height, area.height as f64 / scale * 0.95);
    }
    tauri::LogicalSize::new(width, height)
}

/// Build on a worker: WebView2 creation can deadlock inside native event handlers.
fn create_setup_window(app: &AppHandle) -> tauri::Result<WebviewWindow> {
    let size = default_size(app);
    #[cfg_attr(target_os = "linux", allow(unused_mut))]
    let mut builder = tauri::WebviewWindowBuilder::new(
        app,
        "setup",
        tauri::WebviewUrl::App("/?window=setup".into()),
    )
    .title(crate::development::name())
    .inner_size(size.width, size.height)
    .resizable(false)
    .maximizable(false)
    .center()
    .visible(false);
    #[cfg(target_os = "macos")]
    {
        builder = builder
            .title_bar_style(tauri::TitleBarStyle::Overlay)
            .hidden_title(true);
    }
    // Windows: no native title bar; WindowControls.tsx draws ours.
    #[cfg(target_os = "windows")]
    {
        builder = builder
            .decorations(false)
            .shadow(true)
            .skip_taskbar(!crate::tray::show_dock_icon(app));
    }
    builder.build()
}

/// Reconcile window ownership on the native event thread after each transition.
fn sync_setup_window(app: &AppHandle) {
    let action = app
        .state::<PresentationState>()
        .0
        .lock()
        .unwrap()
        .next_setup_action();
    match action {
        Some(SetupWindowAction::Create) => {
            let app = app.clone();
            std::thread::spawn(move || {
                let result = create_setup_window(&app);
                let handle = app.clone();
                let _ = app.run_on_main_thread(move || {
                    let state = handle.state::<PresentationState>();
                    let mut state = state.0.lock().unwrap();
                    state.setup_window = if result.is_ok() {
                        SetupWindowState::Live
                    } else {
                        SetupWindowState::Absent
                    };
                    let reveal = state.request.setup_step.is_some() && state.can_reveal();
                    drop(state);
                    if let Err(error) = result {
                        log::error!("Could not create setup window: {error}");
                        if setup_is_active(&handle) {
                            select(&handle, None, None, true);
                        }
                        return;
                    }
                    #[cfg(any(target_os = "windows", target_os = "macos"))]
                    crate::shortcut::apply_window_theme(
                        &handle,
                        crate::settings::get_settings(&handle).theme,
                    );
                    if reveal {
                        crate::show_window(&handle, "setup");
                    }
                    // The user may have left setup while its webview was building.
                    sync_setup_window(&handle);
                });
            });
        }
        Some(SetupWindowAction::Destroy) => {
            if let Some(window) = app.get_webview_window("setup") {
                if let Err(error) = window.destroy() {
                    app.state::<PresentationState>()
                        .0
                        .lock()
                        .unwrap()
                        .setup_window = SetupWindowState::Live;
                    log::warn!("Could not release setup window: {error}");
                }
            }
        }
        None => {}
    }
}

/// RunEvent arrives after Tauri removes the old window from its manager.
pub fn window_destroyed(app: &AppHandle, label: &str) {
    if label == "setup" {
        let state = app.state::<PresentationState>();
        let request = state.0.lock().unwrap().setup_destroyed();
        if let Some(request) = request {
            if let Err(error) = app.emit("window-presentation", request) {
                log::error!("Could not send replacement setup presentation: {error}");
            }
        }
        sync_setup_window(app);
    }
}

// Called on the native event thread so hiding, selecting and revealing cannot interleave.
fn select(app: &AppHandle, step: Option<u32>, section: Option<String>, reveal: bool) {
    select_request(app, step, section, reveal, false);
}

fn select_request(
    app: &AppHandle,
    step: Option<u32>,
    section: Option<String>,
    reveal: bool,
    all_set: bool,
) {
    for label in ["main", "setup"] {
        if let Some(window) = app.get_webview_window(label) {
            if let Err(error) = window.hide() {
                log::warn!("Could not hide {label}: {error}");
            }
        }
    }
    // Each new setup run starts at its fixed size, centred.
    if step.is_some() {
        if let Some(window) = app.get_webview_window("setup") {
            if let Err(error) = window.set_size(default_size(app)) {
                log::warn!("Could not size setup: {error}");
            }
            let _ = window.center();
        }
    }
    crate::commands::microphone_check::stop(app, None);
    crate::commands::dictation::set_onboarding_practice(app.clone(), None, None);
    let state = app.state::<PresentationState>();
    let request = {
        let mut state = state.0.lock().unwrap();
        state.select(step, section, reveal);
        state.request.all_set = all_set;
        state.request.clone()
    };
    if let Err(error) = app.emit("window-presentation", request) {
        log::error!("Could not send window presentation: {error}");
    }
    sync_setup_window(app);
}

pub fn main(app: &AppHandle, section: Option<String>) {
    let handle = app.clone();
    if let Err(error) = app.run_on_main_thread(move || select(&handle, None, section, true)) {
        log::error!("Could not open main window: {error}");
    }
}

/// Opens setup at its Downloading screen. The screen's position differs by
/// platform, so the wizard maps this number to it (`DOWNLOAD_ENTRY` in
/// OnboardingWizard.tsx).
pub const SETUP_DOWNLOAD_STEP: u32 = 4;

pub fn setup(app: &AppHandle) {
    setup_at(app, 0);
}

pub fn setup_at(app: &AppHandle, step: u32) {
    let handle = app.clone();
    if let Err(error) = app.run_on_main_thread(move || select(&handle, Some(step), None, true)) {
        log::error!("Could not open setup window: {error}");
    }
}

/// Dock and taskbar requests raise the current window without resetting setup.
pub fn raise_current(app: &AppHandle) {
    let handle = app.clone();
    let _ = app.run_on_main_thread(move || {
        let state = handle.state::<PresentationState>();
        let mut state = state.0.lock().unwrap();
        let notify = state.raise();
        let request = state.request.clone();
        let ready = state.can_reveal();
        drop(state);
        if notify {
            let _ = handle.emit("window-presentation", request);
        } else if ready {
            crate::show_window(&handle, request.label());
        }
    });
}

/// Closing setup stops its hooks and practice session, without opening the app.
pub fn close(app: &AppHandle, label: &str) {
    let state = app.state::<PresentationState>();
    let mut state = state.0.lock().unwrap();
    if state.request.label() != label {
        return;
    }
    if label == "setup" {
        drop(state);
        select(app, None, None, false);
    } else {
        state.request.reveal = false;
    }
}

/// Setup is open and the user is in it, so a dictation belongs to setup.
/// Dictating into another app while setup is open behaves as usual.
pub fn setup_has_focus(app: &AppHandle) -> bool {
    setup_is_active(app)
        && app
            .get_webview_window("setup")
            .and_then(|window| window.is_focused().ok())
            .unwrap_or(false)
}

pub fn setup_is_active(app: &AppHandle) -> bool {
    app.state::<PresentationState>()
        .0
        .lock()
        .unwrap()
        .request
        .setup_step
        .is_some()
}

#[tauri::command]
#[specta::specta]
pub fn get_window_presentation(app: AppHandle) -> WindowPresentation {
    app.state::<PresentationState>()
        .0
        .lock()
        .unwrap()
        .request
        .clone()
}

/// Startup checks may choose setup only until the user explicitly navigates.
#[tauri::command]
#[specta::specta]
pub fn complete_window_startup(
    app: AppHandle,
    setup_step: Option<u32>,
    recovery: bool,
) -> Result<(), String> {
    let handle = app.clone();
    app.run_on_main_thread(move || {
        if handle
            .state::<PresentationState>()
            .0
            .lock()
            .unwrap()
            .request
            .id
            != 0
        {
            return;
        }
        let settings = crate::settings::get_settings(&handle);
        let args = handle.state::<crate::CliArgs>();
        let tray_available = settings.show_tray_icon && !args.no_tray;
        // Opening the app shows its window. It stays in the tray when started
        // at login (`--start-hidden`) or only to control dictation. macOS
        // cannot tell a login start apart, so it shows the window only until
        // setup is done.
        let background = args.start_hidden || args.toggle_transcription || args.cancel;
        let opened =
            !background && (cfg!(not(target_os = "macos")) || !settings.onboarding_completed);
        let reveal = recovery || opened || !tray_available || (tauri::is_dev() && !background);
        select(&handle, setup_step, None, reveal);
    })
    .map_err(|error| error.to_string())
}

#[tauri::command]
#[specta::specta]
pub fn open_setup_assistant(app: AppHandle) {
    setup(&app);
}

#[tauri::command]
#[specta::specta]
pub fn window_content_ready(app: AppHandle, window: WebviewWindow, id: u32) -> Result<(), String> {
    let handle = app.clone();
    let label = window.label().to_owned();
    app.run_on_main_thread(move || {
        let reveal = {
            let state = handle.state::<PresentationState>();
            let mut state = state.0.lock().unwrap();
            // Fast Refresh can acknowledge the same presentation again.
            // Never raise a background preview over the one being compared.
            let refresh = tauri::is_dev() && state.ready;
            state.acknowledge(id, &label) && !refresh
        };
        if reveal {
            crate::show_window(&handle, &label);
        }
    })
    .map_err(|error| error.to_string())
}

/// Leaves setup for Home. `all_set` greets the user there, once: setup ended
/// with its practice, not only a download.
#[tauri::command]
#[specta::specta]
pub fn finish_setup_window(app: AppHandle, id: u32, all_set: bool) -> Result<(), String> {
    let handle = app.clone();
    app.run_on_main_thread(move || {
        let state = handle.state::<PresentationState>();
        let state = state.0.lock().unwrap();
        if state.request.id != id || state.request.setup_step.is_none() {
            return;
        }
        drop(state);
        select_request(&handle, None, Some("home".into()), true, all_set);
    })
    .map_err(|error| error.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stale_or_wrong_window_cannot_reveal_after_navigation() {
        let mut state = Presentation::default();
        state.select(Some(0), None, true);
        let setup_id = state.request.id;
        state.select(None, Some("home".into()), true);
        assert!(!state.acknowledge(setup_id, "setup"));
        assert!(!state.acknowledge(state.request.id, "setup"));
        assert!(state.acknowledge(state.request.id, "main"));
    }

    #[test]
    fn only_the_finishing_request_carries_the_greeting() {
        let mut state = Presentation::default();
        state.select(None, Some("home".into()), true);
        state.request.all_set = true;
        let home = state.request.id;
        // Neither raising the window nor a stale acknowledgment consumes it.
        assert!(!state.raise());
        assert_eq!(state.request.id, home);
        assert!(!state.acknowledge(home - 1, "main"));
        assert!(!state.acknowledge(home, "setup"));
        assert!(state.request.all_set);
        assert!(state.acknowledge(home, "main"));
        assert!(!state.request.all_set);
        assert!(!state.raise());
        assert!(!state.request.all_set);
        state.select(None, Some("settings".into()), true);
        assert!(!state.request.all_set);
    }

    #[test]
    fn raising_hidden_main_publishes_an_explicit_request_but_preserves_setup() {
        let mut state = Presentation::default();
        state.select(None, Some("settings".into()), false);
        let hidden_id = state.request.id;
        assert!(state.raise());
        assert!(state.request.id > hidden_id);
        assert!(state.request.reveal);
        assert_eq!(state.request.section, None);
        assert!(!state.ready);
        state.select(Some(3), None, false);
        let setup_id = state.request.id;
        assert!(!state.raise());
        assert_eq!(state.request.id, setup_id);
        assert_eq!(state.request.setup_step, Some(3));
        assert!(state.request.reveal);
    }

    #[test]
    fn hidden_startup_and_reopened_setup_keep_their_own_readiness() {
        let mut state = Presentation::default();
        state.select(Some(0), None, false);
        assert_eq!(state.next_setup_action(), Some(SetupWindowAction::Create));
        assert!(!state.acknowledge(state.request.id, "setup"));
        assert!(state.ready);
        state.setup_window = SetupWindowState::Live;
        assert!(!state.can_reveal());
        state.select(Some(3), None, true);
        assert!(!state.ready);
        assert_eq!(state.request.setup_step, Some(3));
        assert!(state.acknowledge(state.request.id, "setup"));
    }

    #[test]
    fn duplicate_opens_share_creation_and_closing_discards_the_finished_window() {
        let mut state = Presentation::default();
        state.select(Some(0), None, true);
        assert_eq!(state.next_setup_action(), Some(SetupWindowAction::Create));
        let first_id = state.request.id;
        state.select(Some(3), None, true);
        assert_eq!(state.next_setup_action(), None);
        assert!(!state.acknowledge(first_id, "setup"));
        state.select(None, None, false);
        assert_eq!(state.next_setup_action(), None);
        state.setup_window = SetupWindowState::Live;
        assert!(!state.can_reveal());
        assert_eq!(state.next_setup_action(), Some(SetupWindowAction::Destroy));
    }

    #[test]
    fn reopening_waits_for_destruction_and_for_the_new_windows_content() {
        let mut state = Presentation {
            setup_window: SetupWindowState::Live,
            ..Presentation::default()
        };
        state.select(None, None, false);
        assert_eq!(state.next_setup_action(), Some(SetupWindowAction::Destroy));
        state.select(Some(3), None, true);
        assert_eq!(state.next_setup_action(), None);
        // Even an acknowledgement for the new request cannot reuse the dying view.
        assert!(!state.acknowledge(state.request.id, "setup"));
        assert!(!state.ready);
        let retiring_id = state.request.id;
        let replacement = state.setup_destroyed().unwrap();
        assert!(replacement.id > retiring_id);
        assert_eq!(replacement.setup_step, Some(3));
        assert!(replacement.reveal);
        assert_eq!(state.next_setup_action(), Some(SetupWindowAction::Create));
        assert!(!state.acknowledge(retiring_id, "setup"));
        assert!(!state.ready);
        assert!(!state.acknowledge(state.request.id, "setup"));
        assert!(state.ready);
        state.setup_window = SetupWindowState::Live;
        assert!(!state.acknowledge(retiring_id, "setup"));
        assert!(state.can_reveal());
    }
}
