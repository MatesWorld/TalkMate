//! A Draw session belongs to exactly one recording. Strokes drawn close
//! together on the same display go into one screenshot. History keeps the
//! screenshots with the dictation, and sync carries them as files. Speech
//! and cleanup requests never see their pixels.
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
use std::collections::BTreeMap;
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc, Mutex,
};
use std::time::{Duration, Instant};
use tauri::{AppHandle, Emitter, Manager, WebviewWindow};

const TRAY: &str = "draw-tray";
const MAX_SHOTS: usize = 12;
const MAX_PENDING: usize = 3;
/// Leave the marks on screen so the next press can add to the picture.
const CAPTURE_DELAY: Duration = Duration::from_millis(800);
/// Allow the drawing layer to return the completed ink after capture is requested.
const STROKE_ARRIVAL: Duration = Duration::from_millis(300);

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
    /// The shortcut that started the dictation, which may still be held.
    dictation: Option<Hotkey>,
    monitors: Vec<tauri::Monitor>,
    shots: BTreeMap<u32, Shot>,
    next: u32,
    strokes: Vec<windows::Stroke>,
    pen_down: bool,
    /// Display index to the screenshot still accepting strokes.
    marks: BTreeMap<usize, u32>,
    capture_at: Option<Instant>,
    failed: bool,
    /// Screen Recording is off: the tray says how to allow it.
    permission: bool,
    expanded: bool,
}

impl Session {
    fn begin(&mut self, displays: usize) {
        self.pen_down = true;
        self.strokes = vec![windows::Stroke::default(); displays];
    }

    fn track(&mut self, index: usize, point: (i32, i32), scale: f64) -> (Option<u32>, u32) {
        let existing = self.marks.get(&index).copied();
        let id = existing.unwrap_or(self.next + 1);
        let stroke = &mut self.strokes[index];
        if stroke.id.is_some() || !stroke.moved(point, scale) {
            return (stroke.id, id);
        }
        stroke.id = Some(id);
        if existing.is_some() {
            return (Some(id), id);
        }
        self.next = id;
        // Only the first stroke to cross the movement threshold needs a
        // background. Keep it in memory so a scroll during the pause can't
        // put the ink over different content. Cancelling drops it.
        if self.make_room(Instant::now()) {
            let frame = self.monitors.get(index).cloned().map(capture::prepare);
            self.shots.insert(
                id,
                Shot {
                    frame,
                    ..Default::default()
                },
            );
        }
        (Some(id), id)
    }

    fn lift(&mut self, pen: Pen, now: Instant, sample: usize) {
        self.pen_down = false;
        for (index, stroke) in self.strokes.drain(..).enumerate() {
            let Some(id) = stroke.id else { continue };
            // Continuing a picture never allocates another letter. Cancelling
            // that stroke leaves the earlier marks and their timing intact.
            if self.marks.contains_key(&index) {
                continue;
            }
            if pen == Pen::Cancel {
                self.shots.remove(&id);
                self.next -= 1;
                continue;
            }
            self.marks.insert(index, id);
            if let Some(shot) = self.shots.get_mut(&id) {
                shot.sample = sample;
            } else {
                self.failed = true;
            }
        }
        if pen == Pen::Cancel {
            self.finish_early(now);
        } else if !self.marks.is_empty() {
            self.capture_at = Some(now + CAPTURE_DELAY);
        }
    }

    fn finish_early(&mut self, now: Instant) {
        if !self.marks.is_empty() {
            self.capture_at = Some(now);
        }
    }

    fn stop(&mut self, now: Instant, sample: usize) {
        if self.pen_down {
            self.lift(Pen::Up, now, sample);
        }
        self.finish_early(now);
    }

    fn take_marks(&mut self, now: Instant) -> BTreeMap<usize, u32> {
        if self.pen_down || self.capture_at.is_none_or(|at| at > now) {
            return BTreeMap::new();
        }
        self.capture_at = None;
        let marks = std::mem::take(&mut self.marks);
        for (&index, &id) in &marks {
            if let Some(shot) = self.shots.get_mut(&id) {
                shot.awaiting_ink = Some((index, now));
            }
        }
        marks
    }

    fn pending(&self) -> usize {
        self.shots
            .values()
            .filter(|shot| shot.png.is_none())
            .count()
    }

    fn make_room(&mut self, now: Instant) -> bool {
        let full = |s: &Self| s.shots.len() >= MAX_SHOTS || s.pending() >= MAX_PENDING;
        if !full(self) {
            return true;
        }
        // A layer that missed the first points has no ink to return. Free
        // its frame under pressure, but keep every picture being encoded.
        let before = self.shots.len();
        self.shots.retain(|_, shot| !shot.ink_expired(now));
        self.failed |= self.shots.len() < before;
        !full(self)
    }

