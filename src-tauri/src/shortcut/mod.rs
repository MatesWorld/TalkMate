//! Keyboard shortcut management module
//!
//! This module provides a unified interface for keyboard shortcuts with
//! multiple backend implementations:
//!
//! - `tauri`: Uses Tauri's built-in global-shortcut plugin
//! - `handy_keys`: Uses the handy-keys library for more control
//!
//! The active implementation is determined by the `keyboard_implementation`
//! setting and can be changed at runtime.

pub mod gesture;
mod handler;
pub mod handy_keys;
pub mod tauri_impl;

use log::{debug, error, info, warn};
use serde::Serialize;
use specta::Type;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, MutexGuard};
use tauri::{AppHandle, Emitter, Manager};

use crate::settings::{
    self, get_settings, AutoSubmitKey, ClipboardHandling, KeyboardImplementation, OverlayPosition,
    OverlayStyle, PasteMethod, RecordingRetention, ShortcutBinding, SoundTheme, Theme, TypingTool,
};
use crate::tray;

fn idle_bindings(
    settings: &settings::AppSettings,
) -> impl Iterator<Item = (String, ShortcutBinding)> + '_ {
    settings::get_default_settings()
        .bindings
        .into_iter()
        .filter(|(id, _)| settings.is_idle_binding(id))
        .map(move |(id, default)| {
            let binding = settings.bindings.get(&id).cloned().unwrap_or(default);
            (id, binding)
        })
}

/// Initialize shortcuts using the configured implementation
pub fn init_shortcuts(app: &AppHandle) {
    let user_settings = get_settings(app);
    match user_settings.keyboard_implementation {
        KeyboardImplementation::Tauri => {
            tauri_impl::init_shortcuts(app, &user_settings);
        }
        KeyboardImplementation::HandyKeys => {
            if let Err(e) = handy_keys::init_shortcuts(app, &user_settings) {
                error!("Failed to initialize handy-keys shortcuts: {}", e);
                // Fall back to Tauri implementation and persist this fallback
                warn!("Falling back to Tauri global shortcut implementation and saving fallback to settings");

                // Update settings to persist the fallback so we don't retry HandyKeys on next launch
                let mut settings = settings::get_settings(app);
                settings.keyboard_implementation = KeyboardImplementation::Tauri;
                settings::write_settings(app, settings);

                tauri_impl::init_shortcuts(app, &get_settings(app));
            }
        }
    }
}

/// Register the cancel shortcut (called when recording starts). No dictation
/// runs while TalkMate is paused, so then it is not registered.
pub fn register_cancel_shortcut(app: &AppHandle) {
    if crate::pause::is_paused() {
        return;
    }
    let mut toast = failure_toast_holds_cancel();
    *toast = false;
    register_cancel_keys(app);
}

fn register_cancel_keys(app: &AppHandle) {
    // Track recording lifecycle independently of the current implementation so
    // switching implementations mid-recording cannot leave stale fallback state.
    crate::secure_input::register_cancel_fallback(app);

    let settings = get_settings(app);
    match settings.keyboard_implementation {
        KeyboardImplementation::Tauri => tauri_impl::register_cancel_shortcut(app),
        KeyboardImplementation::HandyKeys => handy_keys::register_cancel_shortcut(app),
    }
}

/// Unregister the cancel shortcut (called when recording stops)
pub fn unregister_cancel_shortcut(app: &AppHandle) {
    let mut toast = failure_toast_holds_cancel();
    *toast = false;
    unregister_cancel_keys(app);
}

fn unregister_cancel_keys(app: &AppHandle) {
    crate::secure_input::unregister_cancel_fallback(app);

    let settings = get_settings(app);
    match settings.keyboard_implementation {
        KeyboardImplementation::Tauri => tauri_impl::unregister_cancel_shortcut(app),
        KeyboardImplementation::HandyKeys => handy_keys::unregister_cancel_shortcut(app),
    }
}

/// Whether Cancel is registered only to close a failure toast. A dictation
/// that registers it takes it over, so the toast going away leaves it alone.
/// Locked while Cancel is registered or released, so the two never mix.
static FAILURE_TOAST_HOLDS_CANCEL: Mutex<bool> = Mutex::new(false);

fn failure_toast_holds_cancel() -> MutexGuard<'static, bool> {
    FAILURE_TOAST_HOLDS_CANCEL
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// Lets Cancel (Escape by default) close the failure toast on screen.
/// On the main thread, where toasts are shown. One that goes away meanwhile
/// is no longer visible by the time it asks for the lock.
pub fn register_failure_toast_shortcut(app: &AppHandle) {
    let handle = app.clone();
    let _ = app.run_on_main_thread(move || {
        let mut toast = failure_toast_holds_cancel();
        if crate::pause::is_paused() || !crate::overlay::failure_toast_visible() {
            return;
        }
        register_cancel_keys(&handle);
        *toast = true;
    });
}

/// A dictation replaces the failure toast and uses Cancel from here on.
pub fn hand_over_failure_toast_shortcut() {
    *failure_toast_holds_cancel() = false;
}

/// Gives Cancel's keys back once the failure toast is gone.
pub fn release_failure_toast_shortcut(app: &AppHandle) {
    let mut toast = failure_toast_holds_cancel();
    if std::mem::take(&mut *toast) {
        unregister_cancel_keys(app);
    }
}

/// The modal's Copy and Save to Notes shortcuts, armed only while the Copy
/// Fallback Modal is showing. Copy behaves like its button; Save to Notes has
/// no button and shows a toast once saved. Its Close shortcut is not here: it
/// takes over Cancel's registration instead (see [`active_cancel_bindings`]).
/// Each of Copy and Save to Notes has three slots, unset ones included, so
/// the order never changes.
const COPY_FALLBACK_CHORDS: usize = 6;

fn copy_fallback_bindings(app: &AppHandle) -> [ShortcutBinding; COPY_FALLBACK_CHORDS] {
    let bindings = get_settings(app).modal_bindings;
    let defaults = settings::get_default_settings().modal_bindings;
    let [copy, copy_2, copy_3] = settings::slots_of(settings::COPY_FALLBACK_COPY_ID);
    let [save, save_2, save_3] = settings::slots_of(settings::COPY_FALLBACK_SAVE_ID);
    [copy, copy_2, copy_3, save, save_2, save_3].map(|id| match bindings.get(&id) {
        Some(binding) => binding.clone(),
        None => defaults[&id].clone(),
    })
}

/// The shortcuts that should hold Cancel's registrations right now: Close's
/// while the Copy Fallback Modal shows, Cancel's otherwise. Slot by slot they
/// are registered under Cancel's ids, so the two can share a key (Escape by
/// default) and swapping never leaves a duplicate registration behind.
pub fn active_cancel_bindings(settings: &settings::AppSettings) -> Vec<ShortcutBinding> {
    let action = if COPY_FALLBACK.armed.load(Ordering::SeqCst) {
        settings::COPY_FALLBACK_CLOSE_ID
    } else {
        settings::CANCEL_ID
    };
    settings::slots_of(action)
        .iter()
        .zip(settings::slots_of(settings::CANCEL_ID))
        .filter_map(|(id, cancel_id)| {
            let mut binding = settings.shortcut(id)?.clone();
            binding.id = cancel_id;
            binding.is_set().then_some(binding)
        })
        .collect()
}

/// Every registration Cancel can hold, set or not, for releasing them.
pub fn cancel_registrations(settings: &settings::AppSettings) -> Vec<ShortcutBinding> {
    settings::slots_of(settings::CANCEL_ID)
        .iter()
        .filter_map(|id| settings.shortcut(id).cloned())
        .collect()
}

/// Each card keeps its request across pause. Only the main thread changes
/// the backend registrations, including when switching implementations.
struct ModalKeys<const N: usize> {
    armed: AtomicBool,
    registered: [AtomicBool; N],
    bindings: fn(&AppHandle) -> [ShortcutBinding; N],
}

impl<const N: usize> ModalKeys<N> {
    const fn new(bindings: fn(&AppHandle) -> [ShortcutBinding; N]) -> Self {
        Self {
            armed: AtomicBool::new(false),
            registered: [const { AtomicBool::new(false) }; N],
            bindings,
        }
    }

    fn active(&self, paused: bool) -> bool {
        !paused && self.armed.load(Ordering::SeqCst)
    }

    // A release may come from a hotkey callback. Touching the backend
    // synchronously there would deadlock, so defer to the next main-loop turn.
    fn schedule(&'static self, app: &AppHandle) {
        let app = app.clone();
        tauri::async_runtime::spawn(async move {
            let handle = app.clone();
            let _ = app.run_on_main_thread(move || {
                self.reconcile(
                    crate::pause::is_paused(),
                    (self.bindings)(&handle),
                    |binding, armed| {
                        if armed {
                            register_shortcut(&handle, binding)
                        } else {
                            unregister_shortcut(&handle, binding)
                        }
                    },
                );
            });
        });
    }

    fn reconcile(
        &self,
        paused: bool,
        bindings: [ShortcutBinding; N],
        mut change: impl FnMut(ShortcutBinding, bool) -> Result<(), String>,
    ) {
        let armed = self.active(paused);
        for (binding, registered) in bindings.into_iter().zip(&self.registered) {
            if armed != registered.load(Ordering::SeqCst) {
                let id = binding.id.clone();
                match change(binding, armed) {
                    Ok(()) => registered.store(armed, Ordering::SeqCst),
                    Err(e) => error!("Failed to reconcile {id} shortcut: {e}"),
                }
            }
        }
    }

