//! Pause TalkMate: frees the keyboard, the microphone and this computer's
//! models, for a game or anything else that wants them, until Resume.
//!
//! Paused, TalkMate:
//! - registers no dictation shortcut, so every keystroke reaches the app in
//!   front (Cancel and the Copy Fallback Modal keys only exist during a
//!   dictation, and none can start);
//! - starts no dictation, from any shortcut, the TalkMate Bar, the command
//!   line or a Retry;
//! - closes the microphone stream it keeps ready;
//! - has its own server let go of its speech and cleanup models, and does not
//!   load them again. A paired computer, and devices that use this computer's
//!   server, are left as they are.
//!
//! The pause lasts while the app runs: a new launch starts unpaused. It never
//! starts while a dictation runs, so no dictation is lost.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use tauri::{AppHandle, Emitter, Manager};
use tokio::sync::{RwLock, RwLockReadGuard};

/// Sent to the windows with the new state (`true` while paused).
pub const CHANGED_EVENT: &str = "talkmate-paused-changed";

/// How long after a resume shortcut input is ignored: a key still held then
/// must not start a dictation.
const RESUME_SETTLE: Duration = Duration::from_millis(500);

static PAUSED: AtomicBool = AtomicBool::new(false);
// An inactive preview releases the same resources as Pause, but should
// keep showing the screen being compared in the other window.
static PARKED: AtomicBool = AtomicBool::new(false);
static RESUMED_AT: Mutex<Option<Instant>> = Mutex::new(None);
/// Retries can run outside the recording loop, before the tray shows any
/// activity. Never unload the models underneath one.
static SWITCHING: RwLock<()> = RwLock::const_new(());

pub(crate) fn begin_retry() -> Result<RwLockReadGuard<'static, ()>, String> {
    SWITCHING
        .try_read()
        .ok()
        .filter(|_| !is_paused())
        .ok_or_else(|| "TalkMate is paused".to_string())
}

pub fn is_paused() -> bool {
    PAUSED.load(Ordering::SeqCst)
}

/// Whether a dictation input counts now: not while paused, nor just after a
/// resume.
pub fn accepts_input() -> bool {
    !is_paused() && settled(*resumed_at(), Instant::now())
}

fn settled(resumed_at: Option<Instant>, now: Instant) -> bool {
    resumed_at.is_none_or(|at| now.saturating_duration_since(at) >= RESUME_SETTLE)
}

fn resumed_at() -> std::sync::MutexGuard<'static, Option<Instant>> {
    RESUMED_AT
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// Why TalkMate did not pause.
#[derive(Debug, PartialEq, Eq)]
pub enum PauseRefused {
    /// A dictation records or is being transcribed.
    Busy,
}

impl std::fmt::Display for PauseRefused {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("A dictation is running")
    }
}

/// Pauses TalkMate, unless a dictation runs. Takes the coordinator's thread,
/// which starts every dictation, so none starts in between. Blocks: call it
/// off the main thread.
pub fn pause(app: &AppHandle) -> Result<(), PauseRefused> {
    pause_for(app, false)
}

fn pause_for(app: &AppHandle, parked: bool) -> Result<(), PauseRefused> {
    let _switching = SWITCHING.try_write().map_err(|_| PauseRefused::Busy)?;
    if is_paused() {
        return Ok(());
    }
    let coordinator = app.state::<crate::TranscriptionCoordinator>();
    if !coordinator.pause() {
        return Err(PauseRefused::Busy);
    }
    PARKED.store(parked, Ordering::SeqCst);
    log::info!("TalkMate paused");
    if shortcuts_ready(app) {
        crate::shortcut::suspend_all_shortcuts(app);
    }
    crate::shortcut::unregister_cancel_shortcut(app);
    crate::shortcut::sync_modal_shortcuts(app);
    crate::secure_input::reconcile_fallback(app);
    app.state::<Arc<crate::managers::audio::AudioRecordingManager>>()
        .release_microphone_stream();
    crate::model_readiness::release(app);
    announce(app, !parked);
    Ok(())
}

