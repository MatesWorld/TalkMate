use crate::asr::{SegmentCache, SpeechModel, TalkMateAsr};
use crate::audio_feedback::{play_feedback_sound, play_feedback_sound_blocking, SoundType};
use crate::audio_toolkit::{
    constants::ASR_SAMPLE_RATE, is_microphone_access_denied, is_no_input_device_error, VadPolicy,
};
use crate::cleanup::{CleanupDecision, NoCleanup, TextMode};
use crate::dictation_pipeline::{cleanup_prompt_start, process_dictation, ProcessedDictation};
use crate::dictation_session::{
    DictationSession, DictationSessionStore, RecoverableDictation, RecoverableDictationStore,
};
use crate::insertion::{FocusedInsertionService, FocusedInsertionSnapshot, TextInsertionFormatter};
use crate::live_transcription::{
    settled_in_background, LiveTranscript, LiveTranscription, TranscriptSink, TranscriptWatch,
};
use crate::managers::audio::AudioRecordingManager;
use crate::managers::history::{HistoryManager, Screenshot};
use crate::model_readiness::{DictationReadiness, ModelReadiness};
use crate::settings::{
    get_settings, CloudSpeech, OverlayStyle, PASTE_CLIPBOARD_ID, PASTE_DICTATION_ID,
};
use crate::shortcut;
use crate::stores::TalkMateStores;
use crate::talkmate_server::{ServerCleanupTarget, ServerError, ServerLink, ServerProblem};
use crate::tray::{set_tray_state, TrayIconState};
use crate::utils::{
    self, show_processing_overlay, show_recording_overlay, show_transcribing_overlay,
};
use crate::TranscriptionCoordinator;
use log::{debug, error, info, warn};
use once_cell::sync::Lazy;
use std::collections::HashMap;
use std::future::Future;
use std::sync::Arc;
use std::time::{Duration, Instant};
use talkmate_core::cleanup::practice::{self, PracticeRound};
use tauri::Manager;
use tauri::{AppHandle, Emitter};

/// Practice uses its own microphone meter and receives the cleaned text directly.
#[derive(Clone, serde::Serialize)]
#[serde(tag = "state", rename_all = "snake_case")]
pub(crate) enum Practice<'a> {
    FirstTap,
    Listening { binding_id: &'a str },
    Latched,
    Interrupted,
    Processing,
    Result { said: &'a str, text: &'a str },
    Empty,
    Cancelled,
}

impl Practice<'_> {
    pub(crate) fn emit(self, app: &AppHandle) {
        let _ = app.emit_to("setup", "practice-dictation", self);
    }
}

#[derive(Clone)]
pub(crate) struct PracticeLesson {
    pub round: PracticeRound,
    pub double_tap_binding: Option<String>,
}

pub(crate) static ONBOARDING_PRACTICE: std::sync::Mutex<Option<PracticeLesson>> =
    std::sync::Mutex::new(None);

/// Only the focused email lesson can require a double-tap to start.
pub(crate) fn practice_double_tap(app: &AppHandle) -> Option<String> {
    let lesson = ONBOARDING_PRACTICE.lock().unwrap().clone()?;
    lesson.double_tap_binding.filter(|_| {
        lesson.round == PracticeRound::Email && crate::window_presentation::setup_has_focus(app)
    })
}

/// Only a recording started with setup focused receives a practice round.
fn focused_practice(app: &AppHandle) -> Option<PracticeRound> {
    let round = ONBOARDING_PRACTICE
        .lock()
        .unwrap()
        .as_ref()
        .map(|lesson| lesson.round);
    round.filter(|_| crate::window_presentation::setup_has_focus(app))
}

const CANCELLATION_POLL_INTERVAL: Duration = Duration::from_millis(25);
const CLEANUP_TIMEOUT_FLOOR: Duration = Duration::from_secs(4);
const CLEANUP_TIMEOUT_SPOKEN_RATIO: f64 = 0.08;

fn cleanup_timeout(spoken_duration: Duration) -> Duration {
    Duration::from_secs_f64(
        (spoken_duration.as_secs_f64() * CLEANUP_TIMEOUT_SPOKEN_RATIO)
            .max(CLEANUP_TIMEOUT_FLOOR.as_secs_f64()),
    )
}

#[derive(Clone, serde::Serialize)]
struct RecordingErrorEvent {
    error_type: String,
    detail: Option<String>,
}

/// Only the modal's explicit Copy action writes to the clipboard. `reason`
/// goes to the log: the modal shows only the dictation.
fn show_copy_fallback(app: &AppHandle, text: String, reason: &str) {
    show_copy_fallback_with(app, text, reason, Vec::new());
}

fn show_copy_fallback_with(
    app: &AppHandle,
    text: String,
    reason: &str,
    screenshots: Vec<Screenshot>,
) {
    if !reason.is_empty() {
        info!("Offering the Copy Fallback Modal: {reason}");
    }
    crate::overlay::FALLBACK_SCREENSHOTS
        .store(!screenshots.is_empty(), std::sync::atomic::Ordering::SeqCst);
    crate::overlay::FALLBACK_LINES.store(
        crate::write::lines_of(&text),
        std::sync::atomic::Ordering::SeqCst,
    );
    crate::overlay::show_recovery(
        app,
        crate::overlay::RecoveryCard::CopyFallback { text, screenshots },
    );
}

/// Ignore a superseded paste and check dictation ownership again when
/// the UI handles the result, which may be seconds after the shortcut.
fn on_paste_result(
    app: &AppHandle,
    generation: u64,
    receipt: crate::paste_tx::ReadReceipt,
    present: impl FnOnce(&AppHandle, bool) + Send + 'static,
) {
    let app = app.clone();
    tauri::async_runtime::spawn(async move {
        if let Ok(read) = receipt.await {
            present_current_dictation(&app, generation, move |app| present(app, read));
        }
    });
}

/// Pastes `text` into the focused text field, or shows the Copy Fallback
/// Modal when none is focused or the paste fails. Shared by the bar and shortcuts.
/// `verbatim` pastes the text exactly (a Clipboard entry); otherwise it gets
/// a dictation's spacing (recent dictations, Voice Shortcuts).
pub(crate) fn insert_text_at_focus(app: &AppHandle, text: String, verbatim: bool) {
    let handle = app.clone();
    let service = Arc::clone(&app.state::<Arc<FocusedInsertionService>>());
    let capture = move || {
        service
            .capture(false)
            .unwrap_or_else(|error| {
                debug!("Focused paste target unavailable: {error:#}");
                None
            })
            .filter(|value| !value.secure)
    };
    #[cfg(any(windows, target_os = "linux"))]
    let capture = queued_history_target(capture);
    let _ = crate::clipboard::dispatch_insertion(app, move || {
        let Some(snapshot) = capture() else {
            show_copy_fallback(&handle, text, "No text field is focused");
            return;
        };
        let insertion = if verbatim {
            text.clone()
        } else {
            TextInsertionFormatter::prepare(&text, snapshot.context.as_ref())
        };
        let generation = handle
            .state::<Arc<AudioRecordingManager>>()
            .cancel_generation();
        match utils::paste(insertion, handle.clone(), false, &snapshot) {
            Ok(Some(receipt)) => on_paste_result(&handle, generation, receipt, move |app, read| {
                if !read {
                    show_copy_fallback(app, text, "");
                }
            }),
            Ok(None) => {}
            Err(error) => {
                error!("Failed to paste text: {error}");
                show_copy_fallback(&handle, text, "");
            }
        }
    });
}

/// The insertion queue can be busy with another paste. Bind the request now
/// and check its destination again when the worker reaches it.
#[cfg(any(windows, target_os = "linux", test))]
fn queued_history_target(
    capture: impl Fn() -> Option<crate::insertion::FocusedInsertionSnapshot>,
) -> impl FnOnce() -> Option<crate::insertion::FocusedInsertionSnapshot> {
    let intended = capture();
    move || capture().filter(|now| unchanged_target(intended.as_ref(), now))
}

fn show_transcription_failure(app: &AppHandle, samples: Arc<Vec<f32>>, session: DictationSession) {
    if session.practice.is_some() {
        Practice::Cancelled.emit(app);
    }
    show_failure_toast(app, samples, session);
}

fn show_failure_toast(app: &AppHandle, samples: Arc<Vec<f32>>, session: DictationSession) {
    let card = crate::overlay::RecoveryCard::TranscriptionFailure {
        recording_saved: session.history_entry_id.is_some(),
    };
    app.state::<Arc<RecoverableDictationStore>>()
        .replace(samples, session);
    crate::overlay::show_recovery(app, card);
    set_tray_state(app, TrayIconState::Idle);
}

/// A queued paste or Retry must stay at the original insertion point.
/// Retry retains the target and selection but discards the surrounding text.
fn unchanged_target(
    original: Option<&FocusedInsertionSnapshot>,
    now: &FocusedInsertionSnapshot,
) -> bool {
    original.is_some_and(|start| {
        !start.secure
            && !now.secure
            && start.numeric == now.numeric
            && start.target_identifier == now.target_identifier
            && start
                .selection
                .is_none_or(|selection| now.selection == Some(selection))
            && start
                .context
                .as_ref()
                .is_none_or(|context| now.context.as_ref() == Some(context))
    })
}

/// A queued accessibility lookup can start late or retry. Verify the
/// shortcut's destination on both sides of that lookup.
#[cfg(any(windows, target_os = "macos", test))]
fn field_at_stop<T>(
    expected: Option<crate::insertion::ForegroundWindow>,
    foreground: impl Fn() -> Option<crate::insertion::ForegroundWindow>,
    read: impl FnOnce() -> Option<T>,
) -> Option<T> {
    if expected.is_none() || foreground() != expected {
        return None;
    }
    read().filter(|_| foreground() == expected)
}

#[cfg(any(windows, target_os = "macos", test))]
fn validate_stop_field(
    pinned: Option<&crate::insertion::FocusedTextTargetIdentifier>,
    read: impl FnOnce() -> Option<FocusedInsertionSnapshot>,
) -> Option<FocusedInsertionSnapshot> {
    let pinned = pinned?;
    read().filter(|field| !field.secure && &field.target_identifier == pinned)
}

/// The user can place the caret while speaking. For a fresh dictation the
/// field at Stop is authoritative. Retry and Linux use the original target.
fn can_finish_in(
    start: Option<&FocusedInsertionSnapshot>,
    stop: Option<&FocusedInsertionSnapshot>,
    now: &FocusedInsertionSnapshot,
) -> bool {
    match stop {
        Some(field) => {
            !start.is_some_and(|s| s.secure) && crate::clipboard::same_paste_target(now, field)
        }
        None => unchanged_target(start, now),
    }
}

/// Draw borrows the verified identity. Keep the whole Stop snapshot for
/// text even if saving the screenshots fails or produces no images.
fn draw_field(
    target: Option<&FocusedInsertionSnapshot>,
) -> Option<crate::insertion::FocusedTextTargetIdentifier> {
    target
        .filter(|s| !s.secure && !s.unverified)
        .map(|s| s.target_identifier.clone())
}

/// Drop guard that notifies the [`TranscriptionCoordinator`] when the
/// transcription pipeline finishes — whether it completes normally or panics.
struct FinishGuard(AppHandle, u64);
impl Drop for FinishGuard {
    fn drop(&mut self) {
        let app = self.0.clone();
        let generation = self.1;
        tauri::async_runtime::spawn_blocking(move || {
            app.state::<Arc<FocusedInsertionService>>()
                .drafts
                .cancel(generation);
            if let Some(c) = app.try_state::<TranscriptionCoordinator>() {
                c.notify_processing_finished(generation);
            }
        });
        // Trim after dropping the audio buffers so glibc can return their
        // pages to the OS before they end up in swap.
        crate::memory::trim_freed_memory();
    }
}

/// Check ownership when queued UI work actually runs, not just when it is sent.
fn present_current_dictation(
    app: &AppHandle,
    generation: u64,
    present: impl FnOnce(&AppHandle) + Send + 'static,
) {
    let handle = app.clone();
    if let Err(error) = app.run_on_main_thread(move || {
        if !handle
            .state::<Arc<AudioRecordingManager>>()
            .was_cancelled_since(generation)
        {
            present(&handle);
        }
    }) {
        error!("Could not update dictation presentation: {error}");
    }
}

/// Pastes a dictation with screenshots into the field it ended in, and
/// offers the Copy Fallback Modal with whatever did not paste.
#[cfg(any(target_os = "macos", windows))]
async fn deliver_screenshots(
    app: &AppHandle,
    generation: u64,
    text: String,
    screenshots: Vec<Screenshot>,
    target: Option<crate::insertion::FocusedTextTargetIdentifier>,
    send: bool,
    mut timing: Option<FieldTiming>,
) {
    let Ok(first) = app
        .state::<Arc<FocusedInsertionService>>()
        .drafts
        .restore(generation)
    else {
        present_current_dictation(app, generation, move |app| {
            show_copy_fallback_with(app, text, "Draft changed", screenshots);
            set_tray_state(app, TrayIconState::Idle);
        });
        return;
    };
    if let (Some(field), Some(first)) = (&mut timing, first) {
        field.field_visible(Display::Draft, first);
    }
    let current = crate::clipboard::Current::new(generation);
    use crate::clipboard::DrawTarget;
    let target = target.map_or(DrawTarget::NoField, DrawTarget::Field);
    let result = paste_screenshots(app, text.clone(), &screenshots, target, send, current).await;
    let delivered_at = Instant::now();
    present_current_dictation(app, generation, move |app| {
        if let Some(mut timing) = timing.filter(|_| result.is_ok() && !text.trim().is_empty()) {
            timing.field_visible(Display::Final, delivered_at);
        }
        finish_screenshot_paste(app, text, screenshots, result);
        set_tray_state(app, TrayIconState::Idle);
    });
}

#[cfg(any(target_os = "macos", windows))]
async fn paste_screenshots(
    app: &AppHandle,
    text: String,
    screenshots: &[Screenshot],
    target: crate::clipboard::DrawTarget,
    send: bool,
    current: crate::clipboard::Current,
) -> Result<(), crate::clipboard::PartialPaste> {
    let paths: Vec<_> = screenshots
        .iter()
        .map(|shot| std::path::PathBuf::from(&shot.path))
        .collect();
    let handle = app.clone();
    tauri::async_runtime::spawn_blocking(move || {
        crate::clipboard::paste_with_screenshots(&handle, text, &paths, target, send, current)
    })
    .await
    .unwrap_or_else(|error| {
        Err(crate::clipboard::PartialPaste {
            pasted: 0,
            reason: format!("The paste worker failed: {error}"),
        })
    })
}

#[cfg(any(target_os = "macos", windows))]
fn finish_screenshot_paste(
    app: &AppHandle,
    text: String,
    screenshots: Vec<Screenshot>,
    result: Result<(), crate::clipboard::PartialPaste>,
) {
    match result {
        Ok(()) => {
            play_feedback_sound(app, SoundType::Inserted);
            utils::hide_recording_overlay(app);
        }
        Err(partial) => {
            log::info!(
                "Screenshot paste stopped after {}: {}",
                partial.pasted,
                partial.reason
            );
            // Copy takes the whole dictation again: a partial paste never sends.
            show_copy_fallback_with(app, text, "partial paste", screenshots);
            play_feedback_sound(app, SoundType::Failed);
        }
    }
}

/// Pastes a past dictation, screenshots first, at the focused field. Never
/// sends. Shared by the TalkMate Bar and Paste last dictation.
#[cfg(any(target_os = "macos", windows))]
pub(crate) fn insert_dictation_at_focus(
    app: &AppHandle,
    text: String,
    screenshots: Vec<Screenshot>,
) {
    if screenshots.is_empty() {
        insert_text_at_focus(app, text, false);
        return;
    }
    insert_screenshots_at_focus(app, text, screenshots, None);
}

#[cfg(any(target_os = "macos", windows))]
pub(crate) fn insert_screenshots_at_focus(
    app: &AppHandle,
    text: String,
    screenshots: Vec<Screenshot>,
    copy: Option<crate::draw::copied::Paste>,
) {
    let current = crate::clipboard::Current {
        generation: app
            .state::<Arc<AudioRecordingManager>>()
            .cancel_generation(),
        copy: copy.map(Arc::new),
    };
    let handle = app.clone();
    tauri::async_runtime::spawn(async move {
        let app = handle.clone();
        let target = tauri::async_runtime::spawn_blocking(move || {
            crate::clipboard::DrawTarget::capture(&app)
        })
        .await
        .unwrap_or(crate::clipboard::DrawTarget::Unavailable);
        let result = paste_screenshots(
            &handle,
            text.clone(),
            &screenshots,
            target,
            false,
            current.clone(),
        )
        .await;
        present_current_dictation(&handle, current.generation, move |app| {
            if current.valid(app) {
                finish_screenshot_paste(app, text, screenshots, result);
            }
        });
    });
}

