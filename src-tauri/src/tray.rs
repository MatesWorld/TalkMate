//! System tray icon and menu.
//!
//! The tray is driven by a single *desired state* snapshot ([`TrayDesired`])
//! that callers update through [`set_tray_state`], [`refresh_tray_icon`] and
//! [`update_tray_menu`]. Every such call just records intent and schedules a
//! single applier on the main thread, which diffs the desired snapshot against
//! what is currently displayed and touches the native tray only for the parts
//! that actually changed. Requests that arrive while an apply is pending are
//! coalesced into it, so bursts of state changes never queue up native work.
//!
//! Serializing updates prevents concurrent rebuilds from leaving a stale menu.
//!
//! Exception: [`set_tray_visibility`] and [`recreate_tray_icon`] call the tray
//! directly. Visibility is a separate attribute that never participates in the
//! icon/menu diff, both are rare and user-initiated, and Tauri marshals them
//! onto the main thread so they serialize with the applier anyway. Re-showing
//! a hidden tray relies on tray-icon recreating it from the last applied
//! icon/menu/tooltip, so those must only ever be set through the applier.

use crate::settings;
use crate::tray_i18n::get_tray_translations;
use log::{debug, error, info, trace, warn};
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{Mutex, MutexGuard};
use std::time::Instant;
use tauri::image::Image;
use tauri::menu::{IconMenuItem, Menu, MenuItem, PredefinedMenuItem};
use tauri::tray::TrayIcon;
use tauri::{AppHandle, Manager, Theme};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TrayIconState {
    Idle,
    Recording,
    Transcribing,
}

impl TrayIconState {
    /// Recording and Transcribing share the same menu ("Cancel"), so only the
    /// idle/busy distinction matters for the menu.
    fn is_busy(self) -> bool {
        self != TrayIconState::Idle
    }
}

/// Everything the tray *menu* (and tooltip) is built from. When two snapshots
/// compare equal the menu is not rebuilt. The busy Cancel row is not an input:
/// it is inserted or removed in place (see [`TrayMenu`]).
#[derive(Clone, Debug, PartialEq, Eq)]
struct MenuInputs {
    warning: bool,
    /// macOS Accessibility permission is missing. Shows a "Missing: Accessibility"
    /// nudge that opens the Setup Assistant. Always false off macOS.
    permission_warning: bool,
    locale: String,
    /// TalkMate is paused: the row reads Resume, and the tooltip says so.
    paused: bool,
}

/// Complete description of what the tray should look like.
#[derive(Clone, Debug, PartialEq, Eq)]
struct TrayDesired {
    icon_path: &'static str,
    /// Show the Cancel row (recording or transcribing).
    busy: bool,
    menu: MenuInputs,
}

/// The native menu set on the tray. Dictation start and end only add or remove
/// the Cancel row, and turn the Pause row off and on: rebuilding the whole
/// menu held the main thread for up to ~190ms just as the Dictation Capsule
/// needed it to appear.
#[derive(Clone)]
struct TrayMenu {
    /// Inputs the menu was built from.
    inputs: MenuInputs,
    /// Whether the Cancel row is currently shown.
    busy: bool,
    menu: Menu<tauri::Wry>,
    cancel: MenuItem<tauri::Wry>,
    cancel_separator: PredefinedMenuItem<tauri::Wry>,
    /// Where the Cancel row goes: below the brand header and any warnings.
    cancel_position: usize,
    /// Pause TalkMate, or Resume. Off while a dictation runs, so none is lost.
    pause: MenuItem<tauri::Wry>,
}

impl TrayMenu {
    fn set_busy(&mut self, busy: bool) -> tauri::Result<()> {
        if busy == self.busy {
            return Ok(());
        }
        if busy {
            self.menu.insert_items(
                &[&self.cancel, &self.cancel_separator],
                self.cancel_position,
            )?;
        } else {
            self.menu.remove(&self.cancel)?;
            self.menu.remove(&self.cancel_separator)?;
        }
        self.pause.set_enabled(!busy)?;
        self.busy = busy;
        Ok(())
    }
}

/// How the native menu must change to match the desired snapshot.
#[derive(Debug, PartialEq, Eq)]
enum MenuUpdate {
    None,
    CancelRow,
    Rebuild,
}

