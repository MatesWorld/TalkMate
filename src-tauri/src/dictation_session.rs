use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use crate::asr::DictationLanguage;
use crate::audio_toolkit::audio::SpeechRanges;
use crate::cleanup::{Styling, TextMode};
use crate::insertion::{window_text, FocusedInsertionSnapshot};
use crate::settings::AppSettings;
use crate::stores::{PersonalVocabularyEntry, TalkMateStores, VoiceShortcut};
use crate::talkmate_server::Selection;
use talkmate_core::cleanup::practice::PracticeRound;
use talkmate_core::recognition::{recognition_vocabulary, RecognitionTerm};
use talkmate_core::vocabulary::screen::{context_terms, conversation_excerpt, MAXIMUM_TERMS};

/// User data captured when recording starts, with what the start reads from
/// the screen. A settings edit made during a dictation only affects the next
/// dictation.
#[derive(Clone)]
pub struct DictationSession {
    pub history_entry_id: Option<i64>,
    /// Setup renders its own result. Never paste it into a different app.
    pub practice: Option<PracticeRound>,
    pub mode: TextMode,
    /// The writing style and layout, from the place the dictation goes
    /// when Automatic styling found it.
    pub styling: Styling,
    /// The languages the user dictates in; cleanup skips other languages.
    pub languages: Vec<DictationLanguage>,
    /// Raw ISO language hints for cloud speech APIs (unfiltered by local model
    /// capabilities; empty when auto-detect is on).
    pub cloud_languages: Vec<String>,
    pub vocabulary: Vec<PersonalVocabularyEntry>,
    pub voice_shortcuts: Vec<VoiceShortcut>,
    pub recognition_vocabulary: Vec<RecognitionTerm>,
    /// Subset of `shown` terms borrowed from the previous dictation in the
    /// same Slack/editor app, so late active-window terms always take priority.
    pub(crate) reused_hints: Vec<RecognitionTerm>,
    /// None keeps all surrounding text on this device, including the
    /// cursor text used for spacing and capitalization.
    pub(crate) conversation: Option<String>,
    /// In-memory PNG data URI of the active window for multimodal speech
    /// (`GPT-Realtime-2.1`), populated only while `conversation` is allowed.
    /// Never saved to History, logs, or Retry.
    pub(crate) screen_image: Option<String>,
    /// Keeps the dictation's final full stop instead of dropping it.
    pub end_with_full_stop: bool,
    /// Writes spoken numbers, punctuation, symbols and line breaks as text.
    pub spoken_formatting: bool,
    pub cloud_speech: Option<crate::settings::CloudSpeech>,
    pub cloud: crate::server_status::CloudSettings,
    pub(crate) api_stream: Option<Arc<crate::live_api::LiveApi>>,
    /// The Stop Phrase, when it is on: it ends a hands-free dictation, and
    /// leaves the transcript of a dictation it ended.
    pub stop_phrase: Option<Arc<crate::stop_phrase::StopPhraseWatch>>,
    pub insertion_snapshot: Option<FocusedInsertionSnapshot>,
    /// Windows of this dictation already transcribed while it was recorded.
    pub(crate) live_transcription: Option<Arc<crate::live_transcription::LiveTranscription>>,
    /// Model turns of this dictation's cleanup already done while it was
    /// recorded. Shared across clones.
    pub(crate) cleaned_ahead: Arc<talkmate_core::cleanup::FinishedTurns>,
    /// Where the VAD heard speech in this dictation's recording; unknown
    /// until the recording stops.
    pub speech: SpeechRanges,
    /// The server had not said what the user chose when the dictation
    /// started, so its speech model, styling and languages are read once the
    /// models are ready. Nothing is transcribed before then.
    pub choices_pending: bool,
    /// The Draw shortcut can take screenshots in this recording, so its
    /// words are timed to place them.
    pub draw: bool,
    /// The field focused when the user finished drawing and dictating.
    /// Keep the start snapshot separate for styling and cleanup.
    pub draw_target: Option<crate::insertion::FocusedTextTargetIdentifier>,
    /// Presses the send key after the paste: Auto-send is on, or the Paste
    /// and send shortcut ended this dictation.
    pub send_after_paste: bool,
    /// The recording is a Write for me request, not a dictation: what was
    /// said is never pasted, sent or saved to History. It goes to the
    /// Write for me preview instead.
    pub write: bool,
    /// Shared across clones and live background tasks so a Write for me
    /// promotion stays visible even after the recording is removed on stop.
    pub(crate) promoted_to_write: Arc<AtomicBool>,
    /// Shared across clones and live background tasks so revoking screen
    /// consent stays visible even after the recording is removed on stop.
    pub(crate) screen_revoked: Arc<AtomicBool>,
}