    fn release(&self, app: &AppHandle, implementation: KeyboardImplementation) {
        self.armed.store(false, Ordering::SeqCst);
        for (binding, registered) in (self.bindings)(app).into_iter().zip(&self.registered) {
            if !registered.swap(false, Ordering::SeqCst) {
                continue;
            }
            let id = binding.id.clone();
            let result = match implementation {
                KeyboardImplementation::Tauri => tauri_impl::unregister_shortcut(app, binding),
                KeyboardImplementation::HandyKeys => handy_keys::unregister_shortcut(app, binding),
            };
            if let Err(e) = result {
                warn!("Failed to release {id} shortcut during switch: {e}");
            }
        }
    }
}

static COPY_FALLBACK: ModalKeys<COPY_FALLBACK_CHORDS> = ModalKeys::new(copy_fallback_bindings);

/// Register the modal chords (called when the Copy Fallback Modal appears).
/// Dynamic registration is disabled on Linux, like the cancel shortcut; the
/// modal's buttons still work there.
pub fn register_copy_fallback_shortcut(app: &AppHandle) {
    #[cfg(target_os = "linux")]
    {
        let _ = app;
    }
    #[cfg(not(target_os = "linux"))]
    {
        COPY_FALLBACK.armed.store(true, Ordering::SeqCst);
        COPY_FALLBACK.schedule(app);
    }
}

/// Keep the modal's request until it closes, even across a pause.
pub fn sync_modal_shortcuts(app: &AppHandle) {
    let copy = COPY_FALLBACK.armed.load(Ordering::SeqCst);
    let paused = crate::pause::is_paused();
    if copy {
        COPY_FALLBACK.schedule(app);
    }
    #[cfg(not(target_os = "linux"))]
    WRITE_KEYS_STATE.schedule(app);
    if (copy && !paused) || WRITE_KEYS_STATE.active(paused) {
        register_cancel_shortcut(app);
    }
    // A failure toast that waits for the user outlives a pause too.
    register_failure_toast_shortcut(app);
}

/// Release the modal chords (called whenever the modal goes away).
/// Cancellation runs this far more often than the modal shows, so it spawns
/// nothing unless the chords were armed.
pub fn unregister_copy_fallback_shortcut(app: &AppHandle) {
    if COPY_FALLBACK.armed.swap(false, Ordering::SeqCst) {
        COPY_FALLBACK.schedule(app);
    }
}

/// The keys of a Write for me result card: Tab and Shift+Tab move between
/// its close button, its pencil and its main button, and Enter presses the
/// one in focus. The card never takes the keyboard from the user's app, so
/// these fixed keys are registered only while such a card is on screen,
/// through the same main-thread reconcile as the modal chords above.
pub const WRITE_ACCEPT_ID: &str = "write_accept";
pub const WRITE_NEXT_ID: &str = "write_next";
pub const WRITE_PREVIOUS_ID: &str = "write_previous";
const WRITE_KEYS: usize = 3;

static WRITE_KEYS_STATE: ModalKeys<WRITE_KEYS> = ModalKeys::new(|_| write_key_bindings());

fn write_key_bindings() -> [ShortcutBinding; WRITE_KEYS] {
    [
        (WRITE_ACCEPT_ID, "enter"),
        (WRITE_NEXT_ID, "tab"),
        (WRITE_PREVIOUS_ID, "shift+tab"),
    ]
    .map(|(id, key)| ShortcutBinding {
        id: id.to_string(),
        name: "Write for me".to_string(),
        description: String::new(),
        default_binding: key.to_string(),
        current_binding: key.to_string(),
        double_tap: false,
    })
}

/// Arms or releases the result card's keys. Dynamic registration is
/// disabled on Linux, as for the modal chords; the card's buttons still
/// work there.
pub fn set_write_keys(app: &AppHandle, armed: bool) {
    #[cfg(target_os = "linux")]
    {
        let _ = (app, armed);
    }
    #[cfg(not(target_os = "linux"))]
    {
        // Releases far outnumber shows, so nothing is spawned without a change.
        if WRITE_KEYS_STATE.armed.swap(armed, Ordering::SeqCst) != armed {
            WRITE_KEYS_STATE.schedule(app);
        }
    }
}

pub(crate) fn inactive_writing_shortcut(app: &AppHandle, id: &str) -> bool {
    settings::action_of(id) == settings::WRITE_ID && !crate::write::available(app)
}

/// Release custom keys when the last writing connection goes away. Leave the
/// saved bindings intact so connecting again restores them.
pub(crate) fn sync_writing_shortcuts(app: &AppHandle, enabled: bool) {
    if app
        .try_state::<crate::commands::ShortcutsInitialized>()
        .is_none()
        || crate::pause::is_paused()
        || app
            .try_state::<handy_keys::HandyKeysState>()
            .is_some_and(|state| state.recording_shortcut())
    {
        return;
    }
    let settings = get_settings(app);
    for id in settings::slots_of(settings::WRITE_ID) {
        let Some(binding) = settings
            .shortcut(&id)
            .filter(|b| b.is_set() && !b.is_write_switch())
        else {
            continue;
        };
        let result = if enabled {
            register_shortcut(app, binding.clone())
        } else {
            unregister_shortcut(app, binding.clone())
        };
        if let Err(error) = result {
            debug!("Writing shortcut {id} did not change: {error}");
        }
    }
    crate::secure_input::reconcile_fallback(app);
}

/// Register a shortcut using the appropriate implementation
pub fn register_shortcut(app: &AppHandle, binding: ShortcutBinding) -> Result<(), String> {
    let settings = get_settings(app);
    match settings.keyboard_implementation {
        KeyboardImplementation::Tauri => tauri_impl::register_shortcut(app, binding),
        KeyboardImplementation::HandyKeys => handy_keys::register_shortcut(app, binding),
    }
}

/// Unregister a shortcut using the appropriate implementation
pub fn unregister_shortcut(app: &AppHandle, binding: ShortcutBinding) -> Result<(), String> {
    let settings = get_settings(app);
    match settings.keyboard_implementation {
        KeyboardImplementation::Tauri => tauri_impl::unregister_shortcut(app, binding),
        KeyboardImplementation::HandyKeys => handy_keys::unregister_shortcut(app, binding),
    }
}

/// A distinct, recording-specific id prevents a delayed W from starting a
/// new request after release, cancellation or the next recording.
const WRITE_SWITCH_PREFIX: &str = "write_during_dictation:";

fn write_switch_binding(
    settings: &settings::AppSettings,
    held: Option<&str>,
    generation: u64,
) -> Option<ShortcutBinding> {
    let mut binding = settings
        .bindings
        .values()
        .find(|b| b.is_write_switch())?
        .clone();
    if let Some(id) = held {
        let hold = settings.shortcut(id)?.current_binding.as_str();
        let keys = hold.parse::<::handy_keys::Hotkey>().ok()?;
        if keys.key == Some(::handy_keys::Key::W) {
            return None;
        }
        binding.current_binding = match settings.keyboard_implementation {
            KeyboardImplementation::HandyKeys => format!("{hold}+w"),
            // Tauri matches modifiers, not a held non-modifier key.
            KeyboardImplementation::Tauri => {
                // The global shortcut parser only accepts whole modifier
                // groups, even when the stored hold names one side.
                use ::handy_keys::Modifiers as M;
                let mut modifiers = M::empty();
                for group in [M::CTRL, M::OPT, M::SHIFT, M::CMD] {
                    if keys.modifiers.intersects(group) {
                        modifiers |= group;
                    }
                }
                ::handy_keys::Hotkey::new(modifiers, ::handy_keys::Key::W)
                    .ok()?
                    .to_handy_string()
            }
        };
    }
    validate_shortcut(settings, &binding.id, &binding.current_binding, false).ok()?;
    binding.id = format!("{WRITE_SWITCH_PREFIX}{generation}");
    Some(binding)
}

/// Owned by the coordinator from the first speech until recording stops,
/// including after W. Release on the same backend that armed it.
pub(crate) struct WriteSwitch {
    app: AppHandle,
    binding: ShortcutBinding,
    backend: KeyboardImplementation,
    pub generation: u64,
}

impl WriteSwitch {
    pub fn arm(app: &AppHandle, held: Option<&str>, generation: u64) -> Option<Self> {
        if !crate::write::available(app) {
            return None;
        }
        let settings = get_settings(app);
        let Some(binding) = write_switch_binding(&settings, held, generation) else {
            if settings
                .bindings
                .values()
                .any(ShortcutBinding::is_write_switch)
            {
                let _ = app.emit_to("bar_toast", "write-switch-unavailable", ());
            }
            return None;
        };
        let backend = settings.keyboard_implementation;
        let registered = match backend {
            KeyboardImplementation::HandyKeys => {
                handy_keys::register_shortcut(app, binding.clone())
            }
            KeyboardImplementation::Tauri => tauri_impl::register_shortcut(app, binding.clone()),
        };
        if let Err(error) = registered {
            warn!("Could not listen for W during dictation: {error}");
            let _ = app.emit_to("bar_toast", "write-switch-unavailable", ());
            return None;
        }
        Some(Self {
            app: app.clone(),
            binding,
            backend,
            generation,
        })
    }
}

impl Drop for WriteSwitch {
    fn drop(&mut self) {
        let released = match self.backend {
            KeyboardImplementation::HandyKeys => {
                handy_keys::unregister_shortcut(&self.app, self.binding.clone())
            }
            KeyboardImplementation::Tauri => {
                tauri_impl::unregister_shortcut(&self.app, self.binding.clone())
            }
        };
        if let Err(error) = released {
            warn!("Could not release the dictation W shortcut: {error}");
        }
    }
}