/// `applied` is the inputs and busy state of the menu on the tray, if any.
fn menu_update(applied: Option<(&MenuInputs, bool)>, desired: &TrayDesired) -> MenuUpdate {
    match applied {
        Some((inputs, busy)) if *inputs == desired.menu => {
            if busy == desired.busy {
                MenuUpdate::None
            } else {
                MenuUpdate::CancelRow
            }
        }
        _ => MenuUpdate::Rebuild,
    }
}

struct TrayInner {
    /// Intent set by [`set_tray_state`].
    icon_state: TrayIconState,
    /// Latest computed snapshot, waiting to be (or just) applied.
    desired: Option<TrayDesired>,
    /// Icon the native tray currently shows. Only updated when `set_icon`
    /// succeeds, so a failed update is retried on the next sync.
    applied_icon: Option<&'static str>,
    /// Menu last successfully set on the tray; `None` forces a rebuild on the
    /// next sync. Only the main-thread applier reads or writes it. The tooltip
    /// is derived from the same inputs and set best-effort alongside the menu;
    /// it is not tracked separately.
    applied_menu: Option<TrayMenu>,
    /// An apply is scheduled on the main thread.
    pending: bool,
    /// Decoded icons by resource path so the main thread never touches disk.
    icons: HashMap<&'static str, Image<'static>>,
    /// Handed out to each sync request in trigger order, so a slow request
    /// can't overwrite the snapshot of one that was triggered after it.
    next_seq: u64,
    /// Sequence number of the request that produced `desired`.
    desired_seq: u64,
}

/// Tauri managed state owning the tray's desired/applied snapshots.
pub struct TrayState(Mutex<TrayInner>);

impl TrayState {
    pub fn new() -> Self {
        Self(Mutex::new(TrayInner {
            icon_state: TrayIconState::Idle,
            desired: None,
            applied_icon: None,
            applied_menu: None,
            pending: false,
            icons: HashMap::new(),
            next_seq: 0,
            desired_seq: 0,
        }))
    }

    fn lock(&self) -> MutexGuard<'_, TrayInner> {
        self.0.lock().unwrap_or_else(|poisoned| {
            warn!("Tray state mutex was poisoned, recovering");
            poisoned.into_inner()
        })
    }
}

impl Default for TrayState {
    fn default() -> Self {
        Self::new()
    }
}

#[derive(Clone, Debug, PartialEq)]
pub enum AppTheme {
    Dark,
    Light,
    Colored, // Pink/colored theme for Linux
}

/// Gets the current app theme, with Linux defaulting to Colored theme
pub fn get_current_theme(app: &AppHandle) -> AppTheme {
    if cfg!(target_os = "linux") {
        // On Linux, always use the colored theme
        AppTheme::Colored
    } else {
        // On Windows the tray icon sits on the taskbar, which follows the
        // *system* theme (SystemUsesLightTheme), not the app theme. With the
        // "Custom" personalization mode the two can differ (e.g. dark taskbar
        // + light apps), and the window theme would pick an icon that is
        // invisible against the taskbar.
        #[cfg(target_os = "windows")]
        if let Some(theme) = windows_taskbar_theme() {
            return theme;
        }

        // On other platforms, map system theme to our app theme
        if let Some(main_window) = app.get_webview_window("main") {
            match main_window.theme().unwrap_or(Theme::Dark) {
                Theme::Light => AppTheme::Light,
                Theme::Dark => AppTheme::Dark,
                _ => AppTheme::Dark, // Default fallback
            }
        } else {
            AppTheme::Dark
        }
    }
}

/// Reads the Windows taskbar theme from the registry.
///
/// Returns None if the value is missing (older Windows 10 builds default to a
/// dark taskbar there, but falling back to the window theme is safer than
/// guessing).
#[cfg(target_os = "windows")]
fn windows_taskbar_theme() -> Option<AppTheme> {
    use winreg::enums::HKEY_CURRENT_USER;
    use winreg::RegKey;

    let personalize = RegKey::predef(HKEY_CURRENT_USER)
        .open_subkey("Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize")
        .ok()?;
    let system_uses_light: u32 = personalize.get_value("SystemUsesLightTheme").ok()?;
    Some(if system_uses_light == 1 {
        AppTheme::Light
    } else {
        AppTheme::Dark
    })
}