impl DictationSession {
    /// `mode` comes from the shortcut or the dictation being retried, the
    /// writing style and languages from the server's `selection`, and the
    /// rest of the session's choices from `settings`. The style is that of
    /// Everything else until the place the dictation goes is known.
    pub fn capture(
        stores: &TalkMateStores,
        mode: TextMode,
        settings: &AppSettings,
        selection: &Selection,
    ) -> Self {
        let vocabulary = stores.vocabulary_entries();
        let voice_shortcuts = stores.voice_shortcuts();
        // Recognition guidance improves what the speech model hears; it is
        // independent from AI Text Cleanup and therefore applies in Raw mode.
        let recognition_vocabulary = recognition_vocabulary(&vocabulary, &voice_shortcuts);
        Self {
            history_entry_id: None,
            practice: None,
            mode,
            styling: selection.styling(None),
            languages: selection.spoken_languages(),
            cloud_languages: selection.cloud_languages.clone(),
            vocabulary,
            voice_shortcuts,
            recognition_vocabulary,
            reused_hints: Vec::new(),
            conversation: settings.screen_vocabulary.then(String::new),
            screen_image: None,
            end_with_full_stop: settings.end_with_full_stop,
            spoken_formatting: settings.spoken_formatting,
            cloud_speech: selection.cloud.route(settings.cloud_speech),
            cloud: selection.cloud.clone(),
            api_stream: None,
            stop_phrase: crate::stop_phrase::StopPhraseWatch::new(settings),
            insertion_snapshot: None,
            live_transcription: None,
            cleaned_ahead: Arc::default(),
            speech: SpeechRanges::UNKNOWN,
            choices_pending: false,
            draw: false,
            draw_target: None,
            send_after_paste: settings.auto_submit,
            write: false,
            promoted_to_write: Arc::new(AtomicBool::new(false)),
            screen_revoked: Arc::new(AtomicBool::new(!settings.screen_vocabulary)),
        }
    }

    /// Turns this session into a Write for me request. Its result is only
    /// shown, so nothing may press send, and setup's practice and the Stop
    /// Phrase are for dictations.
    pub fn for_write(&mut self) {
        self.write = true;
        self.promoted_to_write.store(true, Ordering::Release);
        self.draw = false;
        self.draw_target = None;
        self.send_after_paste = false;
        self.practice = None;
        self.stop_phrase = None;
    }

    /// A dictation can have read window text before it became a request.
    /// Keep saved vocabulary, but drop hints contributed by that window.
    pub fn omit_window_text(&mut self) {
        self.screen_revoked.store(true, Ordering::Release);
        self.conversation = None;
        self.screen_image = None;
        self.recognition_vocabulary.retain(|term| !term.shown);
        self.reused_hints.clear();
        // Its prompts may hold the text around the cursor.
        self.cleaned_ahead = Arc::default();
    }

    /// Takes the server's `selection` as it is now, for a dictation started
    /// before the server said what the user chose. The place the dictation
    /// goes was not read then, as Automatic styling may be off: it is
    /// styled as Everything else.
    pub fn read_pending_choices(&mut self, selection: &Selection) {
        if !std::mem::take(&mut self.choices_pending) {
            return;
        }
        self.select_styling(selection);
        self.languages = selection.spoken_languages();
        self.cloud_languages = selection.cloud_languages.clone();
        self.cloud = selection.cloud.clone();
        self.cloud_speech = self.cloud.route(self.cloud_speech);
    }

    pub fn select_styling(&mut self, selection: &Selection) {
        self.styling = match self.practice {
            Some(round) => round.styling(&selection.styles),
            None => selection.styling(
                self.insertion_snapshot
                    .as_ref()
                    .and_then(|snapshot| snapshot.destination.as_ref()),
            ),
        };
    }

    /// The focused field is also read for mechanical paste formatting.
    /// Only this separate, permission-checked view may go to a model.
    pub fn model_cursor(&self) -> Option<crate::cleanup::CursorCleanupContext> {
        self.conversation.as_ref()?;
        self.model_field()
            .and_then(crate::cleanup::ContextualCleanup::window)
    }

    fn model_field(&self) -> Option<&talkmate_core::FocusedTextContext> {
        self.cursor_text().filter(|field| {
            !talkmate_core::vocabulary::screen::omit_cursor(
                &field.text_before_cursor,
                &field.text_after_cursor,
            )
        })
    }

    /// Use the same target for the cursor, the window and any later OCR.
    /// A missing or protected target leaves just the saved vocabulary.
    pub fn read_context(
        &mut self,
        window: Option<window_text::WindowText>,
    ) -> Option<window_text::PendingRead> {
        self.conversation.as_ref()?;
        let allowed = self.practice.is_none()
            && self.insertion_snapshot.as_ref().is_some_and(|snapshot| {
                !snapshot.secure
                    && snapshot.numeric.is_none()
                    && snapshot.target_identifier.process_identifier != std::process::id()
                    && window_text::context_allowed(snapshot.destination.as_ref())
                    && !snapshot.context.as_ref().is_some_and(|context| {
                        talkmate_core::vocabulary::screen::private_context(
                            &context.text_before_cursor,
                            &context.selected_text,
                            &context.text_after_cursor,
                        )
                    })
            });
        if !allowed {
            self.conversation = None;
            return None;
        }
        let snapshot = self.insertion_snapshot.as_ref()?;
        let target = &snapshot.target_identifier;
        // Require a verified, readable focused field before authorizing raw
        // active-window pixels to be sent to a cloud model.
        let allow_image = snapshot.context.is_some();
        let nearby = self.nearby_text();
        let read = window.and_then(|read| read.finish_for(target, &nearby, allow_image));
        self.add_window_text(&nearby, read.as_ref().map_or("", |(text, _)| text));
        read.map(|(_, pending)| pending)
    }

    fn nearby_text(&self) -> String {
        self.model_field()
            .map(|c| format!("{}\n{}", c.text_before_cursor, c.text_after_cursor))
            .unwrap_or_default()
    }

    fn add_window_text(&mut self, nearby: &str, text: &str) {
        if self.conversation.is_none() {
            return;
        }
        let room = MAXIMUM_TERMS.saturating_sub(self.screen_hints().count());
        if room > 0 {
            let shown = context_terms(nearby, text, &self.recognition_vocabulary);
            self.recognition_vocabulary
                .extend(shown.into_iter().take(room));
        }
        self.conversation = Some(conversation_excerpt(nearby, text));
    }