/// Files the screenshots drawn during this recording with its History
/// entry, so they outlast a failure, a retry and a restart. Returns all of
/// the entry's screenshots, with where each was marked in the recording.
/// `retried` reads those an earlier attempt kept; a new recording without
/// drawings touches no database.
///
/// A stroke that did not become a screenshot turns off sending, so a
/// message never goes out naming a screenshot it lacks.
async fn keep_screenshots(
    app: &AppHandle,
    hm: &Arc<HistoryManager>,
    generation: u64,
    session: &mut DictationSession,
    history_id: Option<i64>,
    retried: bool,
) -> (Vec<Screenshot>, Vec<(usize, Option<char>)>) {
    #[cfg(any(target_os = "macos", windows))]
    let drawn = if session.draw {
        let drawn = crate::draw::settle(app, generation).await;
        if drawn.failed {
            session.send_after_paste = false;
        }
        drawn.screenshots
    } else {
        Vec::new()
    };
    #[cfg(not(any(target_os = "macos", windows)))]
    let drawn: Vec<crate::managers::history::NewScreenshot> = {
        let _ = (app, generation, &session);
        Vec::new()
    };
    if drawn.is_empty() && (history_id.is_none() || !retried) {
        return Default::default();
    }
    let marks: Vec<(usize, Option<char>)> = drawn
        .iter()
        .map(|shot| (shot.sample.unwrap_or(0) as usize, Some(shot.letter)))
        .collect();
    let history = Arc::clone(hm);
    let pending = hm.begin_save();
    let kept = tauri::async_runtime::spawn_blocking(move || {
        let _pending = pending;
        let saved = if drawn.is_empty() {
            Vec::new()
        } else {
            history.save_screenshots(history_id, drawn)?
        };
        match history_id {
            Some(id) => anyhow::Ok((
                history.entry_screenshots(id)?,
                history.screenshot_marks(id)?,
            )),
            None => Ok((saved, marks)),
        }
    })
    .await;
    match kept {
        Ok(Ok(kept)) => kept,
        Ok(Err(error)) => {
            error!("Could not keep the dictation's screenshots: {error:#}");
            session.send_after_paste = false;
            Default::default()
        }
        Err(error) => {
            error!("Screenshot worker failed: {error}");
            session.send_after_paste = false;
            Default::default()
        }
    }
}

fn finish_empty_dictation(app: &AppHandle, generation: u64, practice: bool) {
    present_current_dictation(app, generation, move |app| {
        if practice {
            Practice::Empty.emit(app);
        }
        play_feedback_sound(app, SoundType::Failed);
        utils::hide_recording_overlay(app);
        set_tray_state(app, TrayIconState::Idle);
    });
}

// Shortcut Action Trait
pub trait ShortcutAction: Send + Sync {
    fn start(&self, app: &AppHandle, binding_id: &str, shortcut_str: &str);
    fn stop(&self, _app: &AppHandle, _binding_id: &str, _shortcut_str: &str) {}
}

// Transcribe Action
// AI Text Cleanup is always on, so every dictation starts in clean mode.
struct TranscribeAction;

async fn complete_unless_cancelled<F, C>(operation: F, is_cancelled: C) -> Option<F::Output>
where
    F: Future,
    C: Fn() -> bool,
{
    tokio::pin!(operation);

    loop {
        if is_cancelled() {
            return None;
        }

        if let Ok(result) =
            tokio::time::timeout(CANCELLATION_POLL_INTERVAL, operation.as_mut()).await
        {
            return (!is_cancelled()).then_some(result);
        }
    }
}

/// Start resolving the field at Stop while the audio is transcribed.
struct DictationFinish {
    released_at: Instant,
    capture_stop: Duration,
    field: Option<tauri::async_runtime::JoinHandle<Option<FocusedInsertionSnapshot>>>,
}

/// One clock per Stop. The field owner reports a draft only after inserting
/// it. Without a draft, the final insertion is also the first visible text.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Display {
    Draft,
    Final,
}

struct FieldTiming {
    stop: Instant,
    speech: &'static str,
    seconds: u64,
    transcript: Duration,
    cleanup: &'static str,
    turn: Option<(Instant, Instant)>,
    draft: Option<Instant>,
    finalized: bool,
}

impl FieldTiming {
    fn speech_route(session: &DictationSession) -> &'static str {
        match session.cloud_speech {
            Some(CloudSpeech::OpenaiApi | CloudSpeech::GeminiApi) if session.cloud.paired => {
                "computer"
            }
            Some(_) if session.api_stream.is_some() => "live",
            Some(_) => "upload",
            None if session.cloud.paired => "local_fallback",
            None => "local",
        }
    }

    fn field_visible(&mut self, display: Display, at: Instant) {
        if let Some(summary) = self.record(display, at) {
            info!("{summary}");
        }
    }

    fn record(&mut self, display: Display, at: Instant) -> Option<String> {
        if self.finalized {
            return None;
        }
        let elapsed = at.duration_since(self.stop);
        if display == Display::Draft {
            self.draft.get_or_insert(at);
            return None;
        }
        self.finalized = true;
        // A live preview may be confirmed before Stop. Use signed offsets
        // for that event and the same Stop for every stage.
        let first = self.draft.unwrap_or(at);
        let first_ms = if first < self.stop {
            -(self.stop.duration_since(first).as_millis() as i128)
        } else {
            first.duration_since(self.stop).as_millis() as i128
        };
        let (start, end) = self.turn.map_or(("-".into(), "-".into()), |(start, end)| {
            let ms = |time: Instant| time.duration_since(self.stop).as_millis().to_string();
            (ms(start), ms(end))
        });
        Some(format!(
            "dictation field timing speech={} seconds={} cleanup={} transcript_ms={} \
             cleanup_start_ms={start} cleanup_end_ms={end} first={} first_ms={} final_ms={}",
            self.speech,
            self.seconds,
            self.cleanup,
            self.transcript.as_millis(),
            if self.draft.is_some() {
                "draft"
            } else {
                "final"
            },
            first_ms,
            elapsed.as_millis()
        ))
    }
}

pub(crate) struct ProcessedTranscription {
    pub final_text: String,
    pub post_processed_text: Option<String>,
    pub cleanup_report: String,
    cleanup_route: &'static str,
    cleanup_turn: Option<(Instant, Instant)>,
}

/// Local diagnostics only. Never persist a provider's error message, prompt,
/// transcript, vocabulary, or the text around the cursor in this report.
#[derive(Debug, serde::Serialize)]
struct CleanupAttempt {
    provider: String,
    model: Option<String>,
    decision: CleanupDecision,
    problem: Option<ServerProblem>,
}

#[derive(Debug, serde::Serialize)]
struct CleanupReport {
    primary: CleanupAttempt,
    local_retry: Option<CleanupAttempt>,
}

fn screen_context_permitted(
    session: &DictationSession,
    settings: &crate::settings::AppSettings,
) -> bool {
    settings.screen_vocabulary && (!session.write || settings.write_screen_text == Some(true))
}

fn screen_image_permitted(
    session: &DictationSession,
    settings: &crate::settings::AppSettings,
) -> bool {
    !session.cloud.paired
        && session.conversation.is_some()
        && screen_context_permitted(session, settings)
        && settings.realtime_screen_image
}

/// Applies current Context awareness, Write screen text, and picture-sharing
/// settings right before sending context to a model so toggling any of them
/// off during recording never leaks previously captured screen or cursor text.
fn apply_current_context_consent<'a>(
    session: &'a DictationSession,
    settings: &crate::settings::AppSettings,
) -> std::borrow::Cow<'a, DictationSession> {
    if !screen_context_permitted(session, settings) {
        let mut sanitized = session.clone();
        sanitized.omit_window_text();
        return std::borrow::Cow::Owned(sanitized);
    }
    if !screen_image_permitted(session, settings) && session.screen_image.is_some() {
        let mut sanitized = session.clone();
        sanitized.screen_image = None;
        return std::borrow::Cow::Owned(sanitized);
    }
    std::borrow::Cow::Borrowed(session)
}

fn live_consent_check(
    app: &AppHandle,
    session: &DictationSession,
) -> crate::live_api::ConsentCheck {
    let app = app.clone();
    let paired = session.cloud.paired;
    let promoted_to_write = Arc::clone(&session.promoted_to_write);
    let screen_revoked = Arc::clone(&session.screen_revoked);
    crate::live_api::ConsentCheck::new(move || {
        if screen_revoked.load(std::sync::atomic::Ordering::Acquire) {
            return crate::live_api::LiveConsent::None;
        }
        let current = get_settings(&app);
        let is_write = promoted_to_write.load(std::sync::atomic::Ordering::Acquire);
        let allow_text =
            current.screen_vocabulary && (!is_write || current.write_screen_text == Some(true));
        if !allow_text {
            crate::live_api::LiveConsent::None
        } else if !paired && current.realtime_screen_image {
            crate::live_api::LiveConsent::TextAndImage
        } else {
            crate::live_api::LiveConsent::TextOnly
        }
    })
}

fn audio_speech_instructions_without_screen(session: &DictationSession) -> String {
    let saved = session.protected_terms();
    if session.write {
        talkmate_core::cleanup::chat::audio_request_instructions_with_options(
            &saved,
            None,
            "",
            false,
            &session.cloud_languages,
        )
    } else {
        let styling = session.cleanup_styling();
        let instructions = talkmate_core::cleanup::chat::audio_instructions_with_options(
            styling.style,
            styling.format,
            &saved,
            None,
            "",
            false,
            &session.cloud_languages,
        );
        practice::instructions(instructions, session.practice).into_owned()
    }
}

fn audio_speech_instructions(session: &DictationSession, has_image: bool) -> String {
    let context = session.model_cursor();
    let spellings = session.spellings();
    let conversation = session.conversation.as_deref().unwrap_or_default();
    if session.write {
        talkmate_core::cleanup::chat::audio_request_instructions_with_options(
            &spellings,
            context.as_ref(),
            conversation,
            has_image,
            &session.cloud_languages,
        )
    } else {
        let styling = session.cleanup_styling();
        let instructions = talkmate_core::cleanup::chat::audio_instructions_with_options(
            styling.style,
            styling.format,
            &spellings,
            context.as_ref(),
            conversation,
            has_image,
            &session.cloud_languages,
        );
        practice::instructions(instructions, session.practice).into_owned()
    }
}

pub(crate) async fn cloud_transcript(
    provider: CloudSpeech,
    app: &AppHandle,
    samples: &Arc<Vec<f32>>,
    session: &DictationSession,
    cancelled: impl Fn() -> bool + Send + Sync + Clone + 'static,
) -> anyhow::Result<String> {
    let current_settings = get_settings(app);
    let session = apply_current_context_consent(session, &current_settings);
    let session = session.as_ref();
    let realtime = provider == CloudSpeech::OpenaiApi && session.cloud.openai_realtime;
    let context = session.model_cursor();
    let allow_image = realtime && screen_image_permitted(session, &current_settings);
    if session.cloud.live(provider) {
        let consent = live_consent_check(app, session);
        let end = if realtime {
            let image = allow_image.then(|| session.screen_image.clone()).flatten();
            let instructions_without_screen = audio_speech_instructions_without_screen(session);
            let instructions_without_image = audio_speech_instructions(session, false);
            let instructions = if image.is_some() {
                audio_speech_instructions(session, true)
            } else {
                instructions_without_image.clone()
            };
            crate::live_api::LiveFinish {
                instructions: Some(instructions),
                instructions_without_image: Some(instructions_without_image),
                instructions_without_screen: Some(instructions_without_screen),
                image,
                consent: Some(consent.clone()),
            }
        } else {
            crate::live_api::LiveFinish {
                consent: Some(consent.clone()),
                ..Default::default()
            }
        };
        let heard = if let Some(stream) = &session.api_stream {
            match stream.finish(samples, end.clone()).await {
                Some(result) => result?,
                None => {
                    crate::live_api::check_length(provider, samples.len())?;
                    let stream = crate::live_api::LiveApi::start(
                        Arc::clone(&app.state::<Arc<ServerLink>>()),
                        provider,
                        session.cloud.clone(),
                        crate::live_api::LiveConfig {
                            keywords: session.protected_terms(),
                            screen_keywords: session.screen_hints().cloned().collect(),
                            consent: Some(consent.clone()),
                            languages: session.cloud_languages.clone(),
                            instructions: end.instructions_without_image.clone(),
                            instructions_without_screen: end.instructions_without_screen.clone(),
                            ..Default::default()
                        },
                        Arc::default(),
                        Default::default(),
                        cancelled.clone(),
                    );
                    stream
                        .finish(samples, end)
                        .await
                        .unwrap_or_else(|| Err(anyhow::anyhow!("Live transcription failed")))?
                }
            }
        } else {
            // Reject oversized history and retries before opening a paid connection.
            crate::live_api::check_length(provider, samples.len())?;
            let stream = crate::live_api::LiveApi::start(
                Arc::clone(&app.state::<Arc<ServerLink>>()),
                provider,
                session.cloud.clone(),
                crate::live_api::LiveConfig {
                    keywords: session.protected_terms(),
                    screen_keywords: session.screen_hints().cloned().collect(),
                    consent: Some(consent),
                    languages: session.cloud_languages.clone(),
                    instructions: end.instructions_without_image.clone(),
                    instructions_without_screen: end.instructions_without_screen.clone(),
                    ..Default::default()
                },
                Arc::default(),
                Default::default(),
                cancelled,
            );
            stream
                .finish(samples, end)
                .await
                .unwrap_or_else(|| Err(anyhow::anyhow!("Live transcription failed")))?
        };
        return Ok(if realtime {
            talkmate_core::cleanup::chat::audio_text(&heard, context.as_ref())
        } else {
            heard
        });
    }
    if matches!(provider, CloudSpeech::OpenaiApi | CloudSpeech::GeminiApi) {
        let image = allow_image.then(|| session.screen_image.clone()).flatten();
        let options = crate::talkmate_server::ApiSpeechOptions {
            keywords: session.spellings(),
            languages: session.cloud_languages.clone(),
            instructions: realtime.then(|| audio_speech_instructions(session, image.is_some())),
            image,
        };
        let heard = app
            .state::<Arc<ServerLink>>()
            .api_speech(provider, samples, &session.cloud, &options)
            .await?;
        return Ok(if realtime {
            talkmate_core::cleanup::chat::audio_text(&heard, context.as_ref())
        } else {
            heard
        });
    }
    let instructions = audio_speech_instructions(session, false);
    let heard = app
        .state::<Arc<ServerLink>>()
        .dictate_with_plan(provider, samples, instructions)
        .await?;
    Ok(talkmate_core::cleanup::chat::audio_text(
        &heard,
        context.as_ref(),
    ))
}

/// `text` as a dictation that is not cleaned: every step of the pipeline
/// but AI Text Cleanup. `decision` says why it was not cleaned.
fn raw_pipeline_fallback(
    text: &str,
    mut session: DictationSession,
    decision: CleanupDecision,
) -> ProcessedDictation {
    session.mode = TextMode::Raw;
    process_dictation(text, &session, NoCleanup)
        .map(|mut processed| {
            processed.cleanup_decision = decision;
            processed
        })
        .unwrap_or_else(|_| ProcessedDictation {
            text: text.trim().to_string(),
            cleanup_decision: decision,
        })
}

/// A spoken Write for me request, cleaned as a dictation is with the user's
/// own settings: speech formatting, vocabulary, Voice Shortcuts and AI
/// cleanup. A cleanup that fails keeps the formatted words. Nothing is
/// pasted, sent or kept in History. `None` when nothing is left to ask.
async fn clean_request(
    server: &Arc<ServerLink>,
    transcription: &str,
    session: &DictationSession,
    spoken_duration: Duration,
) -> Option<String> {
    if transcription.trim().is_empty() {
        return None;
    }
    let (processed, report) =
        cleanup_with_fallback(server, transcription, session, spoken_duration).await;
    debug!("Write for me request cleaned with {report:?}");
    let request = processed.text.trim();
    (!request.is_empty()).then(|| request.to_string())
}