/// Gets the appropriate icon path for the given theme and state.
///
/// `warning` overlays a badge on the idle icon while keyboard shortcuts are
/// blocked (macOS Secure Input); recording/transcribing states keep their
/// normal icons so in-flight activity stays recognizable. `paused` overlays a
/// pause badge on the idle icon instead, on every platform: paused, TalkMate
/// holds no shortcut that could be blocked.
///
/// The `tray_*` PNGs are 36x36 with the glyph from the native app's
/// MenuBarIcon asset (32x32 @2x) centered. tray-icon always draws the tray
/// image 18pt tall on macOS, so 36px renders 1:1 on retina and the glyph
/// comes out 14pt tall — the same size the native app draws it. Keep new
/// variants on this canvas or the menu bar icon changes size.
pub fn get_icon_path(
    theme: AppTheme,
    state: TrayIconState,
    warning: bool,
    paused: bool,
) -> &'static str {
    // Windows uses the app logo at rest, on either taskbar theme.
    #[cfg(target_os = "windows")]
    if state == TrayIconState::Idle {
        return if paused {
            "resources/talkmate_logo_paused.png"
        } else {
            "resources/talkmate_logo.png"
        };
    }

    if paused && state == TrayIconState::Idle {
        return match theme {
            AppTheme::Dark => "resources/tray_idle_paused_dark.png",
            AppTheme::Light => "resources/tray_idle_paused.png",
            AppTheme::Colored => "resources/talkmate_paused.png",
        };
    }

    if warning && state == TrayIconState::Idle {
        return match theme {
            AppTheme::Dark => "resources/tray_idle_warning_dark.png",
            AppTheme::Light => "resources/tray_idle_warning.png",
            // Linux never sets the warning flag (Secure Input is macOS-only),
            // but fall back to the normal icon just in case.
            AppTheme::Colored => "resources/talkmate.png",
        };
    }
    match (theme, state) {
        // `_dark` names the background theme: these assets contain light glyphs.
        (AppTheme::Dark, TrayIconState::Idle) => "resources/tray_idle_dark.png",
        (AppTheme::Dark, TrayIconState::Recording) => "resources/tray_recording_dark.png",
        (AppTheme::Dark, TrayIconState::Transcribing) => "resources/tray_transcribing_dark.png",
        // Light backgrounds use the dark glyphs in the unsuffixed assets.
        (AppTheme::Light, TrayIconState::Idle) => "resources/tray_idle.png",
        (AppTheme::Light, TrayIconState::Recording) => "resources/tray_recording.png",
        (AppTheme::Light, TrayIconState::Transcribing) => "resources/tray_transcribing.png",
        // Colored theme (Linux): the app logo at rest, coloured status icons while busy
        (AppTheme::Colored, TrayIconState::Idle) => "resources/talkmate.png",
        (AppTheme::Colored, TrayIconState::Recording) => "resources/recording.png",
        (AppTheme::Colored, TrayIconState::Transcribing) => "resources/transcribing.png",
    }
}

/// Sets the recording state shown by the tray (icon + Cancel menu).
pub fn set_tray_state(app: &AppHandle, state: TrayIconState) {
    sync_tray_with(app, |inner| inner.icon_state = state);
}

/// Re-syncs the tray after something other than the recording state changed
/// (theme, Secure Input warning). The recording state itself is preserved.
pub fn refresh_tray_icon(app: &AppHandle) {
    sync_tray(app);
}

/// Re-syncs the tray after something the menu depends on changed.
pub fn update_tray_menu(app: &AppHandle) {
    sync_tray(app);
}

/// Whether a dictation records or is being transcribed, as the tray shows it
/// (with its Cancel row).
pub fn is_busy(app: &AppHandle) -> bool {
    app.try_state::<TrayState>()
        .is_some_and(|state| state.lock().icon_state.is_busy())
}

/// Records the current desired tray state and schedules one apply on the main
/// thread (or lets an already-pending apply pick it up). Never blocks on the
/// main thread.
///
/// The snapshot (settings, model list, loaded state) is computed on the
/// *calling* thread on purpose: the main-thread applier must not take manager
/// locks that a worker may hold across slow work.
pub fn sync_tray(app: &AppHandle) {
    sync_tray_with(app, |_| {});
}

