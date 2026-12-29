//! A Draw session belongs to exactly one recording. While it records, the
//! Draw shortcut draws on screen and its release takes a screenshot. The
//! screenshots then belong to the dictation: History keeps them, and sync
//! carries them as files. Speech and cleanup requests never see their pixels.
mod capture;
mod compose;
pub(crate) mod copied;
mod keys;
mod windows;

pub(crate) use compose::annotate;

use crate::audio_toolkit::audio::LiveRecording;
use crate::managers::audio::AudioRecordingManager;
use crate::managers::history::NewScreenshot;
use crate::settings::{get_settings, DRAW_ID};
use base64::{engine::general_purpose::STANDARD, Engine};
use handy_keys::Hotkey;
use keys::Pen;
use std::collections::{BTreeMap, BTreeSet};
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc, Mutex,
};
use std::time::{Duration, Instant};
use tauri::{AppHandle, Emitter, Manager, WebviewWindow};

const TRAY: &str = "draw-tray";
const MAX_SHOTS: usize = 12;
const MAX_PENDING: usize = 3;

#[derive(Default)]
struct Draw {
    session: Mutex<Option<Session>>,
    listener: Mutex<Option<Arc<AtomicBool>>>,
    /// The Draw shortcuts that are set.
    triggers: Mutex<keys::Triggers>,
    /// Strokes refused for want of Screen Recording since TalkMate opened.
    #[cfg(target_os = "macos")]
    refused: std::sync::atomic::AtomicUsize,
}

#[derive(Default)]
struct Session {
    generation: u64,
    recording: Option<Arc<LiveRecording>>,
    /// Where the recording ended, for a stroke still held then.
    stopped_at: Option<usize>,
    /// The shortcut that started the dictation, which may still be held.
    dictation: Option<Hotkey>,
    monitors: Vec<tauri::Monitor>,
    shots: BTreeMap<u32, Shot>,
    next: u32,
    strokes: Vec<windows::Stroke>,
    pen_down: bool,
    /// Numbered marks released but not yet returned by the drawing layer.
    awaiting: BTreeSet<u32>,
    failed: bool,
    /// Screen Recording is off: the tray says how to allow it.
    permission: bool,
    expanded: bool,
}

impl Session {
    fn pending(&self) -> usize {
        self.shots
            .values()
            .filter(|shot| shot.png.is_none())
            .count()
    }

    fn previews(&self) -> Vec<(u32, String)> {
        self.shots
            .iter()
            .filter_map(|(&id, shot)| Some((id, shot.preview.clone()?)))
            .collect()
    }

    fn settled(&self) -> bool {
        self.pending() == 0 && !self.pen_down && self.awaiting.is_empty()
    }

    fn lift(&mut self, pen: Pen) {
        self.pen_down = false;
        for id in self.strokes.drain(..).filter_map(|stroke| stroke.id) {
            if pen == Pen::Cancel {
                self.next -= 1;
            } else {
                self.awaiting.insert(id);
            }
        }
    }

    fn receive_stroke(&mut self, id: u32, allowed: bool) -> Result<(), String> {
        if !self.awaiting.remove(&id) {
            return Err("Unknown stroke".into());
        }
        self.permission = !allowed;
        if !allowed {
            self.failed = true;
            return Err("Screen Recording is off".into());
        }
        Ok(())
    }

    fn remove_preview(&mut self, id: u32) {
        self.shots.remove(&id);
        self.expanded = false;
    }

    // Once numbered for paste, a late capture must not change what an
    // image number refers to.
    fn freeze(&mut self) -> Vec<NewScreenshot> {
        self.failed |= self.pending() > 0
            || !self.awaiting.is_empty()
            || self.strokes.iter().any(|stroke| stroke.id.is_some());
        std::mem::take(&mut self.shots)
            .into_iter()
            .filter_map(|(id, shot)| {
                Some(NewScreenshot {
                    sample: Some(shot.sample as u64),
                    png: shot.png?,
                    letter: compose::letter(id),
                })
            })
            .collect()
    }
}

// Reserve the position on release. A preview can be viewed or deleted
// while the full-size image is still being compressed.
#[derive(Default)]
struct Shot {
    sample: usize,
    preview: Option<String>,
    png: Option<Vec<u8>>,
}

pub(crate) fn install(app: &AppHandle) {
    app.manage(Draw::default());
    shortcut_changed(app);
}