pub(crate) async fn process_transcription_output(
    app: &AppHandle,
    transcription: &str,
    session: DictationSession,
    spoken_duration: Duration,
) -> ProcessedTranscription {
    let session = apply_current_context_consent(&session, &get_settings(app)).into_owned();
    let server = Arc::clone(&app.state::<Arc<ServerLink>>());
    let start = Instant::now();
    let (processed, report) =
        cleanup_with_fallback(&server, transcription, &session, spoken_duration).await;
    let end = Instant::now();
    let cleanup_route = match report.primary.provider.as_str() {
        _ if report.local_retry.is_some() => "local_fallback",
        "combined" => "combined",
        "off" | "unavailable" => "off",
        _ if matches!(
            report.primary.decision,
            CleanupDecision::NotEnglish
                | CleanupDecision::EmptyTranscript
                | CleanupDecision::RawMode
        ) =>
        {
            "skipped"
        }
        "local" => "local",
        _ => "cloud",
    };
    let text = processed.text;
    debug!("Text pipeline completed with {report:?}");
    ProcessedTranscription {
        cleanup_route,
        cleanup_turn: matches!(cleanup_route, "cloud" | "local" | "local_fallback")
            .then_some((start, end)),
        post_processed_text: (text != transcription).then(|| text.clone()),
        final_text: text,
        cleanup_report: serde_json::to_string(&report)
            .expect("cleanup report has only scalar fields"),
    }
}

async fn cleanup_with_fallback(
    server: &Arc<ServerLink>,
    text: &str,
    session: &DictationSession,
    duration: Duration,
) -> (ProcessedDictation, CleanupReport) {
    let combined = session.cloud.combined(session.cloud_speech);
    let target = (session.mode == TextMode::Clean && !combined)
        .then(|| server.configured_cleanup())
        .flatten();
    let Some(target) = target else {
        let (provider, decision, problem) = if combined {
            ("combined", CleanupDecision::Cleaned, None)
        } else if session.mode == TextMode::Clean
            && server.status().is_none_or(|s| s.cleanup.is_some())
        {
            (
                "unavailable",
                CleanupDecision::FallbackModelError,
                Some(ServerProblem::NotReady),
            )
        } else {
            ("off", CleanupDecision::RawMode, None)
        };
        let primary = CleanupAttempt {
            provider: provider.into(),
            model: None,
            decision,
            problem,
        };
        return (
            raw_pipeline_fallback(text, session.clone(), decision),
            CleanupReport {
                primary,
                local_retry: None,
            },
        );
    };

    let cloud = target.is_chat();
    let (first, primary) = attempt_cleanup(server, target, text, session, duration).await;
    let mut report = CleanupReport {
        primary,
        local_retry: None,
    };
    let failed = matches!(
        first.cleanup_decision,
        CleanupDecision::FallbackTimeout
            | CleanupDecision::FallbackModelError
            | CleanupDecision::FallbackOutputContract
            | CleanupDecision::FallbackTruncated
            | CleanupDecision::FallbackVocabularyGuard
    );
    let left_paired = report.primary.problem == Some(ServerProblem::LeftPaired);
    if failed && (cloud || left_paired) {
        if let Some(local) = server.local_cleanup_target().await {
            // A new budget lets the local model run even after a cloud timeout.
            // Each attempt starts with the original speech and applies shortcuts once.
            let (result, retry) = attempt_cleanup(server, local, text, session, duration).await;
            report.local_retry = Some(retry);
            return (result, report);
        }
    }
    (first, report)
}

async fn attempt_cleanup(
    server: &Arc<ServerLink>,
    target: ServerCleanupTarget,
    text: &str,
    session: &DictationSession,
    duration: Duration,
) -> (ProcessedDictation, CleanupAttempt) {
    let provider = target.offer.provider.clone();
    let model = target.offer.model.clone();
    let result = if let Some(problem) = target.unavailable {
        Err(problem)
    } else {
        clean_on_server(server, target, text, session, duration).await
    };
    let (processed, problem) = match result {
        Ok(processed) => (processed, None),
        Err(problem) => {
            warn!("AI Text Cleanup failed: {problem:?}");
            let decision = if matches!(
                problem,
                ServerProblem::TooSlow | ServerProblem::ProviderTimeout
            ) {
                CleanupDecision::FallbackTimeout
            } else {
                CleanupDecision::FallbackModelError
            };
            (
                raw_pipeline_fallback(text, session.clone(), decision),
                Some(problem),
            )
        }
    };
    let decision = processed.cleanup_decision;
    (
        processed,
        CleanupAttempt {
            provider,
            model,
            decision,
            problem,
        },
    )
}

/// Turn an active dictation into a request without restarting capture.
/// The coordinator serializes this with stop, cancel and new recordings.
pub(crate) fn promote_to_write(app: &AppHandle, binding_id: &str) -> bool {
    let sessions = app.state::<Arc<DictationSessionStore>>();
    let rm = app.state::<Arc<AudioRecordingManager>>();
    // Setup's lessons are for dictations.
    let Some(mut session) = sessions
        .recording(binding_id)
        .filter(|session| session.practice.is_none() && !session.write)
    else {
        return false;
    };
    #[cfg(any(target_os = "macos", windows))]
    let drawing = session.draw;
    app.state::<Arc<FocusedInsertionService>>()
        .drafts
        .cancel(rm.cancel_generation());
    session.for_write();
    // Window text helps only when the user has allowed it.
    let settings = get_settings(app);
    if !settings.screen_vocabulary || settings.write_screen_text != Some(true) {
        session.omit_window_text();
    }
    // Without Automatic styling or screen vocabulary, the dictation did not
    // read where it goes, and Write for me checks that before reading the
    // field. Read it now, only if the field is still the one it started in.
    if let Some(snapshot) = session
        .insertion_snapshot
        .as_mut()
        .filter(|snapshot| snapshot.destination.is_none())
    {
        match app.state::<Arc<FocusedInsertionService>>().capture(true) {
            Ok(Some(now)) if now.target_identifier == snapshot.target_identifier => {
                snapshot.secure |= now.secure;
                snapshot.destination = now.destination;
            }
            Ok(_) => {}
            Err(error) => debug!("The request's destination is unavailable: {error:#}"),
        }
    }
    let edit = crate::write::dictation_request(app, &session);
    if edit.blocked() {
        session.omit_window_text();
        session.mode = TextMode::Raw;
    }
    let write = crate::settings::WRITE_ID;
    let Some(recording) = rm.transfer_recording(binding_id, write) else {
        return false;
    };
    if !sessions.rekey(binding_id, write, session) {
        let _ = rm.transfer_recording(write, binding_id);
        return false;
    }
    // A request draws nothing; its words are never pasted, sent or saved.
    #[cfg(any(target_os = "macos", windows))]
    if drawing {
        crate::draw::cancel(app);
    }
    crate::write::take_over(app, edit, recording);
    true
}

/// Has the cleanup model on this computer read ahead how the dictation
/// recording under `binding_id` will be cleaned, from the words `heard` so
/// far, so that only what follows them is left to read when it stops.
/// Cleanup itself still reads the whole transcript.
fn read_ahead_cleanup(
    app: &AppHandle,
    binding_id: &str,
    heard: &str,
    is_cancelled: &dyn Fn() -> bool,
) {
    let sessions = app.state::<Arc<DictationSessionStore>>();
    // Ended or cancelled: nothing is left to prepare.
    let Some(session) = sessions.recording(binding_id) else {
        return;
    };
    // As at the start of the recording, where the prompt's start is read
    // (`warm_cleanup`). Choices not known yet would style it differently.
    if session.write
        || session.mode != TextMode::Clean
        || session.choices_pending
        || session.cloud.combined(session.cloud_speech)
    {
        return;
    }
    app.state::<Arc<ServerLink>>().read_ahead_cleanup(|model| {
        let start = cleanup_prompt_start(heard, &session, model)?;
        // Stopped or cancelled meanwhile: cleanup reads the whole transcript
        // itself, or nothing is left to clean.
        (sessions.recording(binding_id).is_some() && !is_cancelled()).then_some(start)
    });
}

async fn clean_on_server(
    server: &Arc<ServerLink>,
    target: ServerCleanupTarget,
    transcription: &str,
    session: &DictationSession,
    spoken_duration: Duration,
) -> Result<ProcessedDictation, ServerProblem> {
    let timeout = if target.is_api() {
        Duration::from_secs(60)
    } else if target.is_chat() {
        cleanup_timeout(spoken_duration).max(crate::talkmate_server::CHAT_CLEANUP_BUDGET)
    } else {
        cleanup_timeout(spoken_duration)
    };
    let until = Instant::now() + timeout;
    let cancellation = crate::cleanup::CleanupCancellation::until(until);
    let _cancel_on_drop = cancellation.cancel_on_drop();
    let provider = crate::talkmate_server::ServerCleanup {
        link: Arc::clone(server),
        practice: session.practice,
        conversation: session.conversation.clone().unwrap_or_default(),
        screen_hints: session.screen_hints().cloned().collect(),
        target,
        cancellation,
        until,
    };
    let session = session.clone();
    let text = transcription.to_owned();
    let task =
        tauri::async_runtime::spawn_blocking(move || process_dictation(&text, &session, provider));
    let result = tokio::time::timeout(until.saturating_duration_since(Instant::now()), task)
        .await
        .map_err(|_| ServerProblem::TooSlow)?
        .map_err(|_| ServerProblem::Failed)?;
    result.map_err(|error| {
        if error.is::<crate::cleanup::cancellation::CleanupDeadlineExceeded>() {
            ServerProblem::TooSlow
        } else {
            error
                .downcast_ref::<ServerError>()
                .map_or(ServerProblem::Failed, |e| e.problem)
        }
    })
}

/// Numeric audio diagnostics let logs distinguish quiet input from decoder errors.
pub(crate) fn log_recording_diagnostics(history_id: Option<i64>, samples: &[f32]) {
    let peak = samples
        .iter()
        .fold(0.0_f32, |peak, sample| peak.max(sample.abs()));
    let rms = (samples
        .iter()
        .map(|sample| f64::from(*sample).powi(2))
        .sum::<f64>()
        / samples.len().max(1) as f64)
        .sqrt();
    let clipped = samples
        .iter()
        .filter(|sample| sample.abs() >= 0.999)
        .count();
    info!("Recording diagnostics: history_id={history_id:?}, duration_ms={}, samples={}, rms={rms:.6}, peak={peak:.6}, clipped_samples={clipped}",
        samples.len() * 1000 / ASR_SAMPLE_RATE as usize, samples.len());
}