fn sync_tray_with(app: &AppHandle, update: impl FnOnce(&mut TrayInner)) {
    let Some(state) = app.try_state::<TrayState>() else {
        return;
    };

    // Record intent and claim a sequence number in one critical section, so
    // sequence order == the order in which state changes were requested.
    let (seq, icon_state) = {
        let mut inner = state.lock();
        update(&mut inner);
        inner.next_seq += 1;
        (inner.next_seq, inner.icon_state)
    };

    // Tray not built yet (early secure-input monitor callbacks). The intent
    // is kept and picked up by the first sync after the tray exists.
    if app.try_state::<TrayIcon>().is_none() {
        return;
    }

    let desired = compute_desired(app, icon_state);

    // Decode the icon off the main thread, once per path, outside the lock.
    let needs_icon = !state.lock().icons.contains_key(desired.icon_path);
    let loaded_icon = if needs_icon {
        match load_tray_icon(
            app.path()
                .resolve(desired.icon_path, tauri::path::BaseDirectory::Resource),
        ) {
            Ok(image) => Some(image),
            Err(err) => {
                error!("Failed to load tray icon '{}': {err}", desired.icon_path);
                None
            }
        }
    } else {
        None
    };

    let schedule = {
        let mut inner = state.lock();
        if let Some(image) = loaded_icon {
            inner.icons.insert(desired.icon_path, image);
        }
        if seq < inner.desired_seq {
            // A request triggered after this one already stored its snapshot
            // (and scheduled an apply). Ours is stale; drop it.
            trace!(
                "tray sync: request {seq} superseded by {}",
                inner.desired_seq
            );
            return;
        }
        inner.desired = Some(desired);
        inner.desired_seq = seq;
        // If an apply is already pending it will read the snapshot we just
        // stored; otherwise schedule one.
        !std::mem::replace(&mut inner.pending, true)
    };

    if schedule {
        post_apply(app);
    } else {
        trace!("tray sync: apply already pending");
    }
}

fn compute_desired(app: &AppHandle, icon_state: TrayIconState) -> TrayDesired {
    let settings = settings::get_settings(app);
    let theme = get_current_theme(app);
    let warning = crate::secure_input::tray_warning_active(app);
    let paused = crate::pause::is_paused();
    TrayDesired {
        icon_path: get_icon_path(theme, icon_state, warning, paused),
        busy: icon_state.is_busy(),
        menu: MenuInputs {
            warning,
            permission_warning: permission_warning_active(),
            locale: settings.app_language,
            paused,
        },
    }
}

/// Whether to show the macOS Accessibility permission nudge in the tray menu.
/// Only macOS can be missing this permission; every other platform returns false.
#[cfg(target_os = "macos")]
fn permission_warning_active() -> bool {
    !crate::insertion::has_accessibility_permission()
}
#[cfg(not(target_os = "macos"))]
fn permission_warning_active() -> bool {
    false
}

fn post_apply(app: &AppHandle) {
    let handle = app.clone();
    if let Err(err) = app.run_on_main_thread(move || apply_on_main(&handle)) {
        // Event loop is gone (shutdown). Clear `pending` so a later call, if
        // any, doesn't wait forever for an apply that will never run.
        error!("Failed to dispatch tray update to the main thread: {err}");
        if let Some(state) = app.try_state::<TrayState>() {
            state.lock().pending = false;
        }
    }
}