/// Every set Paste and send shortcut, matched as it will actually be pressed.
fn send_bindings(settings: &settings::AppSettings, held: Option<&str>) -> Vec<ShortcutBinding> {
    settings::slots_of(settings::PASTE_AND_SEND_ID)
        .iter()
        .filter_map(|id| send_binding(settings, id, held))
        .collect()
}

/// Match the shortcut as it will actually be pressed. A held Alt changes
/// Enter into Alt+Enter. A held mouse button adds no keyboard modifiers.
fn send_binding(
    settings: &settings::AppSettings,
    id: &str,
    held: Option<&str>,
) -> Option<ShortcutBinding> {
    let mut binding = settings.shortcut(id)?.clone();
    if !binding.is_set() {
        return None;
    }
    if let Some(held) = held {
        let hold = held.parse::<::handy_keys::Hotkey>().ok()?;
        let mut send = binding
            .current_binding
            .parse::<::handy_keys::Hotkey>()
            .ok()?;
        if !hold.modifiers.is_empty() {
            send.modifiers |= hold.modifiers;
            binding.current_binding = send.to_handy_string();
        }
    }
    // The combined chord must never trigger another TalkMate action.
    validate_shortcut(settings, &binding.id, &binding.current_binding, false).ok()?;
    Some(binding)
}

/// Keep the exact registration for this recording, even if settings change.
pub(crate) struct SendShortcut {
    app: AppHandle,
    bindings: Vec<ShortcutBinding>,
}

impl SendShortcut {
    pub fn arm(app: &AppHandle, held: Option<&str>) -> Self {
        let bindings: Vec<_> = send_bindings(&get_settings(app), held)
            .into_iter()
            .filter(|binding| {
                if let Err(error) = register_shortcut(app, binding.clone()) {
                    warn!("Could not register Paste and send: {error}");
                    return false;
                }
                true
            })
            .collect();
        #[cfg(target_os = "macos")]
        if !bindings.is_empty() {
            crate::secure_input::set_send_fallback(app, bindings.clone());
        }
        Self {
            app: app.clone(),
            bindings,
        }
    }
}

impl Drop for SendShortcut {
    fn drop(&mut self) {
        let bindings = std::mem::take(&mut self.bindings);
        #[cfg(target_os = "macos")]
        if !bindings.is_empty() {
            crate::secure_input::set_send_fallback(&self.app, Vec::new());
        }
        for binding in bindings {
            if let Err(error) = unregister_shortcut(&self.app, binding) {
                warn!("Could not release Paste and send: {error}");
            }
        }
    }
}

// ============================================================================
// Binding Management Commands
// ============================================================================

#[derive(Serialize, Type)]
pub struct BindingResponse {
    success: bool,
    binding: Option<ShortcutBinding>,
    error: Option<String>,
}

#[tauri::command]
#[specta::specta]
pub fn change_binding(
    app: AppHandle,
    id: String,
    binding: String,
) -> Result<BindingResponse, String> {
    // Reject empty bindings — every shortcut should have a value
    if binding.trim().is_empty() {
        return Err("Binding cannot be empty".to_string());
    }

    let mut settings = settings::get_settings(&app);

    // Get the binding to modify, or create it from defaults if it doesn't exist
    let binding_to_modify = match settings.bindings.get(&id) {
        Some(binding) => binding.clone(),
        None => {
            // Try to get the default binding for this id
            let default_settings = settings::get_default_settings();
            match default_settings.bindings.get(&id) {
                Some(default_binding) => {
                    warn!(
                        "Binding '{}' not found in settings, creating from defaults",
                        id
                    );
                    default_binding.clone()
                }
                None => {
                    let error_msg = format!("Binding with id '{}' not found in defaults", id);
                    warn!("change_binding error: {}", error_msg);
                    return Ok(BindingResponse {
                        success: false,
                        binding: None,
                        error: Some(error_msg),
                    });
                }
            }
        }
    };

    // On-demand shortcuts must never be registered system-wide by an edit.
    if !settings.is_idle_binding(&id) {
        if let Some(mut b) = settings.bindings.get(&id).cloned() {
            b.current_binding = binding;
            settings.bindings.insert(id.clone(), b.clone());
            settings::write_settings(&app, settings);
            crate::secure_input::reconcile_fallback(&app);
            return Ok(BindingResponse {
                success: true,
                binding: Some(b.clone()),
                error: None,
            });
        }
    }

    if let Err(e) = unregister_shortcut(&app, binding_to_modify.clone()) {
        let error_msg = format!("Failed to unregister hotkey: {}", e);
        error!("change_binding error: {}", error_msg);
    }

    if let Err(e) = validate_shortcut_for_implementation(&binding, settings.keyboard_implementation)
    {
        warn!("change_binding validation error: {}", e);
        restore_registration(&app, &binding_to_modify);
        return Err(e);
    }

    let mut updated_binding = binding_to_modify.clone();
    updated_binding.current_binding = binding;

    if let Err(e) = register_shortcut(&app, updated_binding.clone()) {
        let error_msg = format!("Failed to register hotkey: {}", e);
        error!("change_binding error: {}", error_msg);
        restore_registration(&app, &binding_to_modify);
        return Ok(BindingResponse {
            success: false,
            binding: None,
            error: Some(error_msg),
        });
    }

    settings
        .bindings
        .insert(id.clone(), updated_binding.clone());
    settings::write_settings(&app, settings);
    crate::secure_input::reconcile_fallback(&app);

    Ok(BindingResponse {
        success: true,
        binding: Some(updated_binding),
        error: None,
    })
}

/// Best-effort re-register of the previous binding after a failed change,
/// so a failure leaves the user's shortcut working exactly as before.
fn restore_registration(app: &AppHandle, binding: &ShortcutBinding) {
    if !binding.is_set() || settings::is_dynamic_binding(&binding.id) {
        return;
    }
    if let Err(e) = register_shortcut(app, binding.clone()) {
        error!(
            "Failed to restore previous binding '{}' ({}): {}",
            binding.id, binding.current_binding, e
        );
    }
}

#[tauri::command]
#[specta::specta]
pub fn reset_binding(app: AppHandle, id: String) -> Result<BindingResponse, String> {
    let binding = settings::get_stored_binding(&app, &id);
    change_binding(app, id, binding.default_binding)
}

/// Set one shortcut from the Shortcuts settings. Dictation slots re-register
/// at once. On-demand shortcuts only need saving. `double_tap` is valid only for a
/// Hands-free slot bound to one modifier.
#[tauri::command]
#[specta::specta]
pub fn set_shortcut(
    app: AppHandle,
    id: String,
    binding: String,
    double_tap: bool,
) -> Result<(), String> {
    let settings = get_settings(&app);
    if settings.shortcut(&id).is_none() {
        return Err(format!("Unknown hotkey: {id}"));
    }
    validate_shortcut(&settings, &id, &binding, double_tap)?;
    ensure_handy_keys(&app)?;

    // Handy-keys releases on-demand shortcuts by id, so a change while one
    // is live cannot strand the old key.
    if !settings.is_idle_binding(&id) {
        let mut settings = get_settings(&app);
        if let Some(slot) = settings.shortcut_mut(&id) {
            slot.current_binding = binding;
        }
        settings::write_settings(&app, settings);
        crate::secure_input::reconcile_fallback(&app);
        #[cfg(any(target_os = "macos", windows))]
        if settings::action_of(&id) == settings::DRAW_ID {
            crate::draw::shortcut_changed(&app);
        }
        return Ok(());
    }

    let response = change_binding(app.clone(), id.clone(), binding)?;
    if !response.success {
        return Err(response
            .error
            .unwrap_or_else(|| "Failed to change hotkey".into()));
    }
    let mut updated = get_settings(&app);
    if let Some(slot) = updated.bindings.get_mut(&id) {
        slot.double_tap = double_tap;
    }
    settings::write_settings(&app, updated);
    Ok(())
}

/// Remove a shortcut. At least one dictation shortcut stays, and Cancel and
/// each Copy Fallback Modal action always keep one key.
#[tauri::command]
#[specta::specta]
pub fn clear_shortcut(app: AppHandle, id: String) -> Result<(), String> {
    let mut settings = get_settings(&app);
    check_removable(&settings, &id)?;
    let Some(slot) = settings.shortcut_mut(&id) else {
        return Err(format!("Unknown hotkey: {id}"));
    };
    if let Err(e) = unregister_shortcut(&app, slot.clone()) {
        debug!("clear_shortcut: could not unregister '{}': {}", id, e);
    }
    slot.current_binding.clear();
    slot.double_tap = false;
    settings::write_settings(&app, settings);
    crate::secure_input::reconcile_fallback(&app);
    #[cfg(any(target_os = "macos", windows))]
    if settings::action_of(&id) == settings::DRAW_ID {
        crate::draw::shortcut_changed(&app);
    }
    Ok(())
}

/// Whether the shortcut in slot `id` may be removed.
fn check_removable(settings: &settings::AppSettings, id: &str) -> Result<(), String> {
    let set_elsewhere = |is_family: &dyn Fn(&str) -> bool| {
        settings
            .shortcuts()
            .any(|(other, binding)| other != id && is_family(other) && binding.is_set())
    };
    if settings::is_dictation_slot(id) {
        if !set_elsewhere(&settings::is_dictation_slot) {
            return Err("Keep at least one hotkey to start dictating".into());
        }
        return Ok(());
    }
    let action = settings::action_of(id);
    if !settings::MULTI_SLOT_ACTIONS.contains(&action) {
        return Err(format!("Hotkey {id} cannot be removed"));
    }
    let keeps_a_key = matches!(
        action,
        settings::CANCEL_ID
            | settings::COPY_FALLBACK_COPY_ID
            | settings::COPY_FALLBACK_SAVE_ID
            | settings::COPY_FALLBACK_CLOSE_ID
    );
    if keeps_a_key && !set_elsewhere(&|other: &str| settings::action_of(other) == action) {
        return Err(format!("Hotkey {id} cannot be removed"));
    }
    Ok(())
}