    /// A late hint can only fill an empty spot. Earlier hints and saved
    /// misspellings keep priority, and the model's prompt stays bounded.
    fn add_hints(&mut self, hints: Vec<RecognitionTerm>) -> Vec<RecognitionTerm> {
        let current = &mut self.recognition_vocabulary;
        let used = current.iter().filter(|term| term.shown).count();
        let mut taken: std::collections::HashSet<_> = current
            .iter()
            .flat_map(|term| std::iter::once(&term.text).chain(&term.aliases))
            .map(|text| text.to_lowercase())
            .collect();
        let added: Vec<_> = hints
            .into_iter()
            .filter(|hint| taken.insert(hint.text.to_lowercase()))
            .take(MAXIMUM_TERMS.saturating_sub(used))
            .collect();
        current.extend(added.iter().cloned());
        added
    }

    /// The text around the cursor when the dictation started, unless the
    /// field is secure or could not be read.
    pub fn cursor_text(&self) -> Option<&talkmate_core::FocusedTextContext> {
        self.insertion_snapshot
            .as_ref()
            .filter(|snapshot| self.practice.is_none() && !snapshot.secure)
            .and_then(|snapshot| snapshot.context.as_ref())
    }

    /// The style and layout this dictation is written in, for both preparation
    /// and cleanup. The email layout shapes a whole message, so it only goes
    /// into a field known to be empty: one whose text could not be read may
    /// hold a draft.
    pub fn cleanup_styling(&self) -> Styling {
        let empty_field = self.cursor_text().is_some_and(|context| {
            context.text_before_cursor.trim().is_empty()
                && context.text_after_cursor.trim().is_empty()
        });
        if self.practice.is_some() || empty_field {
            self.styling
        } else {
            Styling {
                format: talkmate_core::WritingFormat::General,
                ..self.styling
            }
        }
    }

    /// The phrases nothing downstream may rewrite: Personal Vocabulary terms
    /// and Voice Shortcut abbreviations alike. AI Text Cleanup masks them so
    /// the model cannot recase or repunctuate them — an abbreviation cleanup
    /// reworded would no longer match at expansion, silently dropping the
    /// shortcut. Insertion formatting is mechanical only (spacing and
    /// deduplication of punctuation beside the cursor) and never recases.
    ///
    /// This list is prepared before speech is heard. The final cleanup can
    /// also protect names that the recognizer actually heard.
    pub fn protected_terms(&self) -> Vec<String> {
        self.recognition_vocabulary
            .iter()
            .filter(|term| !term.shown)
            .map(|term| term.text.clone())
            .collect()
    }

    /// Screen spellings can guide chat even when recognition missed them.
    pub fn screen_hints(&self) -> impl Iterator<Item = &String> {
        self.recognition_vocabulary
            .iter()
            .filter(|term| term.shown)
            .map(|term| &term.text)
    }

    /// Every spelling the speech step is given: the saved terms, then the
    /// terms the window shows.
    pub fn spellings(&self) -> Vec<String> {
        self.recognition_vocabulary
            .iter()
            .map(|term| term.text.clone())
            .collect()
    }
}

/// Sessions are keyed by shortcut binding because the audio recorder uses the
/// same stable key. Taking a session at stop also prevents stale reuse.
#[derive(Default)]
pub struct DictationSessionStore {
    sessions: Mutex<HashMap<String, Recording>>,
    recent: Mutex<Option<RecentTerms>>,
}

/// Reuse only spelling hints from the preceding dictation in the same
/// Slack app or editor. Never cache message text, pictures or drafts.
struct RecentTerms {
    process: u32,
    place: String,
    at: Instant,
    terms: Vec<RecognitionTerm>,
}

struct Recording {
    session: DictationSession,
    pending: Option<window_text::PendingRead>,
    allow_screen_image: bool,
}

#[derive(Clone)]
pub struct RecoverableDictation {
    pub samples: Arc<Vec<f32>>,
    pub session: DictationSession,
}

impl RecoverableDictation {
    /// Its recording is not in History, so this is all that is left of it.
    pub(crate) fn unsaved(&self) -> bool {
        self.session.history_entry_id.is_none()
    }
}

/// The latest failed attempt, for its toast. A new dictation, success,
/// dismissal, cancellation, or retry consumes it.
#[derive(Default)]
pub struct RecoverableDictationStore {
    attempts: Mutex<FailedAttempts>,
}

#[derive(Default)]
struct FailedAttempts {
    latest: Option<RecoverableDictation>,
    /// One recording that could not be saved, kept while a newer dictation
    /// takes its toast's place.
    held: Option<RecoverableDictation>,
}

impl RecoverableDictationStore {
    pub fn replace(&self, samples: Arc<Vec<f32>>, mut session: DictationSession) {
        // Retry needs the original paste target, never the conversation.
        session.omit_window_text();
        if let Some(snapshot) = &mut session.insertion_snapshot {
            snapshot.context = None;
        }
        session.live_transcription = None;
        let mut attempts = self.attempts();
        let previous = attempts
            .latest
            .replace(RecoverableDictation { samples, session });
        if let Some(previous) = previous.filter(RecoverableDictation::unsaved) {
            attempts.held = Some(previous);
        }
    }

    fn attempts(&self) -> std::sync::MutexGuard<'_, FailedAttempts> {
        self.attempts
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    pub fn take(&self) -> Option<RecoverableDictation> {
        self.attempts().latest.take()
    }

    /// A new dictation starts: lets go of what is in History, and hands over
    /// the recordings that are not, oldest first, to be saved after all.
    pub fn supersede(&self) -> Vec<RecoverableDictation> {
        let mut attempts = self.attempts();
        let (held, latest) = (attempts.held.take(), attempts.latest.take());
        held.into_iter()
            .chain(latest)
            .filter(RecoverableDictation::unsaved)
            .collect()
    }