/// The single writer to the native tray. Runs on the main thread.
fn apply_on_main(app: &AppHandle) {
    let Some(state) = app.try_state::<TrayState>() else {
        return;
    };
    let Some(tray) = app.try_state::<TrayIcon>() else {
        return;
    };

    let started = Instant::now();
    let (desired, icon, icon_changed, menu_update, mut applied_menu) = {
        let mut inner = state.lock();
        inner.pending = false;
        let Some(desired) = inner.desired.clone() else {
            return;
        };
        let icon_changed = inner.applied_icon != Some(desired.icon_path);
        let menu_update = menu_update(
            inner
                .applied_menu
                .as_ref()
                .map(|menu| (&menu.inputs, menu.busy)),
            &desired,
        );
        if !icon_changed && menu_update == MenuUpdate::None {
            trace!("tray apply: nothing changed");
            return;
        }
        let icon = inner.icons.get(desired.icon_path).cloned();
        (
            desired,
            icon,
            icon_changed,
            menu_update,
            inner.applied_menu.clone(),
        )
    };

    // Each part is recorded as applied only if its native call succeeded, so a
    // transient failure is retried on the next sync instead of being
    // remembered as displayed.
    let mut icon_ok = false;
    if icon_changed {
        match icon {
            Some(image) => match tray.set_icon_with_as_template(Some(image), true) {
                Ok(()) => icon_ok = true,
                Err(err) => error!("Failed to update tray icon '{}': {err}", desired.icon_path),
            },
            None => error!("Tray icon '{}' is not loaded", desired.icon_path),
        }
    }

    match menu_update {
        MenuUpdate::None => {}
        MenuUpdate::CancelRow => {
            if let Some(menu) = applied_menu.as_mut() {
                if let Err(err) = menu.set_busy(desired.busy) {
                    error!("Failed to update tray Cancel row: {err}");
                    // The row may be half-applied; rebuild on the next sync.
                    applied_menu = None;
                }
            }
        }
        MenuUpdate::Rebuild => {
            applied_menu = None;
            match build_menu(app, &desired.menu).and_then(|(mut menu, tooltip)| {
                menu.set_busy(desired.busy)?;
                Ok((menu, tooltip))
            }) {
                Ok((menu, tooltip)) => match tray.set_menu(Some(menu.menu.clone())) {
                    Ok(()) => {
                        applied_menu = Some(menu);
                        // Best-effort: logged, not retried. The tooltip is
                        // cosmetic and can only fail on Windows, where a
                        // failing Shell_NotifyIcon call means the icon is
                        // failing too. Gating the applied menu on it would
                        // re-run the full rebuild on every sync for the
                        // cheapest mutation.
                        if let Err(err) = tray.set_tooltip(Some(tooltip)) {
                            error!("Failed to set tray tooltip: {err}");
                        }
                    }
                    Err(err) => error!("Failed to set tray menu: {err}"),
                },
                Err(err) => error!("Failed to build tray menu: {err}"),
            }
        }
    }

    {
        let mut inner = state.lock();
        if icon_ok {
            inner.applied_icon = Some(desired.icon_path);
        }
        inner.applied_menu = applied_menu;
    }

    debug!(
        "tray apply: icon={} menu={} busy={} took={:?}",
        if icon_changed {
            desired.icon_path
        } else {
            "unchanged"
        },
        match menu_update {
            MenuUpdate::None => "unchanged",
            MenuUpdate::CancelRow => "cancel-row",
            MenuUpdate::Rebuild => "rebuilt",
        },
        desired.busy,
        started.elapsed()
    );
}

fn load_tray_icon(resolved_icon_path: tauri::Result<PathBuf>) -> tauri::Result<Image<'static>> {
    let resolved_icon_path = resolved_icon_path?;
    Image::from_path(&resolved_icon_path).map(Image::to_owned)
}

pub fn tray_tooltip() -> String {
    version_label()
}

fn version_label() -> String {
    if tauri::is_dev() {
        return crate::development::name();
    }
    if cfg!(debug_assertions) {
        format!("TalkMate v{} (Dev)", env!("CARGO_PKG_VERSION"))
    } else {
        format!("TalkMate v{}", env!("CARGO_PKG_VERSION"))
    }
}