/// Put every shortcut back to its default.
#[tauri::command]
#[specta::specta]
pub fn reset_shortcuts(app: AppHandle) -> Result<(), String> {
    // The default Push to talk key is a lone modifier, which only handy-keys
    // can register.
    ensure_handy_keys(&app)?;
    suspend_all_shortcuts(&app);
    let mut settings = get_settings(&app);
    let defaults = settings::get_default_settings();
    settings.bindings = defaults.bindings;
    settings.modal_bindings = defaults.modal_bindings;
    settings::write_settings(&app, settings);
    resume_all_shortcuts(&app);
    crate::secure_input::reconcile_fallback(&app);
    Ok(())
}

/// Checks a new shortcut against its slot and every other shortcut. Two
/// shortcuts can never share keys, except Cancel and the modal's Close: they
/// are never live together, and Close takes over Cancel's registration.
pub(crate) fn validate_shortcut(
    settings: &settings::AppSettings,
    id: &str,
    binding: &str,
    double_tap: bool,
) -> Result<(), String> {
    let hotkey = handy_keys::parse_shortcut(binding)?;
    if hotkey.held_key.is_some()
        && (settings::action_of(id) != settings::WRITE_ID
            || !settings::PUSH_TO_TALK_SLOTS.iter().any(|slot| {
                settings.shortcut(slot).is_some_and(|hold| {
                    binding.strip_suffix("+w") == Some(hold.current_binding.as_str())
                })
            }))
    {
        return Err("Only Write for me can add W to a held Push to talk hotkey".into());
    }
    let action = settings::action_of(id);
    if !settings::ON_DEMAND_SEND
        && action == settings::PASTE_AND_SEND_ID
        && hotkey.modifiers.is_empty()
        && hotkey.key == Some(::handy_keys::Key::Return)
    {
        return Err("Choose a hotkey with a modifier so Enter stays available for typing".into());
    }
    if action == settings::DRAW_ID && !draw_shape(&hotkey) {
        return Err("Choose modifier keys, such as Shift, or a side mouse button".into());
    }
    if double_tap {
        if !settings::is_hands_free_slot(id) {
            return Err("Only Hands-free hotkeys can be a double-tap".into());
        }
        if hotkey.key.is_some() || binding.contains('+') {
            return Err("A double-tap hotkey must be one modifier key".into());
        }
    }
    let shares_cancel_slot = |a: &str, b: &str| {
        matches!(
            (settings::action_of(a), settings::action_of(b)),
            (settings::CANCEL_ID, settings::COPY_FALLBACK_CLOSE_ID)
                | (settings::COPY_FALLBACK_CLOSE_ID, settings::CANCEL_ID)
        )
    };
    // Overlap, not equality: Option+Space also fires on Left Option+Space.
    let overlaps = |other: ::handy_keys::Hotkey| {
        other.key == hotkey.key
            && (other.modifiers.matches(hotkey.modifiers)
                || hotkey.modifiers.matches(other.modifiers))
    };
    for (other_id, other) in settings.shortcuts() {
        if other_id == id || !other.is_set() || shares_cancel_slot(id, other_id) {
            continue;
        }
        // Linux skips Cancel and the modal shortcuts.
        if cfg!(target_os = "linux") && settings::is_dynamic_binding(other_id) {
            continue;
        }
        if handy_keys::parse_shortcut(&other.current_binding).is_ok_and(overlaps) {
            return Err(format!("Already used by {}", other.name));
        }
    }
    Ok(())
}

/// Draw is held while the pointer moves, and every key still reaches the
/// app in front. A key that types would type, so only modifiers or a mouse
/// side button can draw.
fn draw_shape(hotkey: &::handy_keys::Hotkey) -> bool {
    use ::handy_keys::Key;
    match hotkey.key {
        None => !hotkey.modifiers.is_empty(),
        Some(Key::MouseMiddle | Key::MouseX1 | Key::MouseX2) => hotkey.modifiers.is_empty(),
        Some(_) => false,
    }
}

/// Modifier-only and double-tap shortcuts need raw press/release events, and
/// recording a shortcut needs handy-keys too. Use the same backend on every
/// desktop OS so the gestures do not fork.
pub fn ensure_handy_keys(app: &AppHandle) -> Result<(), String> {
    if get_settings(app).keyboard_implementation != KeyboardImplementation::HandyKeys {
        change_keyboard_implementation_setting(app.clone(), "handy_keys".into())?;
    }
    Ok(())
}

#[cfg(test)]
mod validate_shortcut_tests {
    use super::*;

    fn defaults() -> settings::AppSettings {
        settings::get_default_settings()
    }

    #[test]
    fn bar_hotkeys_follow_the_overlay_but_can_restore_a_hidden_bar() {
        let mut settings = defaults();
        settings.show_talkmate_bar = false;
        let registered = |settings: &settings::AppSettings| {
            idle_bindings(settings)
                .filter(|(id, _)| settings::action_of(id) == settings::TOGGLE_BAR_ID)
                .count()
        };
        assert_eq!(registered(&settings), 3);
        settings.overlay_style = OverlayStyle::None;
        assert_eq!(registered(&settings), 0);
        assert!(settings.is_idle_binding("push_to_talk"));
        settings.overlay_style = OverlayStyle::Minimal;
        assert_eq!(registered(&settings), 3);
    }

    #[test]
    fn idle_shortcuts_keep_saved_keys_and_fill_only_missing_slots() {
        let mut settings = defaults();
        settings
            .bindings
            .get_mut("push_to_talk")
            .unwrap()
            .current_binding = "ctrl+g".into();
        settings.bindings.remove("hands_free");
        let idle: std::collections::HashMap<_, _> = idle_bindings(&settings).collect();
        assert_eq!(idle["push_to_talk"].current_binding, "ctrl+g");
        assert_eq!(
            idle["hands_free"].current_binding,
            defaults().bindings["hands_free"].current_binding
        );
        assert!(!idle.contains_key(settings::CANCEL_ID));
    }

    #[test]
    fn setting_values_use_stored_names_and_the_commands_fallback() {
        assert_eq!(
            parse_setting("auto submit key", "cmd_enter", AutoSubmitKey::Enter),
            AutoSubmitKey::CmdEnter
        );
        assert_eq!(
            parse_setting("overlay style", "LIVE", OverlayStyle::Minimal),
            OverlayStyle::Minimal
        );
    }

    #[cfg(not(target_os = "linux"))]
    #[test]
    fn pause_releases_write_controls_and_only_restores_a_card_still_open() {
        let keys = ModalKeys::new(|_| write_key_bindings());
        keys.armed.store(true, Ordering::SeqCst);
        let sync = |paused| {
            let mut changes = Vec::new();
            keys.reconcile(paused, write_key_bindings(), |binding, on| {
                changes.push((binding.current_binding, on));
                Ok(())
            });
            changes
        };
        let controls = |on| ["enter", "tab", "shift+tab"].map(|key| (key.to_owned(), on));
        assert_eq!(sync(false), controls(true));
        assert_eq!(sync(true), controls(false));
        assert!(!keys.active(true));
        assert!(keys.active(false));
        assert_eq!(sync(false), controls(true));
        assert!(sync(false).is_empty());
        assert_eq!(sync(true), controls(false));
        keys.armed.store(false, Ordering::SeqCst);
        assert!(sync(false).is_empty());
        assert!(!keys.active(false));
    }

    #[test]
    fn the_fallback_uses_a_platform_modifier_for_a_side_specific_hold() {
        let mut settings = defaults();
        settings.keyboard_implementation = KeyboardImplementation::Tauri;
        settings
            .shortcut_mut("push_to_talk")
            .unwrap()
            .current_binding = "ctrl_left+space".into();
        let chord = write_switch_binding(&settings, Some("push_to_talk"), 11).unwrap();
        assert_eq!(chord.current_binding, "ctrl+w");
        assert!(chord
            .current_binding
            .parse::<tauri_plugin_global_shortcut::Shortcut>()
            .is_ok());
        settings
            .shortcut_mut("hands_free_2")
            .unwrap()
            .current_binding = "ctrl_right+w".into();
        assert!(write_switch_binding(&settings, Some("push_to_talk"), 12).is_none());
    }

    #[test]
    fn speech_switch_uses_only_the_current_hold_or_bare_w_when_hands_free() {
        let mut settings = defaults();
        let slot = "push_to_talk_2";
        assert!(settings.bindings[settings::WRITE_ID].is_write_switch());
        for key in ["mousex1", "ctrl_left", "option", "ctrl+space"] {
            settings.shortcut_mut(slot).unwrap().current_binding = key.into();
            let binding = write_switch_binding(&settings, Some(slot), 42).unwrap();
            assert_eq!(binding.current_binding, format!("{key}+w"));
            assert_eq!(binding.id, "write_during_dictation:42");
            assert!(!binding.is_write_switch());
        }
        let free = write_switch_binding(&settings, None, 43).unwrap();
        assert_eq!(free.current_binding, "w");
        assert_eq!(free.id, "write_during_dictation:43");
        settings.shortcut_mut(slot).unwrap().current_binding = "w".into();
        assert!(write_switch_binding(&settings, Some(slot), 43).is_none());
        assert!(write_switch_binding(&settings, None, 43).is_none());
        settings.shortcut_mut(slot).unwrap().current_binding.clear();
        settings
            .shortcut_mut(settings::WRITE_ID)
            .unwrap()
            .current_binding = "f10".into();
        assert!(write_switch_binding(&settings, None, 44).is_none());
    }