    /// Keeps a recording that could still not be saved until its toast can
    /// show again. Only the last one, so memory stays bounded. False when
    /// that drops an older one.
    pub fn hold(&self, failed: RecoverableDictation) -> bool {
        self.attempts().held.replace(failed).is_none()
    }

    pub fn has_unsaved(&self) -> bool {
        let attempts = self.attempts();
        attempts.held.is_some()
            || attempts
                .latest
                .as_ref()
                .is_some_and(RecoverableDictation::unsaved)
    }

    /// A recording that is not in History, to show its toast again.
    pub fn take_unsaved(&self) -> Option<RecoverableDictation> {
        let mut attempts = self.attempts();
        if attempts
            .latest
            .as_ref()
            .is_some_and(RecoverableDictation::unsaved)
        {
            return attempts.latest.take();
        }
        attempts.held.take()
    }

    pub fn clear(&self) {
        self.take();
    }

    /// Lets go of a failed attempt whose recording is in History. False when
    /// one that was never saved stays.
    pub fn clear_saved(&self) -> bool {
        let mut attempts = self.attempts();
        if attempts
            .latest
            .as_ref()
            .is_some_and(RecoverableDictation::unsaved)
        {
            return false;
        }
        attempts.latest = None;
        true
    }
}

impl DictationSessionStore {
    /// Only live recordings remain here. Stop takes the session for cleanup.
    pub fn recording_practice(&self) -> bool {
        self.sessions
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .values()
            .any(|recording| recording.session.practice.is_some())
    }

    /// Forgets cached recent terms AND strips window text, cursor context,
    /// screen hints, pending reads, and screen images from every active
    /// recording when Context awareness is turned off.
    pub fn forget_context(&self) {
        *self.recent.lock().unwrap_or_else(|e| e.into_inner()) = None;
        let mut sessions = self
            .sessions
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        for recording in sessions.values_mut() {
            recording.session.omit_window_text();
            recording.pending = None;
            recording.allow_screen_image = false;
        }
    }

    /// Revokes any pending or captured active-window image across all active
    /// recordings (for example when the user disables picture sharing while a
    /// recording is in progress).
    pub fn forget_screen_images(&self) {
        let mut sessions = self
            .sessions
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        for recording in sessions.values_mut() {
            recording.session.screen_image = None;
            recording.allow_screen_image = false;
        }
    }

    /// Revokes window text, cursor context, screen hints, pending reads, and
    /// active-window images on active Write for me recordings when Write
    /// screen text is disabled.
    pub fn forget_write_window_context(&self) {
        let mut sessions = self
            .sessions
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        for recording in sessions.values_mut() {
            if recording.session.write {
                recording.session.omit_window_text();
                recording.pending = None;
                recording.allow_screen_image = false;
            }
        }
    }

    pub fn reuse_terms(&self, session: &mut DictationSession) {
        let mut recent = self.recent.lock().unwrap_or_else(|e| e.into_inner());
        let previous = recent.take();
        let Some((process, place, slack)) = reusable_place(session) else {
            return;
        };
        let terms = reusable_terms(session, slack);
        *recent = Some(RecentTerms {
            process,
            place: place.clone(),
            at: Instant::now(),
            terms,
        });
        if let Some(previous) = previous.filter(|last| {
            last.process == process
                && last.place == place
                && last.at.elapsed() < Duration::from_secs(300)
        }) {
            session.reused_hints = session.add_hints(previous.terms);
        }
    }

    /// Updates cached terms from late window text/OCR only while `recent` still
    /// belongs to this same recording (so `forget_context()` is never undone).
    fn refresh_recent(&self, session: &DictationSession) {
        let Some((process, place, slack)) = reusable_place(session) else {
            return;
        };
        let mut recent = self.recent.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(entry) = recent
            .as_mut()
            .filter(|last| last.process == process && last.place == place)
        {
            entry.at = Instant::now();
            entry.terms = reusable_terms(session, slack);
        }
    }

    pub fn clear(&self) {
        self.sessions
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clear();
    }

    pub fn begin(
        &self,
        binding_id: impl Into<String>,
        session: DictationSession,
        pending: Option<window_text::PendingRead>,
    ) {
        self.sessions
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .insert(
                binding_id.into(),
                Recording {
                    session,
                    pending,
                    allow_screen_image: true,
                },
            );
    }

    /// The Paste and send shortcut ends the dictation recording under
    /// `binding_id`. False when that dictation is already ending: its
    /// session was taken, so a second press must not end it again.
    pub fn send_after_paste(&self, binding_id: &str) -> bool {
        let mut sessions = self
            .sessions
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        let Some(recording) = sessions
            .get_mut(binding_id)
            .filter(|recording| !recording.session.write)
        else {
            return false;
        };
        recording.session.send_after_paste = true;
        true
    }

    /// A copy of the dictation recording under `binding_id`, while it
    /// records: `None` once it ends or is cancelled.
    pub fn recording(&self, binding_id: &str) -> Option<DictationSession> {
        self.sessions
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .get(binding_id)
            .map(|recording| recording.session.clone())
    }