/// Builds the idle tray menu and tooltip from the captured inputs. On macOS,
/// also syncs the application menu's update action. Called on the main thread.
fn build_menu(app: &AppHandle, inputs: &MenuInputs) -> tauri::Result<(TrayMenu, String)> {
    let strings = get_tray_translations(Some(inputs.locale.clone()));

    // Platform-specific accelerators
    #[cfg(target_os = "macos")]
    let quit_accelerator = Some("Cmd+Q");
    #[cfg(not(target_os = "macos"))]
    let quit_accelerator = Some("Ctrl+Q");

    // Locales that haven't translated a key yet get "" from build.rs; fall back
    // to English so a menu row is never blank.
    let en = get_tray_translations(Some("en".to_string()));
    let label = |localized: &str, fallback: &str| {
        if localized.is_empty() {
            fallback.to_string()
        } else {
            localized.to_string()
        }
    };

    // Brand header: the app-icon logo + "TalkMate" wordmark. Native menus can't
    // render our mixed-font wordmark, but an IconMenuItem shows the logo in full
    // color (unlike the templated tray icon) on macOS and Windows. Enabled so it
    // renders in color rather than greyed; clicking it just opens the app. If the
    // logo fails to load, it degrades to a plain text header.
    let logo = app
        .path()
        .resolve(
            "resources/talkmate_logo.png",
            tauri::path::BaseDirectory::Resource,
        )
        .ok()
        .and_then(|path| Image::from_path(path).ok());
    let header_i = IconMenuItem::with_id(
        app,
        "version",
        crate::development::name(),
        true,
        logo,
        None::<&str>,
    )?;

    // Pause TalkMate frees the keyboard, microphone and models, e.g. for a
    // game; the same row then resumes. Clicks are wired in lib.rs.
    let pause_i = MenuItem::with_id(
        app,
        "pause_toggle",
        &if inputs.paused {
            label(&strings.resume, &en.resume)
        } else {
            label(&strings.pause, &en.pause)
        },
        true,
        None::<&str>,
    )?;

    // Starts a Write for me request, as its shortcut does.
    let write_i = MenuItem::with_id(
        app,
        "write_for_me",
        &label(&strings.write_for_me, &en.write_for_me),
        !inputs.paused,
        None::<&str>,
    )?;

    // Create common menu items. The nav rows mirror the app sidebar; their IDs
    // are the SidebarSection keys so the click handler can navigate directly.
    let home_i = MenuItem::with_id(
        app,
        "home",
        &label(&strings.home, &en.home),
        true,
        None::<&str>,
    )?;
    let vocabulary_i = MenuItem::with_id(
        app,
        "vocabulary",
        &label(&strings.personal_vocabulary, &en.personal_vocabulary),
        true,
        None::<&str>,
    )?;
    let shortcuts_i = MenuItem::with_id(
        app,
        "shortcuts",
        &label(&strings.voice_shortcuts, &en.voice_shortcuts),
        true,
        None::<&str>,
    )?;
    let settings_i = MenuItem::with_id(
        app,
        "settings",
        &label(&strings.settings, &en.settings),
        true,
        None::<&str>,
    )?;
    let setup_assistant_i = MenuItem::with_id(
        app,
        "setup_assistant",
        &label(&strings.setup_assistant, &en.setup_assistant),
        true,
        None::<&str>,
    )?;
    let check_updates_i = MenuItem::with_id(
        app,
        "check_updates",
        &label(&strings.check_updates, &en.check_updates),
        !tauri::is_dev(),
        None::<&str>,
    )?;
    // Tauri's default macOS menu starts with the application submenu. Keep
    // its update action below About, using the same global event as the tray.
    #[cfg(target_os = "macos")]
    if let Some(menu) = app.menu() {
        if let Some(tauri::menu::MenuItemKind::Submenu(app_menu)) = menu.items()?.first() {
            if let Some(tauri::menu::MenuItemKind::MenuItem(item)) = app_menu.get("check_updates") {
                item.set_text(check_updates_i.text()?)?;
            } else {
                app_menu.insert(&check_updates_i, 1)?;
            }
        }
    }
    let quit_i = MenuItem::with_id(
        app,
        "quit",
        &label(&strings.quit, &en.quit),
        true,
        quit_accelerator,
    )?;
    let separator = || PredefinedMenuItem::separator(app);

    // Built idle; TrayMenu::set_busy inserts the Cancel row below the header
    // and warnings while dictation runs, above the Pause row.
    let menu = Menu::with_items(
        app,
        &[
            &header_i,
            &separator()?,
            &pause_i,
            &write_i,
            &separator()?,
            &home_i,
            &vocabulary_i,
            &shortcuts_i,
            &settings_i,
            &separator()?,
            &setup_assistant_i,
            &check_updates_i,
            &separator()?,
            &quit_i,
        ],
    )?;
    let cancel = MenuItem::with_id(app, "cancel", &strings.cancel, true, None::<&str>)?;

    // Warnings sit directly under the brand header, so they are the first
    // actionable thing seen. The Accessibility nudge comes first, then the
    // Secure Input notice; each opens the relevant window when clicked (wired
    // in lib.rs).
    let mut warnings: Vec<MenuItem<tauri::Wry>> = Vec::new();
    if inputs.permission_warning {
        warnings.push(MenuItem::with_id(
            app,
            "permission_warning",
            &label(&strings.permission_warning, &en.permission_warning),
            true,
            None::<&str>,
        )?);
    }
    if inputs.warning {
        warnings.push(MenuItem::with_id(
            app,
            "secure_input_warning",
            &label(&strings.secure_input_warning, &en.secure_input_warning),
            true,
            None::<&str>,
        )?);
    }

    let mut tooltip = version_label();
    if inputs.paused {
        tooltip = format!("{tooltip} — {}", label(&strings.paused, &en.paused));
    }
    let mut position = 2;
    for warning_item in &warnings {
        menu.insert(warning_item, position)?;
        menu.insert(&separator()?, position + 1)?;
        position += 2;
        tooltip = format!("{} — {}", tooltip, warning_item.text().unwrap_or_default());
    }

    let menu = TrayMenu {
        inputs: inputs.clone(),
        busy: false,
        menu,
        cancel,
        cancel_separator: separator()?,
        cancel_position: position,
        pause: pause_i,
    };
    Ok((menu, tooltip))
}