    #[cfg(not(target_os = "linux"))]
    #[test]
    fn send_uses_only_the_modifiers_still_held_for_dictation() {
        let mut settings = defaults();
        let chord = |settings: &settings::AppSettings, held| {
            send_binding(settings, crate::settings::PASTE_AND_SEND_ID, held)
                .map(|b| b.current_binding.parse::<::handy_keys::Hotkey>().unwrap())
        };
        let enter = Some("enter".parse().unwrap());
        assert_eq!(chord(&settings, None), enter);
        assert_eq!(chord(&settings, Some("mousex2")), enter);
        assert_eq!(
            chord(&settings, Some("alt_left")),
            Some("alt_left+enter".parse().unwrap())
        );
        settings
            .shortcut_mut(settings::PASTE_AND_SEND_ID)
            .unwrap()
            .current_binding = "shift+f9".into();
        assert_eq!(
            chord(&settings, Some("ctrl+space")),
            Some("ctrl+shift+f9".parse().unwrap())
        );
        settings.shortcut_mut("hands_free").unwrap().current_binding = "ctrl+shift+f9".into();
        assert_eq!(chord(&settings, Some("ctrl+space")), None);
        settings
            .shortcut_mut(settings::PASTE_AND_SEND_ID)
            .unwrap()
            .current_binding
            .clear();
        assert_eq!(chord(&settings, None), None);
    }

    #[test]
    fn every_action_has_three_slots_and_extra_slots_start_unset() {
        let settings = defaults();
        for action in settings::MULTI_SLOT_ACTIONS {
            let Some(first) = settings.shortcut(action) else {
                // Draw and Paste last clipboard entry are not on every OS.
                continue;
            };
            for id in settings::slots_of(action).iter().skip(1) {
                let slot = settings.shortcut(id).expect(id);
                assert!(!slot.is_set(), "{id} starts unset");
                assert_eq!(slot.name, first.name);
                assert_eq!(settings::action_of(id), action);
                assert_eq!(
                    settings::is_dynamic_binding(id),
                    settings::is_dynamic_binding(action)
                );
            }
        }
        // Dictation slots stay separate gestures.
        assert_eq!(settings::action_of("push_to_talk_2"), "push_to_talk_2");
        assert_eq!(settings::action_of("hands_free_3"), "hands_free_3");
    }

    #[test]
    fn a_second_slot_cannot_take_keys_from_its_own_action_or_another() {
        let mut settings = defaults();
        let paste = settings.bindings[settings::PASTE_DICTATION_ID]
            .current_binding
            .clone();
        assert!(validate_shortcut(&settings, "paste_last_dictation_2", &paste, false).is_err());
        assert!(validate_shortcut(&settings, "write_for_me_2", &paste, false).is_err());
        assert!(validate_shortcut(&settings, "paste_last_dictation_2", "ctrl+f9", false).is_ok());
        settings
            .shortcut_mut("write_for_me_3")
            .unwrap()
            .current_binding = "ctrl+f9".into();
        assert!(validate_shortcut(&settings, "paste_last_dictation_2", "ctrl+f9", false).is_err());
    }

    #[cfg(not(target_os = "linux"))]
    #[test]
    fn extra_cancel_and_close_slots_may_share_keys() {
        let mut settings = defaults();
        assert!(validate_shortcut(&settings, "cancel_2", "escape", false).is_err());
        settings
            .shortcut_mut("copy_fallback_close_2")
            .unwrap()
            .current_binding = "ctrl+f8".into();
        assert!(validate_shortcut(&settings, "cancel_3", "ctrl+f8", false).is_ok());
        assert!(validate_shortcut(&settings, "push_to_talk_2", "ctrl+f8", false).is_err());
    }

    #[cfg(any(target_os = "macos", windows))]
    #[test]
    fn extra_draw_slots_follow_draws_rules() {
        let settings = defaults();
        assert!(validate_shortcut(&settings, "draw_2", "a", false).is_err());
        assert!(validate_shortcut(&settings, "draw_2", "mousex2", false).is_ok());
    }

    #[test]
    fn removal_keeps_one_dictation_shortcut_and_one_key_for_cancel_and_the_modal() {
        let mut settings = defaults();
        let set = |settings: &mut settings::AppSettings, id: &str, keys: &str| {
            settings.shortcut_mut(id).unwrap().current_binding = keys.into();
        };
        assert!(check_removable(&settings, "push_to_talk").is_ok());
        set(&mut settings, "hands_free", "");
        assert!(check_removable(&settings, "push_to_talk").is_err());
        set(&mut settings, "hands_free_3", "f14");
        assert!(check_removable(&settings, "push_to_talk").is_ok());

        assert!(check_removable(&settings, settings::PASTE_DICTATION_ID).is_ok());
        assert!(check_removable(&settings, settings::TOGGLE_BAR_ID).is_ok());
        assert!(check_removable(&settings, settings::WRITE_ID).is_ok());
        assert!(check_removable(&settings, "write_for_me_2").is_ok());
        for action in [
            settings::CANCEL_ID,
            settings::COPY_FALLBACK_COPY_ID,
            settings::COPY_FALLBACK_SAVE_ID,
            settings::COPY_FALLBACK_CLOSE_ID,
        ] {
            assert!(check_removable(&settings, action).is_err(), "{action}");
            set(&mut settings, &format!("{action}_2"), "f15");
            assert!(check_removable(&settings, action).is_ok(), "{action}");
            assert!(check_removable(&settings, &format!("{action}_2")).is_ok());
            set(&mut settings, &format!("{action}_2"), "");
        }
    }

    #[test]
    fn closes_slots_take_over_cancels_registrations() {
        let mut settings = defaults();
        settings.shortcut_mut("cancel_3").unwrap().current_binding = "ctrl+f8".into();
        let ids = |bindings: Vec<ShortcutBinding>| {
            bindings
                .into_iter()
                .map(|b| (b.id, b.current_binding))
                .collect::<Vec<_>>()
        };
        assert_eq!(
            ids(active_cancel_bindings(&settings)),
            [
                ("cancel".to_string(), "escape".to_string()),
                ("cancel_3".to_string(), "ctrl+f8".to_string())
            ]
        );
        settings
            .shortcut_mut("copy_fallback_close_2")
            .unwrap()
            .current_binding = "ctrl+f7".into();
        COPY_FALLBACK.armed.store(true, Ordering::SeqCst);
        let armed = ids(active_cancel_bindings(&settings));
        COPY_FALLBACK.armed.store(false, Ordering::SeqCst);
        assert_eq!(
            armed,
            [
                ("cancel".to_string(), "escape".to_string()),
                ("cancel_2".to_string(), "ctrl+f7".to_string())
            ]
        );
        assert_eq!(cancel_registrations(&settings).len(), 3);
    }

    #[test]
    fn rejects_keys_already_used_by_another_shortcut() {
        let settings = defaults();
        let taken = settings.bindings["push_to_talk"].current_binding.clone();
        assert!(validate_shortcut(&settings, "hands_free", &taken, true)
            .unwrap_err()
            .contains("Push to talk"));
        // Cancel holds Escape, except on Linux, which never registers it.
        assert_eq!(
            validate_shortcut(&settings, "push_to_talk_2", "escape", false).is_err(),
            !cfg!(target_os = "linux")
        );
    }

    #[test]
    fn rejects_a_side_specific_variant_of_a_taken_combo() {
        let mut settings = defaults();
        settings
            .bindings
            .get_mut("hands_free")
            .unwrap()
            .current_binding = "option+space".into();
        assert!(
            validate_shortcut(&settings, "push_to_talk_2", "option_left+space", false).is_err()
        );
        assert!(
            validate_shortcut(&settings, "push_to_talk_2", "option+shift+space", false).is_ok()
        );
    }

    #[test]
    fn cancel_and_close_may_share_a_key() {
        let settings = defaults();
        assert!(validate_shortcut(&settings, "cancel", "escape", false).is_ok());
        assert!(
            validate_shortcut(&settings, settings::COPY_FALLBACK_CLOSE_ID, "escape", false).is_ok()
        );
    }

    #[test]
    fn double_tap_needs_a_hands_free_slot_and_one_modifier() {
        let settings = defaults();
        assert!(validate_shortcut(&settings, "push_to_talk_2", "shift", true).is_err());
        assert!(validate_shortcut(&settings, "hands_free", "ctrl+shift", true).is_err());
        assert!(validate_shortcut(&settings, "hands_free", "f13", true).is_err());
        assert!(validate_shortcut(&settings, "hands_free", "ctrl", true).is_ok());
    }

    #[cfg(any(target_os = "macos", windows))]
    #[test]
    fn draw_takes_modifiers_or_a_side_button_that_no_other_shortcut_uses() {
        let settings = defaults();
        for good in ["shift", "ctrl+shift", "fn", "mousex1"] {
            assert!(
                validate_shortcut(&settings, settings::DRAW_ID, good, false).is_ok(),
                "{good}"
            );
        }
        // A key that types would type into the app while drawing.
        for typing in ["a", "shift+a", "space", "shift+mousex1"] {
            assert!(
                validate_shortcut(&settings, settings::DRAW_ID, typing, false).is_err(),
                "{typing}"
            );
        }
        // Draw holds Shift by default, so no other shortcut may take it.
        assert!(validate_shortcut(&settings, "push_to_talk_2", "shift_left", false).is_err());
        assert!(validate_shortcut(&settings, "push_to_talk_2", "ctrl+shift", false).is_ok());
    }
}