    pub fn take(&self, binding_id: &str) -> Option<DictationSession> {
        let Recording {
            mut session,
            pending,
            allow_screen_image,
        } = self
            .sessions
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .remove(binding_id)?;
        if !allow_screen_image {
            session.screen_image = None;
        }
        let Some(pending) = pending.filter(|_| session.conversation.is_some()) else {
            return Some(session);
        };
        let late_text = session
            .insertion_snapshot
            .as_ref()
            .and_then(|snapshot| pending.try_text(&snapshot.target_identifier));
        let late_ocr = pending.try_ocr();
        if late_text.is_some() || late_ocr.is_some() {
            let reused = std::mem::take(&mut session.reused_hints);
            if let Some(text) = late_text {
                // Rebuild active-window terms and excerpt from the full read so
                // reused hints from an earlier dictation never crowd them out.
                session.recognition_vocabulary.retain(|term| !term.shown);
                session.add_window_text(&session.nearby_text(), &text);
            } else if !reused.is_empty() {
                let borrowed: std::collections::HashSet<_> =
                    reused.iter().map(|term| term.text.to_lowercase()).collect();
                session
                    .recognition_vocabulary
                    .retain(|term| !(term.shown && borrowed.contains(&term.text.to_lowercase())));
            }
            if let Some(result) = late_ocr {
                session.add_hints(result.terms);
                if let Some(conversation) = &mut session.conversation {
                    talkmate_core::vocabulary::screen::append_excerpt(
                        conversation,
                        &result.excerpt,
                    );
                    if allow_screen_image && result.image.is_some() {
                        session.screen_image = result.image;
                    }
                }
            }
            // Refresh cached terms with the current window's final merged terms
            // before refilling remaining capacity with reused hints.
            self.refresh_recent(&session);
            session.reused_hints = session.add_hints(reused);
        }
        Some(session)
    }

    /// Move the same recording to a new shortcut. Discard late window
    /// hints if the request no longer has permission to use window text.
    pub fn rekey(&self, from: &str, to: &str, mut session: DictationSession) -> bool {
        let mut sessions = self
            .sessions
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        if sessions.contains_key(to) {
            return false;
        }
        let Some(mut recording) = sessions.remove(from) else {
            return false;
        };
        if session.conversation.is_none() {
            recording.pending = None;
        }
        if !recording.allow_screen_image {
            session.screen_image = None;
        }
        recording.session = session;
        sessions.insert(to.to_string(), recording);
        true
    }

    pub fn discard(&self, binding_id: &str) {
        self.sessions
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(binding_id);
    }
}

fn reusable_place(session: &DictationSession) -> Option<(u32, String, bool)> {
    let snapshot = session.insertion_snapshot.as_ref()?;
    if session.conversation.is_none() || snapshot.secure {
        return None;
    }
    let destination = snapshot.destination.as_ref()?;
    let place = &destination.website.as_ref().unwrap_or(&destination.app).id;
    let slack = matches!(
        place.as_str(),
        "app:slack.exe" | "app:com.tinyspeck.slackmacgap" | "site:slack.com"
    ) || place.starts_with("site:") && place.ends_with(".slack.com");
    let editor = matches!(
        place.as_str(),
        "app:code.exe"
            | "app:com.microsoft.vscode"
            | "app:cursor.exe"
            | "app:com.todesktop.230313mzl4w4u92"
            | "app:com.apple.dt.xcode"
            | "app:zed.exe"
            | "app:dev.zed.zed"
    );
    (slack || editor).then(|| {
        (
            snapshot.target_identifier.process_identifier,
            place.clone(),
            slack,
        )
    })
}