async fn process_recorded_samples(
    ah: AppHandle,
    rm: Arc<AudioRecordingManager>,
    hm: Arc<HistoryManager>,
    samples: Arc<Vec<f32>>,
    mut session: DictationSession,
    cancel_generation: u64,
    timing: DictationFinish,
    finish_guard: FinishGuard,
) {
    let post_process = session.mode == TextMode::Clean;
    let spoken_duration =
        Duration::from_secs_f64(samples.len() as f64 / f64::from(ASR_SAMPLE_RATE));
    let is_new_recording = session.history_entry_id.is_none();
    // Saving and recognition share immutable audio and run independently. Join
    // both before handling the result so failures keep a retryable recording
    // and cancellation can discard it after its last write.
    let previous_id = session.history_entry_id;
    // When each word started, to place screenshot numbers in the text.
    let word_starts: Arc<std::sync::Mutex<Vec<usize>>> = Arc::default();
    // A Write for me request is an instruction, not a dictation: its
    // recording and its words stay out of History.
    let write = session.write;
    let recording_save = async {
        if write {
            return None;
        }
        if !is_new_recording {
            return previous_id;
        }
        let history = Arc::clone(&hm);
        let audio = Arc::clone(&samples);
        let pending = history.begin_save();
        match tauri::async_runtime::spawn_blocking(move || {
            let _pending = pending;
            history.save_recording(&audio, post_process)
        })
        .await
        {
            Ok(Ok(entry)) => Some(entry.id),
            result => {
                error!("Could not save dictation recording: {result:?}");
                None
            }
        }
    };
    let recognition = async {
        let transcription_time = Instant::now();
        if session.choices_pending {
            let status = match crate::model_readiness::wait_for_choices(&ah, || {
                rm.was_cancelled_since(cancel_generation)
            })
            .await
            {
                Ok(status) => status,
                Err(error) => return (Err(error.into()), transcription_time.elapsed()),
            };
            session.read_pending_choices(&crate::talkmate_server::selection_of(Some(&status)));
        }
        let mut left = None;
        if let Some(provider) = session.cloud_speech {
            let cancel_rm = Arc::clone(&rm);
            let result = complete_unless_cancelled(
                cloud_transcript(provider, &ah, &samples, &session, move || {
                    cancel_rm.was_cancelled_since(cancel_generation)
                }),
                || rm.was_cancelled_since(cancel_generation),
            )
            .await
            .unwrap_or_else(|| Err(anyhow::anyhow!("Dictation cancelled")));
            match result {
                // The paired computer was left: this computer's own speech
                // model takes the recording, and cleanup is separate.
                Err(error) if crate::talkmate_server::left_paired(&error) => {
                    session.cloud_speech = None;
                    left = Some(error);
                }
                result => return (result, transcription_time.elapsed()),
            }
        }
        // A dictation recorded while its speech model got ready waits for
        // it here: the model its live windows used, or the one in use now.
        // A load that fails keeps the recording for Retry.
        let model = session
            .live_transcription
            .as_ref()
            .and_then(|live| live.cache())
            .map(|cache| cache.model());
        if left.is_none() {
            if let Err(error) = crate::model_readiness::wait_for_models(&ah, model, || {
                rm.was_cancelled_since(cancel_generation)
            })
            .await
            {
                return (Err(error.into()), transcription_time.elapsed());
            }
        }
        let asr = Arc::clone(&ah.state::<Arc<TalkMateAsr>>());
        let vocabulary = session.recognition_vocabulary.clone();
        let speech = session.speech.clone();
        let samples_for_asr = Arc::clone(&samples);
        let recording = Arc::clone(&rm);
        let live = session.live_transcription.clone();
        let timed = session.draw.then(|| Arc::clone(&word_starts));
        let result = tauri::async_runtime::spawn_blocking(move || {
            if recording.was_cancelled_since(cancel_generation) {
                anyhow::bail!("Dictation cancelled before recognition");
            }
            let mut timing = timed.as_ref().map(|_| Vec::new());
            let own = left.map(|error| SegmentCache::new(asr.own_plan(&error)));
            let live = live.as_deref().and_then(LiveTranscription::cache);
            let result = asr.transcribe_with_cache(
                samples_for_asr.as_slice(),
                &speech,
                &vocabulary,
                own.as_ref().or(live),
                timing.as_mut(),
                || recording.was_cancelled_since(cancel_generation),
            );
            if let (Some(shared), Some(times)) = (timed, timing) {
                *shared.lock().unwrap_or_else(|e| e.into_inner()) = times;
            }
            result
        })
        .await
        .map_err(|error| anyhow::anyhow!("ASR worker panicked: {error}"))
        .and_then(|result| result);
        (result, transcription_time.elapsed())
    };
    // History can finish later than recognition. Timestamp the result before joining.
    let (history_id, ((transcription_result, asr_elapsed), transcript)) =
        futures_util::future::join(recording_save, async {
            (recognition.await, timing.released_at.elapsed())
        })
        .await;
    session.history_entry_id = history_id;
    log_recording_diagnostics(history_id, &samples);

    let hm_for_cancel = Arc::clone(&hm);
    let discard = move || hm_for_cancel.discard_cancelled_recording(history_id, is_new_recording);
    if rm.was_cancelled_since(cancel_generation) {
        discard();
        return;
    }
    let resolving_stop = timing.field.is_some();
    let stop_target = match timing.field {
        Some(field) => field.await.ok().flatten(),
        None => None,
    };
    if resolving_stop {
        // Never let a draft write back to the starting field after Stop
        // selected another one, even if focus has already returned.
        let same = session
            .insertion_snapshot
            .as_ref()
            .zip(stop_target.as_ref())
            .is_some_and(|(start, stop)| crate::clipboard::same_paste_target(stop, start));
        if !same {
            ah.state::<Arc<FocusedInsertionService>>()
                .drafts
                .invalidate_target(cancel_generation);
        }
        if session.draw {
            session.draw_target = draw_field(stop_target.as_ref());
        }
    }
    let (screenshots, marks) = keep_screenshots(
        &ah,
        &hm,
        cancel_generation,
        &mut session,
        history_id,
        !is_new_recording,
    )
    .await;
    if rm.was_cancelled_since(cancel_generation) {
        discard();
        return;
    }

    let transcription = match transcription_result {
        // A Stop Phrase that ended the dictation is left out of its text and
        // its History, and a dictation of only the phrase inserts nothing.
        Ok(transcription) => match &session.stop_phrase {
            Some(stop_phrase) => stop_phrase.strip(transcription),
            None => transcription,
        },
        Err(err) => {
            error!("Transcription failed: history_id={history_id:?}, reason={err:#}");
            if write {
                let failed = !err.is::<crate::asr::NoSpeech>();
                present_current_dictation(&ah, cancel_generation, move |app| {
                    crate::write::not_heard(app, failed);
                });
                return;
            }
            if let Some(id) = history_id {
                hm.publish_failed_recording(id, is_new_recording);
            }
            if err.is::<crate::asr::NoSpeech>() {
                #[cfg(any(target_os = "macos", windows))]
                if !screenshots.is_empty() {
                    deliver_screenshots(
                        &ah,
                        cancel_generation,
                        String::new(),
                        screenshots,
                        session.draw_target.clone(),
                        session.send_after_paste,
                        None,
                    )
                    .await;
                    return;
                }
                finish_empty_dictation(&ah, cancel_generation, session.practice.is_some());
                return;
            }
            let session = for_retry(session, &screenshots);
            present_current_dictation(&ah, cancel_generation, move |app| {
                play_feedback_sound(app, SoundType::Failed);
                show_transcription_failure(app, samples, session);
            });
            return;
        }
    };

    debug!("Transcription completed in {:?}", asr_elapsed);

    // What was said, cleaned as a dictation is, is the request. It fills
    // the request's card and the model writes from it at once. It is never
    // pasted or sent: the model's result is shown first, and only the
    // user's own Replace types anything.
    if write {
        let server = Arc::clone(&ah.state::<Arc<ServerLink>>());
        let Some(request) = complete_unless_cancelled(
            clean_request(&server, &transcription, &session, spoken_duration),
            || rm.was_cancelled_since(cancel_generation),
        )
        .await
        else {
            return;
        };
        if rm.was_cancelled_since(cancel_generation) {
            return;
        }
        match request {
            Some(request) => {
                crate::write::spoken(&ah, request, session, Box::new(finish_guard));
            }
            None => present_current_dictation(&ah, cancel_generation, |app| {
                crate::write::not_heard(app, false);
            }),
        }
        return;
    }

    if post_process {
        present_current_dictation(&ah, cancel_generation, show_processing_overlay);
    }
    if post_process
        && screenshots.is_empty()
        && !session.cloud.combined(session.cloud_speech)
        && ah.state::<Arc<ServerLink>>().configured_cleanup().is_some()
    {
        let service = Arc::clone(&ah.state::<Arc<FocusedInsertionService>>());
        let raw = transcription.clone();
        let initial = session.clone();
        tauri::async_runtime::spawn_blocking(move || {
            if service.drafts.watch(cancel_generation) {
                let draft = raw_pipeline_fallback(&raw, initial, CleanupDecision::RawMode);
                service.drafts.preview(cancel_generation, &draft.text, true);
            }
        });
    }
    let review_target = (session.mode == TextMode::Clean
        && !session.cloud.combined(session.cloud_speech))
    .then(|| ah.state::<Arc<ServerLink>>().cleanup_target())
    .flatten()
    .filter(ServerCleanupTarget::is_chat);
    let mut field = FieldTiming {
        stop: timing.released_at,
        seconds: spoken_duration.as_secs(),
        speech: FieldTiming::speech_route(&session),
        transcript,
        cleanup: "off",
        turn: None,
        draft: None,
        finalized: false,
    };
    let text_pipeline_time = Instant::now();
    let Some(processed) = complete_unless_cancelled(
        process_transcription_output(&ah, &transcription, session.clone(), spoken_duration),
        || rm.was_cancelled_since(cancel_generation),
    )
    .await
    else {
        discard();
        return;
    };

    if rm.was_cancelled_since(cancel_generation) {
        discard();
        return;
    }
    field.cleanup = processed.cleanup_route;
    field.turn = processed.cleanup_turn;
    #[cfg(any(target_os = "macos", windows))]
    if !screenshots.is_empty() {
        let word_starts = word_starts
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone();
        let mark = |text: &str| {
            crate::draw::annotate(text, &marks, &session.speech, samples.len(), &word_starts)
        };
        let final_text = mark(&processed.final_text);
        if !processed.final_text.trim().is_empty() {
            hm.queue_entry(
                mark(&transcription),
                post_process,
                processed.post_processed_text.as_deref().map(mark),
                processed.cleanup_report,
                history_id.map(|id| (id, is_new_recording)),
            );
        } else if let Some(id) = history_id {
            hm.publish_failed_recording(id, is_new_recording);
        }
        deliver_screenshots(
            &ah,
            cancel_generation,
            final_text,
            screenshots,
            session.draw_target.clone(),
            session.send_after_paste,
            Some(field),
        )
        .await;
        return;
    }
    #[cfg(not(any(target_os = "macos", windows)))]
    let _ = (&screenshots, &marks, &word_starts);
    if processed.final_text.trim().is_empty() {
        if let Some(id) = history_id {
            hm.publish_failed_recording(id, is_new_recording);
        }
        finish_empty_dictation(&ah, cancel_generation, session.practice.is_some());
        return;
    }

    let text_pipeline_elapsed = text_pipeline_time.elapsed();

    let ah_clone = ah.clone();
    let paste_time = Instant::now();
    let final_text = processed.final_text;
    let insertion_service = Arc::clone(&ah.state::<Arc<FocusedInsertionService>>());
    let rm_for_paste = Arc::clone(&rm);
    let send_after_paste = session.send_after_paste;
    // A modifier still held for Push to talk could turn Ctrl+V into
    // Ctrl+Alt+V. Wait off the UI thread and fall back to Copy if it sticks.
    let mut modifiers_released = true;
    if session.practice.is_none() && (cfg!(windows) || send_after_paste) {
        let deadline = Instant::now() + Duration::from_secs(2);
        while crate::input::paste_modifiers_held() {
            if rm_for_paste.was_cancelled_since(cancel_generation) || Instant::now() >= deadline {
                modifiers_released = false;
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    }
    let start_target = session.insertion_snapshot;
    let languages = session.languages;
    let shown: Vec<_> = session
        .recognition_vocabulary
        .into_iter()
        .filter(|t| t.shown)
        .map(|t| t.text)
        .collect();
    crate::clipboard::dispatch_insertion(&ah, move || {
        // Keep completion tied to this paste, including time in the queue.
        let _finish_guard = finish_guard;
        let mut keep_overlay_open = false;
        let mut pending = None;
        let mut outcome = "pasted";
        if rm_for_paste.was_cancelled_since(cancel_generation) {
            discard();
            return;
        }

        // Practice belongs to setup even if focus moved during cleanup. Never
        // paste or auto-send its text in another app. Keep normal history.
        let snapshot = if session.practice.is_some() {
            Practice::Result {
                said: &transcription,
                text: &final_text,
            }
            .emit(&ah_clone);
            None
        } else if !modifiers_released || (resolving_stop && stop_target.is_none()) {
            None
        } else {
            insertion_service
                .capture(false)
                .or_else(|error| {
                    // A slow editor can time out while returning its text.
                    // Recheck the field alone before giving up. An explicit
                    // non-editor or password result never takes this path.
                    if stop_target.is_none() {
                        return Err(error);
                    }
                    debug!("Could not read paste context: {error:#}");
                    insertion_service.target()
                })
                .unwrap_or_else(|error| {
                    debug!("Focused paste target unavailable: {error:#}");
                    None
                })
                .filter(|value| can_finish_in(start_target.as_ref(), stop_target.as_ref(), value))
        };
        // Accessibility checks can block while Escape or a new dictation arrives.
        if rm_for_paste.was_cancelled_since(cancel_generation) {
            discard();
            return;
        }
        let insertion = snapshot
            .as_ref()
            .and_then(|target| target.prepare_dictation(&transcription, final_text.trim()));
        hm.queue_entry(
            transcription,
            post_process,
            processed.post_processed_text,
            processed.cleanup_report,
            history_id.map(|id| (id, is_new_recording)),
        );
        if session.practice.is_some() {
            outcome = "practice";
            play_feedback_sound(&ah_clone, SoundType::Inserted);
        } else if let Some(mut snapshot) = snapshot {
            let inline = insertion_service.drafts.finish(
                cancel_generation,
                &final_text,
                || !rm_for_paste.was_cancelled_since(cancel_generation),
                |text, confirmed, first| {
                    field.field_visible(Display::Draft, first);
                    field.field_visible(Display::Final, Instant::now());
                    if rm_for_paste.was_cancelled_since(cancel_generation) {
                        return Ok(());
                    }
                    let original = start_target
                        .as_ref()
                        .ok_or("Missing original draft target")?;
                    crate::clipboard::after_draft(
                        &ah_clone,
                        text,
                        send_after_paste,
                        cancel_generation,
                        &original.target_identifier,
                        confirmed,
                    )
                },
            );
            let mut inserts = false;
            let (observation_text, paste) = match inline {
                Some(Ok(text)) => {
                    snapshot.context = start_target.as_ref().and_then(|s| s.context.clone());
                    (text, Ok(None))
                }
                Some(Err(reason)) => (String::new(), Err(reason)),
                None => {
                    let text = insertion;
                    let paste = if rm_for_paste.was_cancelled_since(cancel_generation) {
                        Err("The paste was cancelled".into())
                    } else if let Some(text) = &text {
                        let settings = get_settings(&ah_clone);
                        inserts = settings.paste_method != crate::settings::PasteMethod::None;
                        crate::clipboard::paste_with_settings(
                            text.clone(),
                            ah_clone.clone(),
                            send_after_paste,
                            cancel_generation,
                            &snapshot,
                            settings,
                        )
                    } else {
                        Err("Could not read a number".into())
                    };
                    (text.unwrap_or_default(), paste)
                }
            };
            if rm_for_paste.was_cancelled_since(cancel_generation) {
                return;
            }
            // Give feedback once, after the read on a reliable paste.
            let delivered = move |app: &AppHandle| -> bool {
                if inserts {
                    field.field_visible(Display::Final, Instant::now());
                }
                play_feedback_sound(app, SoundType::Inserted);
                // For a moment, Write for me may change what was just added
                // ("make it shorter"). Not a dictation that was sent.
                if !send_after_paste {
                    crate::write::remember_added(
                        app,
                        &snapshot.target_identifier,
                        &observation_text,
                    );
                }
                if !send_after_paste
                    && snapshot.numeric.is_none()
                    && !snapshot.unverified
                    && get_settings(app).learn_vocabulary
                {
                    let same_field =
                        start_target.filter(|s| s.target_identifier == snapshot.target_identifier);
                    crate::insertion::correction::observe_after_paste(
                        app.clone(),
                        snapshot,
                        observation_text,
                        if same_field.is_some() { shown } else { vec![] },
                        same_field.and_then(|s| s.destination),
                        review_target,
                        languages,
                        cancel_generation,
                    );
                }
                // This computer's own models took over from the paired
                // computer: said once, now that the text is in.
                let took_over = app.state::<Arc<ServerLink>>().took_over();
                if took_over {
                    crate::overlay::show_overlay_presentation(app, "took_over");
                }
                took_over
            };
            let copy_text = final_text.trim().to_string();
            let undelivered = move |app: &AppHandle| {
                // Recovery uses the existing copy controls; error
                // details stay in the internal log.
                show_copy_fallback(app, copy_text, "");
                play_feedback_sound(app, SoundType::Failed);
            };
            match paste {
                Err(error) => {
                    error!("Failed to paste transcription: {error}");
                    undelivered(&ah_clone);
                    outcome = "copy_fallback";
                    keep_overlay_open = true;
                }
                Ok(None) => keep_overlay_open = delivered(&ah_clone),
                Ok(Some(receipt)) => {
                    outcome = "paste_pending";
                    pending = Some((receipt, move |app: &AppHandle, read: bool| {
                        if read {
                            delivered(app);
                        } else {
                            info!("[reliable-paste] no read, offering copy fallback");
                            undelivered(app);
                        }
                    }));
                }
            }
        } else {
            show_copy_fallback(
                &ah_clone,
                final_text.trim().to_string(),
                if modifiers_released {
                    "No text field is focused"
                } else {
                    "A hotkey is still held"
                },
            );
            keep_overlay_open = true;
            outcome = "copy_fallback";
            play_feedback_sound(&ah_clone, SoundType::Failed);
        }
        // The one-line stage breakdown of "hotkey release -> text delivered".
        // Every latency-tuning decision starts from this log.
        log::info!(
            "dictation timing: capture_stop={:?} asr={asr_elapsed:?} \
             text_pipeline={text_pipeline_elapsed:?} insert={:?} total={:?} ({outcome})",
            timing.capture_stop,
            paste_time.elapsed(),
            timing.released_at.elapsed(),
        );
        if !keep_overlay_open {
            utils::hide_recording_overlay(&ah_clone);
        }
        // A ready receipt can run immediately on another thread. Hide the
        // capsule first so it cannot dismiss the recovery card that follows.
        if let Some((receipt, present)) = pending {
            on_paste_result(&ah_clone, cancel_generation, receipt, present);
        }
        set_tray_state(&ah_clone, TrayIconState::Idle);
    })
    .unwrap_or_else(|error| {
        error!("Failed to queue paste: {error:?}");
    });
}

// Screenshots saved without a History entry can be pasted on this attempt,
// but Retry cannot retrieve them. Never send the remaining text on its own.
fn for_retry(mut session: DictationSession, screenshots: &[Screenshot]) -> DictationSession {
    if session.history_entry_id.is_none() && !screenshots.is_empty() {
        session.send_after_paste = false;
    }
    session
}

// Retry refreshes model choices and vocabulary, but these decisions belong to
// the recording. Draw has already settled and cannot report a lost shot again.
fn resume_recording(session: &mut DictationSession, original: &DictationSession) {
    session.insertion_snapshot = original.insertion_snapshot.clone();
    session.practice = original.practice;
    session.history_entry_id = original.history_entry_id;
    session.speech = original.speech.clone();
    session.stop_phrase = original.stop_phrase.clone();
    session.draw = original.draw;
    session.draw_target = original.draw_target.clone();
    session.send_after_paste &= original.send_after_paste;
}

// A new dictation can start and stop while Retry prepares. Keep the audio
// for its toast if this was the only copy, but never resume the old work.
fn retry_samples(
    failed: RecoverableDictation,
    store: &RecoverableDictationStore,
    claim: u64,
    current: u64,
    recording: bool,
) -> Option<Arc<Vec<f32>>> {
    if claim == current && !recording {
        return Some(failed.samples);
    }
    if failed.unsaved() && !store.hold(failed) {
        error!("An older recording that could not be saved was dropped");
    }
    None
}

pub(crate) async fn retry_failed_dictation(app: AppHandle) -> Result<(), String> {
    let retry = crate::pause::begin_retry()?;
    // Give this retry its own ownership, so dismissal or a new dictation
    // can invalidate it.
    let rm = Arc::clone(&app.state::<Arc<AudioRecordingManager>>());
    let previous_generation = rm.cancel_generation();
    let Some((failed, cancel_generation)) = app
        .state::<TranscriptionCoordinator>()
        .claim_retry(previous_generation)
        .await?
    else {
        return Ok(());
    };
    let guard = FinishGuard(app.clone(), cancel_generation);

    // Match the native lifecycle: use current vocabulary/settings, while
    // retaining the original focus target and text mode.
    let stores = app.state::<Arc<TalkMateStores>>();
    let settings = get_settings(&app);
    let status = app
        .state::<Arc<ServerLink>>()
        .status()
        .filter(|s| crate::model_readiness::status_is_settled(&app, s));
    let selection = crate::talkmate_server::selection_of(status.as_ref());
    let mut session =
        DictationSession::capture(&stores, failed.session.mode, &settings, &selection);
    session.choices_pending = status.is_none();
    resume_recording(&mut session, &failed.session);
    session.select_styling(&selection);
    let Some(samples) = retry_samples(
        failed,
        &app.state::<Arc<RecoverableDictationStore>>(),
        cancel_generation,
        rm.cancel_generation(),
        rm.is_recording(),
    ) else {
        present_unsaved_dictation_soon(&app);
        return Ok(());
    };
    if session.practice.is_some() {
        Practice::Processing.emit(&app);
    }
    // A model the server could not load before is tried again. The retry
    // itself waits for a server that is starting, and loads what is missing.
    crate::model_readiness::prepare(&app);

    let hm = Arc::clone(&app.state::<Arc<HistoryManager>>());
    present_current_dictation(&app, cancel_generation, |app| {
        set_tray_state(app, TrayIconState::Transcribing);
        utils::hide_recording_overlay(app);
        show_transcribing_overlay(app);
    });

    tauri::async_runtime::spawn(async move {
        let _retry = retry;
        process_recorded_samples(
            app,
            rm,
            hm,
            samples,
            session,
            cancel_generation,
            DictationFinish {
                released_at: Instant::now(),
                // Retry starts from stored samples; there is nothing to stop.
                capture_stop: Duration::ZERO,
                field: None,
            },
            guard,
        )
        .await;
    });
    Ok(())
}

/// The failure toast's time is up: its recording is on Home. One that could
/// not be saved keeps its toast until Try again or Escape.
pub(crate) fn dismiss_failed_dictation(app: &AppHandle) {
    if app.state::<Arc<RecoverableDictationStore>>().clear_saved() {
        crate::overlay::hide_failure_toast(app);
    }
}

/// A new dictation takes the place of a failed one. A recording that could
/// not be saved gets another chance. If that fails too, it is held, and its
/// toast shows again after the new dictation.
fn supersede_failed_dictation(app: &AppHandle) {
    let store = Arc::clone(&app.state::<Arc<RecoverableDictationStore>>());
    let unsaved = store.supersede();
    if unsaved.is_empty() {
        return;
    }
    let history = Arc::clone(&app.state::<Arc<HistoryManager>>());
    let pending = history.begin_save();
    let app = app.clone();
    tauri::async_runtime::spawn_blocking(move || {
        let _pending = pending;
        for failed in unsaved {
            let clean = failed.session.mode == TextMode::Clean;
            match history.save_recording(&failed.samples, clean) {
                Ok(entry) => history.publish_failed_recording(entry.id, true),
                Err(error) => {
                    error!("Could not save the replaced recording: {error:#}");
                    if !store.hold(failed) {
                        error!("An older recording that could not be saved was dropped");
                    }
                }
            }
        }
        // The new dictation may be over already.
        present_unsaved_dictation_soon(&app);
    });
}

/// Shows the toast of a recording that is not in History again, once nothing
/// else runs or shows. Call it on the main thread. Every overlay that goes
/// away asks for this, so such a recording never stays out of sight.
pub(crate) fn present_unsaved_dictation(app: &AppHandle) -> bool {
    let Some(store) = app.try_state::<Arc<RecoverableDictationStore>>() else {
        return false;
    };
    let overlay = crate::overlay::overlay_hydration();
    if !store.has_unsaved()
        || (overlay.visible && !overlay.bar && !overlay.parked)
        || crate::tray::is_busy(app)
        || app.state::<Arc<AudioRecordingManager>>().is_recording()
        || crate::write::editor_open(app)
    {
        return false;
    }
    let Some(failed) = store.take_unsaved() else {
        return false;
    };
    show_failure_toast(app, failed.samples, failed.session);
    true
}

/// The same from any thread, once what just ended has settled.
pub(crate) fn present_unsaved_dictation_soon(app: &AppHandle) {
    if !app
        .try_state::<Arc<RecoverableDictationStore>>()
        .is_some_and(|store| store.has_unsaved())
    {
        return;
    }
    let app = app.clone();
    std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(300));
        let handle = app.clone();
        let _ = app.run_on_main_thread(move || {
            present_unsaved_dictation(&handle);
        });
    });
}