/// Unregister every binding while the user is recording a new shortcut in
/// the UI, so no existing shortcut can fire — or swallow the keystrokes —
/// mid-capture, and while TalkMate is paused. The "cancel" binding is
/// untouched: it is managed dynamically by the recording lifecycle.
pub fn suspend_all_shortcuts(app: &AppHandle) {
    #[cfg(any(target_os = "macos", windows))]
    crate::draw::listen(app, false);
    for (id, binding) in settings::get_bindings(app) {
        if settings::is_dynamic_binding(&id) {
            continue;
        }
        if let Err(e) = unregister_shortcut(app, binding) {
            debug!(
                "suspend_all_shortcuts: could not unregister '{}': {}",
                id, e
            );
        }
    }
}

/// Re-register every binding from settings after shortcut recording ends,
/// or TalkMate resumes. While paused nothing registers.
/// Registering an already-registered shortcut fails
/// cleanly in both implementations, so this is idempotent and safe on every
/// exit path.
pub fn resume_all_shortcuts(app: &AppHandle) {
    let settings = get_settings(app);
    #[cfg(any(target_os = "macos", windows))]
    crate::draw::shortcut_changed(app);
    for (id, binding) in &settings.bindings {
        if !settings.is_idle_binding(id) {
            continue;
        }
        if let Err(e) = register_shortcut(app, binding.clone()) {
            debug!("resume_all_shortcuts: could not register '{}': {}", id, e);
        }
    }
}

// ============================================================================
// Keyboard Implementation Switching
// ============================================================================

/// Result of changing keyboard implementation
#[derive(Serialize, Type)]
pub struct ImplementationChangeResult {
    pub success: bool,
    /// List of binding IDs that were reset to defaults due to incompatibility
    pub reset_bindings: Vec<String>,
}

/// Change the keyboard implementation with runtime switching.
/// This will unregister all shortcuts from the old implementation,
/// validate shortcuts for the new implementation (resetting invalid ones to defaults),
/// and register them with the new implementation.
fn change_keyboard_implementation_setting(
    app: AppHandle,
    implementation: String,
) -> Result<ImplementationChangeResult, String> {
    let current_settings = settings::get_settings(&app);
    let current_impl = current_settings.keyboard_implementation;
    let new_impl = parse_keyboard_implementation(&implementation);

    if current_impl == new_impl {
        return Ok(ImplementationChangeResult {
            success: true,
            reset_bindings: vec![],
        });
    }

    info!(
        "Switching keyboard implementation from {:?} to {:?}",
        current_impl, new_impl
    );

    unregister_all_shortcuts(&app, current_impl);

    let mut settings = settings::get_settings(&app);
    settings.keyboard_implementation = new_impl;
    settings::write_settings(&app, settings);

    // Carbon fallback registrations use the Tauri plugin. Remove them before
    // registering the full Tauri implementation to avoid duplicate conflicts.
    if new_impl == KeyboardImplementation::Tauri {
        crate::secure_input::reconcile_fallback(&app);
    }

    // Initialize new implementation if needed (HandyKeys needs state)
    if new_impl == KeyboardImplementation::HandyKeys && initialize_handy_keys_with_rollback(&app)? {
        // Shortcuts already registered during init.
        crate::secure_input::reconcile_fallback(&app);
        return Ok(ImplementationChangeResult {
            success: true,
            reset_bindings: vec![],
        });
    }

    // Register all shortcuts with new implementation, resetting invalid ones
    let reset_bindings = register_all_shortcuts_for_implementation(&app, new_impl);
    crate::secure_input::reconcile_fallback(&app);

    let _ = app.emit(
        "settings-changed",
        serde_json::json!({
            "setting": "keyboard_implementation",
            "value": implementation,
            "reset_bindings": reset_bindings
        }),
    );

    info!("Keyboard implementation switched to {:?}", new_impl);

    Ok(ImplementationChangeResult {
        success: true,
        reset_bindings,
    })
}

// ============================================================================
// Validation Helpers
// ============================================================================

/// Validate a shortcut for a specific implementation
fn validate_shortcut_for_implementation(
    raw: &str,
    implementation: KeyboardImplementation,
) -> Result<(), String> {
    match implementation {
        KeyboardImplementation::Tauri => tauri_impl::validate_shortcut(raw),
        KeyboardImplementation::HandyKeys => handy_keys::validate_shortcut(raw),
    }
}

/// Parse a keyboard implementation string into the enum
fn parse_keyboard_implementation(s: &str) -> KeyboardImplementation {
    match s {
        "tauri" => KeyboardImplementation::Tauri,
        "handy_keys" => KeyboardImplementation::HandyKeys,
        other => {
            warn!(
                "Invalid keyboard implementation '{}', defaulting to tauri",
                other
            );
            KeyboardImplementation::Tauri
        }
    }
}

/// Unregister all shortcuts for the current implementation
fn unregister_all_shortcuts(app: &AppHandle, implementation: KeyboardImplementation) {
    // The modal chords live outside settings; release them from the
    // implementation that owns them before the setting flips, or they would be
    // stranded there. Runs on the main thread (sync command), like the
    // reconcile above.
    WRITE_KEYS_STATE.release(app, implementation);
    COPY_FALLBACK.release(app, implementation);
    let bindings = settings::get_bindings(app);

    for (id, binding) in bindings {
        // Skip on-demand shortcuts (cancel, Copy Fallback Modal)
        if settings::is_dynamic_binding(&id) {
            continue;
        }

        let result = match implementation {
            KeyboardImplementation::Tauri => tauri_impl::unregister_shortcut(app, binding),
            KeyboardImplementation::HandyKeys => handy_keys::unregister_shortcut(app, binding),
        };

        if let Err(e) = result {
            warn!("Failed to unregister hotkey '{}' during switch: {}", id, e);
        }
    }
}

/// Register all shortcuts for a specific implementation, validating and resetting invalid ones
fn register_all_shortcuts_for_implementation(
    app: &AppHandle,
    implementation: KeyboardImplementation,
) -> Vec<String> {
    let mut reset_bindings = Vec::new();
    let default_bindings = settings::get_default_settings().bindings;
    let mut current_settings = settings::get_settings(app);

    for (id, default_binding) in &default_bindings {
        if !current_settings.is_idle_binding(id) {
            continue;
        }

        let mut binding = current_settings
            .bindings
            .get(id)
            .cloned()
            .unwrap_or_else(|| default_binding.clone());
        // An unset slot stays unset; resetting it would add a shortcut.
        if !binding.is_set() {
            continue;
        }

        if let Err(e) =
            validate_shortcut_for_implementation(&binding.current_binding, implementation)
        {
            info!(
                "Hotkey '{}' ({}) is invalid for {:?}: {}. Resetting to default.",
                id, binding.current_binding, implementation, e
            );

            binding.current_binding = default_binding.current_binding.clone();
            current_settings
                .bindings
                .insert(id.clone(), binding.clone());
            reset_bindings.push(id.clone());
        }

        let result = match implementation {
            KeyboardImplementation::Tauri => tauri_impl::register_shortcut(app, binding),
            KeyboardImplementation::HandyKeys => handy_keys::register_shortcut(app, binding),
        };

        if let Err(e) = result {
            error!(
                "Failed to register hotkey '{}' for {:?}: {}",
                id, implementation, e
            );
        }
    }

    // Save settings if any bindings were reset
    if !reset_bindings.is_empty() {
        settings::write_settings(app, current_settings);
    }

    reset_bindings
}

/// Initialize HandyKeys if not already initialized, with rollback on failure
fn initialize_handy_keys_with_rollback(app: &AppHandle) -> Result<bool, String> {
    if app.try_state::<handy_keys::HandyKeysState>().is_some() {
        return Ok(false); // Already initialized, caller should continue
    }

    if let Err(e) = handy_keys::init_shortcuts(app, &get_settings(app)) {
        error!("Failed to initialize HandyKeys: {}", e);
        // Rollback to Tauri
        let mut settings = settings::get_settings(app);
        settings.keyboard_implementation = KeyboardImplementation::Tauri;
        settings::write_settings(app, settings);
        crate::secure_input::reconcile_fallback(app);
        tauri_impl::init_shortcuts(app, &get_settings(app));
        return Err(format!(
            "Failed to initialize HandyKeys: {}. Reverted to Tauri.",
            e
        ));
    }

    // init_shortcuts already registered shortcuts
    Ok(true)
}

// ============================================================================
// General Settings Commands
// ============================================================================

fn emit_setting(app: &AppHandle, setting: &str, value: impl Serialize) {
    let _ = app.emit(
        "settings-changed",
        serde_json::json!({ "setting": setting, "value": value }),
    );
}

fn parse_setting<T: serde::de::DeserializeOwned + Serialize>(
    name: &str,
    value: &str,
    default: T,
) -> T {
    serde_json::from_value(value.into()).unwrap_or_else(|_| {
        let fallback = serde_json::json!(default);
        warn!(
            "Invalid {name} '{value}', defaulting to {}",
            fallback.as_str().unwrap_or_default()
        );
        default
    })
}

/// Saves the retention and expires anything it now excludes, so shortening it
/// takes effect immediately rather than at the next daily pass.
#[tauri::command]
#[specta::specta]
pub fn change_recording_retention_setting(
    app: AppHandle,
    retention: RecordingRetention,
) -> Result<(), String> {
    let mut settings = settings::get_settings(&app);
    settings.recording_retention = retention;
    settings::write_settings(&app, settings);
    if let Some(history) =
        app.try_state::<std::sync::Arc<crate::managers::history::HistoryManager>>()
    {
        let history = std::sync::Arc::clone(&history);
        tauri::async_runtime::spawn(async move { history.run_recording_cleanup().await });
    }
    Ok(())
}