fn reusable_terms(session: &DictationSession, slack: bool) -> Vec<RecognitionTerm> {
    session
        .recognition_vocabulary
        .iter()
        .filter(|term| term.shown && (slack || term.text.contains('.')))
        .cloned()
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_write_request_never_presses_send() {
        let store = DictationSessionStore::default();
        let temporary = tempfile::tempdir().unwrap();
        let stores = TalkMateStores::load(temporary.path());
        let settings = AppSettings {
            auto_submit: true,
            stop_phrase_enabled: true,
            ..Default::default()
        };
        let mut session =
            DictationSession::capture(&stores, TextMode::Clean, &settings, &Selection::default());
        assert!(session.send_after_paste);
        session.draw = true;
        session.for_write();
        assert!(session.write && !session.send_after_paste && !session.draw);
        assert!(session.stop_phrase.is_none());
        store.begin("write_for_me", session, None);
        // The Paste and send shortcut cannot mark it either.
        assert!(!store.send_after_paste("write_for_me"));
        assert!(!store.take("write_for_me").unwrap().send_after_paste);
    }

    #[test]
    fn a_dictation_that_becomes_a_request_goes_on_as_one_session() {
        let store = DictationSessionStore::default();
        let temporary = tempfile::tempdir().unwrap();
        let stores = TalkMateStores::load(temporary.path());
        let settings = AppSettings {
            auto_submit: true,
            ..Default::default()
        };
        let mut session =
            DictationSession::capture(&stores, TextMode::Clean, &settings, &Selection::default());
        session.draw = true;
        session.add_window_text("", "Priyanka: is Kubernetes ready?");
        assert!(!session.spellings().is_empty());
        store.begin("push_to_talk", session, None);
        let mut request = store.recording("push_to_talk").unwrap();
        request.for_write();
        request.omit_window_text();
        assert!(!store.rekey("hands_free", "write_for_me", request.clone()));
        assert!(store.rekey("push_to_talk", "write_for_me", request));
        // The dictation is gone: its read-ahead and Paste and send find
        // nothing, and the request is taken once, when it stops.
        assert!(store.recording("push_to_talk").is_none());
        assert!(!store.send_after_paste("push_to_talk"));
        let taken = store.take("write_for_me").unwrap();
        assert!(taken.write && !taken.send_after_paste && !taken.draw);
        assert!(taken.conversation.is_none() && taken.spellings().is_empty());
        assert!(store.take("write_for_me").is_none());
    }

    fn raw_session() -> DictationSession {
        DictationSession {
            history_entry_id: None,
            practice: None,
            mode: TextMode::Raw,
            styling: Styling::default(),
            languages: vec![DictationLanguage::En],
            cloud_languages: Vec::new(),
            vocabulary: Vec::new(),
            voice_shortcuts: Vec::new(),
            recognition_vocabulary: Vec::new(),
            reused_hints: Vec::new(),
            conversation: None,
            screen_image: None,
            end_with_full_stop: false,
            spoken_formatting: false,
            cloud_speech: None,
            cloud: Default::default(),
            api_stream: None,
            stop_phrase: None,
            insertion_snapshot: None,
            live_transcription: None,
            cleaned_ahead: Arc::default(),
            speech: SpeechRanges::UNKNOWN,
            choices_pending: false,
            draw: false,
            draw_target: None,
            send_after_paste: false,
            write: false,
            promoted_to_write: Arc::new(AtomicBool::new(false)),
            screen_revoked: Arc::new(AtomicBool::new(false)),
        }
    }

    #[test]
    fn taking_a_session_consumes_it() {
        let store = DictationSessionStore::default();
        let session = raw_session();
        store.begin("dictate", session, None);
        assert!(!store.recording_practice());
        // Paste and send marks only the dictation that records.
        assert!(!store.send_after_paste("another"));
        assert!(store.send_after_paste("dictate"));

        let mut session = store.take("dictate").unwrap();
        assert!(session.send_after_paste);
        session.practice = Some(PracticeRound::Question);
        store.begin("dictate", session, None);
        assert!(store.recording_practice());
        store.discard("dictate");
        assert!(!store.recording_practice());
        assert!(store.take("dictate").is_none());
        // Its session is taken: a second press finds nothing to end.
        assert!(!store.send_after_paste("dictate"));
    }

    #[test]
    fn a_dictation_that_can_draw_still_sends() {
        let temporary = tempfile::tempdir().unwrap();
        let stores = TalkMateStores::load(temporary.path());
        for auto_submit in [false, true] {
            let settings = AppSettings {
                auto_submit,
                ..Default::default()
            };
            let mut session = DictationSession::capture(
                &stores,
                TextMode::Clean,
                &settings,
                &Selection::default(),
            );
            assert_eq!(session.send_after_paste, auto_submit);
            assert!(!session.draw);
            session.draw = true;
            let store = DictationSessionStore::default();
            store.begin("push_to_talk", session, None);
            assert!(store.send_after_paste("push_to_talk"));
            let taken = store.take("push_to_talk").unwrap();
            assert!(taken.draw && taken.send_after_paste);
        }
    }

    #[test]
    fn raw_mode_still_guides_speech_recognition() {
        let temporary = tempfile::tempdir().unwrap();
        let stores = TalkMateStores::load(temporary.path());
        stores.add_vocabulary("TalkMate", &[], false).unwrap();

        let session = DictationSession::capture(
            &stores,
            TextMode::Raw,
            &AppSettings::default(),
            &Selection::default(),
        );

        assert_eq!(session.recognition_vocabulary.len(), 1);
        assert_eq!(session.recognition_vocabulary[0].text, "TalkMate");
        assert_eq!(session.protected_terms(), ["TalkMate"]);
    }

    #[test]
    fn release_merges_late_window_text_only_while_permitted() {
        use crate::insertion::FocusedTextTargetIdentifier;
        use talkmate_core::styling::{Destination, Place};
        let temporary = tempfile::tempdir().unwrap();
        let stores = TalkMateStores::load(temporary.path());
        stores.add_vocabulary("GitHub", &[], false).unwrap();
        let store = DictationSessionStore::default();
        let target = FocusedTextTargetIdentifier {
            process_identifier: 42,
            element_identifier: vec![1],
        };
        for omit in [false, true] {
            let mut session = DictationSession::capture(
                &stores,
                TextMode::Clean,
                &AppSettings::default(),
                &Selection::default(),
            );
            session.insertion_snapshot = Some(FocusedInsertionSnapshot {
                target_identifier: target.clone(),
                selection: None,
                context: None,
                secure: false,
                numeric: None,
                unverified: false,
                destination: Some(Destination::new(Place::app("slack.exe", "Slack"))),
            });
            let (read, add) = window_text::unfinished(target.clone());
            add("TalkMate");
            let pending = session.read_context(Some(read));
            assert_eq!(session.spellings(), ["GitHub", "TalkMate"]);
            store.begin("recording", session, pending);
            add("Try GitHub with FluidVoice");
            let mut session = store.recording("recording").unwrap();
            if omit {
                session.omit_window_text();
            }
            assert!(store.rekey("recording", "request", session));
            let final_session = store.take("request").unwrap();
            if omit {
                assert_eq!(final_session.spellings(), ["GitHub"]);
                assert!(final_session.conversation.is_none());
            } else {
                assert_eq!(
                    final_session.spellings(),
                    ["GitHub", "TalkMate", "FluidVoice"]
                );
                assert_eq!(
                    final_session.conversation.as_deref(),
                    Some("TalkMate\nTry GitHub with FluidVoice")
                );
            }
        }
    }

    #[test]
    fn late_window_terms_beat_reused_hints_and_refresh_recent_cache() {
        use crate::insertion::FocusedTextTargetIdentifier;
        use talkmate_core::styling::{Destination, Place};
        let temporary = tempfile::tempdir().unwrap();
        let stores = TalkMateStores::load(temporary.path());
        let store = DictationSessionStore::default();
        let target = FocusedTextTargetIdentifier {
            process_identifier: 77,
            element_identifier: vec![1],
        };
        let make_session = || {
            let mut session = DictationSession::capture(
                &stores,
                TextMode::Clean,
                &AppSettings::default(),
                &Selection::default(),
            );
            session.insertion_snapshot = Some(FocusedInsertionSnapshot {
                target_identifier: target.clone(),
                selection: None,
                context: None,
                secure: false,
                numeric: None,
                unverified: false,
                destination: Some(Destination::new(Place::app("slack.exe", "Slack"))),
            });
            session
        };

        // Dictation 1 fills all MAXIMUM_TERMS slots with earlier channel terms.
        let mut first = make_session();
        let old_terms: String = (0..MAXIMUM_TERMS)
            .map(|i| format!("and Zq{}x ", (b'a' + i as u8) as char))
            .collect();
        first.add_window_text("", &old_terms);
        assert_eq!(first.screen_hints().count(), MAXIMUM_TERMS);
        store.reuse_terms(&mut first);

        // Dictation 2 starts in a slow channel (nothing ready at START_WAIT):
        // live transcription borrows all 24 previous terms, then late text arrives.
        let mut second = make_session();
        let (read, add) = window_text::unfinished(target.clone());
        let pending = second.read_context(Some(read));
        store.reuse_terms(&mut second);
        assert_eq!(second.screen_hints().count(), MAXIMUM_TERMS);
        store.begin("recording", second, pending);

        add("Hi Anshy, try TalkMate and FluidVoice");
        let taken = store.take("recording").unwrap();
        let spellings = taken.spellings();
        assert_eq!(spellings.len(), MAXIMUM_TERMS);
        assert_eq!(&spellings[..3], ["Anshy", "TalkMate", "FluidVoice"]);

        // Dictation 3 receives the refreshed cache from Dictation 2's late merge.
        let mut third = make_session();
        store.reuse_terms(&mut third);
        assert_eq!(third.spellings(), ["Anshy", "TalkMate", "FluidVoice"]);
    }

    #[test]
    fn unbound_slow_window_merges_only_when_target_matches() {
        use crate::insertion::FocusedTextTargetIdentifier;
        use talkmate_core::styling::{Destination, Place};
        let temporary = tempfile::tempdir().unwrap();
        let stores = TalkMateStores::load(temporary.path());
        let store = DictationSessionStore::default();
        let expected = FocusedTextTargetIdentifier {
            process_identifier: 91,
            element_identifier: vec![5],
        };
        let other = FocusedTextTargetIdentifier {
            process_identifier: 91,
            element_identifier: vec![6],
        };
        for (actual, should_merge) in [(expected.clone(), true), (other, false)] {
            let mut session = DictationSession::capture(
                &stores,
                TextMode::Clean,
                &AppSettings::default(),
                &Selection::default(),
            );
            session.insertion_snapshot = Some(FocusedInsertionSnapshot {
                target_identifier: expected.clone(),
                selection: None,
                context: None,
                secure: false,
                numeric: None,
                unverified: false,
                destination: Some(Destination::new(Place::app("slack.exe", "Slack"))),
            });
            let (read, finish) = window_text::unfinished_unbound();
            let pending = session.read_context(Some(read));
            assert!(session.spellings().is_empty());
            store.begin("recording", session, pending);
            finish(actual, "TalkMate");
            let taken = store.take("recording").unwrap();
            if should_merge {
                assert_eq!(taken.spellings(), ["TalkMate"]);
                assert_eq!(taken.conversation.as_deref(), Some("TalkMate"));
            } else {
                assert!(taken.spellings().is_empty());
                assert_eq!(taken.conversation.as_deref(), Some(""));
            }
        }
    }

    #[test]
    fn screen_vocabulary_joins_one_dictation_after_the_saved_terms() {
        let temporary = tempfile::tempdir().unwrap();
        let stores = TalkMateStores::load(temporary.path());
        stores.add_vocabulary("priyanka", &[], false).unwrap();
        let capture = || {
            DictationSession::capture(
                &stores,
                TextMode::Clean,
                &AppSettings::default(),
                &Selection::default(),
            )
        };

        let mut session = capture();
        session.add_window_text("", "Priyanka: is Kubernetes ready?");
        // The saved spelling stays. Window spellings are hints until heard.
        assert_eq!(session.spellings(), ["priyanka", "Kubernetes"]);
        assert_eq!(session.protected_terms(), ["priyanka"]);
        assert!(session
            .vocabulary
            .iter()
            .all(|entry| entry.term != "Kubernetes"));
        // The next dictation starts from the saved terms alone.
        assert_eq!(capture().protected_terms(), ["priyanka"]);
    }

    // Cleanup runs before expansion, so a reworded abbreviation would no
    // longer match. Abbreviations are protected alongside vocabulary terms.
    #[test]
    fn protected_terms_cover_voice_shortcut_abbreviations() {
        let temporary = tempfile::tempdir().unwrap();
        let stores = TalkMateStores::load(temporary.path());
        stores.add_vocabulary("TalkMate", &[], false).unwrap();
        stores
            .add_voice_shortcut("email sign off", "Best regards, Anshuman", &[], None)
            .unwrap();

        let session = DictationSession::capture(
            &stores,
            TextMode::Clean,
            &AppSettings::default(),
            &Selection::default(),
        );

        assert_eq!(session.protected_terms(), ["TalkMate", "email sign off"]);
    }

    #[test]
    fn a_dictation_started_before_the_server_answered_reads_its_choices_once() {
        use crate::server_status::tests::speech_model;
        let temporary = tempfile::tempdir().unwrap();
        let stores = TalkMateStores::load(temporary.path());
        let mut session = DictationSession::capture(
            &stores,
            TextMode::Clean,
            &AppSettings::default(),
            &Selection::default(),
        );
        let chosen = Selection {
            speech_model: speech_model("qwen3_asr"),
            languages: vec![DictationLanguage::De],
            ..Default::default()
        };
        // Its choices were known at the start: they stay.
        session.read_pending_choices(&chosen);
        assert_eq!(session.languages, Selection::default().spoken_languages());
        // Started before the server answered: read once it has.
        session.choices_pending = true;
        session.read_pending_choices(&chosen);
        assert!(!session.choices_pending);
        assert_eq!(session.languages, chosen.spoken_languages());
        assert_eq!(session.styling, chosen.styling(None));
        // A later change waits for the next dictation.
        session.read_pending_choices(&Selection::default());
        assert_eq!(session.languages, chosen.spoken_languages());
    }

    #[test]
    fn recoverable_dictation_is_single_use() {
        let store = RecoverableDictationStore::default();
        let session = raw_session();
        let saved = DictationSession {
            history_entry_id: Some(1),
            ..session.clone()
        };
        store.replace(Arc::new(vec![0.1, 0.2]), session.clone());

        // Never saved, so time alone does not drop it.
        assert!(!store.clear_saved());
        assert_eq!(&*store.take().unwrap().samples, &[0.1, 0.2]);
        assert!(store.take().is_none());

        store.replace(Arc::new(vec![0.1]), saved.clone());
        assert!(store.clear_saved());
        assert!(store.take().is_none());

        // A new dictation asks only for what History does not have.
        store.replace(Arc::new(vec![0.1]), saved.clone());
        assert!(store.supersede().is_empty());
        store.replace(Arc::new(vec![0.1]), session.clone());
        let mut unsaved = store.supersede();
        assert_eq!(unsaved.len(), 1);
        assert!(!store.has_unsaved());

        // It could not be saved: it waits behind the new dictation, whose own
        // failure, dismissal and Escape leave it alone.
        assert!(store.hold(unsaved.remove(0)));
        store.replace(Arc::new(vec![0.2]), saved);
        assert!(store.clear_saved());
        store.replace(Arc::new(vec![0.2]), session.clone());
        store.clear();
        assert!(store.has_unsaved());
        assert_eq!(&*store.take_unsaved().unwrap().samples, &[0.1]);
        assert!(!store.has_unsaved());

        // The latest comes first, and the held one is never lost to it.
        store.replace(Arc::new(vec![0.1]), session.clone());
        store.replace(Arc::new(vec![0.2]), session);
        assert_eq!(&*store.take_unsaved().unwrap().samples, &[0.2]);
        assert_eq!(&*store.take_unsaved().unwrap().samples, &[0.1]);
        assert!(store.take_unsaved().is_none());
    }

    #[test]
    fn revoking_picture_or_context_consent_clears_active_screen_data() {
        let store = DictationSessionStore::default();
        let mut dictation = raw_session();
        dictation.vocabulary.push(PersonalVocabularyEntry {
            id: "1".into(),
            term: "TalkMate".into(),
            aliases: Vec::new(),
            added_from_suggestion: false,
            created_at: String::new(),
            updated_at: String::new(),
        });
        dictation
            .recognition_vocabulary
            .push(RecognitionTerm::new("TalkMate"));
        dictation.conversation = Some(String::new());
        dictation.add_window_text("", "Priyanka: is Kubernetes ready?");
        dictation.screen_image = Some("data:image/png;base64,AAAA".into());
        let mut write = dictation.clone();
        write.write = true;

        store.begin("dictate", dictation, None);
        store.begin("write", write, None);

        // Turning off Write screen text strips all screen text, hints, and images on Write only.
        store.forget_write_window_context();
        let active_write = store.recording("write").unwrap();
        assert!(active_write.conversation.is_none());
        assert!(active_write.screen_image.is_none());
        assert_eq!(active_write.spellings(), ["TalkMate"]);
        assert!(store.recording("dictate").unwrap().screen_image.is_some());
        assert!(store.recording("dictate").unwrap().conversation.is_some());

        // Turning off picture sharing drops only the active screen image.
        store.forget_screen_images();
        let active_dictate = store.recording("dictate").unwrap();
        assert!(active_dictate.screen_image.is_none());
        assert!(active_dictate.conversation.is_some());

        // Turning off Context awareness strips conversation, hints, and cursor access too.
        store.forget_context();
        let taken = store.take("dictate").unwrap();
        assert!(taken.conversation.is_none());
        assert!(taken.screen_image.is_none());
        assert!(taken.model_cursor().is_none());
        assert_eq!(taken.spellings(), ["TalkMate"]);
        assert!(taken.screen_revoked.load(Ordering::Acquire));
        assert!(store.take("write").unwrap().conversation.is_none());

        // Write-for-me promotion and revocation stay observable via shared flags
        // even after `take` removes the recording from the store.
        let mut live = raw_session();
        let promoted_flag = Arc::clone(&live.promoted_to_write);
        let revoked_flag = Arc::clone(&live.screen_revoked);
        live.conversation = Some("context".into());
        store.begin("ptt", live, None);
        let mut promoted = store.recording("ptt").unwrap();
        promoted.for_write();
        promoted.omit_window_text();
        assert!(store.rekey("ptt", "write_for_me", promoted));
        let _ = store.take("write_for_me").unwrap();
        assert!(promoted_flag.load(Ordering::Acquire));
        assert!(revoked_flag.load(Ordering::Acquire));
    }
}