impl ShortcutAction for TranscribeAction {
    fn start(&self, app: &AppHandle, binding_id: &str, _shortcut_str: &str) {
        let start_time = Instant::now();
        debug!("TranscribeAction::start called for binding: {}", binding_id);

        // Write for me records a request with the same recorder. It needs a
        // model that can write: without one, its card says so and nothing is
        // recorded. Setup's lessons are for dictations.
        let write = binding_id == crate::settings::WRITE_ID;
        if write {
            if focused_practice(app).is_some() || !crate::write::can_listen(app) {
                return;
            }
        } else {
            // A dictation replaces a Write for me card still on screen,
            // and goes where the user was, never into the editor.
            crate::write::dictation_starts(app);
        }

        // Starting a new dictation supersedes any older failed attempt.
        #[cfg(any(target_os = "macos", windows))]
        crate::draw::cancel(app);
        supersede_failed_dictation(app);
        let audio = app.state::<Arc<AudioRecordingManager>>();
        let previous = audio.cancel_generation();
        audio.invalidate_processing();
        app.state::<Arc<FocusedInsertionService>>()
            .drafts
            .cancel(previous);

        let settings = get_settings(app);
        let server = Arc::clone(&app.state::<Arc<ServerLink>>());
        // The speech model and writing styles are the server's, as it has
        // them now. Until it has said what the user chose, they are the
        // defaults, and the dictation reads them once it has
        // (`DictationSession::choices_pending`). Both come from one look at
        // the server, so defaults are never taken for its choices.
        let status = server.status();
        let choices_known = status
            .as_ref()
            .is_some_and(|status| crate::model_readiness::status_is_settled(app, status));
        let selection =
            crate::talkmate_server::selection_of(status.as_ref().filter(|_| choices_known));
        let stores = app.state::<Arc<TalkMateStores>>();
        let mut session =
            DictationSession::capture(&stores, TextMode::Clean, &settings, &selection);
        // The user can speak while the server starts or loads the speech
        // model: the dictation waits for it once they stop. Only a failure
        // shows the modal, so the user can fix it.
        let models = app.state::<Arc<ModelReadiness>>().status(app);
        // Write for me checks the destination before asking any provider to get ready.
        if !write && models != DictationReadiness::Ready {
            crate::model_readiness::prepare(app);
        }
        if !models.can_record() && session.cloud_speech.is_none() {
            if write {
                if crate::write::keep_editor_on_failed_start(app, None) {
                    crate::model_readiness::prepare(app);
                    return;
                }
                // A failed load returns before the usual field check. Retry only
                // when the current destination is known and allows writing.
                let snapshot = app
                    .state::<Arc<FocusedInsertionService>>()
                    .capture(true)
                    .ok()
                    .flatten();
                if let Some(reason) = snapshot.as_ref().and_then(crate::write::blocked_field) {
                    crate::write::unavailable(app, reason);
                    return;
                }
                if snapshot.is_some() {
                    crate::model_readiness::prepare(app);
                }
                crate::write::discard(app);
            }
            // The modal replaces any Copy Fallback Modal; release its keys.
            shortcut::unregister_cancel_shortcut(app);
            shortcut::unregister_copy_fallback_shortcut(app);
            crate::overlay::show_model_readiness_overlay(app);
            debug!("Dictation unavailable while required models are {models:?}");
            return;
        }
        session.practice = focused_practice(app);
        #[cfg(any(target_os = "macos", windows))]
        if !write && session.practice.is_none() && crate::draw::available(app) {
            session.draw = true;
        }
        session.choices_pending = !choices_known;
        // A request's run tells its speech from anything recorded before it.
        let write_run = write.then(|| {
            session.for_write();
            // Window text helps only when the user has allowed it.
            if settings.write_screen_text != Some(true) {
                session.conversation = None;
            }
            crate::write::begin_listening(app)
        });
        let rm = app.state::<Arc<AudioRecordingManager>>();

        let binding_id = binding_id.to_string();

        let vad_policy = if settings.vad_enabled {
            VadPolicy::Offline
        } else {
            VadPolicy::Disabled
        };
        // Include every pre-capture step in the timing. The microphone manager
        // ensures VAD is ready; a competing preload thread only adds contention.
        debug!("start-path pre-recording steps: {:?}", start_time.elapsed());

        // The window is read while the microphone opens, so the read adds
        // little to the start. Uploading an in-memory PNG for GPT-Realtime-2.1
        // requires its own explicit opt-in (`realtime_screen_image`), never
        // runs on paired computers, and always runs local OCR on the same
        // capture so any detected secrets suppress the PNG before upload.
        let picture_mode = if session.practice.is_none() && session.conversation.is_some() {
            let realtime_image = session.cloud_speech == Some(CloudSpeech::OpenaiApi)
                && session.cloud.openai_realtime
                && !session.cloud.paired
                && settings.realtime_screen_image;
            if realtime_image {
                crate::insertion::window_text::PictureMode::OcrAndImage
            } else if settings.screenshot_recognition {
                crate::insertion::window_text::PictureMode::OcrOnly
            } else {
                crate::insertion::window_text::PictureMode::None
            }
        } else {
            crate::insertion::window_text::PictureMode::None
        };
        let window_text = (session.practice.is_none() && session.conversation.is_some())
            .then(|| crate::insertion::window_text::start(picture_mode))
            .flatten();
        let recording_start_time = Instant::now();
        match rm.try_start_recording(&binding_id, vad_policy) {
            Ok(readiness) => {
                // Capture is underway; show the Dictation Capsule now. The show
                // is queued on the main thread, so it appears while the window
                // and the focused target are read below. The capsule never
                // takes focus, so it cannot change either.
                // A request shows its own capsule instead
                // (`write::begin_listening`).
                match settings.overlay_style {
                    _ if write => {}
                    OverlayStyle::Live | OverlayStyle::Minimal => show_recording_overlay(app),
                    // No capsule replaces a failure toast still on screen.
                    OverlayStyle::None => crate::overlay::replace_failure_toast(app),
                }
                let pending = if session.practice.is_some() {
                    Practice::Listening {
                        binding_id: &binding_id,
                    }
                    .emit(app);
                    session.conversation = None;
                    None
                } else {
                    // Capture audio while the platform reads the focused target.
                    // Finish the snapshot before signalling readiness, so the
                    // target still belongs to the start of this dictation.
                    // With Automatic styling, it also says where the dictation
                    // goes, which picks its style.
                    let snapshot_started = Instant::now();
                    match app.state::<Arc<FocusedInsertionService>>().capture(
                        write
                            || selection.automatic_styling
                            || settings.screen_vocabulary
                            || settings.learn_vocabulary,
                    ) {
                        Ok(snapshot) => session.insertion_snapshot = snapshot,
                        Err(error) => debug!("Focused insertion snapshot unavailable: {error:#}"),
                    }
                    debug!(
                        "Focused insertion snapshot took {:?}",
                        snapshot_started.elapsed()
                    );
                    let pending = session.read_context(window_text);
                    app.state::<Arc<DictationSessionStore>>()
                        .reuse_terms(&mut session);
                    if write {
                        if !crate::write::listening_in(app, &session) {
                            rm.cancel_recording();
                            return;
                        }
                        if models != DictationReadiness::Ready {
                            crate::model_readiness::prepare(app);
                        }
                    }
                    pending
                };
                // Long dictations transcribe their finished windows while the
                // user speaks. With live transcription, the capsule also shows
                // what was heard so far.
                let recording = Arc::clone(&rm);
                let generation = rm.cancel_generation();
                // Read the original field before creating any Draw windows.
                // The microphone readiness counter has a different lifetime.
                #[cfg(any(target_os = "macos", windows))]
                if session.draw {
                    crate::draw::start(app, readiness.live_recording(), &binding_id);
                }
                // A request shows what was heard beneath its capsule, even
                // when dictation hides its own overlay.
                let shows_transcript = settings.live_transcription
                    && (write || settings.overlay_style != OverlayStyle::None);
                let draft = session
                    .insertion_snapshot
                    .as_ref()
                    .filter(|_| {
                        settings.live_transcription
                            && !write
                            && session.practice.is_none()
                            && !matches!(
                                settings.paste_method,
                                crate::settings::PasteMethod::None
                                    | crate::settings::PasteMethod::ExternalScript
                            )
                    })
                    .and_then(|snapshot| {
                        app.state::<Arc<FocusedInsertionService>>()
                            .begin_draft(generation, snapshot)
                    });
                let transcript = (shows_transcript || draft.is_some()).then(|| {
                    let app = app.clone();
                    let recording = Arc::clone(&rm);
                    let live = readiness.live_recording();
                    Box::new(move |transcript: &LiveTranscript| {
                        // A recording cancelled or replaced since shows
                        // nothing more over the next one.
                        if recording.was_cancelled_since(generation) {
                            return;
                        }
                        // Words heard are speech, also with VAD off. A
                        // request's card says so before they show, also
                        // for a dictation that became a request.
                        if !transcript.settled.trim().is_empty()
                            || !transcript.tentative.trim().is_empty()
                        {
                            live.mark_transcribed();
                            crate::write::words_heard(&app);
                        }
                        if let Some(draft) = &draft {
                            let _ = draft
                                .send(format!("{}{}", transcript.settled, transcript.tentative));
                        }
                        if shows_transcript {
                            crate::overlay::emit_live_transcript(&app, transcript);
                        }
                    }) as TranscriptSink
                });
                // The Stop Phrase reads the live transcript. A hands-free
                // dictation builds it for the phrase even when it is not
                // shown; only such a dictation can end with the phrase.
                let watch = session
                    .stop_phrase
                    .clone()
                    .map(|stop_phrase| TranscriptWatch {
                        listens: Box::new(crate::overlay::is_hands_free),
                        read: Box::new({
                            let app = app.clone();
                            move |transcript: &str| {
                                if stop_phrase.observe(transcript) {
                                    app.state::<TranscriptionCoordinator>()
                                        .notify_stop_phrase(generation, Arc::clone(&stop_phrase));
                                }
                            }
                        }),
                    });
                // A cloud transcript must come from that same live stream. Never
                // prepare from local captions for a recording uploaded at Stop.
                let live_api = session
                    .cloud_speech
                    .filter(|route| choices_known && session.cloud.live(*route));
                let read_ahead = if !write
                    && session.mode == TextMode::Clean
                    && (session.cloud_speech.is_none()
                        || (live_api.is_some()
                            && !session.cloud.combined(live_api)
                            && server.can_read_ahead()))
                {
                    let recording = Arc::clone(&rm);
                    let (app, binding_id) = (app.clone(), binding_id.clone());
                    settled_in_background(
                        move |heard, is_cancelled| {
                            read_ahead_cleanup(&app, &binding_id, heard, is_cancelled)
                        },
                        move || recording.was_cancelled_since(generation),
                    )
                } else {
                    None
                };
                if let Some(route) = live_api {
                    // Leave time to send the tail and receive the final transcript.
                    app.state::<TranscriptionCoordinator>().finish_after(
                        generation,
                        crate::live_api::limit(route) - Duration::from_secs(10),
                    );
                    let preview = transcript.is_some() || watch.is_some();
                    session.api_stream = Some(crate::live_api::LiveApi::start(
                        Arc::clone(&server),
                        route,
                        session.cloud.clone(),
                        crate::live_api::LiveConfig {
                            keywords: session.protected_terms(),
                            screen_keywords: session.screen_hints().cloned().collect(),
                            consent: Some(live_consent_check(app, &session)),
                            languages: session.cloud_languages.clone(),
                            preview,
                            ..Default::default()
                        },
                        readiness.live_recording(),
                        crate::live_api::LiveUpdates {
                            sink: transcript,
                            watch,
                            read_ahead,
                        },
                        move || recording.was_cancelled_since(generation),
                    ));
                } else if session.cloud_speech.is_none() || transcript.is_some() || watch.is_some()
                {
                    // Whether the dictation's speech model (the one in use when
                    // `None`) is loaded.
                    let models_ready = {
                        let readiness = Arc::clone(&app.state::<Arc<ModelReadiness>>());
                        let app = app.clone();
                        move |model: Option<&SpeechModel>| {
                            readiness.status_for(&app, model) == DictationReadiness::Ready
                        }
                    };
                    // Until the server says which speech model is in use, the
                    // worker has no plan: it takes the one in use once the server
                    // has said, and decodes from the recording's start then.
                    let asr = Arc::clone(&app.state::<Arc<TalkMateAsr>>());
                    let live = LiveTranscription::start(
                        Arc::clone(&asr),
                        readiness.live_recording(),
                        (!session.choices_pending).then(|| asr.plan()),
                        session.recognition_vocabulary.clone(),
                        move || recording.was_cancelled_since(generation),
                        models_ready.clone(),
                        transcript,
                        watch,
                        read_ahead,
                    );
                    session.live_transcription = Some(Arc::clone(&live));
                    // After idle, the next decode runs slower; wake the speech
                    // models while the user speaks so release doesn't pay for it.
                    // A model still loading is woken once it has loaded.
                    // Stopping ends it; so does a cancel or the next dictation's
                    // start, which both move the cancel generation on.
                    let recording = Arc::clone(&rm);
                    std::thread::spawn(move || {
                        let speaking =
                            || !live.is_stopped() && !recording.was_cancelled_since(generation);
                        while !models_ready(live.cache().map(|cache| cache.model())) {
                            if !speaking() {
                                return;
                            }
                            std::thread::sleep(Duration::from_millis(100));
                        }
                        asr.wake(speaking)
                    });
                }
                debug!(
                    "Recording request accepted in {:?}; waiting for first microphone samples",
                    recording_start_time.elapsed()
                );
                let destination = session
                    .insertion_snapshot
                    .as_ref()
                    .and_then(|snapshot| snapshot.destination.clone());
                session.select_styling(&selection);
                let practice = session.practice;
                // Warm the exact prefix cleanup will send.
                let warm_styling = session.cleanup_styling();
                // Write for me prepares its provider separately, once its field
                // is checked (`write::listening_in`).
                let warm_cleanup = !write
                    && !session.choices_pending
                    && session.mode == TextMode::Clean
                    && !session.cloud.combined(session.cloud_speech);
                // The owner can choose a category for the app and website on
                // ServeMate's page once they are used.
                if let Some(destination) = destination.filter(|_| selection.automatic_styling) {
                    let server = Arc::clone(&server);
                    tauri::async_runtime::spawn(
                        async move { server.note_places(&destination).await },
                    );
                }
                let cloud_speech = session.cloud_speech;
                let watch_write_switch = !write
                    && session.practice.is_none()
                    && settings
                        .bindings
                        .values()
                        .any(|binding| binding.is_write_switch());
                app.state::<Arc<DictationSessionStore>>()
                    .begin(&binding_id, session, pending);
                // What cleans the dictation gets ready while the user
                // speaks: a model on the server reads the start of the
                // cleanup prompt.
                match cloud_speech {
                    None | Some(CloudSpeech::OpenaiApi | CloudSpeech::GeminiApi) => {
                        if warm_cleanup {
                            tauri::async_runtime::spawn(async move {
                                server.warm_cleanup(warm_styling, true, practice).await
                            });
                        }
                    }
                    Some(CloudSpeech::Antigravity) => {
                        tauri::async_runtime::spawn(async move { server.warm_antigravity().await });
                    }
                    Some(CloudSpeech::Codex) => {}
                }
                set_tray_state(app, TrayIconState::Recording);
                let generation = readiness.generation();
                let app_clone = app.clone();
                let rm_clone = Arc::clone(&rm);
                let recording = readiness.live_recording();
                std::thread::spawn(move || {
                    if let Err(error) = readiness.wait() {
                        warn!("Microphone failed to become ready: {error}");
                        app_clone
                            .state::<TranscriptionCoordinator>()
                            .notify_recording_failed(generation);
                        return;
                    }
                    // A request listens for speech from here, so a quick one
                    // is heard, but not what was caught as capture started.
                    if let Some(run) = write_run {
                        crate::write::watch_for_speech(&app_clone, Arc::clone(&recording), run);
                    } else if watch_write_switch {
                        crate::write::watch_for_switch(
                            &app_clone,
                            Arc::clone(&recording),
                            generation,
                        );
                    }

                    // Development-only preview hook for evaluating the brief
                    // arming animation on hardware that normally starts too fast
                    // to make it visible.
                    #[cfg(debug_assertions)]
                    if let Ok(delay_ms) = std::env::var("TALKMATE_DEBUG_MIC_READY_DELAY_MS")
                        .unwrap_or_default()
                        .parse::<u64>()
                    {
                        let delay_ms = delay_ms.min(10_000);
                        if delay_ms > 0 {
                            debug!("Delaying microphone-ready cue by {delay_ms}ms for UI preview");
                            std::thread::sleep(Duration::from_millis(delay_ms));
                        }
                    }

                    if !rm_clone.is_recording_readiness_current(generation) {
                        debug!("Microphone became ready for an inactive recording");
                        return;
                    }

                    debug!("Microphone is receiving samples; recording is ready");
                    // The start chime is a readiness cue, so it must follow the
                    // first real input callback rather than Stream::play() or a
                    // fixed delay. Adjust playback only after the chime.
                    if rm_clone.is_recording_readiness_current(generation) {
                        play_feedback_sound_blocking(&app_clone, SoundType::Start);
                    }
                    rm_clone.adjust_playback(generation);
                });

                // A new dictation replaces any Copy Fallback Modal still on screen.
                shortcut::unregister_copy_fallback_shortcut(app);
                // Register in a separate task to avoid deadlock.
                shortcut::register_cancel_shortcut(app);
            }
            Err(err) => {
                debug!("Failed to start recording: {}", err);
                app.state::<Arc<DictationSessionStore>>()
                    .discard(binding_id.as_str());
                if write {
                    crate::write::discard(app);
                }
                // Starting failed (for example due to blocked microphone
                // permissions). Recording tray state and the overlay are only
                // applied after a successful start, so there is nothing from THIS
                // session to revert — but a failure overlay from a previous
                // dictation may still be on screen, and its retry store was
                // cleared at the top of start(), so dismiss it.
                utils::hide_recording_overlay(app);
                set_tray_state(app, TrayIconState::Idle);
                let error_type = if is_microphone_access_denied(&err) {
                    "microphone_permission_denied"
                } else if is_no_input_device_error(&err) {
                    "no_input_device"
                } else {
                    "unknown"
                };
                let _ = app.emit(
                    "recording-error",
                    RecordingErrorEvent {
                        error_type: error_type.to_string(),
                        detail: Some(err),
                    },
                );
                play_feedback_sound(app, SoundType::Failed);
            }
        }

        debug!(
            "TranscribeAction::start completed in {:?}",
            start_time.elapsed()
        );
    }