    fn capture_permission(&mut self, id: u32, allowed: bool) {
        self.permission = !allowed;
        if !allowed {
            self.shots.remove(&id);
            self.failed = true;
        }
    }

    fn remove_preview(&mut self, id: u32) {
        self.shots.remove(&id);
        self.expanded = false;
    }

    fn previews(&self) -> Vec<(u32, String)> {
        self.shots
            .iter()
            .filter_map(|(&id, shot)| Some((id, shot.preview.clone()?)))
            .collect()
    }

    /// Done once every stroke is in, or at `deadline`.
    fn settled(&self, now: Instant) -> bool {
        !self.pen_down
            && self.marks.is_empty()
            && self
                .shots
                .values()
                .all(|shot| shot.png.is_some() || shot.ink_expired(now))
    }

    // Once numbered for paste, a late capture must not change what an
    // image number refers to.
    fn freeze(&mut self) -> Vec<NewScreenshot> {
        self.failed |= !self.marks.is_empty() || self.pending() > 0;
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

// A preview can be viewed or deleted while the full-size image is still
// being compressed.
#[derive(Default)]
struct Shot {
    sample: usize,
    frame: Option<tokio::sync::oneshot::Receiver<image::RgbaImage>>,
    awaiting_ink: Option<(usize, Instant)>,
    preview: Option<String>,
    png: Option<Vec<u8>>,
}

impl Shot {
    fn ink_expired(&self, now: Instant) -> bool {
        self.awaiting_ink
            .is_some_and(|(_, at)| now.duration_since(at) >= STROKE_ARRIVAL)
    }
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

/// Queue capture on the same thread as the pen edges, in their original
/// order, even if recording stops immediately after a key-up.
fn capture_due(app: &AppHandle, s: &mut Session, now: Instant) {
    let marks = s.take_marks(now);
    if marks.is_empty() {
        return;
    }
    let generation = s.generation;
    let handle = app.clone();
    let _ = app.run_on_main_thread(move || {
        for (index, id) in marks {
            let _ = handle.emit_to(
                format!("draw-screen-{index}"),
                "draw-capture",
                (generation, id),
            );
        }
    });
}

fn begin_stroke(app: &AppHandle, point: Option<(i32, i32)>, now: Instant) {
    let state = app.state::<Draw>();
    let mut guard = state.session.lock().unwrap();
    let Some(s) = guard.as_mut().filter(|s| s.recording.is_some()) else {
        return;
    };
    if let Some((index, ..)) = point.and_then(|p| windows::locate(&s.monitors, p)) {
        if !s.marks.contains_key(&index) {
            s.finish_early(now);
        }
    }
    capture_due(app, s, now);
    s.begin(s.monitors.len());
    windows::pen(app, Pen::Down, s.monitors.len());
    drop(guard);
    if let Some(point) = point {
        windows::pointer(app, point);
    }
}

fn lift(app: &AppHandle, pen: Pen, now: Instant) -> Option<Instant> {
    let state = app.state::<Draw>();
    let mut guard = state.session.lock().unwrap();
    let s = guard.as_mut().filter(|s| s.pen_down)?;
    let recording = s.recording.as_ref()?;
    s.lift(pen, now, recording.sample_count());
    windows::pen(app, pen, s.monitors.len());
    capture_due(app, s, now);
    s.capture_at
}

fn commit(app: &AppHandle, deadline: Instant, now: Instant) {
    let state = app.state::<Draw>();
    let mut guard = state.session.lock().unwrap();
    if let Some(s) = guard.as_mut().filter(|s| s.capture_at == Some(deadline)) {
        s.finish_early(now);
        capture_due(app, s, now);
    }
}

/// End even a held stroke immediately. The user can no longer add to it.
pub(crate) fn stop(app: &AppHandle) -> bool {
    let mut drawn = false;
    if let Some(s) = app.state::<Draw>().session.lock().unwrap().as_mut() {
        let now = Instant::now();
        if let Some(recording) = s.recording.take() {
            if s.pen_down {
                windows::pen(app, Pen::Up, s.monitors.len());
            }
            s.stop(now, recording.sample_count());
        }
        capture_due(app, s, now);
        drawn = !s.shots.is_empty();
    }
    refresh(app);
    drawn
}

pub(crate) fn cancel(app: &AppHandle) {
    if app.state::<Draw>().session.lock().unwrap().take().is_some() {
        windows::end(app);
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
    if !s.settled(now) && now < deadline {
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
    windows::end(app);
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
    let (monitor, frame) = {
        let state = app.state::<Draw>();
        let mut guard = state.session.lock().unwrap();
        let s = guard
            .as_mut()
            .filter(|s| s.generation == generation)
            .ok_or("Draw ended")?;
        let Some(shot) = s.shots.get_mut(&id) else {
            drop(guard);
            refresh(&app);
            return Err("Unknown stroke".into());
        };
        if !shot.awaiting_ink.is_some_and(|(screen, _)| screen == index) {
            return Err("Unexpected drawing layer".into());
        }
        shot.awaiting_ink = None;
        (
            s.monitors.get(index).ok_or("Missing display")?.clone(),
            shot.frame.take(),
        )
    };
    let allowed = screen_permission(&app);
    {
        let state = app.state::<Draw>();
        let mut guard = state.session.lock().unwrap();
        let s = guard
            .as_mut()
            .filter(|s| s.generation == generation)
            .ok_or("Draw ended")?;
        s.capture_permission(id, allowed);
        if !allowed {
            drop(guard);
            refresh(&app);
            return Err("Screen Recording is off".into());
        }
    }
    tauri::async_runtime::spawn_blocking(move || {
        // A first-time permission grant or a failed early grab needs a
        // fresh frame. In the usual case the original view is ready.
        let screen = match frame.and_then(|frame| frame.blocking_recv().ok()) {
            Some(screen) => Ok(screen),
            None => {
                // The first request may have taken seconds to fail. Never
                // ask for another picture after the dictation was discarded.
                let state = app.state::<Draw>();
                if capture_slot(&mut state.session.lock().unwrap(), generation, id).is_none() {
                    return;
                }
                capture::capture(&monitor)
            }
        };
        let result = screen.and_then(|screen| {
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
    fn permission_denial_prevents_sending_even_after_a_later_grant() {
        let mut session = recording();
        session.capture_permission(1, false);
        assert!(session.permission);
        assert!(!session.shots.contains_key(&1));
        session.capture_permission(2, true);
        assert!(!session.permission);
        let mut slot = Some(session);
        finish_capture(&mut slot, 1, 2, Ok(vec![2]));
        let now = Instant::now();
        let (shots, failed) = take_settled(&mut slot, 1, now, now).unwrap();
        assert!(failed);
        assert_eq!(shots.len(), 1);
        assert_eq!(shots[0].letter, 'B');
    }

    #[test]
    fn removing_a_preview_does_not_erase_an_unrelated_capture_failure() {
        let mut slot = Some(recording());
        finish_capture(&mut slot, 1, 1, Err("No pixels".into()));
        slot.as_mut().unwrap().remove_preview(2);
        let now = Instant::now();
        assert!(take_settled(&mut slot, 1, now, now).unwrap().1);
    }

    #[test]
    fn stopping_with_a_held_mark_blocks_sending_if_ink_never_arrives_but_a_tap_does_not() {
        let now = Instant::now();
        let deadline = now + Duration::from_secs(10);
        for mark in [false, true] {
            let mut session = Session::default();
            session.begin(1);
            if mark {
                line(&mut session, 0, 1);
            } else {
                session.track(0, (0, 0), 1.);
                session.track(0, (3, 2), 1.);
            }
            session.stop(now, 100);
            session.take_marks(now);
            let mut slot = Some(session);
            if mark {
                assert!(take_settled(&mut slot, 0, now, deadline).is_none());
            }
            let (shots, failed) = take_settled(&mut slot, 0, deadline, deadline).unwrap();
            assert!(shots.is_empty());
            assert_eq!(failed, mark);
        }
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

    fn line(session: &mut Session, screen: usize, id: u32) {
        assert_eq!(session.track(screen, (0, 0), 1.), (None, id));
        assert_eq!(session.track(screen, (60, 0), 1.).0, Some(id));
    }

    #[test]
    fn each_release_restarts_the_pause_without_moving_the_reference() {
        let now = Instant::now();
        let first = now + Duration::from_millis(800);
        let tick = Duration::from_millis(1);
        let mut session = Session::default();
        session.begin(1);
        line(&mut session, 0, 1);
        session.lift(Pen::Up, now, 320);
        assert!(session.take_marks(first - tick).is_empty());
        assert!(!session.settled(first - tick));
        session.begin(1);
        assert!(session.take_marks(first).is_empty());
        line(&mut session, 0, 1);
        let release = first + Duration::from_secs(3);
        assert!(session.take_marks(release).is_empty());
        session.lift(Pen::Up, release, 640);
        let second = release + Duration::from_millis(800);
        assert!(session.take_marks(second - tick).is_empty());
        assert_eq!(session.take_marks(second)[&0], 1);
        assert!(session.take_marks(second).is_empty());
        assert_eq!(session.shots.len(), 1);
        assert_eq!(session.shots[&1].sample, 320);
        assert!(!session.settled(second));
        assert!(session.settled(second + STROKE_ARRIVAL));
        session.shots.get_mut(&1).unwrap().awaiting_ink = None;
        assert!(!session.settled(second + STROKE_ARRIVAL));
        session.begin(1);
        line(&mut session, 0, 2);
    }

    #[test]
    fn stopping_flushes_released_and_held_marks_immediately() {
        let now = Instant::now();
        for held in [false, true] {
            let mut session = Session::default();
            session.begin(1);
            line(&mut session, 0, 1);
            if !held {
                session.lift(Pen::Up, now, 320);
            }
            session.stop(now, 480);
            assert_eq!(session.take_marks(now)[&0], 1);
            assert_eq!(session.shots[&1].sample, if held { 480 } else { 320 });
            assert!(session.take_marks(now + CAPTURE_DELAY).is_empty());
        }
    }

    #[test]
    fn an_undersized_continuation_or_cancel_keeps_the_earlier_mark_and_its_letter() {
        let now = Instant::now();
        let mut session = Session::default();
        session.begin(2);
        session.lift(Pen::Up, now, 0);
        assert!(session.settled(now));
        assert!(session.capture_at.is_none());

        session.begin(2);
        line(&mut session, 1, 1);
        session.lift(Pen::Up, now, 10);
        session.begin(2);
        let short = now + Duration::from_millis(300);
        session.track(1, (0, 0), 1.);
        session.track(1, (2, 3), 1.);
        session.lift(Pen::Up, short, 15);
        assert_eq!(session.capture_at, Some(short + CAPTURE_DELAY));
        session.begin(2);
        line(&mut session, 1, 1);
        line(&mut session, 0, 2);
        let cancel = now + Duration::from_millis(400);
        session.lift(Pen::Cancel, cancel, 20);
        assert_eq!(session.next, 1);
        let marks = session.take_marks(cancel);
        assert_eq!(marks.len(), 1);
        assert_eq!(marks[&1], 1);
        assert_eq!(session.shots[&1].sample, 10);
    }

    #[test]
    fn one_frame_per_picture_and_no_frame_retained_after_cancellation() {
        let now = Instant::now();
        let mut session = Session::default();
        session.begin(1);
        line(&mut session, 0, 1);
        let (send, receive) = tokio::sync::oneshot::channel();
        session.shots.get_mut(&1).unwrap().frame = Some(receive);
        session.lift(Pen::Cancel, now, 10);
        assert!(send.is_closed());
        assert!(session.shots.is_empty());
        assert_eq!(session.next, 0);

        session.begin(1);
        line(&mut session, 0, 1);
        let (send, receive) = tokio::sync::oneshot::channel();
        session.shots.get_mut(&1).unwrap().frame = Some(receive);
        session.lift(Pen::Up, now, 10);
        for i in 1..=15 {
            session.begin(1);
            line(&mut session, 0, 1);
            session.lift(
                Pen::Up,
                now + Duration::from_millis(i * 100),
                10 + i as usize,
            );
        }
        assert!(!send.is_closed());
        assert!(!session.failed);
        assert_eq!(session.shots.len(), 1);
        assert_eq!(session.next, 1);
        assert_eq!(session.take_marks(now + Duration::from_millis(2300))[&0], 1);
    }

    #[test]
    fn missing_ink_cannot_block_later_pictures_or_evict_an_encoding_picture() {
        let now = Instant::now();
        let mut session = Session::default();
        for id in 1..=MAX_PENDING as u32 {
            session.begin(1);
            line(&mut session, 0, id);
            session.lift(Pen::Up, now, 10);
            session.take_marks(now + CAPTURE_DELAY);
        }
        // One layer replied and its picture is still encoding. The other
        // two never replied, so their reserved frames can be dropped.
        session.shots.get_mut(&1).unwrap().awaiting_ink = None;
        let requested = now + CAPTURE_DELAY;
        assert!(!session.make_room(requested));
        assert!(session.make_room(requested + STROKE_ARRIVAL));
        assert!(session.failed);
        assert_eq!(session.shots.keys().copied().collect::<Vec<_>>(), [1]);
        session.begin(1);
        line(&mut session, 0, MAX_PENDING as u32 + 1);
        assert_eq!(session.pending(), 2);
    }

    #[test]
    fn a_cross_display_stroke_reserves_one_picture_per_marked_display() {
        let now = Instant::now();
        let mut session = Session::default();
        session.begin(2);
        line(&mut session, 1, 1);
        line(&mut session, 0, 2);
        session.lift(Pen::Up, now, 30);
        let marks = session.take_marks(now + CAPTURE_DELAY);
        assert_eq!(marks[&1], 1);
        assert_eq!(marks[&0], 2);
        assert_eq!(session.shots[&1].sample, 30);
        assert_eq!(session.shots[&2].sample, 30);
    }
}