pub fn set_tray_visibility(app: &AppHandle, visible: bool) {
    let tray = app.state::<TrayIcon>();
    if let Err(e) = tray.set_visible(visible) {
        error!("Failed to set tray visibility: {}", e);
    } else {
        info!("Tray visibility set to: {}", visible);
    }
}

/// Whether a tray/menu-bar icon is actually available right now. The Dock /
/// taskbar icon is the only way back into the app when there is none, so the
/// dock-visibility setting never hides it in that case.
pub fn tray_available(app: &AppHandle) -> bool {
    let no_tray = app
        .try_state::<crate::cli::CliArgs>()
        .map(|args| args.no_tray)
        .unwrap_or(false);
    !no_tray && settings::get_settings(app).show_tray_icon
}

pub(crate) fn show_dock_icon(app: &AppHandle) -> bool {
    settings::get_settings(app).show_dock_icon || !tray_available(app)
}

/// Apply the `show_dock_icon` setting to the running app: Dock icon on macOS,
/// taskbar entry on Windows. With the setting off the app lives in the menu
/// bar / system tray only — unless no tray is available, in which case the
/// Dock/taskbar icon stays so the user can still reopen the app.
pub fn apply_dock_visibility(app: &AppHandle) {
    let show = show_dock_icon(app);
    #[cfg(target_os = "macos")]
    {
        let policy = if show {
            tauri::ActivationPolicy::Regular
        } else {
            tauri::ActivationPolicy::Accessory
        };
        if let Err(e) = app.set_activation_policy(policy) {
            error!("Failed to apply dock visibility: {}", e);
        }
    }
    #[cfg(target_os = "windows")]
    {
        for window in app
            .webview_windows()
            .values()
            .filter(|window| matches!(window.label(), "main" | "setup"))
        {
            if let Err(e) = window.set_skip_taskbar(!show) {
                error!("Failed to apply taskbar visibility: {}", e);
            }
        }
    }
}

/// The macOS `NSStatusItem` can vanish without notice (tauri-apps/tauri#12060).
/// When the user reopens TalkMate, hiding and showing the tray restores the
/// icon, menu and tooltip without requiring a restart.
#[cfg(target_os = "macos")]
pub fn recreate_tray_icon(app: &AppHandle) {
    let no_tray = app
        .try_state::<crate::cli::CliArgs>()
        .map(|args| args.no_tray)
        .unwrap_or(false);
    if no_tray || !settings::get_settings(app).show_tray_icon {
        return;
    }
    let Some(tray) = app.try_state::<TrayIcon>() else {
        return;
    };
    info!("Recreating tray icon on relaunch");
    if let Err(e) = tray.set_visible(false).and_then(|_| tray.set_visible(true)) {
        error!("Failed to recreate tray icon: {}", e);
    }
}

#[cfg(test)]
mod tests {
    use super::{
        get_icon_path, load_tray_icon, menu_update, AppTheme, MenuInputs, MenuUpdate, TrayDesired,
        TrayIconState,
    };

    fn inputs() -> MenuInputs {
        MenuInputs {
            warning: false,
            permission_warning: false,
            locale: "en".to_string(),
            paused: false,
        }
    }