/// Follows the Draw shortcut in Settings: listens while one is set.
pub(crate) fn shortcut_changed(app: &AppHandle) {
    let Some(state) = app.try_state::<Draw>() else {
        return;
    };
    let bindings = get_settings(app).bindings;
    let triggers = crate::settings::slots_of(DRAW_ID).map(|id| {
        bindings
            .get(&id)
            .and_then(|binding| binding.current_binding.parse::<Hotkey>().ok())
    });
    *state.triggers.lock().unwrap() = triggers;
    listen(
        app,
        listener_needed(
            crate::pause::is_paused(),
            has_trigger(&state),
            copied::active(),
        ),
    );
}

// The listener must already be installed when the post-resume input delay ends.
fn listener_needed(paused: bool, trigger: bool, copied: bool) -> bool {
    !paused && (trigger || copied)
}

pub(crate) fn listen(app: &AppHandle, on: bool) {
    let Some(state) = app.try_state::<Draw>() else {
        return;
    };
    let mut guard = state.listener.lock().unwrap();
    if on {
        guard.get_or_insert_with(|| {
            let running = Arc::new(AtomicBool::new(true));
            keys::install(app, running.clone());
            running
        });
    } else if let Some(running) = guard.take() {
        running.store(false, Ordering::Release);
    }
}

pub(crate) fn shutdown(app: &AppHandle) {
    if let Some(state) = app.try_state::<Draw>() {
        state.session.lock().unwrap().take();
    }
}

/// Whether a dictation starting now can draw.
pub(crate) fn available(app: &AppHandle) -> bool {
    app.try_state::<Draw>()
        .is_some_and(|state| has_trigger(&state))
        && state_listening(app)
}

fn has_trigger(state: &Draw) -> bool {
    state.triggers.lock().unwrap().iter().any(Option::is_some)
}

fn state_listening(app: &AppHandle) -> bool {
    app.state::<Draw>().listener.lock().unwrap().is_some()
}

fn context(app: &AppHandle) -> Option<keys::Context> {
    let state = app.state::<Draw>();
    let triggers = *state.triggers.lock().unwrap();
    if triggers.iter().all(Option::is_none) {
        return None;
    }
    let guard = state.session.lock().unwrap();
    let session = guard.as_ref()?;
    Some(keys::Context {
        generation: session.generation,
        triggers,
        dictation: session.dictation,
        recording: session.recording.is_some(),
    })
}

/// Starts a Draw session for the recording that `binding_id` started.
pub(crate) fn start(app: &AppHandle, recording: Arc<LiveRecording>, binding_id: &str) {
    // Read this here so a caller cannot pass the microphone's readiness counter.
    let generation = app
        .state::<Arc<AudioRecordingManager>>()
        .cancel_generation();
    let dictation = get_settings(app)
        .bindings
        .get(binding_id)
        .and_then(|binding| binding.current_binding.parse::<Hotkey>().ok());
    let monitors = app.available_monitors().unwrap_or_default();
    *app.state::<Draw>().session.lock().unwrap() = Some(Session {
        generation,
        recording: Some(recording),
        dictation,
        monitors: monitors.clone(),
        ..Session::default()
    });
    windows::prepare(app, monitors);
}

fn pen(app: &AppHandle, pen: Pen) {
    if let Some(s) = app.state::<Draw>().session.lock().unwrap().as_mut() {
        if pen == Pen::Down {
            s.pen_down = true;
            s.strokes = vec![windows::Stroke::default(); s.monitors.len()];
        } else {
            s.lift(pen);
        }
    }
    windows::pen(app, pen);
}

/// A stroke still held finishes when its key comes up. Only ask for a
/// paste target if a screenshot exists or could still arrive.
pub(crate) fn stop(app: &AppHandle) -> bool {
    let mut drawn = false;
    if let Some(s) = app.state::<Draw>().session.lock().unwrap().as_mut() {
        if let Some(recording) = s.recording.take() {
            s.stopped_at = Some(recording.sample_count());
        }
        drawn = !s.shots.is_empty() || !s.settled();
    }
    refresh(app);
    drawn
}

pub(crate) fn cancel(app: &AppHandle) {
    if app.state::<Draw>().session.lock().unwrap().take().is_some() {
        windows::pen(app, Pen::Cancel);
        refresh(app);
    }
}

/// A dictation's screenshots, once its Draw session ended.
pub(crate) struct Drawn {
    /// In order, as PNG.
    pub screenshots: Vec<NewScreenshot>,
    /// A stroke did not become a screenshot, so the text may name one that
    /// is missing: the dictation is not sent.
    pub failed: bool,
}

// A deleted preview or a previous dictation must never come back when
// its background work completes.
fn capture_slot(slot: &mut Option<Session>, generation: u64, id: u32) -> Option<&mut Shot> {
    slot.as_mut()
        .filter(|s| s.generation == generation)?
        .shots
        .get_mut(&id)
}