pub(crate) fn select_preview(app: &AppHandle, selected: bool) {
    if !selected && !is_paused() {
        // The next poll will try again after an ongoing dictation.
        let _ = pause_for(app, true);
    } else if selected && PARKED.load(Ordering::SeqCst) {
        resume(app);
    }
}

/// Takes the pause back: the shortcuts work again, and the microphone and
/// the models get ready by themselves. Blocks: call it off the main thread.
pub fn resume(app: &AppHandle) {
    let _switching = SWITCHING.blocking_write();
    if !is_paused() {
        return;
    }
    // The settle starts before the shortcuts are back, and again once they
    // are: registering one whose keys are held may report a press.
    *resumed_at() = Some(Instant::now());
    PAUSED.store(false, Ordering::SeqCst);
    PARKED.store(false, Ordering::SeqCst);
    log::info!("TalkMate resumed");
    // Before the Setup Assistant finishes, it registers them itself.
    if shortcuts_ready(app) {
        crate::shortcut::resume_all_shortcuts(app);
        crate::shortcut::sync_modal_shortcuts(app);
        crate::secure_input::reconcile_fallback(app);
        *resumed_at() = Some(Instant::now());
        // As at launch: the microphone is prepared once the shortcuts are.
        let recording =
            Arc::clone(&app.state::<Arc<crate::managers::audio::AudioRecordingManager>>());
        std::thread::spawn(move || {
            if let Err(error) = recording.start_microphone_stream() {
                log::debug!("Microphone preparation after resume skipped: {error:#}");
            }
        });
    }
    crate::model_readiness::prepare(app);
    announce(app, false);
}

/// Pauses or resumes in the background, for the tray: the switch blocks.
pub fn toggle_in_background(app: &AppHandle) {
    let app = app.clone();
    std::thread::spawn(move || {
        if is_paused() {
            resume(&app);
        } else if let Err(refused) = pause(&app) {
            log::info!("TalkMate did not pause: {refused}");
        }
    });
}

fn shortcuts_ready(app: &AppHandle) -> bool {
    app.try_state::<crate::commands::ShortcutsInitialized>()
        .is_some()
}

fn announce(app: &AppHandle, paused: bool) {
    crate::typed_shortcuts::refresh();
    crate::overlay::refresh_capsule_layout(app);
    crate::tray::update_tray_menu(app);
    let _ = app.emit(CHANGED_EVENT, paused);
}

#[tauri::command]
#[specta::specta]
pub fn get_paused() -> bool {
    is_paused() && !PARKED.load(Ordering::SeqCst)
}

/// Pauses or resumes TalkMate. A pause is refused while a dictation runs.
#[tauri::command]
#[specta::specta]
pub async fn set_paused(app: AppHandle, paused: bool) -> Result<(), String> {
    tauri::async_runtime::spawn_blocking(move || {
        if paused {
            pause(&app).map_err(|refused| refused.to_string())
        } else {
            resume(&app);
            Ok(())
        }
    })
    .await
    .map_err(|error| error.to_string())?
}

/// Marks the coordinator's pause, on its thread (see
/// `TranscriptionCoordinator::pause`).
pub(crate) fn mark_paused() {
    PAUSED.store(true, Ordering::SeqCst);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn retry_and_pause_cannot_start_over_each_other() {
        let retry = begin_retry().unwrap();
        assert!(SWITCHING.try_write().is_err());
        drop(retry);
        let _switch = SWITCHING.try_write().unwrap();
        assert!(begin_retry().is_err());
    }

    #[test]
    fn input_waits_a_moment_after_a_resume() {
        let now = Instant::now();
        assert!(settled(None, now));
        assert!(!settled(Some(now), now));
        assert!(!settled(Some(now), now + RESUME_SETTLE / 2));
        assert!(settled(Some(now), now + RESUME_SETTLE));
        // A resume stamped after `now` never counts as settled early.
        assert!(!settled(Some(now + Duration::from_secs(1)), now));
    }
}