    fn stop(&self, app: &AppHandle, binding_id: &str, _shortcut_str: &str) {
        let rm = Arc::clone(&app.state::<Arc<AudioRecordingManager>>());
        if !rm.is_recording() {
            return;
        }
        let stop_time = Instant::now();
        let write = binding_id == crate::settings::WRITE_ID;
        let cancel_generation = rm.cancel_generation();
        app.state::<Arc<FocusedInsertionService>>()
            .drafts
            .stop(cancel_generation);
        rm.invalidate_recording_readiness();
        // A slow accessibility provider must not extend the recording.
        let stopping = {
            let recorder = Arc::clone(&rm);
            let binding = binding_id.to_string();
            tauri::async_runtime::spawn_blocking(move || {
                let captured = recorder.stop_recording(&binding, cancel_generation);
                (captured, stop_time.elapsed())
            })
        };
        // Pin the field itself before any queued lookup or overlay change.
        // A later lookup may verify that choice but may never replace it.
        #[cfg(any(target_os = "macos", windows))]
        let foreground = crate::insertion::foreground();
        #[cfg(any(target_os = "macos", windows))]
        let pinned = if !write && foreground.is_some() {
            crate::insertion::stop_field()
        } else {
            None
        };
        #[cfg(any(target_os = "macos", windows))]
        let drawn = crate::draw::stop(app);

        // The cancel (Escape) shortcut stays registered through transcription and
        // insertion so Escape can abort the pipeline, not just the recording; it
        // is released when processing finishes (FinishGuard::drop).

        debug!("TranscribeAction::stop called for binding: {}", binding_id);

        let ah = app.clone();
        let hm = Arc::clone(&app.state::<Arc<HistoryManager>>());

        set_tray_state(app, TrayIconState::Transcribing);
        // Stop should give immediate visual feedback: the compact capsule
        // switches from listening to its processing wave (None no-ops in
        // show_*). A Write for me request keeps its own card.
        if write {
            crate::write::heard(app);
        } else {
            show_transcribing_overlay(app);
        }

        let binding_id = binding_id.to_string(); // Clone binding_id for the async task
        let mut session = app
            .state::<Arc<DictationSessionStore>>()
            .take(&binding_id)
            .unwrap_or_else(|| {
                DictationSession::capture(
                    &app.state::<Arc<TalkMateStores>>(),
                    TextMode::Clean,
                    &get_settings(app),
                    &app.state::<Arc<ServerLink>>().selection(),
                )
            });
        // Whatever the session says, what this shortcut records is a request:
        // it must never be pasted as a dictation.
        if write {
            session.for_write();
        }
        if session.practice.is_some() {
            Practice::Processing.emit(app);
        }
        // Recording is over: no new windows to transcribe in the background.
        if let Some(live) = &session.live_transcription {
            live.stop();
        }
        #[cfg(any(target_os = "macos", windows))]
        let mut field = (!session.write && session.practice.is_none()).then(|| {
            let service = Arc::clone(&app.state::<Arc<FocusedInsertionService>>());
            tauri::async_runtime::spawn_blocking(move || {
                field_at_stop(foreground, crate::insertion::foreground, || {
                    validate_stop_field(pinned.as_ref(), || {
                        service.target().unwrap_or_else(|error| {
                            debug!("Could not identify the field at Stop: {error:#}");
                            None
                        })
                    })
                })
            })
        });
        #[cfg(not(any(target_os = "macos", windows)))]
        let field = None;
        tauri::async_runtime::spawn(async move {
            let guard = FinishGuard(ah.clone(), cancel_generation);
            debug!(
                "Starting async transcription task for binding: {}",
                binding_id
            );

            if let Ok((Some(captured), capture_stop)) = stopping.await {
                let samples = captured.samples;
                // Kept on the session, so a Retry of this recording skips the
                // same silent windows.
                session.speech = captured.speech;
                #[cfg(any(target_os = "macos", windows))]
                // A speech dictation resolves this once in process_recorded_samples.
                // Only the image-only path needs the result here.
                if drawn && (samples.is_empty() || !session.speech.any()) {
                    if let Some(target) = field.take() {
                        session.draw_target = draw_field(target.await.ok().flatten().as_ref());
                    }
                }
                debug!(
                    "Recording stopped and samples retrieved in {:?}, sample count: {}",
                    capture_stop,
                    samples.len()
                );

                if rm.was_cancelled_since(cancel_generation) {
                    debug!("Transcription operation cancelled after recording stop");
                    return;
                }

                if session.write && (samples.is_empty() || !session.speech.any()) {
                    present_current_dictation(&ah, cancel_generation, |app| {
                        crate::write::not_heard(app, false);
                    });
                } else if samples.is_empty() || !session.speech.any() {
                    let history = Arc::clone(&hm);
                    let pending = history.begin_save();
                    let recorder = Arc::clone(&rm);
                    let clean = session.mode == TextMode::Clean;
                    let saved = tauri::async_runtime::spawn_blocking(move || {
                        let _pending = pending;
                        let entry = if samples.is_empty() { None } else {
                            match history.save_recording(&samples, clean) {
                                Ok(entry) => Some(entry),
                                Err(error) => { error!("Failed to save rejected recording: {error:#}"); None }
                            }
                        };
                        let id = entry.map(|entry| entry.id);
                        if recorder.was_cancelled_since(cancel_generation) {
                            history.discard_cancelled_recording(id, true);
                            return None;
                        }
                        if let Some(id) = id { history.publish_failed_recording(id, true); }
                        log_recording_diagnostics(id, &samples);
                        warn!("Dictation skipped: history_id={id:?}, reason={}, speech_detected=false",
                            if samples.is_empty() { "no_audio_samples" } else { "vad_no_speech" });
                        Some(id)
                    }).await;
                    // Screenshots drawn without speech still paste, and stay
                    // with the recording.
                    #[cfg(any(target_os = "macos", windows))]
                    if let Ok(Some(id)) = saved {
                        let (screenshots, _) =
                            keep_screenshots(&ah, &hm, cancel_generation, &mut session, id, false)
                                .await;
                        if !screenshots.is_empty() && !rm.was_cancelled_since(cancel_generation) {
                            if let Some(id) = id {
                                hm.publish_failed_recording(id, false);
                            }
                            deliver_screenshots(
                                &ah,
                                cancel_generation,
                                String::new(),
                                screenshots,
                                session.draw_target.clone(),
                                session.send_after_paste,
                                None,
                            )
                            .await;
                            return;
                        }
                    }
                    #[cfg(not(any(target_os = "macos", windows)))]
                    let _ = saved;
                    finish_empty_dictation(&ah, cancel_generation, session.practice.is_some());
                } else {
                    // The shared path is also used by Retry, so a failed attempt
                    // cannot drift from the normal cleanup and insertion behavior.
                    process_recorded_samples(
                        ah.clone(),
                        Arc::clone(&rm),
                        Arc::clone(&hm),
                        Arc::new(samples),
                        session,
                        cancel_generation,
                        DictationFinish {
                            released_at: stop_time,
                            capture_stop,
                            field,
                        },
                        guard,
                    )
                    .await;
                }
            } else {
                warn!("Dictation produced no recording: capture stopped or was cancelled");
                if session.write {
                    present_current_dictation(&ah, cancel_generation, |app| {
                        crate::write::not_heard(app, false);
                    });
                } else if !rm.was_cancelled_since(cancel_generation) {
                    #[cfg(any(target_os = "macos", windows))]
                    crate::draw::cancel(&ah);
                    finish_empty_dictation(&ah, cancel_generation, session.practice.is_some());
                }
            }
        });

        debug!(
            "TranscribeAction::stop completed in {:?}",
            stop_time.elapsed()
        );
    }
}

#[derive(Clone, Copy)]
enum PasteLast {
    Dictation,
    Clipboard,
}

impl ShortcutAction for PasteLast {
    fn start(&self, _app: &AppHandle, _binding_id: &str, _shortcut_str: &str) {}

    fn stop(&self, app: &AppHandle, _binding_id: &str, _shortcut_str: &str) {
        let source = *self;
        let app = app.clone();
        tauri::async_runtime::spawn_blocking(move || {
            let latest = match source {
                Self::Dictation => match app.state::<Arc<HistoryManager>>().latest_dictation() {
                    Ok(latest) => latest,
                    Err(error) => {
                        warn!("Could not read the last dictation: {error:#}");
                        return;
                    }
                },
                Self::Clipboard => {
                    #[cfg(not(target_os = "linux"))]
                    crate::clipboard_watch::refresh(&app);
                    app.state::<Arc<TalkMateStores>>()
                        .latest_clipboard_text()
                        .map(|text| (text, Vec::new()))
                }
            };
            let Some((text, screenshots)) = latest else {
                return;
            };
            // Wait off the shortcut thread so it can process the key releases.
            let deadline = Instant::now() + Duration::from_secs(2);
            while crate::input::paste_modifiers_held() {
                if Instant::now() >= deadline {
                    return;
                }
                std::thread::sleep(Duration::from_millis(10));
            }
            if crate::pause::is_paused() {
                return;
            }
            // Screenshots first, then the text, and never the send key.
            #[cfg(any(target_os = "macos", windows))]
            if !screenshots.is_empty() {
                insert_dictation_at_focus(&app, text, screenshots);
                return;
            }
            let _ = screenshots;
            insert_text_at_focus(&app, text, matches!(source, Self::Clipboard));
        });
    }
}

struct ToggleBarAction;

impl ShortcutAction for ToggleBarAction {
    fn start(&self, app: &AppHandle, _binding_id: &str, _shortcut_str: &str) {
        if let Some(coordinator) = app.try_state::<TranscriptionCoordinator>() {
            coordinator.toggle_bar();
        }
    }
}

/// The Paste and send shortcut: ends the dictation in progress,
/// and its paste is followed by the send key.
struct PasteAndSendAction;

impl ShortcutAction for PasteAndSendAction {
    fn start(&self, app: &AppHandle, _binding_id: &str, _shortcut_str: &str) {
        if let Some(coordinator) = app.try_state::<crate::TranscriptionCoordinator>() {
            coordinator.notify_finish_and_send();
        }
    }
}

// Cancel Action
struct CancelAction;

impl ShortcutAction for CancelAction {
    fn start(&self, app: &AppHandle, _binding_id: &str, _shortcut_str: &str) {
        // Queue teardown so this callback can release the shortcut backend's
        // locks while preserving the order of cancel and start input.
        utils::cancel_current_operation(app);
    }
}