fn finish_capture(
    slot: &mut Option<Session>,
    generation: u64,
    id: u32,
    result: Result<Vec<u8>, String>,
) -> bool {
    let Some(session) = slot.as_mut().filter(|s| s.generation == generation) else {
        return false;
    };
    let Some(shot) = session.shots.get_mut(&id) else {
        return false;
    };
    match result {
        Ok(png) => {
            shot.png = Some(png);
            false // The preview is already on screen.
        }
        Err(error) => {
            session.shots.remove(&id);
            session.failed = true;
            log::warn!("Draw capture failed: {error}");
            true
        }
    }
}

/// Ends the session of `generation` once its strokes are in, or at
/// `deadline`. `None` while it should still wait.
fn take_settled(
    slot: &mut Option<Session>,
    generation: u64,
    now: Instant,
    deadline: Instant,
) -> Option<(Vec<NewScreenshot>, bool)> {
    let Some(s) = slot.as_mut().filter(|s| s.generation == generation) else {
        return Some((Vec::new(), false));
    };
    if !s.settled() && now < deadline {
        return None;
    }
    let shots = s.freeze();
    let failed = s.failed;
    *slot = None;
    Some((shots, failed))
}

/// Ends the dictation's Draw session once its strokes are in and returns
/// its screenshots.
pub(crate) async fn settle(app: &AppHandle, generation: u64) -> Drawn {
    // ScreenCaptureKit may wait up to 3 s for displays and 5 s for pixels.
    // Leave another 2 s for scaling, adding the mark and encoding.
    let deadline = Instant::now() + Duration::from_secs(10);
    let (shots, failed) = loop {
        let taken = take_settled(
            &mut app.state::<Draw>().session.lock().unwrap(),
            generation,
            Instant::now(),
            deadline,
        );
        if let Some(taken) = taken {
            break taken;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    };
    windows::pen(app, Pen::Cancel);
    refresh(app);
    Drawn {
        failed,
        screenshots: shots,
    }
}

#[derive(Clone, serde::Serialize)]
struct Tray {
    generation: u64,
    failed: bool,
    permission: bool,
    expanded: bool,
    shots: Vec<(u32, String)>,
}

/// The tray shows only while the dictation records, and only once there is
/// something to show. It never stays over what comes after.
fn refresh(app: &AppHandle) {
    let handle = app.clone();
    let _ = app.run_on_main_thread(move || {
        let state = handle.state::<Draw>();
        let tray = state
            .session
            .lock()
            .unwrap()
            .as_ref()
            .filter(|s| s.recording.is_some())
            .map(|s| Tray {
                generation: s.generation,
                failed: s.failed,
                permission: s.permission,
                expanded: s.expanded,
                shots: s.previews(),
            })
            .filter(|t| !t.shots.is_empty() || t.failed || t.permission);
        windows::tray(&handle, tray.as_ref());
        let _ = handle.emit_to(TRAY, "draw-tray", tray);
    });
}

/// Screen Recording, asked for the first time a stroke needs it. On macOS
/// the system asks once; later, System Settings opens once per launch.
fn screen_permission(app: &AppHandle) -> bool {
    if capture::permission() {
        return true;
    }
    #[cfg(target_os = "macos")]
    if app.state::<Draw>().refused.fetch_add(1, Ordering::AcqRel) == 1 {
        use tauri_plugin_opener::OpenerExt;
        let _ = app.opener().open_url(
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture",
            None::<String>,
        );
    }
    #[cfg(not(target_os = "macos"))]
    let _ = app;
    false
}

#[tauri::command]
pub(super) async fn draw_copy(
    app: AppHandle,
    history_manager: tauri::State<'_, Arc<crate::managers::history::HistoryManager>>,
    text: String,
    html: String,
    ids: Vec<String>,
) -> Result<(), String> {
    if ids.is_empty() || ids.len() > MAX_SHOTS {
        return Err("Invalid screenshot count".into());
    }
    let history = Arc::clone(&history_manager);
    tauri::async_runtime::spawn_blocking(move || {
        let shots = ids
            .iter()
            .map(|id| history.screenshot(id))
            .collect::<anyhow::Result<Vec<_>>>()
            .map_err(|e| e.to_string())?;
        let paths: Vec<_> = shots
            .iter()
            .map(|shot| std::path::PathBuf::from(&shot.path))
            .collect();
        let picture = compose::clipboard_picture(&paths).map_err(|e| e.to_string())?;
        crate::paste_tx::copy_dictation(text, &html, &picture, shots)?;
        if !state_listening(&app) && !crate::pause::is_paused() {
            listen(&app, true);
        }
        Ok(())
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command]
pub(super) fn draw_stroke(
    window: WebviewWindow,
    generation: u64,
    id: u32,
    ink: String,
) -> Result<(), String> {
    let index: usize = window
        .label()
        .strip_prefix("draw-screen-")
        .and_then(|s| s.parse().ok())
        .ok_or("Not a drawing layer")?;
    if id == 0 || ink.is_empty() {
        return Err("Invalid stroke".into());
    }
    let app = window.app_handle().clone();
    if !app
        .state::<Draw>()
        .session
        .lock()
        .unwrap()
        .as_ref()
        .is_some_and(|s| s.generation == generation && s.awaiting.contains(&id))
    {
        return Err("Draw ended".into());
    }
    let allowed = screen_permission(&app);
    let monitor = {
        let state = app.state::<Draw>();
        let mut guard = state.session.lock().unwrap();
        let s = guard
            .as_mut()
            .filter(|s| s.generation == generation)
            .ok_or("Draw ended")?;
        let monitor = s.monitors.get(index).ok_or("Missing display")?.clone();
        if let Err(error) = s.receive_stroke(id, allowed) {
            drop(guard);
            refresh(&app);
            return Err(error);
        }
        let sample = s
            .recording
            .as_ref()
            .map(|recording| recording.sample_count())
            .or(s.stopped_at)
            .ok_or("Draw stopped")?;
        if s.shots.len() >= MAX_SHOTS || s.pending() >= MAX_PENDING {
            s.failed = true;
            drop(guard);
            refresh(&app);
            return Err("Too many screenshots".into());
        }
        s.shots.insert(
            id,
            Shot {
                sample,
                ..Default::default()
            },
        );
        monitor
    };
    tauri::async_runtime::spawn_blocking(move || {
        let result = capture::capture(&monitor).and_then(|screen| {
            let bytes = STANDARD.decode(ink).map_err(|e| e.to_string())?;
            let pixels = compose::render(screen, &bytes)?;
            let mut preview = std::io::Cursor::new(Vec::new());
            let thumb = image::DynamicImage::ImageRgba8(pixels);
            thumb
                .thumbnail(640, 400)
                .write_to(&mut preview, image::ImageFormat::Png)
                .map_err(|e| e.to_string())?;
            let preview = STANDARD.encode(preview.into_inner());
            {
                let state = app.state::<Draw>();
                let mut slot = state.session.lock().unwrap();
                let shot = capture_slot(&mut slot, generation, id).ok_or("Draw ended")?;
                shot.preview = Some(preview);
            }
            refresh(&app);
            crate::paste_tx::encode_png(&thumb.into_rgba8(), compose::letter(id))
        });
        let state = app.state::<Draw>();
        if finish_capture(&mut state.session.lock().unwrap(), generation, id, result) {
            refresh(&app);
        }
    });
    Ok(())
}

#[tauri::command]
pub(super) fn draw_control(
    window: WebviewWindow,
    action: String,
    generation: Option<u64>,
    id: Option<u32>,
) -> Result<(), String> {
    let app = window.app_handle();
    if action == "ready" {
        if window.label() == TRAY {
            refresh(app)
        } else if window.label().starts_with("draw-screen-") {
            let active = app
                .state::<Draw>()
                .session
                .lock()
                .unwrap()
                .as_ref()
                .map(|s| s.generation);
            let _ = window.emit_to(window.label(), "draw-session", active);
        }
        return Ok(());
    }
    if window.label() != TRAY {
        return Err("Not the Draw tray".into());
    }
    let state = app.state::<Draw>();
    let mut guard = state.session.lock().unwrap();
    let s = guard
        .as_mut()
        .filter(|s| Some(s.generation) == generation && s.recording.is_some())
        .ok_or("Draw ended")?;
    match action.as_str() {
        "expand" => s.expanded = !s.expanded,
        "remove" => {
            s.remove_preview(id.ok_or("Missing screenshot")?);
        }
        _ => return Err("Unavailable Draw action".into()),
    }
    drop(guard);
    refresh(app);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn recording() -> Session {
        Session {
            generation: 1,
            shots: BTreeMap::from([(1, Shot::default()), (2, Shot::default())]),
            ..Default::default()
        }
    }

    #[test]
    fn resume_restores_draw_even_without_a_clipboard_copy() {
        for (trigger, copied) in [(true, false), (false, true), (true, true)] {
            assert!(!listener_needed(true, trigger, copied));
            assert!(listener_needed(false, trigger, copied));
        }
        assert!(!listener_needed(false, false, false));
    }

    #[test]
    fn previews_stack_in_draw_order_before_encoding_finishes() {
        let mut session = recording();
        session.shots.get_mut(&2).unwrap().preview = Some("second".into());
        assert_eq!(session.previews(), [(2, "second".into())]);
        session.shots.get_mut(&1).unwrap().preview = Some("first".into());
        assert_eq!(
            session.previews(),
            [(1, "first".into()), (2, "second".into())]
        );
        assert_eq!(session.pending(), 2);
        session.shots.get_mut(&2).unwrap().png = Some(vec![2]);
        session.shots.get_mut(&1).unwrap().png = Some(vec![1]);
        let images = session.freeze();
        assert_eq!(
            images.iter().map(|image| image.letter).collect::<Vec<_>>(),
            ['A', 'B']
        );
        assert!(!session.failed);
    }

    #[test]
    fn deleted_and_stale_previews_cannot_return_when_compression_finishes() {
        let mut slot = Some(recording());
        slot.as_mut().unwrap().shots.remove(&1);
        assert!(capture_slot(&mut slot, 1, 1).is_none());
        assert!(capture_slot(&mut slot, 2, 2).is_none());
        assert!(capture_slot(&mut slot, 1, 2).is_some());
        finish_capture(&mut slot, 1, 1, Ok(vec![1]));
        finish_capture(&mut slot, 2, 2, Ok(vec![2]));
        assert_eq!(slot.as_ref().unwrap().pending(), 1);
        assert_eq!(slot.as_ref().unwrap().shots.len(), 1);
    }

    #[test]
    fn failed_compression_removes_its_preview_and_prevents_sending() {
        let mut slot = Some(recording());
        capture_slot(&mut slot, 1, 1).unwrap().preview = Some("first".into());
        assert!(finish_capture(&mut slot, 1, 1, Err("No image".into())));
        finish_capture(&mut slot, 1, 2, Ok(vec![2]));
        let session = slot.unwrap();
        assert!(session.failed && session.previews().is_empty());
        assert_eq!(session.pending(), 0);
    }

    #[test]
    fn settle_waits_for_compression_and_omits_unfinished_previews_on_timeout() {
        let now = Instant::now();
        let later = now + Duration::from_secs(10);
        let mut session = recording();
        session.shots.get_mut(&1).unwrap().preview = Some("first".into());
        session.shots.get_mut(&2).unwrap().png = Some(vec![2]);
        let mut slot = Some(session);
        assert!(take_settled(&mut slot, 1, now, later).is_none());
        let (shots, failed) = take_settled(&mut slot, 1, later, later).unwrap();
        assert!(failed);
        assert_eq!(shots.len(), 1);
        assert_eq!(shots[0].letter, 'B');
        assert!(capture_slot(&mut slot, 1, 1).is_none());
    }

    #[test]
    fn only_real_marks_block_sending_on_timeout() {
        let now = Instant::now();
        let end = now + Duration::from_secs(10);
        for mark in [false, true] {
            for lift in [None, Some(Pen::Up), Some(Pen::Cancel)] {
                let mut session = Session {
                    pen_down: true,
                    strokes: vec![windows::Stroke::default()],
                    next: 1,
                    ..Default::default()
                };
                session.strokes[0].id = mark.then_some(1);
                if let Some(pen) = lift {
                    session.lift(pen);
                }
                let missing = mark && lift != Some(Pen::Cancel);
                let mut slot = Some(session);
                if missing || lift.is_none() {
                    assert!(take_settled(&mut slot, 0, now, end).is_none());
                }
                assert_eq!(take_settled(&mut slot, 0, end, end).unwrap().1, missing);
            }
        }
    }

    #[test]
    fn a_denied_mark_still_prevents_sending_after_another_preview_is_removed() {
        let mut session = Session::default();
        session.awaiting.extend([1, 2]);
        assert!(session.receive_stroke(1, false).is_err());
        assert!(session.permission);
        session.receive_stroke(2, true).unwrap();
        assert!(!session.permission);
        session.shots.insert(2, Shot::default());
        session.remove_preview(2);
        assert!(session.receive_stroke(2, true).is_err());
        let now = Instant::now();
        let (shots, failed) = take_settled(&mut Some(session), 0, now, now).unwrap();
        assert!(shots.is_empty() && failed);
    }

    #[test]
    fn removing_a_preview_does_not_erase_an_unrelated_capture_failure() {
        let mut slot = Some(recording());
        finish_capture(&mut slot, 1, 1, Err("No pixels".into()));
        slot.as_mut().unwrap().remove_preview(2);
        let now = Instant::now();
        assert!(take_settled(&mut slot, 1, now, now).unwrap().1);
    }
}