#[tauri::command]
#[specta::specta]
pub fn change_audio_feedback_setting(app: AppHandle, enabled: bool) -> Result<(), String> {
    let mut settings = settings::get_settings(&app);
    settings.audio_feedback = enabled;
    settings::write_settings(&app, settings);
    Ok(())
}

#[tauri::command]
#[specta::specta]
pub fn change_audio_feedback_volume_setting(app: AppHandle, volume: f32) -> Result<(), String> {
    let mut settings = settings::get_settings(&app);
    settings.audio_feedback_volume = volume;
    settings::write_settings(&app, settings);
    Ok(())
}

#[tauri::command]
#[specta::specta]
pub fn change_sound_theme_setting(app: AppHandle, theme: String) -> Result<(), String> {
    let mut settings = settings::get_settings(&app);
    let parsed = parse_setting("sound theme", &theme, SoundTheme::Native);
    settings.sound_theme = parsed;
    settings::write_settings(&app, settings);
    Ok(())
}

#[tauri::command]
#[specta::specta]
pub fn change_theme_setting(app: AppHandle, theme: String) -> Result<(), String> {
    let mut settings = settings::get_settings(&app);
    let parsed = parse_setting("theme", &theme, Theme::System);
    settings.theme = parsed;
    settings::write_settings(&app, settings);
    #[cfg(any(target_os = "windows", target_os = "macos"))]
    apply_window_theme(&app, parsed);
    // Notify other webviews (the recording overlay) so they re-apply the palette
    // live — they set `data-theme` on their own document and can't see this one.
    let _ = app.emit("theme-changed", parsed);
    Ok(())
}

/// Applies the appearance setting to the native window chrome (title bar), which
/// CSS `data-theme` cannot reach. `System` clears the override so the window
/// follows the OS. Call this on startup and whenever the setting changes to keep
/// the title bar in sync with the in-app palette.
///
/// On Windows the window has no title bar; this only sets the native theme. On macOS `set_theme` sets
/// `NSApp.appearance` app-wide, which is what we want here: it darkens the title
/// bar and keeps the overlay in step. Linux is left to `data-theme` alone, since
/// its window theming is backend-dependent and unreliable.
#[cfg(any(target_os = "windows", target_os = "macos"))]
pub fn apply_window_theme(app: &AppHandle, theme: Theme) {
    let window_theme = match theme {
        Theme::System => None,
        Theme::Light => Some(tauri::Theme::Light),
        Theme::Dark => Some(tauri::Theme::Dark),
    };
    for window in app.webview_windows().values() {
        if let Err(e) = window.set_theme(window_theme) {
            warn!("Failed to apply window theme: {}", e);
        }
    }
}

#[tauri::command]
#[specta::specta]
pub fn change_overlay_position_setting(
    app: AppHandle,
    position: OverlayPosition,
) -> Result<(), String> {
    let mut settings = settings::get_settings(&app);
    settings.overlay_position = position;
    settings::write_settings(&app, settings);

    // Whether the overlay shows at all is owned by overlay_style; position
    // only picks the screen edge, so the enabled cache is untouched here.
    // Update overlay position without recreating window
    crate::utils::update_overlay_position(&app);

    Ok(())
}

#[tauri::command]
#[specta::specta]
pub fn change_overlay_style_setting(app: AppHandle, style: String) -> Result<(), String> {
    let mut settings = settings::get_settings(&app);
    let parsed = parse_setting("overlay style", &style, OverlayStyle::Minimal);
    let was_enabled = settings.overlay_style != OverlayStyle::None;
    let enabled = parsed != OverlayStyle::None;
    settings.overlay_style = parsed;
    settings::write_settings(&app, settings);

    // Keep the cached overlay-enabled flag in sync so emit_levels stops (or
    // resumes) emitting on the next audio callback.
    crate::overlay::update_overlay_enabled_cache(enabled);
    if was_enabled != enabled {
        let settings = get_settings(&app);
        for id in settings::slots_of(settings::TOGGLE_BAR_ID) {
            let Some(binding) = settings.shortcut(&id).filter(|key| key.is_set()) else {
                continue;
            };
            let result = if enabled {
                register_shortcut(&app, binding.clone())
            } else {
                unregister_shortcut(&app, binding.clone())
            };
            if let Err(error) = result {
                warn!("Could not update {id} when changing overlay visibility: {error}");
            }
        }
        crate::secure_input::reconcile_fallback(&app);
    }

    // Reposition in case the window needs to re-center for the new style.
    crate::utils::update_overlay_position(&app);

    Ok(())
}

#[tauri::command]
#[specta::specta]
pub fn change_dictation_indicator_setting(
    app: AppHandle,
    indicator: settings::DictationIndicator,
) -> Result<(), String> {
    let mut settings = settings::get_settings(&app);
    settings.dictation_indicator = indicator;
    settings::write_settings(&app, settings);
    crate::overlay::refresh_capsule_layout(&app);
    Ok(())
}

#[tauri::command]
#[specta::specta]
pub fn change_live_transcription_setting(app: AppHandle, enabled: bool) -> Result<(), String> {
    let mut settings = settings::get_settings(&app);
    settings.live_transcription = enabled;
    settings::write_settings(&app, settings);
    crate::overlay::refresh_capsule_layout(&app);
    Ok(())
}

#[tauri::command]
#[specta::specta]
pub fn change_show_talkmate_bar_setting(app: AppHandle, enabled: bool) -> Result<(), String> {
    set_bar_visibility(&app, settings::get_settings(&app), enabled);
    Ok(())
}

pub(crate) fn toggle_talkmate_bar(app: &AppHandle) {
    let settings = get_settings(app);
    if !settings.is_idle_binding(settings::TOGGLE_BAR_ID) {
        return;
    }
    let enabled = !settings.show_talkmate_bar;
    set_bar_visibility(app, settings, enabled);
}

fn set_bar_visibility(app: &AppHandle, mut settings: settings::AppSettings, enabled: bool) {
    if settings.show_talkmate_bar == enabled {
        return;
    }
    settings.show_talkmate_bar = enabled;
    settings::write_settings(app, settings);
    // Both presses can land between clipboard polls. Mark the boundary
    // now so a copy made while hidden stays out of Recent.
    #[cfg(any(target_os = "macos", windows))]
    crate::clipboard_watch::refresh(app);
    crate::overlay::refresh_capsule_layout(app);
    emit_setting(app, "show_talkmate_bar", enabled);
}

#[tauri::command]
#[specta::specta]
pub fn change_end_with_full_stop_setting(app: AppHandle, enabled: bool) -> Result<(), String> {
    let mut settings = settings::get_settings(&app);
    settings.end_with_full_stop = enabled;
    settings::write_settings(&app, settings);
    Ok(())
}

#[tauri::command]
#[specta::specta]
pub fn change_typed_shortcuts_setting(
    app: AppHandle,
    mode: settings::TypedShortcutsMode,
) -> Result<(), String> {
    let mut settings = settings::get_settings(&app);
    settings.typed_shortcuts = mode;
    settings::write_settings(&app, settings);
    Ok(())
}

#[tauri::command]
#[specta::specta]
pub fn change_spoken_formatting_setting(app: AppHandle, enabled: bool) -> Result<(), String> {
    let mut settings = settings::get_settings(&app);
    settings.spoken_formatting = enabled;
    settings::write_settings(&app, settings);
    Ok(())
}

#[tauri::command]
#[specta::specta]
pub fn change_learn_vocabulary_setting(app: AppHandle, enabled: bool) -> Result<(), String> {
    let mut settings = settings::get_settings(&app);
    settings.learn_vocabulary = enabled;
    settings::write_settings(&app, settings);
    Ok(())
}

#[tauri::command]
#[specta::specta]
pub fn change_screen_vocabulary_setting(app: AppHandle, enabled: bool) -> Result<(), String> {
    let mut settings = settings::get_settings(&app);
    settings.screen_vocabulary = enabled;
    if !enabled {
        let sessions =
            app.state::<std::sync::Arc<crate::dictation_session::DictationSessionStore>>();
        sessions.forget_context();
        sessions.forget_screen_images();
    }
    settings::write_settings(&app, settings);
    Ok(())
}

#[tauri::command]
#[specta::specta]
pub fn change_screenshot_recognition_setting(app: AppHandle, enabled: bool) -> Result<(), String> {
    let mut settings = settings::get_settings(&app);
    settings.screenshot_recognition = enabled;
    settings::write_settings(&app, settings);
    Ok(())
}

#[tauri::command]
#[specta::specta]
pub fn change_realtime_screen_image_setting(app: AppHandle, enabled: bool) -> Result<(), String> {
    let mut settings = settings::get_settings(&app);
    settings.realtime_screen_image = enabled;
    if !enabled {
        app.state::<std::sync::Arc<crate::dictation_session::DictationSessionStore>>()
            .forget_screen_images();
    }
    settings::write_settings(&app, settings);
    Ok(())
}

#[tauri::command]
#[specta::specta]
pub fn change_stop_phrase_enabled_setting(app: AppHandle, enabled: bool) -> Result<(), String> {
    let mut settings = settings::get_settings(&app);
    settings.stop_phrase_enabled = enabled;
    settings::write_settings(&app, settings);
    Ok(())
}