/// Enter, Tab or Shift+Tab pressed while a Write for me result card shows.
/// The card moves its focus or presses the control in focus, so a key acts
/// exactly as a click does.
struct WriteKeyAction(&'static str);

impl ShortcutAction for WriteKeyAction {
    fn start(&self, app: &AppHandle, _binding_id: &str, _shortcut_str: &str) {
        let _ = app.emit_to("recording_overlay", "write-key", self.0);
    }
}

/// Copy chord pressed while the Copy Fallback Modal is showing. The modal
/// itself performs the copy so the Copy -> Copied animation matches a click.
struct CopyFallbackAction;

impl ShortcutAction for CopyFallbackAction {
    fn start(&self, app: &AppHandle, _binding_id: &str, _shortcut_str: &str) {
        let _ = app.emit("copy-fallback-copy", ());
    }
}

/// Save chord pressed while the Copy Fallback Modal is showing. Like the copy
/// chord, the modal performs the save so it animates exactly like a click.
struct SaveToNotesAction;

impl ShortcutAction for SaveToNotesAction {
    fn start(&self, app: &AppHandle, _binding_id: &str, _shortcut_str: &str) {
        let _ = app.emit("copy-fallback-save", ());
    }
}

// Test Action
struct TestAction;

impl ShortcutAction for TestAction {
    fn start(&self, app: &AppHandle, binding_id: &str, shortcut_str: &str) {
        log::info!(
            "Shortcut ID '{}': Started - {} (App: {})", // Changed "Pressed" to "Started" for consistency
            binding_id,
            shortcut_str,
            app.package_info().name
        );
    }

    fn stop(&self, app: &AppHandle, binding_id: &str, shortcut_str: &str) {
        log::info!(
            "Shortcut ID '{}': Stopped - {} (App: {})", // Changed "Released" to "Stopped" for consistency
            binding_id,
            shortcut_str,
            app.package_info().name
        );
    }
}

// Static Action Map
pub static ACTION_MAP: Lazy<HashMap<String, Arc<dyn ShortcutAction>>> = Lazy::new(|| {
    let mut map: HashMap<String, Arc<dyn ShortcutAction>> = HashMap::new();
    map.insert(PASTE_DICTATION_ID.into(), Arc::new(PasteLast::Dictation));
    map.insert(PASTE_CLIPBOARD_ID.into(), Arc::new(PasteLast::Clipboard));
    map.insert(
        crate::settings::TOGGLE_BAR_ID.into(),
        Arc::new(ToggleBarAction),
    );
    map.insert(
        crate::settings::PASTE_AND_SEND_ID.into(),
        Arc::new(PasteAndSendAction),
    );
    map.insert("transcribe".to_string(), Arc::new(TranscribeAction));
    map.insert("cancel".to_string(), Arc::new(CancelAction));
    map.insert(
        crate::settings::COPY_FALLBACK_COPY_ID.to_string(),
        Arc::new(CopyFallbackAction),
    );
    map.insert(
        crate::settings::COPY_FALLBACK_SAVE_ID.to_string(),
        Arc::new(SaveToNotesAction),
    );
    for (id, key) in [
        (shortcut::WRITE_ACCEPT_ID, "enter"),
        (shortcut::WRITE_NEXT_ID, "next"),
        (shortcut::WRITE_PREVIOUS_ID, "previous"),
    ] {
        map.insert(id.to_string(), Arc::new(WriteKeyAction(key)));
    }
    map.insert("test".to_string(), Arc::new(TestAction));
    map
});

#[cfg(test)]
mod tests {
    use super::{cleanup_timeout, complete_unless_cancelled, Practice};
    use std::future;
    use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
    use std::sync::Arc;
    use std::thread;
    use std::time::Duration;

    #[test]
    fn field_timing_uses_the_first_draft_or_the_final_insertion() {
        use super::{Display, FieldTiming, Instant};
        let stop = Instant::now();
        let at = |ms| stop + Duration::from_millis(ms);
        let timing = || FieldTiming {
            stop,
            speech: "live",
            seconds: 3,
            transcript: Duration::from_millis(72),
            cleanup: "cloud",
            turn: Some((at(80), at(350))),
            draft: None,
            finalized: false,
        };
        let mut field = timing();
        let single = field.record(Display::Final, at(370)).unwrap();
        assert!(single.ends_with("first=final first_ms=370 final_ms=370"));
        assert!(field.record(Display::Final, at(371)).is_none());
        assert!(field.record(Display::Draft, at(372)).is_none());
        assert_eq!(field.draft, None);

        let mut field = timing();
        assert!(field.record(Display::Draft, at(78)).is_none());
        assert!(field.record(Display::Draft, at(90)).is_none());
        let draft = field.record(Display::Final, at(370)).unwrap();
        assert!(draft.ends_with("transcript_ms=72 cleanup_start_ms=80 cleanup_end_ms=350 first=draft first_ms=78 final_ms=370"));

        let mut field = timing();
        field.field_visible(Display::Draft, stop - Duration::from_millis(200));
        let live = field.record(Display::Final, at(340)).unwrap();
        assert!(live.ends_with("first=draft first_ms=-200 final_ms=340"));
    }

    #[test]
    fn paired_speech_timing_follows_the_actual_provider() {
        use super::{CloudSpeech, FieldTiming};
        let mut session = test_session(super::TextMode::Clean);
        assert_eq!(FieldTiming::speech_route(&session), "local");
        session.cloud.paired = true;
        session.cloud_speech = Some(CloudSpeech::GeminiApi);
        assert_eq!(FieldTiming::speech_route(&session), "computer");
        session.cloud_speech = Some(CloudSpeech::Codex);
        assert_eq!(FieldTiming::speech_route(&session), "upload");
        session.cloud_speech = None;
        assert_eq!(FieldTiming::speech_route(&session), "local_fallback");
    }

    #[test]
    fn queued_history_cannot_follow_focus_to_another_field() {
        use crate::insertion::{FocusedInsertionSnapshot, FocusedTextTargetIdentifier};
        let focus = std::cell::Cell::new(Some(1));
        let capture = || {
            Some(FocusedInsertionSnapshot {
                target_identifier: FocusedTextTargetIdentifier {
                    process_identifier: 24,
                    element_identifier: vec![focus.get()?],
                },
                selection: None,
                context: None,
                secure: false,
                destination: None,
                numeric: None,
                unverified: false,
            })
        };
        assert_eq!(super::queued_history_target(capture)(), capture());
        let queued = super::queued_history_target(capture);
        focus.set(Some(2));
        assert!(queued().is_none());
        focus.set(None);
        let queued = super::queued_history_target(capture);
        focus.set(Some(1));
        assert!(queued().is_none());
    }

    #[test]
    fn stop_lookup_cannot_follow_a_switch_before_or_during_capture() {
        use super::field_at_stop;
        use crate::insertion::ForegroundWindow;
        let first = Some(ForegroundWindow {
            process: 1,
            window: 10,
        });
        let second = Some(ForegroundWindow {
            process: 1,
            window: 11,
        });
        let window = std::cell::Cell::new(first);
        let current = || window.get();
        assert_eq!(field_at_stop(first, current, || Some(7)), Some(7));
        assert_eq!(field_at_stop::<i32>(None, current, || panic!()), None);
        assert_eq!(field_at_stop::<i32>(second, current, || panic!()), None);
        assert_eq!(
            field_at_stop(first, current, || {
                window.set(second);
                Some(8)
            }),
            None
        );
        window.set(Some(ForegroundWindow {
            process: 2,
            window: 10,
        }));
        assert_eq!(field_at_stop::<i32>(first, current, || panic!()), None);
    }

    #[test]
    fn dictation_follows_the_field_chosen_while_speaking_but_not_a_later_switch() {
        use crate::insertion::{
            FocusedInsertionSnapshot, FocusedTextSelection, FocusedTextTargetIdentifier,
            NumericField,
        };
        let mut field = FocusedInsertionSnapshot {
            target_identifier: FocusedTextTargetIdentifier {
                process_identifier: 24,
                element_identifier: vec![7],
            },
            selection: Some(FocusedTextSelection {
                location: 2,
                length: 0,
            }),
            context: Some(talkmate_core::FocusedTextContext {
                text_before_cursor: "Hi".into(),
                selected_text: String::new(),
                text_after_cursor: String::new(),
            }),
            secure: false,
            numeric: None,
            unverified: false,
            destination: None,
        };
        let start = field.clone();
        field.selection = None;
        field.context = None;
        assert!(super::can_finish_in(Some(&start), Some(&field), &field));
        assert!(super::can_finish_in(None, Some(&field), &field));
        assert!(!super::can_finish_in(None, None, &field));
        assert!(!super::can_finish_in(Some(&start), None, &field));

        // A page at Start, its composer at Stop, then a different input
        // in that same process while transcription is underway.
        field.target_identifier.element_identifier = vec![8];
        // Losing the images after choosing the Draw field cannot redirect
        // the remaining text to the field selected when recording started.
        assert_eq!(
            super::draw_field(Some(&field)),
            Some(field.target_identifier.clone())
        );
        assert!(
            super::validate_stop_field(Some(&start.target_identifier), || Some(field.clone()))
                .is_none()
        );
        assert!(super::validate_stop_field(None, || panic!("no field at Stop")).is_none());
        assert_eq!(
            super::validate_stop_field(Some(&field.target_identifier), || Some(field.clone())),
            Some(field.clone())
        );
        assert!(super::can_finish_in(Some(&start), Some(&field), &field));
        assert!(!super::can_finish_in(Some(&start), Some(&field), &start));
        let mut changed = field.clone();
        changed.numeric = Some(NumericField::Digits);
        assert!(!super::can_finish_in(Some(&start), Some(&field), &changed));
        changed.numeric = None;
        changed.secure = true;
        assert!(!super::can_finish_in(Some(&start), Some(&field), &changed));
        assert!(!super::can_finish_in(Some(&start), Some(&changed), &field));
        assert!(!super::can_finish_in(Some(&changed), Some(&field), &field));
    }

    #[test]
    fn draft_fallback_checks_the_original_field_even_when_retry_dropped_context() {
        use crate::insertion::{
            FocusedInsertionSnapshot, FocusedTextSelection, FocusedTextTargetIdentifier,
        };
        let start = FocusedInsertionSnapshot {
            target_identifier: FocusedTextTargetIdentifier {
                process_identifier: 24,
                element_identifier: vec![7],
            },
            selection: Some(FocusedTextSelection {
                location: 4,
                length: 0,
            }),
            context: None,
            secure: false,
            numeric: None,
            unverified: true,
            destination: None,
        };
        let mut now = start.clone();
        now.context = Some(talkmate_core::FocusedTextContext {
            text_before_cursor: "Hi! ".into(),
            selected_text: String::new(),
            text_after_cursor: String::new(),
        });
        assert!(super::unchanged_target(Some(&start), &now));
        now.numeric = Some(crate::insertion::NumericField::Digits);
        assert!(!super::unchanged_target(Some(&start), &now));
        now.numeric = None;
        assert!(!super::unchanged_target(None, &now));
        let known = now.clone();
        now.context.as_mut().unwrap().text_before_cursor = "Bye ".into();
        assert!(!super::unchanged_target(Some(&known), &now));
        now.secure = true;
        assert!(!super::unchanged_target(Some(&start), &now));
        now.secure = false;
        now.selection = None;
        assert!(!super::unchanged_target(Some(&start), &now));
        now.selection = start.selection;
        now.target_identifier.element_identifier = vec![8];
        assert!(!super::unchanged_target(Some(&start), &now));
    }

    fn test_session(mode: super::TextMode) -> super::DictationSession {
        let directory = tempfile::tempdir().unwrap();
        let stores = crate::stores::TalkMateStores::load(directory.path());
        super::DictationSession::capture(&stores, mode, &Default::default(), &Default::default())
    }

    #[test]
    fn numeric_field_keeps_repeat_words_on_combined_routes() {
        use crate::settings::CloudSpeech::*;
        for route in [GeminiApi, OpenaiApi, Codex, Antigravity] {
            let mut session = test_session(super::TextMode::Clean);
            session.cloud_speech = Some(route);
            session.cloud.openai_realtime = true;
            session.spoken_formatting = true;
            assert!(session.cloud.combined(session.cloud_speech));
            let spoken = "double zero one two";
            let processed =
                super::raw_pipeline_fallback(spoken, session, super::CleanupDecision::Cleaned);
            assert_eq!(
                talkmate_core::spoken_formatting::numeric_field(spoken, &processed.text, None)
                    .as_deref(),
                Some("0012")
            );
        }
    }

    fn chat_status(ready: bool, installed: bool) -> crate::server_status::AiModelsStatus {
        let mut status = crate::server_status::tests::status(serde_json::json!({
            "cleanup": {"provider":"claude_api","kind":"chat","model":"claude-haiku-5-5",
                        "ready":ready,"writing_style":true}
        }));
        status
            .models
            .iter_mut()
            .find(|m| m.id == "s1_mini")
            .unwrap()
            .installed = installed;
        status
    }

    // Chat prompts can span multiple socket reads.
    async fn read_request(
        socket: &mut tokio::net::TcpStream,
        path: &str,
    ) -> (serde_json::Value, String) {
        use tokio::io::AsyncReadExt;
        let mut request = Vec::new();
        loop {
            let mut chunk = [0u8; 4096];
            let n = socket.read(&mut chunk).await.unwrap();
            assert!(n > 0);
            request.extend_from_slice(&chunk[..n]);
            let text = String::from_utf8_lossy(&request);
            if let Some((headers, data)) = text.split_once("\r\n\r\n") {
                if let Ok(value) = serde_json::from_str(data) {
                    assert!(headers.starts_with(&format!("POST {path} ")));
                    return (value, data.to_owned());
                }
            }
        }
    }

    async fn test_cleanup(
        status: crate::server_status::AiModelsStatus,
        replies: Vec<(&'static str, &'static str, &'static str)>,
    ) -> (super::ProcessedDictation, super::CleanupReport) {
        use tokio::io::AsyncWriteExt;
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = format!("http://{}", listener.local_addr().unwrap());
        let choice = status.cleanup.clone();
        let link = crate::talkmate_server::tests::cleanup_link(&address, status);
        let successful_cloud = replies
            .iter()
            .filter(|(path, code, _)| *path == "/v1/text" && *code == "200 OK")
            .count();
        let (tx, rx) = std::sync::mpsc::channel();
        link.on_usage(move |usage| tx.send(usage).unwrap());
        let server = tokio::spawn(async move {
            for (path, code, body) in replies {
                let (mut socket, _) = listener.accept().await.unwrap();
                let (value, _) = read_request(&mut socket, path).await;
                if path == "/v1/completions" {
                    assert_eq!(value["model"], "s1_mini");
                    assert_eq!(value["draft"], "Um, hello there");
                }
                socket.write_all(format!("HTTP/1.1 {code}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len()).as_bytes()).await.unwrap();
            }
        });
        let session = test_session(super::TextMode::Clean);
        let result = tokio::time::timeout(
            Duration::from_secs(5),
            super::cleanup_with_fallback(&link, "Um, hello there", &session, Duration::ZERO),
        )
        .await
        .unwrap();
        assert_eq!(link.status().unwrap().cleanup, choice);
        // Failed requests and local fallbacks must never add cloud usage.
        assert_eq!(rx.try_iter().count(), successful_cloud);
        tokio::time::timeout(Duration::from_secs(1), server)
            .await
            .unwrap()
            .unwrap();
        result
    }

    const LOCAL: (&str, &str, &str) = (
        "/v1/completions",
        "200 OK",
        r#"{"text":"Hello there","finish":"stop"}"#,
    );

    #[tokio::test]
    async fn quota_error_retries_only_local_and_keeps_the_cloud_choice() {
        let (processed, report) = test_cleanup(
            chat_status(true, true),
            vec![
                (
                    "/v1/text",
                    "429 Too Many Requests",
                    r#"{"error":{"problem":"usage_limit","message":"private provider message"}}"#,
                ),
                LOCAL,
            ],
        )
        .await;
        assert_eq!(processed.text, "Hello there");
        assert_eq!(
            report.primary.problem,
            Some(super::ServerProblem::UsageLimit)
        );
        let saved = serde_json::to_string(&report).unwrap();
        assert!(saved.contains("usage_limit"));
        assert!(!saved.contains("private provider message") && !saved.contains("hello"));
        let retry = report.local_retry.unwrap();
        assert_eq!(retry.model.as_deref(), Some("s1_mini"));
        assert_eq!(retry.decision, super::CleanupDecision::Cleaned);
    }

    #[tokio::test]
    async fn timeout_and_invalid_output_get_one_local_attempt() {
        for (code, body, decision) in [
            (
                "504 Gateway Timeout",
                r#"{"error":{"problem":"timeout","message":"expired"}}"#,
                super::CleanupDecision::FallbackTimeout,
            ),
            (
                "200 OK",
                r#"{"text":"<cleaned>unfinished"}"#,
                super::CleanupDecision::FallbackTruncated,
            ),
        ] {
            let (result, report) = test_cleanup(
                chat_status(true, true),
                vec![("/v1/text", code, body), LOCAL],
            )
            .await;
            assert_eq!(report.primary.decision, decision);
            assert_eq!(result.text, "Hello there");
            assert_eq!(
                report.local_retry.unwrap().decision,
                super::CleanupDecision::Cleaned
            );
        }
    }

    #[tokio::test]
    async fn unavailable_cloud_uses_local_and_reports_a_failed_local_attempt() {
        let mut status = chat_status(false, true);
        status.text = serde_json::from_value(serde_json::json!([{
            "id":"claude_api", "name":"Claude", "kind":"chat", "ready":false,
            "problem":"not_signed_in"
        }]))
        .unwrap();
        for (reply, expected, decision) in [
            (LOCAL, "Hello there", super::CleanupDecision::Cleaned),
            (
                (
                    "/v1/completions",
                    "200 OK",
                    r#"{"text":"Partial","finish":"length"}"#,
                ),
                "Um, hello there",
                super::CleanupDecision::FallbackTruncated,
            ),
        ] {
            let (result, report) = test_cleanup(status.clone(), vec![reply]).await;
            assert_eq!(result.text, expected);
            assert_eq!(
                report.primary.problem,
                Some(super::ServerProblem::NotSignedIn)
            );
            assert_eq!(report.local_retry.unwrap().decision, decision);
        }
    }

    #[tokio::test]
    async fn accepted_cloud_text_including_unchanged_text_does_not_retry() {
        let (result, report) = test_cleanup(
            chat_status(true, true),
            vec![(
                "/v1/text",
                "200 OK",
                r#"{"text":"<cleaned>Um, hello there</cleaned>"}"#,
            )],
        )
        .await;
        assert_eq!(result.text, "Um, hello there");
        assert_eq!(report.primary.decision, super::CleanupDecision::Cleaned);
        assert!(report.local_retry.is_none());
    }

    #[tokio::test]
    async fn gemini_smart_skips_the_configured_cleanup_model() {
        use crate::talkmate_server::tests::cleanup_link;
        let mut session = test_session(super::TextMode::Clean);
        session.cloud_speech = Some(super::CloudSpeech::GeminiApi);
        let link = cleanup_link("http://127.0.0.1:1", chat_status(true, true));
        let (result, report) =
            super::cleanup_with_fallback(&link, "Wednesday at three", &session, Duration::ZERO)
                .await;
        assert_eq!(result.text, "Wednesday at three");
        assert_eq!(report.primary.provider, "combined");
        assert_eq!(report.primary.decision, super::CleanupDecision::Cleaned);
        assert!(report.local_retry.is_none());
    }

    #[tokio::test]
    async fn a_spoken_request_is_cleaned_as_a_dictation_is() {
        use tokio::io::AsyncWriteExt;
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = format!("http://{}", listener.local_addr().unwrap());
        let link = crate::talkmate_server::tests::cleanup_link(&address, chat_status(true, true));
        let server = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            // The user's cleanup model cleans it, as it would a dictation.
            let (_, data) = read_request(&mut socket, "/v1/text").await;
            assert!(data.contains("make it shorter"));
            let body = r#"{"text":"<cleaned>Make it shorter.</cleaned>"}"#;
            socket.write_all(format!("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len()).as_bytes()).await.unwrap();
        });
        let mut session = test_session(super::TextMode::Clean);
        session.for_write();
        let request = tokio::time::timeout(
            Duration::from_secs(5),
            super::clean_request(&link, "Um, make it shorter", &session, Duration::ZERO),
        )
        .await
        .unwrap();
        // Normal dictation drops the last full stop with this setting.
        assert_eq!(request.as_deref(), Some("Make it shorter"));
        tokio::time::timeout(Duration::from_secs(1), server)
            .await
            .unwrap()
            .unwrap();
    }

    #[tokio::test]
    async fn a_spoken_request_follows_raw_mode_and_combined_speech_and_needs_words() {
        use crate::talkmate_server::tests::cleanup_link;
        // Nothing listens here: none of these asks a cleanup model.
        let link = cleanup_link("http://127.0.0.1:1", chat_status(true, true));
        let mut raw = test_session(super::TextMode::Raw);
        raw.for_write();
        assert_eq!(
            super::clean_request(&link, "  Um, hello  ", &raw, Duration::ZERO).await,
            Some("Um, hello".to_string())
        );
        // Combined speech heard the request already, told never to carry it out.
        let mut combined = test_session(super::TextMode::Clean);
        combined.for_write();
        combined.cloud_speech = Some(super::CloudSpeech::GeminiApi);
        assert_eq!(
            super::clean_request(&link, "Wednesday at three", &combined, Duration::ZERO).await,
            Some("Wednesday at three".to_string())
        );
        for nothing in ["", "  \n "] {
            assert_eq!(
                super::clean_request(&link, nothing, &combined, Duration::ZERO).await,
                None
            );
        }
    }

    #[tokio::test]
    async fn unavailable_cloud_without_a_download_keeps_text_and_raw_mode_stays_raw() {
        use crate::talkmate_server::tests::cleanup_link;
        let session = test_session(super::TextMode::Clean);
        let link = cleanup_link("http://127.0.0.1:1", chat_status(false, false));
        let (result, report) =
            super::cleanup_with_fallback(&link, "Um, hello", &session, Duration::ZERO).await;
        assert_eq!(result.text, "Um, hello");
        assert_eq!(report.primary.problem, Some(super::ServerProblem::NotReady));
        assert!(report.local_retry.is_none());
        let link = cleanup_link("http://127.0.0.1:1", chat_status(true, true));
        let raw = test_session(super::TextMode::Raw);
        let (_, report) =
            super::cleanup_with_fallback(&link, "Um, hello", &raw, Duration::ZERO).await;
        assert_eq!(report.primary.decision, super::CleanupDecision::RawMode);
        assert!(report.local_retry.is_none());
    }

    #[test]
    fn practice_names_the_shortcut_that_started_the_recording() {
        let start = Practice::Listening {
            binding_id: "hands_free_2",
        };
        assert_eq!(
            serde_json::to_value(start).unwrap(),
            serde_json::json!({"state": "listening", "binding_id": "hands_free_2"})
        );
    }

    #[test]
    fn practice_delivers_both_the_spoken_and_cleaned_words_to_setup() {
        let result = Practice::Result {
            said: "um bring apples and pears",
            text: "Bring:\n- Apples\n- Pears",
        };
        assert_eq!(
            serde_json::to_value(result).unwrap(),
            serde_json::json!({
                "state": "result",
                "said": "um bring apples and pears",
                "text": "Bring:\n- Apples\n- Pears",
            })
        );
    }

    #[test]
    fn completed_operation_returns_its_output() {
        let result = tauri::async_runtime::block_on(complete_unless_cancelled(
            future::ready("done"),
            || false,
        ));

        assert_eq!(result, Some("done"));
    }

    #[test]
    fn pending_operation_stops_after_cancellation() {
        let cancelled = Arc::new(AtomicBool::new(false));
        let cancelled_for_thread = Arc::clone(&cancelled);
        let cancel_thread = thread::spawn(move || {
            thread::sleep(Duration::from_millis(10));
            cancelled_for_thread.store(true, Ordering::Release);
        });

        let result = tauri::async_runtime::block_on(complete_unless_cancelled(
            future::pending::<()>(),
            || cancelled.load(Ordering::Acquire),
        ));

        cancel_thread.join().unwrap();
        assert_eq!(result, None);
    }

    #[test]
    fn cancellation_before_polling_skips_even_a_ready_operation() {
        let generation = AtomicU64::new(0);
        let retry_generation = generation.load(Ordering::Acquire);
        generation.fetch_add(1, Ordering::AcqRel);

        let result = tauri::async_runtime::block_on(complete_unless_cancelled(
            future::ready("prepared"),
            || generation.load(Ordering::Acquire) != retry_generation,
        ));
        assert_eq!(result, None);
    }

    #[test]
    fn cancellation_during_the_final_poll_discards_the_result() {
        let cancelled = AtomicBool::new(false);
        let preparation = async {
            cancelled.store(true, Ordering::Release);
            "prepared"
        };
        let result = tauri::async_runtime::block_on(complete_unless_cancelled(preparation, || {
            cancelled.load(Ordering::Acquire)
        }));
        assert_eq!(result, None);
    }

    #[test]
    fn a_new_recording_supersedes_retry_even_after_it_stops() {
        let store = super::RecoverableDictationStore::default();
        let samples = Arc::new(vec![1.0]);
        for (current, recording) in [(8, true), (9, false)] {
            store.replace(samples.clone(), test_session(super::TextMode::Raw));
            let failed = store.take().unwrap();
            assert!(super::retry_samples(failed, &store, 8, current, recording).is_none());
            let held = store
                .take_unsaved()
                .expect("the unsaved recording must survive");
            let resumed = super::retry_samples(held, &store, 10, 10, false).unwrap();
            assert!(Arc::ptr_eq(&samples, &resumed));
            assert!(!store.has_unsaved());
        }
        let mut saved = test_session(super::TextMode::Raw);
        saved.history_entry_id = Some(1);
        store.replace(samples, saved);
        assert!(super::retry_samples(store.take().unwrap(), &store, 8, 9, false).is_none());
        assert!(store.take_unsaved().is_none());
    }

    #[test]
    fn retry_cannot_send_when_only_the_screenshots_were_saved() {
        let store = super::RecoverableDictationStore::default();
        let shot = super::Screenshot {
            id: "s1".into(),
            number: 1,
            path: String::new(),
        };
        for (id, shots, may_send) in [
            (None, std::slice::from_ref(&shot), false),
            (Some(1), std::slice::from_ref(&shot), true),
            (None, &[][..], true),
        ] {
            let mut session = test_session(super::TextMode::Raw);
            session.draw = true;
            session.send_after_paste = true;
            session.history_entry_id = id;
            store.replace(Arc::new(vec![1.0]), super::for_retry(session, shots));
            let failed = store.take().unwrap();
            let mut retry = test_session(super::TextMode::Raw);
            retry.send_after_paste = true;
            super::resume_recording(&mut retry, &failed.session);
            assert_eq!(retry.send_after_paste, may_send);
        }
    }

    #[test]
    fn repeated_retries_keep_the_ending_phrase_and_never_send_after_a_lost_shot() {
        let store = super::RecoverableDictationStore::default();
        let mut session = test_session(super::TextMode::Raw);
        session.draw = true;
        session.send_after_paste = false;
        session.stop_phrase =
            crate::stop_phrase::StopPhraseWatch::new(&crate::settings::AppSettings {
                stop_phrase_enabled: true,
                stop_phrase: "over and out".into(),
                ..Default::default()
            });
        session.stop_phrase.as_ref().unwrap().mark_ended();
        for _ in 0..2 {
            store.replace(Arc::new(vec![1.0]), session);
            let failed = store.take().unwrap();
            session = test_session(super::TextMode::Raw);
            session.send_after_paste = true;
            super::resume_recording(&mut session, &failed.session);
            assert!(!session.send_after_paste);
            assert_eq!(
                session
                    .stop_phrase
                    .as_ref()
                    .unwrap()
                    .strip("Ship Friday. Over and out.".into()),
                "Ship Friday."
            );
        }
        let mut fresh = test_session(super::TextMode::Raw);
        fresh.send_after_paste = true;
        session.send_after_paste = true;
        super::resume_recording(&mut fresh, &session);
        assert!(fresh.send_after_paste);
    }

    #[test]
    fn cleanup_deadline_has_a_four_second_floor() {
        assert_eq!(
            cleanup_timeout(Duration::from_secs(10)),
            Duration::from_secs(4)
        );
    }

    #[test]
    fn cleanup_deadline_scales_with_long_dictations() {
        assert_eq!(
            cleanup_timeout(Duration::from_secs(100)),
            Duration::from_secs(8)
        );
        assert_eq!(
            cleanup_timeout(Duration::from_secs(120)),
            Duration::from_millis(9_600)
        );
    }

    #[test]
    fn screen_image_upload_rechecks_current_consent_at_submission() {
        let mut session = test_session(super::TextMode::Clean);
        session.conversation = Some("context".into());
        session.screen_image = Some("data:image/png;base64,AAAA".into());
        let mut settings = crate::settings::AppSettings {
            screen_vocabulary: true,
            realtime_screen_image: true,
            write_screen_text: Some(true),
            ..Default::default()
        };
        assert!(super::screen_image_permitted(&session, &settings));

        // Turning off picture sharing blocks upload even if a picture was captured.
        settings.realtime_screen_image = false;
        assert!(!super::screen_image_permitted(&session, &settings));
        settings.realtime_screen_image = true;

        // Turning off Context awareness also blocks upload.
        settings.screen_vocabulary = false;
        assert!(!super::screen_image_permitted(&session, &settings));
        settings.screen_vocabulary = true;

        // Paired mode never uploads screen images.
        session.cloud.paired = true;
        assert!(!super::screen_image_permitted(&session, &settings));
        session.cloud.paired = false;

        // Write for me requires write_screen_text consent too.
        session.write = true;
        assert!(super::screen_image_permitted(&session, &settings));
        settings.write_screen_text = Some(false);
        assert!(!super::screen_image_permitted(&session, &settings));
    }

    #[test]
    fn disabling_context_awareness_or_write_screen_text_strips_screen_data_from_prompt() {
        let mut session = test_session(super::TextMode::Clean);
        session
            .recognition_vocabulary
            .push(talkmate_core::recognition::RecognitionTerm::new("TalkMate"));
        session.conversation = Some("Priyanka: is Kubernetes ready?".into());
        session
            .recognition_vocabulary
            .push(talkmate_core::recognition::RecognitionTerm {
                shown: true,
                ..talkmate_core::recognition::RecognitionTerm::new("Kubernetes")
            });
        session.insertion_snapshot = Some(crate::insertion::FocusedInsertionSnapshot {
            target_identifier: crate::insertion::FocusedTextTargetIdentifier {
                process_identifier: 12,
                element_identifier: vec![1],
            },
            selection: None,
            context: Some(talkmate_core::FocusedTextContext {
                text_before_cursor: "Draft for Priyanka: ".into(),
                selected_text: String::new(),
                text_after_cursor: String::new(),
            }),
            secure: false,
            numeric: None,
            unverified: false,
            destination: None,
        });
        session.screen_image = Some("data:image/png;base64,AAAA".into());

        // With Context awareness off, prompt omits conversation, cursor text, screen hints, and image.
        let off = crate::settings::AppSettings {
            screen_vocabulary: false,
            realtime_screen_image: true,
            ..Default::default()
        };
        let sanitized = super::apply_current_context_consent(&session, &off);
        assert!(sanitized.conversation.is_none());
        assert!(sanitized.screen_image.is_none());
        assert!(sanitized.model_cursor().is_none());
        assert_eq!(sanitized.spellings(), ["TalkMate"]);
        let prompt = super::audio_speech_instructions(&sanitized, false);
        assert!(!prompt.contains("Kubernetes"));
        assert!(!prompt.contains("Priyanka"));
        assert!(!prompt.contains("<conversation>"));
        assert!(!prompt.contains("<document>"));
        assert!(prompt.contains("TalkMate"));

        // Same for Write for me when write_screen_text is disabled mid-recording.
        let mut write_session = session.clone();
        write_session.write = true;
        let write_off = crate::settings::AppSettings {
            screen_vocabulary: true,
            write_screen_text: Some(false),
            realtime_screen_image: true,
            ..Default::default()
        };
        let sanitized_write = super::apply_current_context_consent(&write_session, &write_off);
        let write_prompt = super::audio_speech_instructions(&sanitized_write, false);
        assert!(!write_prompt.contains("Kubernetes"));
        assert!(!write_prompt.contains("Priyanka"));
        assert!(!write_prompt.contains("<conversation>"));
        assert!(!write_prompt.contains("<document>"));
        assert!(sanitized_write.screen_image.is_none());
    }

    #[test]
    fn audio_speech_instructions_include_selected_cloud_languages() {
        let mut session = test_session(super::TextMode::Clean);
        session.cloud_languages = vec!["yue".into(), "en".into()];
        let instructions = super::audio_speech_instructions(&session, false);
        assert!(instructions.contains("Expected spoken language(s) (ISO codes): [\"yue\",\"en\"]"));
    }
}