    #[test]
    fn tray_icon_resolution_failure_is_returned_instead_of_panicking() {
        assert!(load_tray_icon(Err(tauri::Error::UnknownPath)).is_err());
    }

    #[test]
    fn tray_icon_returns_err_when_file_does_not_exist() {
        let dir = tempfile::tempdir().expect("failed to create tempdir");
        let missing = dir.path().join("does_not_exist.png");
        assert!(load_tray_icon(Ok(missing)).is_err());
    }

    #[test]
    fn idle_tray_icon_is_visible_for_each_theme() {
        for (theme, expected_channel) in [(AppTheme::Light, 0), (AppTheme::Dark, 255)] {
            for (warning, paused) in [(false, false), (true, false), (false, true)] {
                let path = get_icon_path(theme.clone(), TrayIconState::Idle, warning, paused);
                let image = load_tray_icon(Ok(
                    std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join(path)
                ))
                .expect("tray asset should decode");
                if cfg!(target_os = "windows") {
                    // The one logo serves both taskbar themes, so only check it shows.
                    assert!(
                        image.rgba().chunks_exact(4).any(|pixel| pixel[3] > 128),
                        "{path} should contain the visible Windows logo"
                    );
                } else {
                    // Ignore transparency and the coloured warning badge; check the glyph itself.
                    let glyph: Vec<_> = image
                        .rgba()
                        .chunks_exact(4)
                        .filter(|pixel| {
                            pixel[3] > 128 && pixel[0] == pixel[1] && pixel[1] == pixel[2]
                        })
                        .collect();
                    assert!(!glyph.is_empty(), "{path} should contain a visible glyph");
                    assert!(
                        glyph.iter().all(|pixel| pixel[0] == expected_channel),
                        "{path} should contrast with {theme:?} backgrounds"
                    );
                }
            }
        }
    }

    fn desired(state: TrayIconState, menu: MenuInputs) -> TrayDesired {
        TrayDesired {
            icon_path: "resources/tray_idle.png",
            busy: state.is_busy(),
            menu,
        }
    }

    #[test]
    fn dictation_only_toggles_the_cancel_row() {
        let applied = inputs();
        let idle = Some((&applied, false));
        let busy = Some((&applied, true));

        let recording = desired(TrayIconState::Recording, inputs());
        let transcribing = desired(TrayIconState::Transcribing, inputs());
        let finished = desired(TrayIconState::Idle, inputs());
        assert_eq!(menu_update(idle, &recording), MenuUpdate::CancelRow);
        assert_eq!(menu_update(busy, &transcribing), MenuUpdate::None);
        assert_eq!(menu_update(busy, &finished), MenuUpdate::CancelRow);
    }

    #[test]
    fn a_pause_badges_the_idle_icon_on_every_theme() {
        for theme in [AppTheme::Light, AppTheme::Dark, AppTheme::Colored] {
            let paused = get_icon_path(theme.clone(), TrayIconState::Idle, false, true);
            assert!(paused.contains("paused"), "{theme:?}: {paused}");
            assert_ne!(
                paused,
                get_icon_path(theme.clone(), TrayIconState::Idle, false, false)
            );
            // The pause badge wins over the Secure Input one.
            assert_eq!(
                paused,
                get_icon_path(theme.clone(), TrayIconState::Idle, true, true)
            );
            let image = load_tray_icon(Ok(
                std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join(paused)
            ));
            assert!(image.is_ok(), "{paused} should decode");
        }
    }

    #[test]
    fn a_pause_rebuilds_the_menu_for_its_resume_row() {
        let applied = inputs();
        let paused = MenuInputs {
            paused: true,
            ..inputs()
        };
        assert_eq!(
            menu_update(
                Some((&applied, false)),
                &desired(TrayIconState::Idle, paused)
            ),
            MenuUpdate::Rebuild
        );
    }

    #[test]
    fn other_menu_inputs_rebuild_the_menu() {
        let applied = inputs();
        let german = MenuInputs {
            locale: "de".to_string(),
            ..inputs()
        };
        assert_eq!(
            menu_update(
                Some((&applied, true)),
                &desired(TrayIconState::Recording, german)
            ),
            MenuUpdate::Rebuild
        );
        assert_eq!(
            menu_update(None, &desired(TrayIconState::Idle, inputs())),
            MenuUpdate::Rebuild
        );
    }
}