/// Saves the Stop Phrase with single spaces between its words. An empty
/// phrase is refused, so the saved one stays.
#[tauri::command]
#[specta::specta]
pub fn change_stop_phrase_setting(app: AppHandle, phrase: String) -> Result<(), String> {
    let phrase = talkmate_core::stop_phrase::normalize(&phrase);
    if phrase.is_empty() {
        return Err("The stop phrase cannot be empty".into());
    }
    let mut settings = settings::get_settings(&app);
    settings.stop_phrase = phrase;
    settings::write_settings(&app, settings);
    Ok(())
}

#[tauri::command]
#[specta::specta]
pub fn change_debug_mode_setting(app: AppHandle, enabled: bool) -> Result<(), String> {
    let mut settings = settings::get_settings(&app);
    settings.debug_mode = enabled;
    settings::write_settings(&app, settings);

    // Keep webview log streaming in sync: the live log viewer only exists in
    // debug mode, so logs are forwarded to the frontend only while it is on.
    crate::WEBVIEW_LOG_STREAMING.store(enabled, std::sync::atomic::Ordering::Relaxed);

    emit_setting(&app, "debug_mode", enabled);

    Ok(())
}

#[tauri::command]
#[specta::specta]
pub fn change_keep_running_on_close_setting(app: AppHandle, enabled: bool) -> Result<(), String> {
    let mut settings = settings::get_settings(&app);
    settings.keep_running_on_close = enabled;
    settings::write_settings(&app, settings);
    emit_setting(&app, "keep_running_on_close", enabled);
    Ok(())
}

#[tauri::command]
#[specta::specta]
pub fn change_autostart_setting(app: AppHandle, enabled: bool) -> Result<(), String> {
    let mut settings = settings::get_settings(&app);
    settings.autostart_enabled = enabled;
    settings::write_settings(&app, settings);

    // Apply the autostart setting immediately
    crate::autostart::apply_autostart(&app, enabled);

    emit_setting(&app, "autostart_enabled", enabled);

    Ok(())
}

#[tauri::command]
#[specta::specta]
pub fn change_update_checks_setting(app: AppHandle, enabled: bool) -> Result<(), String> {
    let mut settings = settings::get_settings(&app);
    settings.update_checks_enabled = enabled;
    settings::write_settings(&app, settings);
    tray::sync_tray(&app);

    emit_setting(&app, "update_checks_enabled", enabled);

    Ok(())
}

#[tauri::command]
#[specta::specta]
pub fn change_preview_code_setting(app: AppHandle, code: Option<String>) -> Result<(), String> {
    let code = code
        .map(|code| code.trim().to_string())
        .filter(|code| !code.is_empty());
    let mut settings = settings::get_settings(&app);
    settings.preview_code = code.clone();
    settings::write_settings(&app, settings);

    emit_setting(&app, "preview_code", code);

    Ok(())
}

#[tauri::command]
#[specta::specta]
pub fn change_show_whats_new_on_update_setting(
    app: AppHandle,
    enabled: bool,
) -> Result<(), String> {
    let mut settings = settings::get_settings(&app);
    settings.show_whats_new_on_update = enabled;
    settings::write_settings(&app, settings);

    emit_setting(&app, "show_whats_new_on_update", enabled);

    Ok(())
}

#[tauri::command]
#[specta::specta]
pub fn change_whats_new_last_seen_version_setting(
    app: AppHandle,
    version: String,
) -> Result<(), String> {
    let version = version.trim().to_string();
    let mut settings = settings::get_settings(&app);
    settings.whats_new_last_seen_version = version.clone();
    settings::write_settings(&app, settings);

    emit_setting(&app, "whats_new_last_seen_version", version);

    Ok(())
}

#[tauri::command]
#[specta::specta]
pub fn change_update_setup_seen_version_setting(
    app: AppHandle,
    version: String,
) -> Result<(), String> {
    let version = version.trim().to_string();
    let mut settings = settings::get_settings(&app);
    settings.update_setup_seen_version = version.clone();
    settings::write_settings(&app, settings);

    emit_setting(&app, "update_setup_seen_version", version);

    Ok(())
}

#[tauri::command]
#[specta::specta]
pub fn change_extra_recording_buffer_setting(app: AppHandle, ms: u64) -> Result<(), String> {
    let mut settings = settings::get_settings(&app);
    settings.extra_recording_buffer_ms = ms;
    settings::write_settings(&app, settings);
    Ok(())
}

#[tauri::command]
#[specta::specta]
pub fn change_paste_delay_ms_setting(app: AppHandle, ms: u64) -> Result<(), String> {
    let mut settings = settings::get_settings(&app);
    settings.paste_delay_ms = ms;
    settings::write_settings(&app, settings);
    Ok(())
}

#[tauri::command]
#[specta::specta]
pub fn change_paste_delay_after_ms_setting(app: AppHandle, ms: u64) -> Result<(), String> {
    let mut settings = settings::get_settings(&app);
    settings.paste_delay_after_ms = ms;
    settings::write_settings(&app, settings);
    Ok(())
}

#[tauri::command]
#[specta::specta]
pub fn change_reliable_paste_setting(app: AppHandle, enabled: bool) -> Result<(), String> {
    let mut settings = settings::get_settings(&app);
    settings.reliable_paste = enabled;
    settings::write_settings(&app, settings);
    Ok(())
}

#[tauri::command]
#[specta::specta]
pub fn change_paste_method_setting(app: AppHandle, method: String) -> Result<(), String> {
    let mut settings = settings::get_settings(&app);
    let parsed = match method.as_str() {
        "ctrl_v" => PasteMethod::CtrlV,
        "direct" => PasteMethod::Direct,
        "none" => PasteMethod::None,
        "shift_insert" => PasteMethod::ShiftInsert,
        "ctrl_shift_v" => PasteMethod::CtrlShiftV,
        "external_script" => return Err("Paste scripts cannot be enabled by a window".into()),
        other => {
            warn!("Invalid paste method '{}', defaulting to ctrl_v", other);
            PasteMethod::CtrlV
        }
    };
    settings.paste_method = parsed;
    settings::write_settings(&app, settings);
    Ok(())
}

#[tauri::command]
#[specta::specta]
pub fn change_typing_tool_setting(app: AppHandle, tool: String) -> Result<(), String> {
    let mut settings = settings::get_settings(&app);
    let parsed = parse_setting("typing tool", &tool, TypingTool::Auto);
    settings.typing_tool = parsed;
    settings::write_settings(&app, settings);
    Ok(())
}

#[tauri::command]
#[specta::specta]
pub fn change_clipboard_handling_setting(app: AppHandle, handling: String) -> Result<(), String> {
    let mut settings = settings::get_settings(&app);
    let parsed = parse_setting(
        "clipboard handling",
        &handling,
        ClipboardHandling::DontModify,
    );
    settings.clipboard_handling = parsed;
    settings::write_settings(&app, settings);
    Ok(())
}

#[tauri::command]
#[specta::specta]
pub fn change_auto_submit_setting(app: AppHandle, enabled: bool) -> Result<(), String> {
    let mut settings = settings::get_settings(&app);
    settings.auto_submit = enabled;
    settings::write_settings(&app, settings);
    Ok(())
}

#[tauri::command]
#[specta::specta]
pub fn change_auto_submit_key_setting(app: AppHandle, key: String) -> Result<(), String> {
    let mut settings = settings::get_settings(&app);
    let parsed = parse_setting("auto submit key", &key, AutoSubmitKey::Enter);
    settings.auto_submit_key = parsed;
    settings::write_settings(&app, settings);
    Ok(())
}

#[tauri::command]
#[specta::specta]
pub async fn change_dictation_sound_setting(
    app: AppHandle,
    sound: settings::DictationSound,
) -> Result<(), String> {
    // Ask from Settings so the first permission prompt doesn't steal focus
    // from the text field where the user is about to dictate.
    #[cfg(target_os = "macos")]
    if sound == settings::DictationSound::Muffle {
        tauri::async_runtime::spawn_blocking(crate::managers::request_muffle_access)
            .await
            .map_err(|error| error.to_string())?;
    }
    let mut settings = settings::get_settings(&app);
    settings.dictation_sound = sound;
    settings::write_settings(&app, settings);
    Ok(())
}

#[tauri::command]
#[specta::specta]
pub fn change_vad_enabled_setting(app: AppHandle, enabled: bool) -> Result<(), String> {
    let mut settings = settings::get_settings(&app);
    settings.vad_enabled = enabled;
    settings::write_settings(&app, settings);
    Ok(())
}

#[tauri::command]
#[specta::specta]
pub fn change_app_language_setting(app: AppHandle, language: String) -> Result<(), String> {
    let mut settings = settings::get_settings(&app);
    settings.app_language = language.clone();
    settings::write_settings(&app, settings);

    tray::sync_tray(&app);

    Ok(())
}

#[tauri::command]
#[specta::specta]
pub fn change_show_tray_icon_setting(app: AppHandle, enabled: bool) -> Result<(), String> {
    let mut settings = settings::get_settings(&app);
    settings.show_tray_icon = enabled;
    settings::write_settings(&app, settings);

    // Apply change immediately
    tray::set_tray_visibility(&app, enabled);
    // The dock/taskbar icon is the fallback way back in when the tray is
    // hidden, so re-apply it too (it stays visible while tray is off).
    tray::apply_dock_visibility(&app);

    Ok(())
}

#[tauri::command]
#[specta::specta]
pub fn change_show_dock_icon_setting(app: AppHandle, enabled: bool) -> Result<(), String> {
    let mut settings = settings::get_settings(&app);
    settings.show_dock_icon = enabled;
    settings::write_settings(&app, settings);

    // Apply change immediately
    tray::apply_dock_visibility(&app);

    Ok(())
}
