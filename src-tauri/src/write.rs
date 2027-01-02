//! Write for me on the desktop: hold to speak or tap for hands-free.
//! Clicking the request card switches to typing. A chat model writes the
//! text, the user sees it in a card, and only their Replace puts it in the
//! field they started from. Everything else is copied.
//!
//! The rules the request and the reply follow are shared ones
//! (`talkmate_core::write`). This module owns the rest: what is read from the
//! field, the capsule and the card the overlay shows, the editor to type a
//! request in, and the checks made again before anything is typed.
//!
//! Safety, in one place:
//! - A password field, a banking or password app, or text that holds a secret
//!   is never sent. The clipboard is never read.
//! - A result is only shown. Replace is offered only for a selection in a
//!   field TalkMate can type in, and checks again that the same field still
//!   has the same selection. Anything else is copied.
//! - Nothing here presses send, whatever Auto-send says.

use std::any::Any;
use std::sync::{mpsc, Arc, Mutex, MutexGuard};
use std::time::{Duration, Instant};

use log::{debug, warn};
use serde::{Deserialize, Serialize};
use specta::Type;
use tauri::{AppHandle, Emitter, Manager};

use talkmate_core::cleanup::chat::ChatTurn;
use talkmate_core::vocabulary::screen::{omit_cursor, private_field};
use talkmate_core::write::{
    self as rules, AppClass, Material, Refusal, Reply, ReplyError, TargetSource,
};

use crate::audio_feedback::{play_feedback_sound, SoundType};
use crate::audio_toolkit::LiveRecording;
use crate::dictation_session::DictationSession;
use crate::insertion::{
    window_text, CorrectionObservationValue, FocusedInsertionService, FocusedInsertionSnapshot,
    FocusedTextTargetIdentifier, ReadOnlySelection,
};
use crate::overlay::WriteLayout;
use crate::settings::{get_settings, write_settings, PasteMethod, WRITE_ID};
use crate::talkmate_server::{ServerCleanupTarget, ServerError, ServerLink, ServerProblem};
use crate::tray::{set_tray_state, TrayIconState};

/// How long the model may take to write.
const BUDGET: Duration = Duration::from_secs(60);
/// How much of the text around the cursor the model reads.
const BEFORE_CURSOR: usize = 1_500;
const AFTER_CURSOR: usize = 500;
/// The editor gives the user's app the keyboard back before a spoken
/// request starts recording.
const SPEAK_INSTEAD_DELAY: Duration = Duration::from_millis(120);
/// How long a request chosen to be said instead of typed waits for its
/// recording to start. One that never starts is forgotten, so a later
/// request reads its own field.
const REVISING_FOR: Duration = Duration::from_secs(3);
/// The longest the editor stays on screen for a capsule that never draws.
const HANDOFF_WAIT: Duration = Duration::from_secs(1);
/// How much speech a request needs before its card says it is listening.
const SPEECH_ONSET: Duration = Duration::from_millis(150);
/// With VAD off, speech is the frames at speech level within this much of
/// the latest audio, so scattered clicks and bumps don't add up.
const SPEECH_WINDOW: Duration = Duration::from_secs(1);
/// With VAD off, how long the start chime may sound in the microphone: its
/// level is not speech. The VAD does not take it for speech.
const CHIME_GUARD: Duration = Duration::from_millis(750);
/// How often a request's recording is checked for speech.
const SPEECH_POLL: Duration = Duration::from_millis(40);
const EDITOR: &str = "write_editor";
const EDITOR_URL: &str = "src/overlay/write.html";

/// What a result's main button does.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, serde::Deserialize, Type)]
#[serde(rename_all = "snake_case")]
pub enum WriteAction {
    /// Types the result over the selection it changes.
    Replace,
    /// Copies the result. Everything that is not a verified Replace.
    Copy,
}

/// Why Write for me stopped, or why a result can only be copied. The card
/// says each in plain words.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Type)]
#[serde(rename_all = "snake_case")]
pub enum WriteNotice {
    /// The writing provider was disconnected.
    NeedsModel,
    /// The chosen provider cannot take requests now.
    NotReady,
    /// The request did not come back.
    Failed,
    /// The reply could be read two ways, so none of it is used.
    Unclear,
    /// Nothing was heard.
    NotHeard,
    /// A password field.
    SecureField,
    /// A banking, payment or password app or website.
    PrivatePlace,
    /// The text to change holds a password, key, code or card number.
    HoldsSecret,
    /// The text to change is too long.
    TooLong,
    /// The model changed nothing.
    NoChange,
    /// The model said it cannot do it; its sentence is the detail.
    Declined,
    /// The paste did not arrive.
    NotPasted,
}

/// What the overlay shows for Write for me.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Type)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum WriteCard {
    /// The request is being recorded, in the Dictation Capsule's place.
    /// `selection` says there is text to change or ask about; `speaking`,
    /// that speech was heard in this request's recording. `adds_to` is the
    /// request typed in the editor that the words go into, when the user
    /// dictated while editing it.
    Listening {
        selection: bool,
        speaking: bool,
        adds_to: Option<WriteInsertion>,
    },
    /// The request is transcribed, then the model writes. The capsule
    /// shows the request once it is heard.
    Working {
        request: Option<String>,
        selection: bool,
    },
    /// What the model wrote, or its answer, to read and then Replace or
    /// Copy. An answer is only ever copied.
    Result {
        request: String,
        text: String,
        action: WriteAction,
        answer: bool,
    },
    Notice {
        reason: WriteNotice,
        /// The model's own sentence, for [`WriteNotice::Declined`].
        detail: Option<String>,
        /// Text the user can still copy.
        text: Option<String>,
        /// The request the pencil edits, after a refusal.
        request: Option<String>,
    },
}

/// The caret in the editor's request, or the selection there, counted as
/// its field counts: in UTF-16 units.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize, Type)]
pub struct WriteCaret {
    pub start: u32,
    pub end: u32,
}

/// The request typed in the editor, around where dictated words go: they
/// take the place of `selected`.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Type)]
pub struct WriteInsertion {
    pub before: String,
    pub selected: String,
    pub after: String,
}

/// What the editor to type a request in shows.
#[derive(Clone, Debug, Serialize, Type)]
pub struct WriteEditor {
    /// The request so far: the last one, when it is being edited.
    pub request: String,
    /// Where the caret goes. None is the end of the request.
    pub caret: Option<WriteCaret>,
    /// There is text to change or ask about.
    pub selection: bool,
    /// Which opening of the editor this is: a new one starts with its own text.
    pub opened: u32,
}

/// The text TalkMate last added to a field, for a follow-up.
struct LastText {
    target: FocusedTextTargetIdentifier,
    text: String,
    /// What it was written for, when Write for me wrote it.
    request: Option<String>,
    at: Instant,
}

/// The follow-up target a request found: text that still stands before the
/// cursor.
#[derive(Clone, Debug, PartialEq, Eq)]
struct Added {
    text: String,
    request: Option<String>,
}

/// The field a request was made in, read once when the request starts.
#[derive(Clone, Debug, Default)]
struct Field {
    snapshot: Option<FocusedInsertionSnapshot>,
    /// The selected text, exactly.
    selection: Option<String>,
    /// The selection is in a place nothing can be typed in, such as a web
    /// page or a received message: its result is only copied.
    read_only: bool,
    added: Option<Added>,
    /// The text around the cursor the model may read.
    before: String,
    after: String,
    /// What the window shows, when it may be read at all.
    screen: Option<String>,
    place: Option<String>,
    blocked: Option<WriteNotice>,
}

impl Field {
    /// A missing field still allows a copy-only result, but no speculative
    /// request.
    fn may_prepare(&self) -> bool {
        (self.snapshot.is_some() || self.read_only) && self.blocked.is_none()
    }
}

/// One request, with everything it is written from.
struct Job {
    request: String,
    field: Field,
    /// The draft this request revises.
    base: Option<Draft>,
    terms: Vec<String>,
}

/// A result the user may Replace with or copy.
#[derive(Clone, Debug)]
struct Draft {
    request: String,
    field: Field,
    action: WriteAction,
    /// The selection Replace takes away.
    original: Option<String>,
    text: String,
}

#[derive(Default)]
enum Stage {
    #[default]
    Idle,
    /// The model is writing.
    Working,
    /// A draft shows.
    Ready(Box<Draft>),
    /// An answer or a refusal shows. Its pencil reopens the request, but
    /// nothing can be typed from it.
    Shown(Box<EditRequest>),
}

/// A request to edit or speak again, with what it was written from.
#[derive(Clone, Default)]
pub(crate) struct EditRequest {
    request: String,
    field: Field,
    base: Option<Draft>,
    /// Dictated while editing: what is said goes into `request` at
    /// `caret`, rather than replacing it.
    dictating: bool,
    /// The editor's caret or selection in `request`. None is its end.
    caret: Option<WriteCaret>,
}

/// Where the UTF-16 offset `units` falls in `text`, in bytes. An offset
/// inside a character moves back to its start, and one past the end stops
/// there.
fn byte_at(text: &str, units: u32) -> usize {
    let mut counted = 0;
    for (at, character) in text.char_indices() {
        counted += character.len_utf16() as u32;
        if counted > units {
            return at;
        }
    }
    text.len()
}

fn utf16_len(text: &str) -> u32 {
    text.encode_utf16().count() as u32
}

impl EditRequest {
    /// `request` around the caret: what is before it, what is selected,
    /// and what is after it.
    fn parts(&self) -> (&str, &str, &str) {
        let request = self.request.as_str();
        let (start, end) = self.caret.map_or((request.len(), request.len()), |caret| {
            let start = byte_at(request, caret.start);
            (start, byte_at(request, caret.end).max(start))
        });
        (&request[..start], &request[start..end], &request[end..])
    }

    fn insertion(&self) -> WriteInsertion {
        let (before, selected, after) = self.parts();
        WriteInsertion {
            before: before.to_owned(),
            selected: selected.to_owned(),
            after: after.to_owned(),
        }
    }

    /// The request with `words` dictated at the caret, in place of any
    /// selection, as typing them would. They are spaced as a dictation
    /// would be. Also where the caret is after them.
    fn with_words(&self, words: &str) -> (String, WriteCaret) {
        let (before, selected, after) = self.parts();
        let context = talkmate_core::FocusedTextContext {
            text_before_cursor: before.to_owned(),
            selected_text: selected.to_owned(),
            text_after_cursor: after.to_owned(),
        };
        let added = crate::insertion::TextInsertionFormatter::prepare(words.trim(), Some(&context));
        // At the end of the request, no space waits for a next word.
        let added = if after.is_empty() {
            added.trim_end()
        } else {
            added.as_str()
        };
        let at = utf16_len(before) + utf16_len(added);
        (
            format!("{before}{added}{after}"),
            WriteCaret { start: at, end: at },
        )
    }

    /// Back to the editor with the request as typed, and `words` dictated
    /// at its caret, if any.
    fn typed(mut self, words: &str) -> Self {
        if !words.trim().is_empty() {
            let (request, caret) = self.with_words(words);
            self.request = request;
            self.caret = Some(caret);
        }
        // prepare_editor consumes the flag after recognizing this as a return
        // to typing, even when the model has become unavailable.
        self
    }

    pub(crate) fn blocked(&self) -> bool {
        self.field.blocked.is_some()
    }
}

struct Editor {
    /// Which opening of the editor this is.
    opened: u32,
    edit: EditRequest,
    /// The window to give the keyboard back to.
    previous: Previous,
    /// The card the editor replaced, shown again if the editor cannot open.
    card: Option<WriteCard>,
}

/// A request the user chose to say instead of typing, waiting for its
/// recording to start.
struct Revising {
    edit: EditRequest,
    at: Instant,
    /// Kept for the dictation that closed the editor, only for W pressed
    /// during it (`dictation_request`).
    dictation: bool,
}

impl Revising {
    fn new(edit: EditRequest) -> Self {
        Self {
            // The whole request is said again, wherever the caret was.
            edit: EditRequest {
                dictating: false,
                caret: None,
                ..edit
            },
            at: Instant::now(),
            dictation: false,
        }
    }

    fn for_dictation(edit: EditRequest) -> Self {
        Self {
            dictation: true,
            ..Self::new(edit)
        }
    }

    /// The request, unless its recording never started in time.
    fn fresh(self, now: Instant) -> Option<EditRequest> {
        (!self.dictation && now.duration_since(self.at) < REVISING_FOR).then_some(self.edit)
    }
}

#[derive(Default)]
struct State {
    /// Moved on by every new request and every dismissal. Work that started
    /// under an older value is no longer wanted.
    run: u64,
    card: Option<WriteCard>,
    stage: Stage,
    /// What the request being recorded works on.
    listening: Option<EditRequest>,
    /// A request the user chose to say instead of typing: what it was typed
    /// for, kept while the recording starts.
    revising: Option<Revising>,
    last: Option<LastText>,
    editor: Option<Editor>,
    /// How often the editor was opened.
    opened: u32,
    /// The last change this opening's editor reported. An earlier one that
    /// arrives late changes nothing.
    revision: u32,
    /// The opening still visible until its listening capsule is drawn.
    handoff: Option<u32>,
    /// Switching from recording to typing needs no second warm-up.
    prepared: Option<(String, Instant)>,
}

impl State {
    fn take_submission(&mut self) -> Option<(Editor, u64)> {
        let editor = self.editor.take()?;
        self.run += 1;
        Some((editor, self.run))
    }

    fn publish(&mut self, run: u64, stage: Stage, card: &WriteCard) -> bool {
        if self.run != run {
            return false;
        }
        if matches!(stage, Stage::Working) {
            self.prepared = None;
        }
        self.stage = stage;
        self.card = Some(card.clone());
        true
    }

    /// The last keystroke or click can reach us after the global shortcut.
    /// Keep it attached to this opening, including while its microphone
    /// starts. True when the card on screen changed.
    fn update_editor(
        &mut self,
        opened: u32,
        revision: u32,
        request: String,
        caret: WriteCaret,
    ) -> bool {
        if self.opened != opened || revision <= self.revision {
            return false;
        }
        self.revision = revision;
        if let Some(editor) = &mut self.editor {
            editor.edit.request = request;
            editor.edit.caret = Some(caret);
            return false;
        }
        let Some(edit) = self.listening.as_mut().filter(|edit| edit.dictating) else {
            return false;
        };
        edit.request = request;
        edit.caret = Some(caret);
        if let Some(WriteCard::Listening { adds_to, .. }) = &mut self.card {
            *adds_to = Some(edit.insertion());
            return true;
        }
        false
    }

    fn discard(&mut self) -> Option<Editor> {
        self.run += 1;
        self.stage = Stage::Idle;
        self.card = None;
        self.listening = None;
        self.revising = None;
        self.editor.take()
    }

    /// Forgets a result or a notice on screen. A newer request or the editor
    /// stays.
    fn discard_card(&mut self) -> bool {
        let on_screen = matches!(
            self.card,
            Some(WriteCard::Result { .. } | WriteCard::Notice { .. })
        );
        if !on_screen || self.editor.is_some() {
            return false;
        }
        self.discard();
        true
    }

    /// The editor, if `opened` is still the opening shown. Anything from an
    /// earlier opening (a late blur, a window that failed to open) must not
    /// close a newer one.
    fn take_editor(&mut self, opened: u32) -> Option<Editor> {
        if self.editor.as_ref()?.opened != opened {
            return None;
        }
        self.editor.take()
    }

    /// Keep the original field and draft through a slow microphone start.
    fn start_handoff(&mut self) -> Option<(u32, Previous)> {
        let editor = self.editor.take()?;
        self.listening = Some(editor.edit);
        self.handoff = Some(editor.opened);
        Some((editor.opened, editor.previous))
    }

    /// Only the first of the reveal and the timeout hides the editor.
    fn finish_handoff(&mut self, opened: Option<u32>) -> bool {
        self.handoff
            .take_if(|pending| opened.is_none_or(|id| id == *pending))
            .is_some()
    }

    /// The editor that could not open as `opened` gives way to what it
    /// replaced: the card, or a notice keeping its request to copy.
    fn editor_failed(&mut self, opened: u32) -> Option<WriteCard> {
        let editor = self.take_editor(opened)?;
        self.run += 1;
        let card = editor
            .card
            .filter(|card| matches!(card, WriteCard::Result { .. } | WriteCard::Notice { .. }))
            .unwrap_or_else(|| WriteCard::Notice {
                reason: WriteNotice::Failed,
                detail: None,
                text: Some(editor.edit.request).filter(|request| !request.trim().is_empty()),
                request: None,
            });
        self.card = Some(card.clone());
        Some(card)
    }

    /// A dictation starts with the editor open: the editor closes, and its
    /// request is kept for the dictation, in case W makes it a request.
    fn dictation_takes_editor(&mut self) -> Option<Previous> {
        let editor = self.discard()?;
        self.revising = Some(Revising::for_dictation(editor.edit));
        Some(editor.previous)
    }

    fn begin_preparation(&mut self, provider: &str, now: Instant) -> bool {
        if self.prepared.as_ref().is_some_and(|(previous, at)| {
            previous == provider && now.duration_since(*at) < Duration::from_secs(1)
        }) {
            return false;
        }
        self.prepared = Some((provider.to_owned(), now));
        true
    }
}

#[derive(Default)]
pub struct WriteStore {
    available: std::sync::atomic::AtomicBool,
    state: Mutex<State>,
}

impl WriteStore {
    fn open_editor(
        &self,
        edit: EditRequest,
        previous: Previous,
        set_tray: impl FnOnce(TrayIconState),
    ) -> Option<(bool, u32)> {
        let mut state = self.lock();
        if state.editor.is_some() {
            return None;
        }
        state.run += 1;
        if !matches!(state.stage, Stage::Ready(_) | Stage::Shown(_)) {
            state.stage = Stage::Idle;
        }
        state.listening = None;
        state.revising = None;
        state.opened = state.opened.wrapping_add(1);
        state.revision = 0;
        state.handoff = None;
        let card = state.card.take();
        let had_card = card.is_some();
        let opened = state.opened;
        state.editor = Some(Editor {
            opened,
            edit,
            previous,
            card,
        });
        drop(state);
        // Silence, a failed transcription and an oversized addition all
        // return control to the editor. Nothing is being transcribed now.
        set_tray(TrayIconState::Idle);
        Some((had_card, opened))
    }

    fn set_editor_dictating(&self, dictating: bool) -> bool {
        let mut state = self.lock();
        let Some(editor) = state.editor.as_mut() else {
            return false;
        };
        editor.edit.dictating = dictating;
        true
    }

    fn keep_editor_on_failed_start(
        &self,
        reason: Option<WriteNotice>,
        notify: impl FnOnce(Option<WriteNotice>),
    ) -> bool {
        if !self.set_editor_dictating(false) {
            return false;
        }
        notify(reason);
        true
    }

    fn listening_for_levels(&self) -> bool {
        self.state
            .try_lock()
            .is_ok_and(|state| matches!(state.card, Some(WriteCard::Listening { .. })))
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }
}

fn store(app: &AppHandle) -> Arc<WriteStore> {
    Arc::clone(&app.state::<Arc<WriteStore>>())
}

// --- Which model writes ----------------------------------------------------

pub(crate) fn available(app: &AppHandle) -> bool {
    app.try_state::<Arc<ServerLink>>()
        .is_some_and(|link| link.can_write())
}

pub(crate) fn sync_availability(app: &AppHandle) {
    let link = app.state::<Arc<ServerLink>>();
    if let Some(id) = link.changed_writing_provider() {
        crate::settings::remember_writing_provider(app, &id);
    }
    let enabled = link.can_write();
    if store(app)
        .available
        .swap(enabled, std::sync::atomic::Ordering::Relaxed)
        != enabled
    {
        crate::tray::sync_tray(app);
        crate::shortcut::sync_writing_shortcuts(app, enabled);
    }
}

fn availability(app: &AppHandle) -> Result<ServerCleanupTarget, WriteNotice> {
    app.state::<Arc<ServerLink>>()
        .writing_target()
        .ok_or(WriteNotice::NeedsModel)
}

// --- Reading the field -----------------------------------------------------

fn utf16_slice(units: &[u16], from: usize, to: usize) -> Option<String> {
    String::from_utf16(units.get(from..to)?).ok()
}

/// The text before the cursor, the selected text and the text after it, from
/// the field's whole value.
fn split_value(value: &CorrectionObservationValue) -> Option<(String, String, String)> {
    let units: Vec<u16> = value.value.encode_utf16().collect();
    let start = value.selection_location;
    let end = start.checked_add(value.selection_length)?;
    Some((
        utf16_slice(&units, 0, start)?,
        utf16_slice(&units, start, end)?,
        utf16_slice(&units, end, units.len())?,
    ))
}

fn tail(text: &str, length: usize) -> &str {
    let count = text.chars().count();
    match text.char_indices().nth(count.saturating_sub(length)) {
        Some((at, _)) => &text[at..],
        None => "",
    }
}

fn head(text: &str, length: usize) -> &str {
    match text.char_indices().nth(length) {
        Some((at, _)) => &text[..at],
        None => text,
    }
}

pub(crate) fn blocked_field(snapshot: &FocusedInsertionSnapshot) -> Option<WriteNotice> {
    if snapshot.secure {
        Some(WriteNotice::SecureField)
    } else if !window_text::context_allowed(snapshot.destination.as_ref()) {
        Some(WriteNotice::PrivatePlace)
    } else {
        None
    }
}

fn place_name(destination: &talkmate_core::styling::Destination) -> Option<String> {
    Some(
        destination
            .website
            .as_ref()
            .unwrap_or(&destination.app)
            .name
            .clone(),
    )
    .filter(|name| !name.trim().is_empty())
}

/// Reads what a request may work on from the focused field. `screen` is the
/// window's text, already filtered. `cursor_text` says whether the text
/// around the cursor may go to a model (Context Awareness).
fn read_field(
    snapshot: Option<FocusedInsertionSnapshot>,
    value: Option<CorrectionObservationValue>,
    last: Option<&LastText>,
    screen: Option<String>,
    cursor_text: bool,
) -> Field {
    let Some(snapshot) = snapshot else {
        return Field::default();
    };
    let blocked = blocked_field(&snapshot);
    if blocked.is_some() {
        return Field {
            snapshot: Some(snapshot),
            blocked,
            ..Field::default()
        };
    }
    let context = snapshot.context.as_ref();
    // The initial selection belongs to the request. A second accessibility
    // read can arrive after the app has moved its caret or lost focus.
    let parts = value
        .as_ref()
        .and_then(split_value)
        .filter(|(_, text, _)| {
            !context.is_some_and(|ctx| !ctx.selected_text.is_empty() && ctx.selected_text != *text)
        })
        .or_else(|| {
            context.map(|context| {
                (
                    context.text_before_cursor.clone(),
                    context.selected_text.clone(),
                    context.text_after_cursor.clone(),
                )
            })
        });
    let (before, selected, after) = parts.unwrap_or_default();
    let selects = snapshot.selection.is_some_and(|range| range.length > 0)
        || value.as_ref().is_some_and(|v| v.selection_length > 0);
    let selection = Some(selected).filter(|text| !text.trim().is_empty());
    let added = last
        .filter(|last| {
            !selects
                && last.target == snapshot.target_identifier
                && last.at.elapsed() <= Duration::from_secs(rules::FOLLOW_UP_SECONDS)
                && rules::still_before_cursor(&before, last.text.trim_start())
        })
        .map(|last| Added {
            text: last.text.trim_start().to_string(),
            request: last.request.clone(),
        });
    let private = private_field(tail(&before, 350), head(&after, 350))
        || omit_cursor(tail(&before, 350), head(&after, 350));
    let readable = cursor_text && !private;
    Field {
        selection,
        read_only: false,
        added,
        before: if readable {
            tail(&before, BEFORE_CURSOR).to_string()
        } else {
            String::new()
        },
        after: if readable {
            head(&after, AFTER_CURSOR).to_string()
        } else {
            String::new()
        },
        screen: screen.filter(|_| !private),
        place: snapshot.destination.as_ref().and_then(place_name),
        blocked: None,
        snapshot: Some(snapshot),
    }
}

/// Adds text selected where nothing can be typed, such as on a web page, to
/// a field that has none of its own. Its result is only copied. Its app is
/// checked as a field's is: a password field or a private app is never read,
/// and a place TalkMate cannot name is left alone.
fn with_read_only(field: Field, found: Option<ReadOnlySelection>) -> Field {
    let Some(found) = found else {
        return field;
    };
    if (field.blocked.is_some() && !unidentified_document(&field))
        || field.selection.is_some()
        || found.process_identifier == std::process::id()
        || field.snapshot.as_ref().is_some_and(|snapshot| {
            snapshot.target_identifier.process_identifier != found.process_identifier
        })
    {
        return field;
    }
    if found.secure {
        return Field {
            blocked: Some(WriteNotice::SecureField),
            ..Field::default()
        };
    }
    if !window_text::context_allowed(found.destination.as_ref()) {
        return field;
    }
    let Some(text) = found.text.filter(|text| !text.trim().is_empty()) else {
        return field;
    };
    Field {
        selection: Some(text),
        read_only: true,
        blocked: None,
        added: None,
        place: found
            .destination
            .as_ref()
            .and_then(place_name)
            .or(field.place),
        ..field
    }
}

fn capture_field(
    app: &AppHandle,
    snapshot: Option<FocusedInsertionSnapshot>,
    screen: Option<String>,
) -> Field {
    let service = app.state::<Arc<FocusedInsertionService>>();
    let value = snapshot.as_ref().and_then(|snapshot| {
        if blocked_field(snapshot).is_some() {
            return None;
        }
        service.observation_value(snapshot).unwrap_or_else(|error| {
            debug!("The field's text could not be read: {error:#}");
            None
        })
    });
    let field = {
        let store = store(app);
        let state = store.lock();
        read_field(
            snapshot,
            value,
            state.last.as_ref(),
            screen,
            get_settings(app).screen_vocabulary,
        )
    };
    // A long selection can exceed the context window and the document can
    // be too large for a second full read. Ask just for the selected range
    // in that case. Without a verifiable range the result is copy-only.
    if !needs_selection_read(&field) {
        return field;
    }
    let found = service.read_only_selection().unwrap_or_else(|error| {
        debug!("No selection to read outside a field: {error:#}");
        None
    });
    with_read_only(field, found)
}

// On Windows a document that may handle paste has no destination in the
// dictation snapshot. Only the selection reader can identify it and check
// the site's privacy rules. If it cannot do both, keep the original block.
fn unidentified_document(field: &Field) -> bool {
    field.blocked == Some(WriteNotice::PrivatePlace)
        && field
            .snapshot
            .as_ref()
            .is_some_and(|shot| shot.unverified && !shot.secure && shot.destination.is_none())
}

fn needs_selection_read(field: &Field) -> bool {
    (field.blocked.is_none() || unidentified_document(field))
        && field.selection.is_none()
        && field.snapshot.as_ref().is_none_or(|shot| {
            shot.unverified || shot.selection.is_none_or(|range| range.length > 0)
        })
}

/// Whether a request changes or asks about text, which picks the words the
/// capsule and the editor start with.
fn changes(field: &Field, base: Option<&Draft>) -> bool {
    base.is_some() || field.selection.is_some()
}

// --- The card ----------------------------------------------------------------

/// Listening and writing show in the Dictation Capsule, with the request's
/// card beneath it every time. A result shows up to ten lines, a notice the
/// Copy Fallback Modal's six.
fn layout(card: &WriteCard) -> WriteLayout {
    match card {
        WriteCard::Listening { .. } | WriteCard::Working { .. } => {
            WriteLayout::Capsule { transcript: true }
        }
        WriteCard::Result { text, request, .. } => WriteLayout::Card {
            lines: lines_of(text).min(10),
            long_request: is_long_request(request),
        },
        WriteCard::Notice {
            detail,
            text,
            request,
            ..
        } => {
            // The message has three lines' room. A request quoted at the top
            // is not repeated beneath it.
            let copyable = text.as_deref().filter(|text| {
                request
                    .as_deref()
                    .is_none_or(|request| request.trim() != text.trim())
            });
            let more: usize = [detail.as_deref(), copyable]
                .into_iter()
                .flatten()
                .map(lines_of)
                .sum();
            WriteLayout::Card {
                lines: (3 + more).min(crate::overlay::MODAL_LINES),
                long_request: request.as_deref().is_some_and(is_long_request),
            }
        }
    }
}

/// Whether the quoted request may take two lines at the top of its card. A
/// line holds about 40 characters there.
fn is_long_request(request: &str) -> bool {
    width_of(request) > 40
}

/// The room `text` takes, counted in characters. Wide ones, as in Chinese or
/// Japanese, count twice.
fn width_of(text: &str) -> usize {
    text.chars()
        .map(|c| if c as u32 >= 0x2E80 { 2 } else { 1 })
        .sum()
}

/// About how many lines `text` takes in a card: rather more than fewer, as
/// text that needs more lines than its window has scrolls. A line holds
/// about 50 characters.
pub(crate) fn lines_of(text: &str) -> usize {
    const LINE: usize = 50;
    text.trim()
        .split('\n')
        .map(|line| width_of(line).div_ceil(LINE).max(1))
        .sum()
}

/// Write can listen even with the ordinary capsule disabled.
pub(crate) fn listening_for_levels(app: &AppHandle) -> bool {
    app.try_state::<Arc<WriteStore>>()
        .is_some_and(|store| store.listening_for_levels())
}

/// Whether `card` is read and acted on: a result or a notice. Their keys
/// (Tab, Shift+Tab and Enter) are armed once the card is drawn.
fn takes_keys(card: &WriteCard) -> bool {
    matches!(card, WriteCard::Result { .. } | WriteCard::Notice { .. })
}

/// Shows `card`, which becomes what the overlay holds.
fn present(app: &AppHandle, card: WriteCard) {
    store(app).lock().card = Some(card.clone());
    show(app, &card);
}

fn show(app: &AppHandle, card: &WriteCard) {
    if !takes_keys(card) {
        crate::shortcut::set_write_keys(app, false);
    }
    if takes_keys(card) {
        set_tray_state(app, TrayIconState::Idle);
    }
    crate::overlay::show_write(app, layout(card));
    let _ = app.emit_to("recording_overlay", "write-card", card);
}

fn notice(app: &AppHandle, reason: WriteNotice) {
    notice_with(app, None, reason, None);
}

fn notice_with(app: &AppHandle, run: Option<u64>, reason: WriteNotice, text: Option<String>) {
    let card = {
        let store = store(app);
        let mut state = store.lock();
        if run.is_some_and(|run| state.run != run) {
            return;
        }
        state.listening = None;
        state.revising = None;
        // Silence or a failure before writing must not lose a ready draft.
        let card = blocked_revision(&state.stage, reason).unwrap_or_else(|| {
            state.stage = Stage::Idle;
            WriteCard::Notice {
                reason,
                detail: None,
                text,
                request: None,
            }
        });
        state.card = Some(card.clone());
        card
    };
    play_feedback_sound(app, SoundType::Failed);
    show(app, &card);
}

fn result_card(draft: &Draft) -> WriteCard {
    WriteCard::Result {
        request: draft.request.clone(),
        text: draft.text.clone(),
        action: draft.action,
        answer: false,
    }
}

/// Forgets the request and the card. The overlay is hidden by the caller:
/// this runs inside every cancellation, which hides it anyway.
pub(crate) fn discard(app: &AppHandle) {
    let Some(store) = app.try_state::<Arc<WriteStore>>() else {
        return;
    };
    // Dictated while editing: the request comes back as it was typed.
    let typed = take_dictating(app);
    let (editor, pending) = {
        let mut state = store.lock();
        (state.discard(), state.handoff)
    };
    crate::shortcut::set_write_keys(app, false);
    if let Some(edit) = typed {
        open_editor_with(app, edit);
    } else if editor.is_some() {
        hide_editor(app, None);
    } else if pending.is_some() {
        let handle = app.clone();
        let _ = app.run_on_main_thread(move || hide_left_editor(&handle, pending));
    }
}

/// Forgets the result or notice on screen once its text is copied. False when
/// a newer request or the editor has taken its place, which this leaves alone.
pub(crate) fn discard_card(app: &AppHandle) -> bool {
    let store = store(app);
    if !store.lock().discard_card() {
        return false;
    }
    crate::shortcut::set_write_keys(app, false);
    true
}

/// The request typed in the editor that a dictation is being added to,
/// taken back.
fn take_dictating(app: &AppHandle) -> Option<EditRequest> {
    let store = store(app);
    let mut state = store.lock();
    if state.listening.as_ref().is_some_and(|edit| edit.dictating) {
        return state.listening.take();
    }
    None
}

/// A dictation shortcut pressed while the editor is open dictates into
/// it: the words go in at the caret of the request typed so far, in place
/// of any selection there, and the request then runs. False without the
/// editor.
pub(crate) fn dictate_into_editor(app: &AppHandle) -> bool {
    store(app).set_editor_dictating(true)
}

/// Whether the request editor is open. It uses Escape itself.
pub(crate) fn editor_open(app: &AppHandle) -> bool {
    store(app).lock().editor.is_some()
}

/// The request did not start, so the editor, still open, works as before.
pub(crate) fn not_dictating_into_editor(app: &AppHandle) {
    store(app).set_editor_dictating(false);
}

/// Takes the card away once Write for me is done with it. A dictation that
/// started meanwhile owns the overlay, and keeps it.
fn finish(app: &AppHandle, run: u64) {
    let store = store(app);
    {
        let mut state = store.lock();
        if state.run != run || state.card.is_none() {
            return;
        }
        state.run += 1;
        state.card = None;
        state.stage = Stage::Idle;
    }
    crate::shortcut::set_write_keys(app, false);
    crate::shortcut::unregister_cancel_shortcut(app);
    set_tray_state(app, TrayIconState::Idle);
    crate::overlay::hide_recording_overlay(app);
}

// --- A spoken request --------------------------------------------------------

/// Called when the Write for me shortcut goes down. False when nothing can
/// write: the card says why, and nothing is recorded.
pub(crate) fn can_listen(app: &AppHandle) -> bool {
    let Err(reason) = availability(app) else {
        return true;
    };
    if !keep_editor_on_failed_start(app, Some(reason)) {
        unavailable(app, reason);
    }
    false
}

/// Give the reason without covering or dismissing the editor. A speech
/// model failure has no writing-provider notice.
pub(crate) fn keep_editor_on_failed_start(app: &AppHandle, reason: Option<WriteNotice>) -> bool {
    store(app).keep_editor_on_failed_start(reason, |reason| {
        play_feedback_sound(app, SoundType::Failed);
        let _ = app.emit_to("bar_toast", "write-editor-unavailable", reason);
    })
}

/// Avoid showing the same unavailable-model notice twice.
pub(crate) fn unavailable(app: &AppHandle, reason: WriteNotice) {
    let showing = matches!(
        store(app).lock().card,
        Some(WriteCard::Notice { reason: shown, .. }) if shown == reason
    );
    if !showing {
        crate::shortcut::register_cancel_shortcut(app);
        notice(app, reason);
    }
}

/// A blocked or failed revision keeps the previous draft available to copy.
fn blocked_revision(stage: &Stage, reason: WriteNotice) -> Option<WriteCard> {
    let Stage::Ready(draft) = stage else {
        return None;
    };
    Some(WriteCard::Notice {
        reason,
        detail: None,
        text: Some(draft.text.clone()),
        request: None,
    })
}

/// Gets the provider ready after checking the field, independently of the
/// listening capsule's delay. It sends nothing the user wrote or selected.
fn prepare_writer(app: &AppHandle, field: &Field) {
    if !field.may_prepare() {
        return;
    }
    let Ok(target) = availability(app) else {
        return;
    };
    let provider = target.offer.provider;
    if store(app)
        .lock()
        .begin_preparation(&provider, Instant::now())
    {
        let server = Arc::clone(&app.state::<Arc<ServerLink>>());
        tauri::async_runtime::spawn(async move { server.warm_write(&provider).await });
    }
}

/// The request starts recording, and its capsule shows at once. Returns the
/// request's run, to tell its speech from anything recorded before it.
pub(crate) fn begin_listening(app: &AppHandle) -> u64 {
    listen(app, false)
}

fn listen(app: &AppHandle, speaking: bool) -> u64 {
    let store = store(app);
    let (card, left, run) = {
        let mut state = store.lock();
        state.run += 1;
        state.listening = None;
        // A draft on screen stays: the request revises it.
        if !matches!(state.stage, Stage::Ready(_)) {
            state.stage = Stage::Idle;
        }
        let left = state.start_handoff();
        let card = WriteCard::Listening {
            selection: state
                .listening
                .as_ref()
                .is_some_and(|edit| changes(&edit.field, edit.base.as_ref())),
            speaking,
            adds_to: state
                .listening
                .as_ref()
                .filter(|edit| edit.dictating)
                .map(EditRequest::insertion),
        };
        state.card = Some(card.clone());
        (card, left, state.run)
    };
    crate::shortcut::set_write_keys(app, false);
    if let Some((opened, previous)) = left {
        hand_over(app, opened, previous);
    }
    show(app, &card);
    run
}

/// The editor's `opened` opening gives way to the request's capsule. The
/// user's app gets the keyboard back at once, before the request reads the
/// window in front. The editor's window stays until the capsule is drawn
/// over it (`overlay_drawn`), so nothing blinks between the two.
fn hand_over(app: &AppHandle, opened: u32, previous: Previous) {
    let _ = app.run_on_main_thread(move || previous.restore());
    // A capsule that never draws must not strand the editor on screen.
    let app = app.clone();
    std::thread::spawn(move || {
        std::thread::sleep(HANDOFF_WAIT);
        let handle = app.clone();
        let _ = app.run_on_main_thread(move || hide_left_editor(&handle, Some(opened)));
    });
}

/// The overlay shows on screen, drawn, so an editor it took over from can
/// go. Runs on the main thread.
pub(crate) fn overlay_drawn(app: &AppHandle) {
    hide_left_editor(app, None);
}

/// Hides the editor's window, unless the editor is open again: a late hide
/// must never take that one away. Runs on the main thread, as opening it
/// does.
fn hide_left_editor(app: &AppHandle, opened: Option<u32>) {
    let left = app
        .try_state::<Arc<WriteStore>>()
        .is_some_and(|store| store.lock().finish_handoff(opened));
    if !left {
        return;
    }
    if let Some(window) = app.get_webview_window(EDITOR) {
        let _ = window.hide();
    }
}

/// Watches the recording of the request listening as `run`, in the
/// background, until speech is heard in it: what the VAD calls speech, or
/// with VAD off, frames at speech level once the start chime is done. Only
/// audio from now on counts, so what was caught as capture started never
/// makes the request speak. Ends once the request stops listening or its
/// recording is handed off.
pub(crate) fn watch_for_speech(app: &AppHandle, recording: Arc<LiveRecording>, run: u64) {
    let app = app.clone();
    let from = recording.sample_count();
    std::thread::spawn(move || {
        let from = speech_from(&recording, from);
        let (onset, window) = (samples(SPEECH_ONSET), samples(SPEECH_WINDOW));
        watch(&app, &recording, run, from, onset, window);
    });
}

fn samples(duration: Duration) -> usize {
    (crate::audio_toolkit::constants::ASR_SAMPLE_RATE as u128 * duration.as_millis() / 1000)
        as usize
}

/// Where speech can start in a recording listened to from `from`: with VAD
/// off, only once the start chime is done.
fn speech_from(recording: &LiveRecording, from: usize) -> usize {
    if recording.vad_heard() {
        from
    } else {
        from + samples(CHIME_GUARD)
    }
}

/// A quick keyboard shortcut or the start chime alone must never take W.
/// Live words also count when the speech detector misses a quiet word.
fn switch_ready(recording: &LiveRecording, from: usize) -> bool {
    recording.has_transcript()
        || recording
            .spoken_since(from, samples(SPEECH_WINDOW))
            .is_some_and(|spoken| spoken >= samples(SPEECH_ONSET))
}

pub(crate) fn watch_for_switch(app: &AppHandle, recording: Arc<LiveRecording>, generation: u64) {
    let app = app.clone();
    std::thread::spawn(move || {
        let audio = app.state::<Arc<crate::managers::audio::AudioRecordingManager>>();
        let from = speech_from(&recording, 0);
        while audio.is_recording_readiness_current(generation) {
            if switch_ready(&recording, from) {
                app.state::<crate::TranscriptionCoordinator>()
                    .dictation_heard(generation);
                break;
            }
            std::thread::sleep(SPEECH_POLL);
        }
    });
}

/// Whether the user has already spoken in this hold, even if they paused
/// before pressing a second key. The start chime alone doesn't count.
pub(crate) fn has_spoken(recording: &LiveRecording) -> bool {
    recording.has_transcript()
        || recording
            .spoken_since(speech_from(recording, 0), usize::MAX)
            .is_some_and(|spoken| spoken >= samples(SPEECH_ONSET))
}

/// A dictation that records as `session` becomes a request where it
/// stands, as when W is pressed during Push to talk. Its recording goes on
/// as the request's, and what was already said in it counts: the card says
/// it hears speech at once. The request works on the field the dictation
/// started in. A field Write for me may not read still records, and then
/// shows its notice with the request to copy (`submit`).
pub(crate) fn take_over(app: &AppHandle, edit: EditRequest, recording: Arc<LiveRecording>) {
    let spoken = has_spoken(&recording);
    let run = listen(app, spoken);
    keep_listening(app, edit);
    if !spoken {
        // The chime happened when dictation started. Don't restart its
        // guard or lose a syllable that straddles the W press.
        let from = speech_from(&recording, 0);
        let app = app.clone();
        std::thread::spawn(move || {
            watch(
                &app,
                &recording,
                run,
                from,
                samples(SPEECH_ONSET),
                samples(SPEECH_WINDOW),
            )
        });
    }
}

fn watch(
    app: &AppHandle,
    recording: &LiveRecording,
    run: u64,
    from: usize,
    onset: usize,
    window: usize,
) {
    loop {
        let listening = {
            let store = store(app);
            let state = store.lock();
            state.run == run
                && matches!(
                    state.card,
                    Some(WriteCard::Listening {
                        speaking: false,
                        ..
                    })
                )
        };
        if !listening {
            return;
        }
        match recording.spoken_since(from, window) {
            None => return,
            Some(spoken) if spoken >= onset => return speech_heard(app, run),
            Some(_) => std::thread::sleep(SPEECH_POLL),
        }
    }
}

/// Speech was heard in the request listening as `run`: its card says so.
/// Live words heard for it count too.
pub(crate) fn speech_heard(app: &AppHandle, run: u64) {
    let store = store(app);
    let mut state = store.lock();
    if state.run != run {
        return;
    }
    if let Some(WriteCard::Listening { speaking, .. }) = &mut state.card {
        if !*speaking {
            *speaking = true;
            let _ = app.emit_to("recording_overlay", "write-card", state.card.as_ref());
        }
    }
}

/// Words were heard in the recording: a request listening says it hears
/// speech. Only the recording that is current shows its words, so they are
/// the request's.
pub(crate) fn words_heard(app: &AppHandle) {
    let run = store(app).lock().run;
    speech_heard(app, run);
}

/// What the request being recorded works on, read while the microphone
/// opens: the field it was made in, or the one a typed request was for.
pub(crate) fn listening_in(app: &AppHandle, session: &DictationSession) -> bool {
    let editing = store(app)
        .lock()
        .listening
        .as_ref()
        .map(|edit| edit.field.clone());
    if let Some(field) = editing {
        if let Some(reason) = field.blocked {
            unavailable(app, reason);
            return false;
        }
        prepare_writer(app, &field);
        return true;
    }
    let edit = request_for(app, session);
    // A pending draft must not bypass the current field's privacy check.
    if let Some(reason) = edit.field.blocked {
        unavailable(app, reason);
        return false;
    }
    keep_listening(app, edit);
    true
}

/// What a dictation W made a request works on: the editor's request, when
/// the dictation started with the editor open, however long it recorded
/// first (`dictation_starts`), or else the field it started in.
pub(crate) fn dictation_request(app: &AppHandle, session: &DictationSession) -> EditRequest {
    let kept = {
        let store = store(app);
        let mut state = store.lock();
        match &state.revising {
            Some(revising) if revising.dictation => state.revising.take(),
            _ => None,
        }
    };
    match kept {
        Some(revising) => revising.edit,
        None => request_for(app, session),
    }
}

/// The field the request was made in, or the one a typed request was for.
pub(crate) fn request_for(app: &AppHandle, session: &DictationSession) -> EditRequest {
    let revising = store(app).lock().revising.take();
    if let Some(edit) = revising.and_then(|revising| revising.fresh(Instant::now())) {
        return edit;
    }
    let screen = session
        .conversation
        .clone()
        .filter(|text| !text.trim().is_empty());
    let field = capture_field(app, session.insertion_snapshot.clone(), screen);
    let base = match &store(app).lock().stage {
        Stage::Ready(draft) => Some((**draft).clone()),
        _ => None,
    };
    EditRequest {
        request: String::new(),
        field,
        base,
        dictating: false,
        caret: None,
    }
}

fn keep_listening(app: &AppHandle, edit: EditRequest) {
    prepare_writer(app, &edit.field);
    let selection = changes(&edit.field, edit.base.as_ref());
    let store = store(app);
    let mut state = store.lock();
    state.listening = Some(edit);
    if let Some(WriteCard::Listening {
        selection: shown, ..
    }) = &mut state.card
    {
        *shown = selection;
        let _ = app.emit_to("recording_overlay", "write-card", state.card.as_ref());
    }
}

/// The user finished speaking. The request is transcribed next.
pub(crate) fn heard(app: &AppHandle) {
    let selection = store(app)
        .lock()
        .listening
        .as_ref()
        .is_some_and(|edit| changes(&edit.field, edit.base.as_ref()));
    present(
        app,
        WriteCard::Working {
            request: None,
            selection,
        },
    );
}

/// Nothing was said, or it could not be transcribed.
pub(crate) fn not_heard(app: &AppHandle, failed: bool) {
    // Dictated while editing: the request comes back as it was typed.
    if let Some(edit) = take_dictating(app) {
        play_feedback_sound(app, SoundType::Failed);
        return open_editor_with(app, edit);
    }
    notice(
        app,
        if failed {
            WriteNotice::Failed
        } else {
            WriteNotice::NotHeard
        },
    );
}

/// The request as it was heard. `guard` keeps Escape and the dictation
/// pipeline tied to this request until the model has answered.
pub(crate) fn spoken(
    app: &AppHandle,
    request: String,
    session: DictationSession,
    guard: Box<dyn Any + Send>,
) {
    // Escape or a duplicate completion must never run an orphaned request.
    let (edit, run) = {
        let store = store(app);
        let mut state = store.lock();
        let Some(edit) = state.listening.take() else {
            return;
        };
        (edit, state.run)
    };
    let request = if edit.dictating {
        let (combined, caret) = edit.with_words(&request);
        // Too long to send whole: the editor shows all of it, to shorten.
        if combined.trim().chars().count() > rules::LONGEST_REQUEST {
            drop(guard);
            return open_editor_with(
                app,
                EditRequest {
                    request: combined,
                    caret: Some(caret),
                    ..edit
                },
            );
        }
        combined.trim().to_owned()
    } else {
        request
    };
    let job = Job {
        request,
        field: edit.field,
        base: edit.base,
        terms: session
            .vocabulary
            .iter()
            .map(|entry| entry.term.clone())
            .collect(),
    };
    submit(app, run, job, Some(guard));
}

// --- Asking the model --------------------------------------------------------

fn submit(app: &AppHandle, run: u64, job: Job, guard: Option<Box<dyn Any + Send>>) {
    if store(app).lock().run != run {
        return;
    }
    // Nothing is sent. Keep the draft for a revision, otherwise the request.
    let refuse = |reason| job_notice(app, run, reason, Some(job.request.clone()));
    let target = match availability(app) {
        Ok(target) => target,
        Err(reason) => return refuse(reason),
    };
    if let Some(reason) = job.field.blocked {
        return refuse(reason);
    }
    generate(app, run, job, target, guard);
}

/// The text before the cursor as the model reads it. Text that was just
/// added stands at its end and is handed over as the target, so it is left
/// out here: the model reads it once.
fn before_target<'a>(before: &'a str, target: Option<(TargetSource, &str)>) -> &'a str {
    match target {
        Some((TargetSource::LastText, added)) => before.strip_suffix(added).unwrap_or(before),
        _ => before,
    }
}

fn material_for<'a>(job: &'a Job, settings: &crate::settings::AppSettings) -> Material<'a> {
    let screen_allowed = settings.screen_vocabulary && settings.write_screen_text == Some(true);
    // A revision is written from what its draft was written from.
    let field = job.base.as_ref().map_or(&job.field, |draft| &draft.field);
    let screen = field
        .screen
        .as_deref()
        .filter(|_| screen_allowed)
        .unwrap_or_default();
    let (target_text, earlier) = match &job.base {
        Some(draft) => (
            Some((TargetSource::Draft, draft.text.as_str())),
            Some(draft.request.as_str()),
        ),
        None => match (&field.selection, &field.added) {
            (Some(selection), _) => (Some((TargetSource::Selection, selection.as_str())), None),
            (None, Some(added)) => (
                Some((TargetSource::LastText, added.text.as_str())),
                added.request.as_deref(),
            ),
            (None, None) => (None, None),
        },
    };
    Material {
        request: &job.request,
        terms: &job.terms,
        target: target_text,
        earlier_request: earlier,
        before_cursor: if settings.screen_vocabulary {
            before_target(&field.before, target_text)
        } else {
            ""
        },
        after_cursor: if settings.screen_vocabulary {
            &field.after
        } else {
            ""
        },
        screen,
        // Never read: the user pastes what they copied into the request.
        clipboard: None,
        place: field.place.as_deref(),
    }
}

fn generate(
    app: &AppHandle,
    run: u64,
    job: Job,
    target: ServerCleanupTarget,
    guard: Option<Box<dyn Any + Send>>,
) {
    let material = material_for(&job, &get_settings(app));
    let field = job.base.as_ref().map_or(&job.field, |draft| &draft.field);
    // The provider fills in the result form, or replies in the text format.
    let message = if target.result {
        rules::form_message(&material, app_class(app, field))
    } else {
        rules::message(&material)
    };
    let message = match message {
        Ok(message) => message,
        Err(refusal) => {
            return job_notice(
                app,
                run,
                match refusal {
                    Refusal::NoRequest => WriteNotice::NotHeard,
                    Refusal::TargetTooLong => WriteNotice::TooLong,
                    Refusal::TargetHoldsSecret => WriteNotice::HoldsSecret,
                },
                None,
            )
        }
    };
    let instructions = if target.result {
        rules::FORM_INSTRUCTIONS
    } else {
        rules::TEXT_INSTRUCTIONS
    };
    let has_target = material.target.is_some();
    let selection = changes(field, job.base.as_ref());
    let store = store(app);
    publish(
        app,
        run,
        Stage::Working,
        WriteCard::Working {
            request: Some(job.request.clone()),
            selection,
        },
        false,
    );
    let app = app.clone();
    tauri::async_runtime::spawn(async move {
        if store.lock().run != run {
            return;
        }
        let server = Arc::clone(&app.state::<Arc<ServerLink>>());
        let turn = ChatTurn {
            instructions,
            input: &message,
        };
        let superseded = async {
            while store.lock().run == run {
                tokio::time::sleep(Duration::from_millis(100)).await;
            }
        };
        let reply = tokio::select! {
            reply = tokio::time::timeout(BUDGET, written(&server, &target, &turn, has_target)) => Some(reply),
            _ = superseded => None,
        };
        // The request is over for the dictation pipeline, whatever came back.
        drop(guard);
        if store.lock().run != run {
            return;
        }
        match reply {
            Some(Ok(Ok(reply))) => show_reply(&app, run, job, reply.ok()),
            Some(Ok(Err(error))) => {
                // Never the provider's message: it can quote the request.
                warn!("Write for me request failed: {:?}", error.problem);
                failed_job(&app, run, job, WriteNotice::Failed);
            }
            Some(Err(_)) => {
                warn!("Write for me request timed out");
                failed_job(&app, run, job, WriteNotice::Failed);
            }
            None => {}
        }
    });
}

/// The kind of app the field is in, by the owner's choices and TalkMate's
/// guesses. Only a place the message names has a class.
fn app_class(app: &AppHandle, field: &Field) -> Option<AppClass> {
    field.place.as_ref()?;
    let destination = field.snapshot.as_ref()?.destination.as_ref()?;
    let chosen = app.state::<Arc<ServerLink>>().selection().chosen_categories;
    AppClass::of(destination, |id| {
        chosen
            .iter()
            .find(|(place, _)| place == id)
            .map(|(_, category)| *category)
    })
}

/// One reply, read: from the `result` form when the provider fills it in,
/// else from the text format. Only an explicit model rejection allows another attempt.
async fn written(
    server: &ServerLink,
    target: &ServerCleanupTarget,
    turn: &ChatTurn<'_>,
    has_target: bool,
) -> Result<Result<Reply, ReplyError>, ServerError> {
    let attempt = async |target: &ServerCleanupTarget| -> Result<_, ServerError> {
        Ok(if target.result {
            rules::read_form(&server.write_form(target, turn, BUDGET).await?, has_target)
        } else {
            rules::read_reply(&server.write_text(target, turn, BUDGET).await?, has_target)
        })
    };
    match attempt(target).await {
        Err(error) if error.problem == ServerProblem::UnknownModel => {
            let alternative = server.writing_alternative(target).ok_or(error)?;
            attempt(&alternative).await
        }
        result => result,
    }
}

/// `text` with the spaces and line breaks `original` starts and ends with,
/// so a replaced sentence keeps its place in the paragraph.
fn keep_edges(original: &str, text: &str) -> String {
    let leading = &original[..original.len() - original.trim_start().len()];
    let trailing = &original[original.trim_end().len()..];
    format!("{leading}{}{trailing}", text.trim())
}

fn resolve_reply(job: Job, reply: Reply, can_paste: bool) -> (Stage, WriteCard) {
    let (text, replaces) = match reply {
        Reply::Insert(text) => (text, false),
        Reply::Replace(text) => (text, true),
        Reply::Answer(text) => {
            let card = WriteCard::Result {
                request: job.request.clone(),
                text,
                action: WriteAction::Copy,
                answer: true,
            };
            return (Stage::Shown(Box::new(edit_of(job))), card);
        }
        Reply::Cannot(detail) => {
            let card = WriteCard::Notice {
                reason: if detail.trim().is_empty() {
                    WriteNotice::Unclear
                } else {
                    WriteNotice::Declined
                },
                detail: (!detail.trim().is_empty()).then_some(detail),
                text: Some(job.request.clone()),
                request: Some(job.request.clone()),
            };
            return (Stage::Shown(Box::new(edit_of(job))), card);
        }
    };
    match written_draft(job, text, replaces, can_paste) {
        Ok(draft) => {
            let card = result_card(&draft);
            (Stage::Ready(Box::new(draft)), card)
        }
        Err(notice) => notice,
    }
}

/// The request a refusal or an answer was for, to edit and send again from
/// what it was written from.
fn edit_of(job: Job) -> EditRequest {
    EditRequest {
        request: job.request,
        field: job.field,
        base: job.base,
        dictating: false,
        caret: None,
    }
}

/// A draft, and what its button does. Replace only takes a selection in a
/// field TalkMate can type in, when the model rewrote it. New text, the text
/// just added and a selection that cannot be typed over are copied.
fn written_draft(
    job: Job,
    text: String,
    replaces: bool,
    can_paste: bool,
) -> Result<Draft, (Stage, WriteCard)> {
    if let Some(base) = job.base {
        // A revised draft goes where its first version would have gone.
        let text = match &base.original {
            Some(original) if base.action == WriteAction::Replace => keep_edges(original, &text),
            _ => text,
        };
        return Ok(Draft {
            request: job.request,
            text,
            ..base
        });
    }
    let field = &job.field;
    let target = match (&field.selection, &field.added) {
        (Some(selection), _) => Some((TargetSource::Selection, selection.clone())),
        (None, Some(added)) => Some((TargetSource::LastText, added.text.clone())),
        (None, None) => None,
    };
    let (action, text, original) = match (replaces, target) {
        (true, Some((source, original))) => {
            if rules::same_text(original.trim(), text.trim()) {
                let card = WriteCard::Notice {
                    reason: WriteNotice::NoChange,
                    detail: None,
                    text: None,
                    request: Some(job.request.clone()),
                };
                return Err((Stage::Shown(Box::new(edit_of(job))), card));
            }
            let editable = source == TargetSource::Selection
                && !field.read_only
                && field.snapshot.as_ref().is_some_and(|shot| !shot.unverified)
                && can_paste;
            if editable {
                let text = keep_edges(&original, &text);
                (WriteAction::Replace, text, Some(original))
            } else {
                (WriteAction::Copy, text, None)
            }
        }
        // `read_reply` refuses a replacement of nothing.
        (true, None) => {
            return Err((
                Stage::Idle,
                WriteCard::Notice {
                    reason: WriteNotice::Unclear,
                    detail: None,
                    text: None,
                    request: None,
                },
            ))
        }
        (false, _) => (WriteAction::Copy, text, None),
    };
    Ok(Draft {
        request: job.request,
        field: job.field,
        action,
        original,
        text,
    })
}

// Check ownership when the main thread actually displays the card. A delayed
// worker (including its failure path) must never take over a newer request.
fn publish(app: &AppHandle, run: u64, stage: Stage, card: WriteCard, failed: bool) {
    let handle = app.clone();
    let _ = app.run_on_main_thread(move || {
        if !store(&handle).lock().publish(run, stage, &card) {
            return;
        }
        if matches!(card, WriteCard::Working { .. }) {
            crate::shortcut::register_cancel_shortcut(&handle);
        } else if failed {
            play_feedback_sound(&handle, SoundType::Failed);
        }
        show(&handle, &card);
    });
}

fn job_notice(app: &AppHandle, run: u64, reason: WriteNotice, text: Option<String>) {
    let handle = app.clone();
    let _ = app.run_on_main_thread(move || {
        notice_with(&handle, Some(run), reason, text);
    });
}

// Once writing starts the draft lives in the job, no longer in Stage::Ready.
fn failed_job(app: &AppHandle, run: u64, job: Job, reason: WriteNotice) {
    job_notice(app, run, reason, job.base.map(|draft| draft.text));
}

fn show_reply(app: &AppHandle, run: u64, job: Job, reply: Option<Reply>) {
    let Some(reply) = reply else {
        return failed_job(app, run, job, WriteNotice::Unclear);
    };
    let can_paste = get_settings(app).paste_method != PasteMethod::None;
    let (stage, card) = resolve_reply(job, reply, can_paste);
    let failed = matches!(card, WriteCard::Notice { .. });
    publish(app, run, stage, card, failed);
}

// --- Replace -------------------------------------------------------------------

/// Only the Replace the visible card offers, pressed on that card, types.
fn replaces(card: Option<&WriteCard>, draft: &Draft) -> bool {
    draft.action == WriteAction::Replace
        && matches!(
            card,
            Some(WriteCard::Result {
                action: WriteAction::Replace,
                ..
            })
        )
}

fn apply_choice(app: &AppHandle) {
    let store = store(app);
    let (draft, run) = {
        let mut state = store.lock();
        let Stage::Ready(draft) = &state.stage else {
            return;
        };
        if state.editor.is_some() || !replaces(state.card.as_ref(), draft) {
            return;
        }
        let Stage::Ready(draft) = std::mem::take(&mut state.stage) else {
            return;
        };
        (draft, state.run)
    };
    crate::shortcut::set_write_keys(app, false);
    apply(app, *draft, run);
}

/// The insertion thread must claim the work while the caller is still waiting.
/// Once claimed, await the actual result rather than reporting a timeout
/// while a paste is in progress.
fn on_insertion_thread<T: Send + 'static>(
    app: &AppHandle,
    work: impl FnOnce(Instant) -> T + Send + 'static,
) -> Option<T> {
    let deadline = Instant::now() + Duration::from_secs(15);
    let (start, waiting) = mpsc::sync_channel(0);
    let (sender, receiver) = mpsc::channel();
    crate::clipboard::dispatch_insertion(app, move || {
        if start.send(()).is_ok() {
            let _ = sender.send(work(deadline));
        }
    })
    .ok()?;
    waiting
        .recv_timeout(deadline.saturating_duration_since(Instant::now()))
        .ok()?;
    receiver.recv().ok()
}

fn apply(app: &AppHandle, draft: Draft, run: u64) {
    let app = app.clone();
    std::thread::spawn(move || match replace(&app, &draft, run) {
        Ok((target, pasted)) => {
            if store(&app).lock().run != run {
                return;
            }
            play_feedback_sound(&app, SoundType::Inserted);
            store(&app).lock().last = Some(LastText {
                target,
                text: pasted,
                request: Some(draft.request.clone()),
                at: Instant::now(),
            });
            finish(&app, run);
        }
        Err(NotReplaced::NotPasted) => {
            job_notice(&app, run, WriteNotice::NotPasted, Some(draft.text));
        }
        Err(NotReplaced::Changed) => {
            let draft = copy_only(draft);
            let card = result_card(&draft);
            publish(&app, run, Stage::Ready(Box::new(draft)), card, true);
        }
    });
}

/// Why Replace typed nothing.
enum NotReplaced {
    /// The field or the selection is no longer what it was, so the result
    /// shows again, to copy.
    Changed,
    /// The paste did not arrive.
    NotPasted,
}

/// `draft` with no selection left to replace.
fn copy_only(draft: Draft) -> Draft {
    Draft {
        action: WriteAction::Copy,
        original: None,
        ..draft
    }
}

/// A full value is optional (for example, a document may be too large).
/// Read it first and always finish with a fresh focused-field snapshot.
fn read_now(
    then: &FocusedInsertionSnapshot,
    replacement: &str,
    value: Option<CorrectionObservationValue>,
    capture: impl FnOnce() -> Option<FocusedInsertionSnapshot>,
) -> Option<(FocusedInsertionSnapshot, String, Option<String>)> {
    let range = then.selection?;
    let full = if let Some(value) = value {
        if value.selection_location != range.location || value.selection_length != range.length {
            return None;
        }
        Some(split_value(&value)?)
    } else {
        None
    };
    let snapshot = capture()?;
    if snapshot.secure
        || snapshot.unverified
        || snapshot.target_identifier != then.target_identifier
        || snapshot.selection != Some(range)
    {
        return None;
    }
    let latest = snapshot
        .context
        .as_ref()
        .map(|ctx| ctx.selected_text.as_str());
    let (selected, expected) = match full {
        Some((before, selected, after)) => {
            if latest.is_some_and(|text| !rules::same_text(text, &selected)) {
                return None;
            }
            (selected, Some(format!("{before}{replacement}{after}")))
        }
        None => (latest?.to_string(), None),
    };
    Some((snapshot, selected, expected))
}

/// Reading the clipboard doesn't mean the editor accepted the replacement.
/// Compare the whole field when available. Looking only for a prefix of the
/// old selection would report a shortened draft as pasted even on failure.
fn replacement_visible(
    current: &FocusedInsertionSnapshot,
    value: Option<&CorrectionObservationValue>,
    expected: Option<&str>,
    text: &str,
) -> bool {
    if let (Some(expected), Some(value)) = (expected, value) {
        return rules::same_text(&value.value, expected);
    }
    current.context.as_ref().is_some_and(|context| {
        rules::same_text(&context.selected_text, text)
            || (context.selected_text.is_empty()
                && rules::still_before_cursor(&context.text_before_cursor, text))
    })
}

fn confirm_replacement(
    app: &AppHandle,
    then: &FocusedInsertionSnapshot,
    expected: Option<&str>,
    text: &str,
    run: u64,
) -> bool {
    let service = app.state::<Arc<FocusedInsertionService>>();
    let deadline = Instant::now() + Duration::from_millis(800);
    while store(app).lock().run == run && Instant::now() < deadline {
        let Ok(Some(current)) = service.capture(false) else {
            return false;
        };
        if current.secure
            || current.unverified
            || current.target_identifier != then.target_identifier
        {
            return false;
        }
        let value = expected.and_then(|_| service.observation_value(&current).ok().flatten());
        if replacement_visible(&current, value.as_ref(), expected, text) {
            return true;
        }
        std::thread::sleep(Duration::from_millis(60));
    }
    false
}

/// Checks the field again and types the draft over the selection it was
/// written for. Returns the field and the text that went in. Any doubt is an
/// error: the caller offers Copy.
fn checked_replacement<T>(
    then: &FocusedInsertionSnapshot,
    original: &str,
    deadline: Instant,
    replacement: &str,
    value: Option<CorrectionObservationValue>,
    capture: impl FnOnce() -> Option<FocusedInsertionSnapshot>,
    paste: impl FnOnce(&FocusedInsertionSnapshot) -> Result<T, NotReplaced>,
) -> Result<(T, Option<String>), NotReplaced> {
    let (snapshot, selected, expected) =
        read_now(then, replacement, value, capture).ok_or(NotReplaced::Changed)?;
    if !rules::same_text(&selected, original) {
        return Err(NotReplaced::Changed);
    }
    if Instant::now() >= deadline {
        return Err(NotReplaced::NotPasted);
    }
    Ok((paste(&snapshot)?, expected))
}

fn replace(
    app: &AppHandle,
    draft: &Draft,
    run: u64,
) -> Result<(FocusedTextTargetIdentifier, String), NotReplaced> {
    // A key still held would turn the paste into another shortcut.
    let deadline = Instant::now() + Duration::from_secs(2);
    while crate::input::paste_modifiers_held() {
        if Instant::now() >= deadline {
            return Err(NotReplaced::NotPasted);
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    let then = draft.field.snapshot.as_ref().ok_or(NotReplaced::Changed)?;
    let original = draft.original.clone().ok_or(NotReplaced::Changed)?;
    let target = then.target_identifier.clone();
    let expected = then.clone();
    let pasted = draft.text.clone();
    let text = pasted.clone();
    let handle = app.clone();
    // Re-read after the queue delay, immediately before typing. Never send.
    let (receipt, expected_value) = on_insertion_thread(app, move |deadline| {
        let service = handle.state::<Arc<FocusedInsertionService>>();
        checked_replacement(
            &expected,
            &original,
            deadline,
            &text,
            service.observation_value(&expected).ok().flatten(),
            || service.capture(false).ok().flatten(),
            |snapshot| {
                if store(&handle).lock().run != run || crate::input::paste_modifiers_held() {
                    return Err(NotReplaced::NotPasted);
                }
                crate::utils::paste(text.clone(), handle.clone(), false, snapshot).map_err(
                    |error| {
                        warn!("Write for me could not paste: {error}");
                        NotReplaced::NotPasted
                    },
                )
            },
        )
    })
    .ok_or(NotReplaced::NotPasted)??;
    if let Some(receipt) = receipt {
        let _ = tauri::async_runtime::block_on(receipt);
    }
    if !confirm_replacement(app, then, expected_value.as_deref(), &pasted, run) {
        return Err(NotReplaced::NotPasted);
    }
    Ok((target, pasted))
}

/// A dictation or another paste of TalkMate's went into `target`. For about
/// 45 seconds, "make it shorter" may work on it. Its result is copied.
pub(crate) fn remember_added(app: &AppHandle, target: &FocusedTextTargetIdentifier, text: &str) {
    if text.trim().is_empty() {
        return;
    }
    if let Some(store) = app.try_state::<Arc<WriteStore>>() {
        store.lock().last = Some(LastText {
            target: target.clone(),
            text: text.to_string(),
            request: None,
            at: Instant::now(),
        });
    }
}

// --- Typing a request --------------------------------------------------------

/// The window that had the keyboard before the editor opened.
#[derive(Clone, Copy, Default)]
struct Previous {
    #[cfg(target_os = "windows")]
    window: isize,
    #[cfg(target_os = "macos")]
    process: i32,
}

impl Previous {
    fn current(snapshot: Option<&FocusedInsertionSnapshot>) -> Self {
        #[cfg(target_os = "windows")]
        {
            let _ = snapshot;
            use windows::Win32::UI::WindowsAndMessaging::GetForegroundWindow;
            Self {
                window: unsafe { GetForegroundWindow() }.0 as isize,
            }
        }
        #[cfg(target_os = "macos")]
        {
            Self {
                process: snapshot
                    .map(|snapshot| snapshot.target_identifier.process_identifier as i32)
                    .or_else(crate::insertion::frontmost_process)
                    .unwrap_or_default(),
            }
        }
        #[cfg(not(any(target_os = "windows", target_os = "macos")))]
        {
            let _ = snapshot;
            Self {}
        }
    }

    /// Gives the keyboard back, so the result can go where the user was.
    fn restore(self) {
        #[cfg(target_os = "windows")]
        {
            use windows::Win32::Foundation::HWND;
            use windows::Win32::UI::WindowsAndMessaging::{IsWindow, SetForegroundWindow};
            let window = HWND(self.window as *mut _);
            unsafe {
                if self.window != 0 && IsWindow(Some(window)).as_bool() {
                    let _ = SetForegroundWindow(window);
                }
            }
        }
        #[cfg(target_os = "macos")]
        {
            use objc2_app_kit::{NSApplicationActivationOptions, NSRunningApplication};
            if self.process > 0 {
                if let Some(application) =
                    NSRunningApplication::runningApplicationWithProcessIdentifier(self.process)
                {
                    application.activateWithOptions(NSApplicationActivationOptions::empty());
                }
            }
        }
    }
}

/// The request a card's pencil edits: a draft's, to revise it, or an
/// answer's or a refusal's, to ask again about the same text.
fn edit_context(stage: &Stage) -> Option<EditRequest> {
    match stage {
        Stage::Ready(draft) => Some(EditRequest {
            request: draft.request.clone(),
            field: draft.field.clone(),
            base: Some((**draft).clone()),
            dictating: false,
            caret: None,
        }),
        Stage::Shown(edit) => Some((**edit).clone()),
        _ => None,
    }
}

// Returning an interrupted addition is local editing, even if the model
// stopped being available while the user was speaking.
fn prepare_editor(
    mut edit: EditRequest,
    ready: impl FnOnce() -> Result<(), WriteNotice>,
) -> Result<EditRequest, WriteNotice> {
    if !edit.dictating {
        ready()?;
    }
    edit.dictating = false;
    Ok(edit)
}

/// Both the listening card and the pencil already have the original
/// selection. Never recapture context from an app that may have changed.
pub(crate) fn open_editor_with(app: &AppHandle, edit: EditRequest) {
    let edit = match prepare_editor(edit, || availability(app).map(|_| ())) {
        Ok(edit) => edit,
        Err(reason) => return unavailable(app, reason),
    };
    let store = store(app);
    let previous = Previous::current(edit.field.snapshot.as_ref());
    let Some((had_card, opened)) =
        store.open_editor(edit, previous, |tray| set_tray_state(app, tray))
    else {
        return;
    };
    crate::shortcut::set_write_keys(app, false);
    if had_card {
        crate::shortcut::unregister_cancel_shortcut(app);
        crate::overlay::hide_recording_overlay(app);
    }
    focus_editor(app, opened);
}

/// Opens the editor as its `opened` opening. The window is made on a thread
/// of its own: on Windows, a webview made on the main thread while it
/// handles a command or an event never finishes, and the app hangs.
/// Only placement, visibility and keyboard focus need the main thread.
fn focus_editor(app: &AppHandle, opened: u32) {
    let handle = app.clone();
    std::thread::spawn(move || {
        let (width, height) = crate::overlay::write_editor_size(&get_settings(&handle));
        let window = match editor_window(&handle, width, height) {
            Ok(window) => window,
            Err(error) => {
                warn!("The Write for me editor could not open: {error}");
                return editor_failed(&handle, opened);
            }
        };
        let app = handle.clone();
        let queued = handle.run_on_main_thread(move || {
            // Closed, or opened again, while the window was made.
            if !is_open(&app, opened) {
                return;
            }
            // Exactly where the Dictation Capsule shows, with room for the card.
            crate::overlay::place_like_capsule(&app, &window, width, height);
            let shown = window
                .show()
                .and_then(|_| window.set_focus())
                .and_then(|_| window.emit("write-editor", ()));
            if let Err(error) = shown {
                warn!("The Write for me editor could not be shown: {error}");
                let _ = window.hide();
                editor_failed(&app, opened);
            }
        });
        if let Err(error) = queued {
            warn!("Could not schedule the Write for me editor: {error}");
            editor_failed(&handle, opened);
        }
    });
}

/// The editor's window, made hidden the first time. Never on the main
/// thread (`focus_editor`).
fn editor_window(app: &AppHandle, width: f64, height: f64) -> tauri::Result<tauri::WebviewWindow> {
    if let Some(window) = app.get_webview_window(EDITOR) {
        return Ok(window);
    }
    let built =
        tauri::WebviewWindowBuilder::new(app, EDITOR, tauri::WebviewUrl::App(EDITOR_URL.into()))
            .title("Write for me")
            .inner_size(width, height)
            .resizable(false)
            .maximizable(false)
            .minimizable(false)
            .decorations(false)
            .shadow(false)
            .transparent(true)
            .always_on_top(true)
            .skip_taskbar(true)
            .visible(false)
            .build();
    #[cfg(target_os = "windows")]
    if let Ok(window) = &built {
        without_window_animations(window);
    }
    // Two openings in quick succession: the other one made it.
    built.or_else(|error| app.get_webview_window(EDITOR).ok_or(error))
}

/// Windows fades and shrinks a window as it hides. The editor's would show
/// through the capsule that takes its place, as a second card closing.
#[cfg(target_os = "windows")]
fn without_window_animations(window: &tauri::WebviewWindow) {
    use windows::core::{BOOL, HRESULT};
    use windows::Win32::Foundation::HWND;
    // The window manager's own call, which the `windows` features in use do
    // not cover.
    windows::core::link!("dwmapi.dll" "system" fn DwmSetWindowAttribute(window: HWND, attribute: u32, value: *const core::ffi::c_void, size: u32) -> HRESULT);
    const DWMWA_TRANSITIONS_FORCEDISABLED: u32 = 3;

    let disabled = BOOL(1);
    let Ok(hwnd) = window.hwnd() else {
        return;
    };
    let set = unsafe {
        DwmSetWindowAttribute(
            hwnd,
            DWMWA_TRANSITIONS_FORCEDISABLED,
            (&raw const disabled).cast(),
            size_of::<BOOL>() as u32,
        )
    };
    if let Err(error) = set.ok() {
        debug!("The Write for me editor keeps its window animations: {error}");
    }
}

fn is_open(app: &AppHandle, opened: u32) -> bool {
    store(app)
        .lock()
        .editor
        .as_ref()
        .is_some_and(|editor| editor.opened == opened)
}

/// The editor could not open: what it replaced shows again.
fn editor_failed(app: &AppHandle, opened: u32) {
    let card = store(app).lock().editor_failed(opened);
    if let Some(card) = card {
        play_feedback_sound(app, SoundType::Failed);
        crate::shortcut::register_cancel_shortcut(app);
        show(app, &card);
    }
}

/// A dictation starts while the editor is open. The editor closes and gives
/// the keyboard back at once, before the dictation reads where it goes, so
/// its words go where the user was, never into the editor. The editor's
/// request stays with the dictation: W pressed during it makes a request
/// about the same text (`take_over`). Otherwise, any card goes.
pub(crate) fn dictation_starts(app: &AppHandle) {
    let previous = store(app).lock().dictation_takes_editor();
    crate::shortcut::set_write_keys(app, false);
    let Some(previous) = previous else {
        return;
    };
    if let Some(window) = app.get_webview_window(EDITOR) {
        let _ = window.hide();
    }
    previous.restore();
}

/// Hides the editor. `previous` gets the keyboard back.
fn hide_editor(app: &AppHandle, previous: Option<Previous>) {
    let handle = app.clone();
    let _ = app.run_on_main_thread(move || {
        if let Some(window) = handle.get_webview_window(EDITOR) {
            let _ = window.hide();
        }
        if let Some(previous) = previous {
            previous.restore();
        }
    });
}

/// Starts a spoken request from the tray menu, as the shortcut does. The
/// menu is given a moment to close, so the window the user was in has the
/// keyboard again when its field is read.
pub(crate) fn listen_in_background(app: &AppHandle) {
    let app = app.clone();
    std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(150));
        crate::signal_handle::send_transcription_input(&app, WRITE_ID, "Tray menu");
    });
}

// --- Commands ----------------------------------------------------------------

/// The card to draw, for an overlay that missed its event.
#[tauri::command]
#[specta::specta]
pub fn get_write_card(app: AppHandle) -> Option<WriteCard> {
    store(&app).lock().card.clone()
}

/// Escape closes the card. Tab, Shift+Tab and Enter move through a result's
/// controls and press one, once the card is drawn.
#[tauri::command]
#[specta::specta]
pub fn arm_write_shortcuts(app: AppHandle) {
    let card = store(&app).lock().card.clone();
    if let Some(card) = card {
        crate::shortcut::register_cancel_shortcut(&app);
        crate::shortcut::set_write_keys(&app, takes_keys(&card));
    }
}

/// Replace, pressed on a result that offers it. Copy happens in the card.
#[tauri::command]
#[specta::specta]
pub fn write_accept(app: AppHandle, action: WriteAction) {
    if action == WriteAction::Replace {
        apply_choice(&app);
    }
}

/// The pencil on a result, an answer or a refusal: edit its request.
///
/// Async, so it never runs on the main thread: the editor's window may be
/// made now (`focus_editor`).
#[tauri::command]
#[specta::specta]
pub async fn write_edit_request(app: AppHandle) {
    let edit = edit_context(&store(&app).lock().stage);
    if let Some(edit) = edit {
        open_editor_with(&app, edit);
    }
}

/// Opens Settings where the model that writes is chosen.
#[tauri::command]
#[specta::specta]
pub fn write_open_settings(app: AppHandle) {
    crate::utils::cancel_current_operation(&app);
    crate::window_presentation::main(&app, Some("settings/ai_models".into()));
}

#[tauri::command]
#[specta::specta]
pub fn get_write_editor(app: AppHandle) -> Option<WriteEditor> {
    let store = store(&app);
    let state = store.lock();
    let editor = state.editor.as_ref()?;
    Some(WriteEditor {
        request: editor.edit.request.clone(),
        caret: editor.edit.caret,
        selection: changes(&editor.edit.field, editor.edit.base.as_ref()),
        opened: editor.opened,
    })
}

/// The request was typed. The editor closes, the user's app gets the
/// keyboard back, and the model writes.
#[tauri::command]
#[specta::specta]
pub fn write_submit(app: AppHandle, request: String) {
    if request.trim().is_empty() || request.trim().chars().count() > rules::LONGEST_REQUEST {
        return;
    }
    let Some((editor, run)) = store(&app).lock().take_submission() else {
        return;
    };
    hide_editor(&app, Some(editor.previous));
    let job = Job {
        request: request.trim().to_string(),
        base: editor.edit.base,
        terms: app
            .state::<Arc<crate::stores::TalkMateStores>>()
            .vocabulary_entries()
            .into_iter()
            .map(|entry| entry.term)
            .collect(),
        field: editor.edit.field,
    };
    std::thread::spawn(move || submit(&app, run, job, None));
}

/// The waveform in the editor: say the request instead. The editor closes,
/// the user's app gets the keyboard back, and a fresh request records for
/// the same text until ✓ or the shortcut finishes it.
#[tauri::command]
#[specta::specta]
pub fn write_speak_instead(app: AppHandle) {
    let (editor, run) = {
        let store = store(&app);
        let mut state = store.lock();
        let Some(editor) = state.editor.take() else {
            return;
        };
        state.run += 1;
        state.revising = Some(Revising::new(editor.edit.clone()));
        (editor, state.run)
    };
    hide_editor(&app, Some(editor.previous));
    std::thread::spawn(move || {
        std::thread::sleep(SPEAK_INSTEAD_DELAY);
        // Escape or another request meanwhile takes the place of this one.
        let current = {
            let store = store(&app);
            let state = store.lock();
            state.run == run && state.revising.is_some()
        };
        if current {
            crate::signal_handle::send_transcription_input(&app, WRITE_ID, "Say it instead");
        }
    });
}

/// The request's card, clicked while listening: type the request instead.
/// The microphone stops, and nothing heard is transcribed or sent. The
/// editor opens with `heard`, the words shown so far, for the same text.
#[tauri::command]
#[specta::specta]
pub fn write_type_instead(app: AppHandle, heard: String) {
    let run = {
        let store = store(&app);
        let state = store.lock();
        if !matches!(state.card, Some(WriteCard::Listening { .. })) {
            return;
        }
        state.run
    };
    // Checked again where recordings start and stop, so a request or
    // dictation started since is never cancelled.
    if let Some(coordinator) = app.try_state::<crate::TranscriptionCoordinator>() {
        coordinator.write_type_instead(run, heard);
    }
}

/// The coordinator captures the field before handling another command.
/// Ignore a late click if a newer operation has started since then.
pub(crate) fn take_listening(app: &AppHandle, run: u64, heard: String) -> Option<EditRequest> {
    let store = store(app);
    let mut state = store.lock();
    if state.run != run || !matches!(state.card, Some(WriteCard::Listening { .. })) {
        return None;
    }
    let mut edit = state.listening.take()?;
    if edit.dictating {
        return Some(edit.typed(&heard));
    }
    if !heard.is_empty() {
        edit.request = heard;
        edit.caret = None;
    }
    Some(edit)
}

/// The editor's `opened` opening was closed without a request: Escape,
/// cancel or a click elsewhere. Write for me ends; nothing it showed comes
/// back. `restore` gives the keyboard back (Escape, cancel); a click
/// elsewhere already moved it. A close from an earlier opening changes
/// nothing.
#[tauri::command]
#[specta::specta]
pub fn write_editor_close(app: AppHandle, restore: bool, opened: u32) {
    let editor = {
        let store = store(&app);
        let mut state = store.lock();
        let Some(editor) = state.take_editor(opened) else {
            return;
        };
        state.discard();
        editor
    };
    crate::shortcut::set_write_keys(&app, false);
    hide_editor(&app, restore.then_some(editor.previous));
    crate::actions::present_unsaved_dictation_soon(&app);
}

/// What is typed in the editor's `opened` opening and where its caret is,
/// as either changes, so a dictation started from it keeps every word and
/// goes where the caret was. `revision` counts the changes.
#[tauri::command]
#[specta::specta]
pub fn write_editor_text(
    app: AppHandle,
    opened: u32,
    revision: u32,
    request: String,
    caret: WriteCaret,
) {
    let store = store(&app);
    let mut state = store.lock();
    if state.update_editor(opened, revision, request, caret) {
        let _ = app.emit_to("recording_overlay", "write-card", state.card.as_ref());
    }
}

/// Whether Write for me may read the text the window shows.
#[tauri::command]
#[specta::specta]
pub fn change_write_screen_text_setting(app: AppHandle, enabled: bool) -> Result<(), String> {
    let mut settings = get_settings(&app);
    settings.write_screen_text = Some(enabled);
    if !enabled {
        app.state::<Arc<crate::dictation_session::DictationSessionStore>>()
            .forget_write_window_context();
    }
    write_settings(&app, settings);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::insertion::FocusedTextSelection;
    use talkmate_core::styling::{Destination, Place};
    use talkmate_core::FocusedTextContext;

    #[tokio::test]
    async fn writing_retries_a_rejected_model_but_never_a_rate_limit() {
        use crate::talkmate_server::tests::{cleanup_link, recording_replies};
        for (problem, count) in [("unknown_model", 2), ("usage_limit", 1)] {
            let error =
                serde_json::json!({"error":{"problem":problem,"message":"refused"}}).to_string();
            let (port, requests) = recording_replies("400 Bad Request", std::iter::repeat(error));
            let status = crate::server_status::tests::status(serde_json::json!({
                "text": [{"id":"claude_api","name":"Claude","kind":"chat","ready":true,
                    "models":[{"id":"other","name":"Other"},{"id":"claude-haiku-5-5","name":"Haiku"}]}]
            }));
            let link = cleanup_link(&format!("http://127.0.0.1:{port}"), status);
            let target = link.writing_target().unwrap();
            let turn = ChatTurn {
                instructions: "Write.",
                input: "Say hi.",
            };
            assert!(written(&link, &target, &turn, false).await.is_err());
            let sent: Vec<_> = requests.try_iter().collect();
            assert_eq!(sent.len(), count);
            assert!(sent[0].contains("claude-haiku-5-5"));
            if count == 2 {
                assert!(sent[1].contains(r#""model":"other""#));
                assert!(sent[1].contains(r#""provider":"claude_api""#));
            }
        }
    }

    fn editor(opened: u32, request: &str, card: Option<WriteCard>) -> Editor {
        Editor {
            opened,
            edit: EditRequest {
                request: request.into(),
                ..Default::default()
            },
            previous: Previous::default(),
            card,
        }
    }

    fn typed(request: &str) -> EditRequest {
        EditRequest {
            request: request.into(),
            dictating: true,
            ..Default::default()
        }
    }

    /// A request dictated into, with `|` where the caret is, or one either
    /// side of the selection.
    fn typed_at(marked: &str) -> EditRequest {
        let mut marks = marked.match_indices('|').map(|(at, _)| at);
        let start = marks.next().expect("a caret");
        let end = marks.next().map_or(start, |end| end - 1);
        let request = marked.replace('|', "");
        let units = |bytes: usize| utf16_len(&request[..bytes]);
        EditRequest {
            caret: Some(WriteCaret {
                start: units(start),
                end: units(end),
            }),
            ..typed(&request)
        }
    }

    fn said(marked: &str, words: &str) -> String {
        typed_at(marked).with_words(words).0
    }

    #[test]
    fn a_copied_card_goes_but_a_newer_request_and_the_editor_stay() {
        let result = || WriteCard::Result {
            request: "reply".into(),
            text: "Friday works.".into(),
            action: WriteAction::Copy,
            answer: false,
        };
        let mut state = State {
            card: Some(result()),
            ..State::default()
        };
        assert!(state.discard_card());
        assert!(state.card.is_none());
        assert!(!state.discard_card());
        // The copy ended after a new request began to listen.
        state.card = Some(WriteCard::Listening {
            selection: false,
            speaking: false,
            adds_to: None,
        });
        let run = state.run;
        assert!(!state.discard_card());
        assert!(state.card.is_some() && state.run == run);
        // Or after Edit request opened the editor.
        state.card = Some(result());
        state.editor = Some(editor(3, "reply", None));
        assert!(!state.discard_card());
        assert!(state.editor.is_some());
    }

    #[test]
    fn a_late_hide_never_takes_an_editor_opened_again() {
        // Open: neither the capsule nor the wait hides it.
        let mut state = State {
            opened: 3,
            editor: Some(editor(3, "reply", None)),
            ..State::default()
        };
        assert!(!state.finish_handoff(None));
        assert!(!state.finish_handoff(Some(3)));
        // Dictating into it: the capsule, once drawn, or the wait hides it.
        assert!(state.start_handoff().is_some());
        assert!(state.finish_handoff(None));
        assert!(!state.finish_handoff(Some(3)));
        assert!(!state.finish_handoff(None));
        // Cancelled, so the typed request is back: the first wait is late.
        state.opened = 4;
        state.editor = Some(editor(4, "reply", None));
        assert!(!state.finish_handoff(None));
        assert!(!state.finish_handoff(Some(3)));
        // Dictating again: only the newer wait, or the capsule, hides it.
        assert!(state.start_handoff().is_some());
        assert!(!state.finish_handoff(Some(3)));
        assert!(state.finish_handoff(Some(4)));
        assert!(!state.finish_handoff(None));
    }

    #[test]
    fn a_late_keystroke_updates_only_the_dictation_that_took_this_editor() {
        let caret = |at| WriteCaret { start: at, end: at };
        let mut state = State {
            opened: 3,
            editor: Some(editor(3, "reply", None)),
            ..State::default()
        };
        state.update_editor(3, 1, "reply to Sa".into(), caret(11));
        let mut edit = state.editor.take().unwrap().edit;
        edit.dictating = true;
        state.card = Some(WriteCard::Listening {
            selection: true,
            speaking: false,
            adds_to: Some(edit.insertion()),
        });
        state.listening = Some(edit);
        assert!(state.update_editor(3, 2, "reply to Sam".into(), caret(12)));
        assert!(!state.update_editor(2, 3, "old request".into(), caret(0)));
        assert!(
            matches!(state.card, Some(WriteCard::Listening { adds_to: Some(ref adds), .. }) if adds.before == "reply to Sam" && adds.after.is_empty())
        );
        let edit = state.listening.take().unwrap();
        assert_eq!(
            edit.with_words("about tomorrow").0,
            "reply to Sam about tomorrow"
        );
        assert!(!state.update_editor(3, 4, "late change".into(), caret(0)));
    }

    #[test]
    fn a_click_or_an_arrow_key_moves_where_the_words_go_without_any_typing() {
        let mut state = State {
            opened: 5,
            editor: Some(editor(5, "reply to Sam", None)),
            ..State::default()
        };
        // Clicked before "Sam": the same text, another caret.
        state.update_editor(5, 1, "reply to Sam".into(), WriteCaret { start: 9, end: 9 });
        // An earlier report that arrives late, and one from another opening.
        state.update_editor(5, 1, "reply to Sam".into(), WriteCaret { start: 0, end: 0 });
        state.update_editor(4, 9, "older".into(), WriteCaret { start: 2, end: 2 });
        let editor = state.editor.as_mut().unwrap();
        assert_eq!(editor.edit.parts(), ("reply to ", "", "Sam"));
        // The shortcut comes first, then the last arrow key: it still counts.
        editor.edit.dictating = true;
        state.card = Some(WriteCard::Listening {
            selection: false,
            speaking: false,
            adds_to: None,
        });
        state.start_handoff();
        assert!(state.update_editor(5, 2, "reply to Sam".into(), WriteCaret { start: 5, end: 8 },));
        assert!(matches!(
            state.card,
            Some(WriteCard::Listening { adds_to: Some(ref adds), .. })
                if adds.before == "reply" && adds.selected == " to" && adds.after == " Sam"
        ));
        assert_eq!(
            state.listening.take().unwrap().with_words("back to").0,
            "reply back to Sam"
        );
    }

    #[test]
    fn dictated_words_go_at_the_end_of_a_request_with_no_caret() {
        let with = |request: &str, words: &str| typed(request).with_words(words).0;
        assert_eq!(
            with("reply to Sam", "and say Friday works."),
            "reply to Sam and say Friday works."
        );
        // Natural spacing: none doubled, none before punctuation.
        assert_eq!(
            with("make it shorter ", " please"),
            "make it shorter please"
        );
        assert_eq!(
            with("make it shorter", ", please."),
            "make it shorter, please."
        );
        assert_eq!(with("", "Make it shorter."), "Make it shorter.");
        assert_eq!(
            with("Include the following:\n", "Thursday"),
            "Include the following:\nThursday"
        );
        // Back in the editor: the typed request, with any words heard, and
        // no longer dictated into.
        let back = prepare_editor(typed("reply to Sam").typed(""), || {
            Err(WriteNotice::NotReady)
        })
        .unwrap();
        assert_eq!(back.request, "reply to Sam");
        assert!(!back.dictating);
        assert_eq!(
            typed("reply to Sam").typed("warmly").request,
            "reply to Sam warmly"
        );
    }

    #[test]
    fn dictated_words_go_in_at_the_caret_and_keep_both_sides() {
        assert_eq!(said("reply to |Sam", "my friend"), "reply to my friend Sam");
        assert_eq!(said("reply to| Sam", "my friend"), "reply to my friend Sam");
        assert_eq!(said("|reply to Sam", "Please"), "Please reply to Sam");
        assert_eq!(said("reply to Sam|", "today"), "reply to Sam today");
        // Against punctuation and inside brackets, as a dictation is spaced.
        assert_eq!(
            said("reply to Sam|, please", "today"),
            "reply to Sam today, please"
        );
        assert_eq!(
            said("reply (|) to Sam", "briefly"),
            "reply (briefly) to Sam"
        );
        // A line of its own keeps its line breaks.
        assert_eq!(
            said("Include:\n|\nThanks", "Thursday"),
            "Include:\nThursday \nThanks"
        );
        // Nothing said changes nothing, whatever is selected.
        assert_eq!(
            typed_at("reply |to| Sam").typed("  ").request,
            "reply to Sam"
        );
    }

    #[test]
    fn dictated_words_replace_the_selection_as_typing_would() {
        assert_eq!(said("reply to |Sam|", "Alex"), "reply to Alex");
        assert_eq!(
            said("reply |to Sam| warmly", "to Alex"),
            "reply to Alex warmly"
        );
        assert_eq!(
            said("|reply to Sam|", "Make it shorter."),
            "Make it shorter."
        );
        // Cancelled, silent or failed: the request and its selection are back.
        let back = typed_at("reply to |Sam|").typed("");
        assert_eq!(back.request, "reply to Sam");
        assert_eq!(back.caret, Some(WriteCaret { start: 9, end: 12 }));
        // Typed instead, mid-dictation: the caret follows the words heard.
        let back = prepare_editor(typed_at("reply to |Sam| warmly").typed("Alex"), || {
            Err(WriteNotice::NotReady)
        })
        .unwrap();
        assert!(!back.dictating);
        assert_eq!(back.request, "reply to Alex warmly");
        assert_eq!(back.caret, Some(WriteCaret { start: 13, end: 13 }));
        // Said instead: the whole request again, wherever the caret was.
        let again = Revising::new(typed_at("reply to |Sam|")).edit;
        assert!(!again.dictating && again.caret.is_none());
    }

    #[test]
    fn the_caret_counts_as_the_field_does_and_never_splits_a_character() {
        // An emoji is two units, an accented letter one, CJK one each. The
        // spacing is the dictation formatter's own.
        assert_eq!(said("ciao 👋| José", "amigo"), "ciao 👋 amigo José");
        assert_eq!(
            said("返信|してください", "丁寧に"),
            "返信 丁寧に してください"
        );
        assert_eq!(said("José |👋👋| ok", "hola"), "José hola ok");
        let request = "a👋b";
        assert_eq!(byte_at(request, 0), 0);
        assert_eq!(byte_at(request, 1), 1);
        // Inside the emoji: back to its start.
        assert_eq!(byte_at(request, 2), 1);
        assert_eq!(byte_at(request, 3), 5);
        assert_eq!(byte_at(request, 4), 6);
        assert_eq!(byte_at(request, 99), 6);
        // A stale caret past the end, or one that ends before it starts.
        let stale = EditRequest {
            caret: Some(WriteCaret { start: 40, end: 2 }),
            ..typed("reply")
        };
        assert_eq!(stale.with_words("now").0, "reply now");
        let (text, caret) = typed_at("ciao 👋| José").with_words("amigo");
        assert_eq!(caret.start, 13);
        assert_eq!(byte_at(&text, caret.start), "ciao 👋 amigo".len());
    }

    #[test]
    fn only_the_editor_shown_can_be_closed() {
        let mut state = State {
            editor: Some(editor(2, "shorter", None)),
            ..Default::default()
        };
        // A blur or a failure from the opening before.
        assert!(state.take_editor(1).is_none());
        assert!(state.editor_failed(1).is_none());
        assert_eq!(state.editor.as_ref().unwrap().opened, 2);
        assert!(state.take_editor(2).is_some());
        assert!(state.take_editor(2).is_none());
    }

    #[test]
    fn an_editor_that_cannot_open_gives_back_what_it_replaced() {
        let result = WriteCard::Result {
            request: "reply yes".into(),
            text: "Yes, Friday works.".into(),
            action: WriteAction::Copy,
            answer: false,
        };
        let mut state = State {
            editor: Some(editor(1, "reply yes", Some(result.clone()))),
            ..Default::default()
        };
        let card = state.editor_failed(1).unwrap();
        assert!(matches!(&card, WriteCard::Result { text, .. } if text == "Yes, Friday works."));
        assert!(matches!(state.card, Some(WriteCard::Result { .. })));
        assert!(state.editor.is_none());
        // Typing instead of a request that was listening: what was heard
        // can still be copied.
        state.editor = Some(editor(
            2,
            "make it",
            Some(WriteCard::Listening {
                selection: false,
                speaking: true,
                adds_to: None,
            }),
        ));
        assert!(matches!(
            state.editor_failed(2),
            Some(WriteCard::Notice {
                reason: WriteNotice::Failed,
                text: Some(text),
                ..
            }) if text == "make it"
        ));
    }

    #[test]
    fn a_dictation_from_the_editor_keeps_its_request_only_for_w() {
        let mut state = State {
            editor: Some(editor(3, "make it friendlier", None)),
            ..Default::default()
        };
        assert!(state.dictation_takes_editor().is_some());
        assert!(state.editor.is_none());
        let kept = state.revising.take().unwrap();
        assert!(kept.dictation);
        assert_eq!(kept.edit.request, "make it friendlier");
        // A Write for me request started later never takes it.
        assert!(Revising::for_dictation(EditRequest::default())
            .fresh(Instant::now())
            .is_none());
        assert!(Revising::new(EditRequest::default())
            .fresh(Instant::now())
            .is_some());
        // Without the editor, nothing is kept.
        assert!(state.dictation_takes_editor().is_none());
        assert!(state.revising.is_none());
    }

    #[test]
    fn a_tap_reuses_preparation_but_a_changed_provider_or_later_request_does_not() {
        let mut state = State::default();
        let start = Instant::now();
        assert!(state.begin_preparation("claude_code", start));
        assert!(!state.begin_preparation("claude_code", start + Duration::from_millis(300)));
        assert!(state.begin_preparation("codex", start + Duration::from_millis(350)));
        assert!(state.begin_preparation("codex", start + Duration::from_secs(2)));
    }

    fn target(element: i32) -> FocusedTextTargetIdentifier {
        FocusedTextTargetIdentifier {
            process_identifier: 4242,
            element_identifier: vec![element],
        }
    }

    fn snapshot(before: &str, selected: &str, after: &str) -> FocusedInsertionSnapshot {
        FocusedInsertionSnapshot {
            target_identifier: target(1),
            selection: Some(FocusedTextSelection {
                location: before.encode_utf16().count(),
                length: selected.encode_utf16().count(),
            }),
            context: Some(FocusedTextContext {
                text_before_cursor: before.into(),
                selected_text: selected.into(),
                text_after_cursor: after.into(),
            }),
            secure: false,
            destination: Some(Destination::new(Place::app("notepad.exe", "Notepad"))),
            numeric: None,
            unverified: false,
        }
    }

    fn value(before: &str, selected: &str, after: &str) -> CorrectionObservationValue {
        CorrectionObservationValue {
            value: format!("{before}{selected}{after}"),
            selection_location: before.encode_utf16().count(),
            selection_length: selected.encode_utf16().count(),
        }
    }

    fn last(text: &str, age: Duration) -> LastText {
        LastText {
            target: target(1),
            text: text.into(),
            request: None,
            at: Instant::now() - age,
        }
    }

    fn job(field: Field) -> Job {
        Job {
            request: "make it shorter".into(),
            field,
            base: None,
            terms: Vec::new(),
        }
    }

    fn draft_from(job: Job, reply: Reply, can_paste: bool) -> Result<Draft, WriteCard> {
        let (stage, card) = resolve_reply(job, reply, can_paste);
        match stage {
            Stage::Ready(draft) => Ok(*draft),
            _ => Err(card),
        }
    }

    fn selected(text: &str) -> Field {
        read_field(
            Some(snapshot("Dear Sam, ", text, " Thanks")),
            Some(value("Dear Sam, ", text, " Thanks")),
            None,
            None,
            true,
        )
    }

    fn read_only(text: &str, app: &str) -> ReadOnlySelection {
        ReadOnlySelection {
            process_identifier: 777,
            secure: false,
            destination: Some(Destination::new(Place::app(
                &format!("{}.exe", app.to_lowercase()),
                app,
            ))),
            text: Some(text.into()),
        }
    }

    #[test]
    fn a_request_always_shows_its_card_and_results_are_modal_sized() {
        for card in [
            WriteCard::Listening {
                selection: false,
                speaking: false,
                adds_to: None,
            },
            WriteCard::Working {
                request: None,
                selection: true,
            },
        ] {
            assert_eq!(layout(&card), WriteLayout::Capsule { transcript: true });
        }
        let result = WriteCard::Result {
            request: "write".into(),
            text: "A long line of a draft.\n".repeat(200),
            action: WriteAction::Copy,
            answer: false,
        };
        let card = |lines, long_request| WriteLayout::Card {
            lines,
            long_request,
        };
        assert_eq!(layout(&result), card(10, false));
        // A notice makes room for text to copy, up to the modal's six lines,
        // but not for the request it already quotes.
        let notice = |text: Option<&str>, request: Option<&str>| {
            layout(&WriteCard::Notice {
                reason: WriteNotice::Failed,
                detail: None,
                text: text.map(Into::into),
                request: request.map(Into::into),
            })
        };
        let long = "Reply that Friday works, and ask who's bringing the projector";
        assert_eq!(notice(None, None), card(3, false));
        assert_eq!(notice(Some("One line."), None), card(4, false));
        assert_eq!(notice(Some(&"Line.\n".repeat(9)), None), card(6, false));
        assert_eq!(notice(Some(long), Some(long)), card(3, true));
    }

    #[test]
    fn a_draft_whose_selection_changed_is_only_copied() {
        let (stage, _) = resolve_reply(job(selected("Old")), Reply::Replace("New".into()), true);
        let Stage::Ready(draft) = stage else {
            panic!("draft lost")
        };
        let then = draft.field.snapshot.as_ref().unwrap();
        let check = |snapshot, value, deadline| {
            checked_replacement(
                then,
                draft.original.as_deref().unwrap(),
                deadline,
                "New",
                value,
                || snapshot,
                |_| Ok(()),
            )
        };
        let later = Instant::now() + Duration::from_secs(15);
        let full = || Some(value("Dear Sam, ", "Old", " Thanks"));
        assert!(check(Some(then.clone()), None, later).is_ok());
        assert!(
            matches!(check(Some(then.clone()), full(), later), Ok(((), Some(expected))) if expected == "Dear Sam, New Thanks")
        );
        assert!(matches!(
            check(Some(then.clone()), full(), Instant::now()),
            Err(NotReplaced::NotPasted)
        ));
        let mut moved = then.clone();
        moved.target_identifier = target(2);
        let shifted = snapshot("Dear Sam, Old ", "Old", "");
        let changed = snapshot("Dear Sam, ", "Bad", " Thanks");
        for (snapshot, observed) in [
            (None, full()),
            (Some(moved), None),
            (Some(shifted), full()),
            (Some(then.clone()), Some(value("Dear Sam, Old ", "Old", ""))),
            (Some(changed.clone()), full()),
            (Some(changed), None),
        ] {
            assert!(matches!(
                check(snapshot, observed, later),
                Err(NotReplaced::Changed)
            ));
        }
        let draft = copy_only(*draft);
        let card = result_card(&draft);
        assert!(matches!(
            &card,
            WriteCard::Result { text, action: WriteAction::Copy, .. } if text == "New"
        ));
        assert!(!replaces(Some(&card), &draft));
    }

    #[test]
    fn a_result_is_measured_in_lines_a_little_generously() {
        assert_eq!(lines_of("Sounds good, see you Friday!"), 1);
        assert_eq!(lines_of(&"word ".repeat(20)), 2);
        // Each paragraph starts a line, and a blank line between counts.
        let email = "Hi Sam,\n\nThanks for the update on the launch. Friday works for me, and I will bring the notes.\n\nBest,\nAlex";
        assert_eq!(lines_of(email), 7);
        // Wide characters take twice the room.
        assert_eq!(lines_of(&"好".repeat(30)), 2);
        assert_eq!(lines_of("\n  Hello\n"), 1);
    }

    #[test]
    fn an_unverified_document_needs_an_independent_destination_check() {
        let mut doc = snapshot("", "", "");
        doc.destination = None;
        doc.unverified = true;
        let blocked = read_field(Some(doc), None, None, None, true);
        assert!(needs_selection_read(&blocked));
        let mut selection = read_only("Long post", "Slack");
        selection.process_identifier = 4242;
        let mut unknown = selection.clone();
        unknown.destination = None;
        assert_eq!(
            with_read_only(blocked.clone(), Some(unknown)).blocked,
            Some(WriteNotice::PrivatePlace)
        );
        let field = with_read_only(blocked, Some(selection));
        assert!(field.blocked.is_none() && field.read_only);
        assert_eq!(field.selection.as_deref(), Some("Long post"));
    }

    #[test]
    fn a_later_caret_does_not_erase_the_selected_source() {
        let shot = snapshot("Dear Sam, ", "the original text", ".");
        let later = value("Dear Sam, the original text", "", ".");
        let field = read_field(Some(shot), Some(later), None, None, true);
        assert_eq!(field.selection.as_deref(), Some("the original text"));
        assert_eq!(field.before, "Dear Sam, ");
        assert!(!needs_selection_read(&field));
    }

    #[test]
    fn an_unreadable_range_can_supply_a_copy_only_source_from_the_same_app() {
        let mut shot = snapshot("", "a long selection", "");
        shot.context = None;
        let field = read_field(Some(shot), None, None, None, true);
        assert!(needs_selection_read(&field));
        let other = read_only("Another window", "Other");
        let field = with_read_only(field, Some(other));
        assert!(field.selection.is_none());
        let mut found = read_only("a long selection", "Notepad");
        found.process_identifier = 4242;
        let field = with_read_only(field, Some(found));
        assert_eq!(field.selection.as_deref(), Some("a long selection"));
        assert_eq!(
            draft_from(job(field), Reply::Replace("short".into()), true)
                .unwrap()
                .action,
            WriteAction::Copy
        );
        let caret = read_field(Some(snapshot("one", "", "two")), None, None, None, true);
        assert!(!needs_selection_read(&caret));
    }

    #[test]
    fn a_refusal_without_a_reason_offers_a_retry_and_keeps_the_request() {
        let (stage, card) = resolve_reply(
            job(selected("a long selection")),
            Reply::Cannot(String::new()),
            true,
        );
        assert!(matches!(
            card,
            WriteCard::Notice {
                reason: WriteNotice::Unclear,
                detail: None,
                ..
            }
        ));
        assert_eq!(edit_context(&stage).unwrap().request, "make it shorter");
    }

    #[test]
    fn the_whole_selection_is_read_even_past_the_snapshot_window() {
        let long = "word ".repeat(400);
        // The snapshot's own context gives up on a selection this long.
        let mut shot = snapshot("Dear Sam, ", "", " Thanks");
        shot.selection = Some(FocusedTextSelection {
            location: 10,
            length: long.encode_utf16().count(),
        });
        shot.context = None;
        let field = read_field(
            Some(shot),
            Some(value("Dear Sam, ", &long, " Thanks")),
            None,
            None,
            true,
        );
        assert_eq!(field.selection.as_deref(), Some(long.as_str()));
        assert_eq!(field.before, "Dear Sam, ");
        assert_eq!(field.after, " Thanks");
        assert_eq!(field.place.as_deref(), Some("Notepad"));
    }

    #[test]
    fn selection_offsets_count_as_the_field_counts_them() {
        // An emoji is two units for the field, one character for Rust.
        let field = read_field(
            Some(snapshot("👍 ok ", "good", " end")),
            Some(value("👍 ok ", "good", " end")),
            None,
            None,
            true,
        );
        assert_eq!(field.selection.as_deref(), Some("good"));
        assert_eq!(field.before, "👍 ok ");
    }

    #[test]
    fn only_a_checked_field_can_prepare_the_writer_even_with_a_pending_draft() {
        let allowed = read_field(Some(snapshot("Hi", "", "")), None, None, None, false);
        assert!(allowed.may_prepare());
        assert!(!Field::default().may_prepare());
        let mut secure = snapshot("", "", "");
        secure.secure = true;
        let mut bank = snapshot("", "", "");
        bank.destination = Some(Destination::new(Place::app("bank.exe", "Bank")));
        let mut unknown = snapshot("", "", "");
        unknown.destination = None;
        for shot in [secure, bank, unknown] {
            let field = read_field(Some(shot), None, None, None, false);
            assert!(!field.may_prepare());
            assert!(field.blocked.is_some());
        }
        // A selection on a page can prepare: it is read, never typed over.
        let page = with_read_only(Field::default(), Some(read_only("A post", "Slack")));
        assert!(page.may_prepare());
    }

    #[test]
    fn the_switch_requires_speech_or_actual_live_words() {
        let live = LiveRecording::default();
        live.push_for_test(&[0.0; 16000], false);
        assert!(!switch_ready(&live, 0));
        assert!(!has_spoken(&live));
        live.push_for_test(&[0.1; 1600], true);
        assert!(!switch_ready(&live, 0));
        live.push_for_test(&[0.1; 1600], true);
        assert!(switch_ready(&live, 0));
        live.push_for_test(&[0.0; 32000], false);
        assert!(has_spoken(&live));
        let quiet = LiveRecording::default();
        assert!(!switch_ready(&quiet, 0));
        quiet.mark_transcribed();
        assert!(switch_ready(&quiet, 0));
        assert!(has_spoken(&quiet));
    }

    #[test]
    fn a_blocked_revision_keeps_the_draft_to_copy_but_never_types_it() {
        let (stage, _) = resolve_reply(job(selected("Old")), Reply::Replace("New".into()), true);
        assert!(matches!(
            blocked_revision(&stage, WriteNotice::NotHeard),
            Some(WriteCard::Notice { reason: WriteNotice::NotHeard, text: Some(text), .. })
                if text == "New"
        ));
        let card = blocked_revision(&stage, WriteNotice::SecureField).unwrap();
        assert_eq!(
            card,
            WriteCard::Notice {
                reason: WriteNotice::SecureField,
                detail: None,
                text: Some("New".into()),
                request: None,
            }
        );
        let Stage::Ready(draft) = stage else {
            panic!("draft lost")
        };
        assert!(!replaces(Some(&card), &draft));
        assert!(replaces(Some(&result_card(&draft)), &draft));
        assert!(blocked_revision(&Stage::Idle, WriteNotice::SecureField).is_none());
    }

    #[test]
    fn a_password_field_and_a_banking_app_are_never_read() {
        let mut secure = snapshot("hunter2", "", "");
        secure.secure = true;
        let field = read_field(Some(secure), None, None, Some("screen".into()), true);
        assert_eq!(field.blocked, Some(WriteNotice::SecureField));
        assert!(field.before.is_empty() && field.screen.is_none() && field.selection.is_none());

        let mut bank = snapshot("Pay 100 to", " Sam", "");
        bank.destination = Some(Destination::new(Place::app("1password.exe", "1Password")));
        let field = read_field(Some(bank), None, None, Some("screen".into()), true);
        assert_eq!(field.blocked, Some(WriteNotice::PrivatePlace));
        assert!(field.before.is_empty() && field.screen.is_none() && field.selection.is_none());
    }

    #[test]
    fn editing_a_draft_respects_context_awareness_at_submission_in_both_formats() {
        let mut field = selected("Old");
        field.screen = Some("Window text".into());
        let mut revision = job(Field::default());
        revision.base =
            Some(draft_from(job(field), Reply::Replace("New draft".into()), true).unwrap());
        for allowed in [true, false] {
            let material = material_for(
                &revision,
                &crate::settings::AppSettings {
                    screen_vocabulary: allowed,
                    write_screen_text: Some(true),
                    ..Default::default()
                },
            );
            for message in [
                rules::message(&material),
                rules::form_message(&material, None),
            ] {
                let message = message.unwrap();
                assert!(message.contains("New draft"));
                for context in ["Dear Sam", "Thanks", "Window text"] {
                    assert_eq!(message.contains(context), allowed, "{message}");
                }
            }
        }
    }

    #[test]
    fn a_delayed_submission_cannot_publish_over_a_new_dictation_or_request() {
        let mut state = State {
            editor: Some(editor(1, "first", None)),
            ..Default::default()
        };
        let (_, first) = state.take_submission().unwrap();
        state.dictation_takes_editor();
        let working = WriteCard::Working {
            request: Some("first".into()),
            selection: false,
        };
        assert!(!state.publish(first, Stage::Working, &working));
        assert!(state.card.is_none());
        state.editor = Some(editor(2, "second", None));
        let (_, second) = state.take_submission().unwrap();
        let card = WriteCard::Working {
            request: Some("second".into()),
            selection: false,
        };
        assert!(state.publish(second, Stage::Working, &card));
        let (stage, reply) =
            resolve_reply(job(selected("Old")), Reply::Replace("New".into()), true);
        assert!(!state.publish(first, stage, &reply));
        assert_eq!(state.card, Some(card));
        assert!(matches!(state.stage, Stage::Working));
    }

    #[test]
    fn the_text_around_the_cursor_stays_here_without_context_awareness() {
        let shot = snapshot("Dear Sam, ", "", " Thanks");
        let field = read_field(
            Some(shot.clone()),
            Some(value("Dear Sam, ", "", " Thanks")),
            None,
            None,
            false,
        );
        assert!(field.before.is_empty() && field.after.is_empty());
        // Nor when the field looks like an address or a secret.
        let field = read_field(
            Some(snapshot("https://example.com/reset?token=abc", "", "")),
            None,
            None,
            Some("screen".into()),
            true,
        );
        assert!(field.before.is_empty() && field.screen.is_none());
    }

    #[test]
    fn a_follow_up_needs_the_same_field_the_exact_text_and_45_seconds() {
        let added = " See you at three.";
        let read = |shot: FocusedInsertionSnapshot, before: &str, last: &LastText| {
            read_field(
                Some(shot),
                Some(value(before, "", "")),
                Some(last),
                None,
                true,
            )
            .added
        };
        let fresh = last(added, Duration::from_secs(5));
        let before = "Hi Sam. See you at three.";
        // The space the paste added in front is not part of the text.
        assert_eq!(
            read(snapshot(before, "", ""), before, &fresh),
            Some(Added {
                text: "See you at three.".into(),
                request: None
            })
        );
        // Edited since, typed after, or the cursor moved away.
        for changed in [
            "Hi Sam. See you at four.",
            "Hi Sam. See you at three. Bye",
            "Hi Sam.",
        ] {
            assert_eq!(read(snapshot(changed, "", ""), changed, &fresh), None);
        }
        // Another field.
        let mut other = snapshot(before, "", "");
        other.target_identifier = target(2);
        assert_eq!(read(other, before, &fresh), None);
        // Too late.
        let stale = last(added, Duration::from_secs(rules::FOLLOW_UP_SECONDS + 1));
        assert_eq!(read(snapshot(before, "", ""), before, &stale), None);
        // A selection wins: the request is about it.
        let field = read_field(
            Some(snapshot("Hi Sam. See you at ", "three.", "")),
            Some(value("Hi Sam. See you at ", "three.", "")),
            Some(&fresh),
            None,
            true,
        );
        assert!(field.added.is_none());
        assert_eq!(field.selection.as_deref(), Some("three."));
    }

    #[test]
    fn the_text_just_added_is_worked_on_but_its_result_is_only_copied() {
        let text = "See you at three.";
        let field = read_field(
            Some(snapshot(text, "", "")),
            Some(value(text, "", "")),
            Some(&last(text, Duration::from_secs(5))),
            None,
            true,
        );
        assert!(field.added.is_some());
        let draft = draft_from(job(field), Reply::Replace("Thanks!".into()), true).unwrap();
        assert_eq!((draft.action, draft.original), (WriteAction::Copy, None));
        assert_eq!(draft.text, "Thanks!");
    }

    #[test]
    fn replace_needs_a_changed_field_even_if_the_clipboard_was_read() {
        let before = snapshot("👍 ", "Hello there", "!");
        let old = value("👍 ", "Hello there", "!");
        let expected = Some("👍 Hello!");
        assert!(!replacement_visible(&before, Some(&old), expected, "Hello"));
        assert!(!replacement_visible(&before, None, None, "Hello"));
        let after = snapshot("👍 Hello", "", "!");
        assert!(replacement_visible(
            &after,
            Some(&value("👍 Hello", "", "!")),
            expected,
            "Hello"
        ));
        assert!(replacement_visible(&after, None, None, "Hello"));
        assert!(!replacement_visible(
            &after,
            Some(&value("👍 Hello", "", " there!")),
            expected,
            "Hello"
        ));
    }

    #[test]
    fn a_replacement_keeps_the_spaces_around_what_it_replaces() {
        let field = read_field(
            Some(snapshot("One.", " Two is long. \n", "Three.")),
            Some(value("One.", " Two is long. \n", "Three.")),
            None,
            None,
            true,
        );
        let draft = draft_from(job(field), Reply::Replace("Two.".into()), true).unwrap();
        assert_eq!(draft.action, WriteAction::Replace);
        assert_eq!(draft.text, " Two. \n");
        assert_eq!(draft.original.as_deref(), Some(" Two is long. \n"));
    }

    #[test]
    fn only_a_rewritten_selection_in_a_field_is_replaced_everything_else_is_copied() {
        // A selection rewritten in a field TalkMate can type in.
        let draft = draft_from(
            job(selected("Their message")),
            Reply::Replace("Shorter".into()),
            true,
        )
        .unwrap();
        assert_eq!(draft.action, WriteAction::Replace);
        // New text over a selection is copied.
        let draft = draft_from(
            job(selected("Their message")),
            Reply::Insert("A reply".into()),
            true,
        )
        .unwrap();
        assert_eq!((draft.action, draft.original), (WriteAction::Copy, None));
        // Pasting is turned off in Settings: only Copy is honest.
        let no_paste = draft_from(
            job(selected("Their message")),
            Reply::Replace("Shorter".into()),
            false,
        )
        .unwrap();
        assert_eq!(no_paste.action, WriteAction::Copy);
        // A field Windows could not confirm takes no Replace either.
        let mut unverified = selected("Their message");
        if let Some(shot) = unverified.snapshot.as_mut() {
            shot.unverified = true;
        }
        let draft = draft_from(job(unverified), Reply::Replace("Shorter".into()), true).unwrap();
        assert_eq!(draft.action, WriteAction::Copy);
    }

    #[test]
    fn a_selection_where_nothing_is_typed_is_read_for_write_and_only_copied() {
        let field = with_read_only(Field::default(), Some(read_only("The old plan", "Slack")));
        assert!(field.read_only && field.snapshot.is_none());
        assert_eq!(field.selection.as_deref(), Some("The old plan"));
        assert_eq!(field.place.as_deref(), Some("Slack"));
        assert!(changes(&field, None));
        let draft = draft_from(job(field), Reply::Replace("The new plan".into()), true).unwrap();
        assert_eq!((draft.action, draft.original), (WriteAction::Copy, None));

        // A password field is said, never read; a private app or a place
        // TalkMate cannot name is left alone.
        let mut secure = read_only("hunter2", "Slack");
        secure.secure = true;
        secure.text = None;
        let field = with_read_only(Field::default(), Some(secure));
        assert_eq!(field.blocked, Some(WriteNotice::SecureField));
        assert!(field.selection.is_none());
        for found in [
            read_only("Balance 100", "1Password"),
            ReadOnlySelection {
                destination: None,
                ..read_only("A post", "Slack")
            },
            ReadOnlySelection {
                process_identifier: std::process::id(),
                ..read_only("TalkMate's own", "Slack")
            },
        ] {
            let field = with_read_only(Field::default(), Some(found));
            assert!(field.selection.is_none() && field.blocked.is_none());
        }
        // A field's own selection comes first.
        let field = with_read_only(selected("Mine"), Some(read_only("A post", "Slack")));
        assert_eq!(field.selection.as_deref(), Some("Mine"));
        assert!(!field.read_only);
    }

    #[test]
    fn an_answer_a_refusal_and_no_change_are_not_drafts_but_keep_their_request() {
        let field = || selected("Same text.");
        let (stage, card) =
            resolve_reply(job(field()), Reply::Answer("It means soon.".into()), true);
        assert_eq!(
            card,
            WriteCard::Result {
                request: "make it shorter".into(),
                text: "It means soon.".into(),
                action: WriteAction::Copy,
                answer: true,
            }
        );
        let edit = edit_context(&stage).unwrap();
        assert_eq!(edit.request, "make it shorter");
        assert_eq!(edit.field.selection.as_deref(), Some("Same text."));

        let mut request = job(field());
        request.request = "Open Chrome".into();
        let (stage, _) = resolve_reply(
            request,
            Reply::Cannot("I can only write text.".into()),
            true,
        );
        let edit = edit_context(&stage).unwrap();
        assert_eq!(edit.request, "Open Chrome");
        assert_eq!(edit.field.selection.as_deref(), Some("Same text."));
        assert!(edit.base.is_none());
        let (stage, card) =
            resolve_reply(job(field()), Reply::Replace(" Same text.\n".into()), true);
        assert!(matches!(card, WriteCard::Notice {
            reason: WriteNotice::NoChange, request: Some(request), text: None, ..
        } if request == "make it shorter"));
        assert!(matches!(stage, Stage::Shown(_)));
        let edit = edit_context(&stage).unwrap();
        assert_eq!(edit.request, "make it shorter");
        assert_eq!(edit.field.selection.as_deref(), Some("Same text."));
        assert!(edit.base.is_none());
    }

    #[test]
    fn a_result_form_replaces_only_a_selection_it_rewrote() {
        use rules::{Form, Status};
        let cursor = || read_field(Some(snapshot("Hi ", "", "")), None, None, None, true);
        // As `generate` reads it: the source is the selection, or the text
        // that was just added.
        let resolve = |field: Field, status: Status, text: &str, reason: &str| {
            let has_source = field.selection.is_some() || field.added.is_some();
            let form = Form {
                status,
                text: text.into(),
                reason: reason.into(),
            };
            resolve_reply(
                job(field),
                rules::read_form(&form, has_source).unwrap(),
                true,
            )
        };
        let (stage, _) = resolve(
            selected("Their message"),
            Status::Write,
            "A shorter one",
            "",
        );
        assert!(matches!(stage, Stage::Ready(draft) if draft.action == WriteAction::Replace));
        let (stage, _) = resolve(cursor(), Status::Write, "A reply", "");
        assert!(matches!(stage, Stage::Ready(draft) if draft.action == WriteAction::Copy));
        // An answer and a refusal are only shown, whatever text comes with
        // them, and nothing types them.
        for field in [selected("Their message"), cursor()] {
            let (stage, card) = resolve(field.clone(), Status::Answer, "It means soon.", "");
            assert!(matches!(stage, Stage::Shown(_)));
            assert!(matches!(
                card,
                WriteCard::Result {
                    action: WriteAction::Copy,
                    answer: true,
                    ..
                }
            ));
            let (stage, card) = resolve(
                field,
                Status::CannotApply,
                "A draft",
                "Select the text to change first",
            );
            assert!(matches!(stage, Stage::Shown(_)));
            assert_eq!(
                card,
                WriteCard::Notice {
                    reason: WriteNotice::Declined,
                    detail: Some("Select the text to change first".into()),
                    text: Some("make it shorter".into()),
                    request: Some("make it shorter".into()),
                }
            );
        }
    }

    #[test]
    fn editing_a_declined_revision_keeps_the_draft_and_the_failed_request() {
        let mut revision = job(Field::default());
        revision.base = Some(
            draft_from(
                job(Field::default()),
                Reply::Insert("First draft".into()),
                false,
            )
            .unwrap(),
        );
        revision.request = "Open Chrome".into();
        let (stage, _) = resolve_reply(revision, Reply::Cannot("I can't open apps.".into()), true);
        let edit = edit_context(&stage).unwrap();
        assert_eq!(edit.request, "Open Chrome");
        assert_eq!(edit.base.unwrap().text, "First draft");
        assert!(edit_context(&Stage::Idle).is_none());
        assert!(edit_context(&Stage::Working).is_none());
    }

    #[test]
    fn a_revised_draft_goes_where_the_first_one_would_have() {
        let field = read_field(
            Some(snapshot("One. ", "Two is long.", " Three.")),
            Some(value("One. ", "Two is long.", " Three.")),
            None,
            None,
            true,
        );
        let first = draft_from(job(field), Reply::Replace("Two.".into()), true).unwrap();
        // The model may call a revised draft either kind.
        for reply in [Reply::Insert("Two!".into()), Reply::Replace("Two!".into())] {
            let revise = Job {
                request: "friendlier".into(),
                field: Field::default(),
                base: Some(first.clone()),
                terms: Vec::new(),
            };
            let second = draft_from(revise, reply, true).unwrap();
            assert_eq!(second.action, WriteAction::Replace);
            assert_eq!(second.text, "Two!");
            assert_eq!(second.request, "friendlier");
            assert_eq!(second.original, first.original);
            assert_eq!(
                second.field.snapshot.as_ref().map(|s| &s.target_identifier),
                first.field.snapshot.as_ref().map(|s| &s.target_identifier)
            );
        }
        // A copied draft stays copied when it is revised.
        let copied = draft_from(job(Field::default()), Reply::Insert("Hi".into()), true).unwrap();
        let revise = Job {
            request: "warmer".into(),
            field: Field::default(),
            base: Some(copied),
            terms: Vec::new(),
        };
        let second = draft_from(revise, Reply::Replace("Hi there!".into()), true).unwrap();
        assert_eq!(second.action, WriteAction::Copy);
    }

    #[test]
    fn text_that_was_just_added_is_handed_over_once() {
        let added = Some((TargetSource::LastText, "See you then. "));
        assert_eq!(before_target("Hi Sam, See you then. ", added), "Hi Sam, ");
        // Anything else stays as it is.
        assert_eq!(
            before_target("Hi Sam, See you soon. ", added),
            "Hi Sam, See you soon. "
        );
        let selected = Some((TargetSource::Selection, "Sam, "));
        assert_eq!(before_target("Hi Sam, ", selected), "Hi Sam, ");
        assert_eq!(before_target("Hi Sam, ", None), "Hi Sam, ");
    }

    #[test]
    fn a_shared_modifier_hands_the_typed_request_to_the_recorder_on_press() {
        use crate::shortcut::gesture::{
            GestureAction, GestureInput, GestureMachine, HotkeyShape, TriggerMode,
        };
        let store = WriteStore::default();
        let (_, opened) = store
            .open_editor(EditRequest::default(), Previous::default(), |_| {})
            .unwrap();
        store.lock().update_editor(
            opened,
            1,
            "reply to Sam warmly".into(),
            WriteCaret { start: 9, end: 12 },
        );
        assert!(store.set_editor_dictating(true));
        let mut machine = GestureMachine::new(HotkeyShape::KeyCombo, TriggerMode::Toggle);
        let actions = machine.handle(GestureInput::ChordPrefixPressed, std::time::Instant::now());
        assert_eq!(actions, [GestureAction::StartDictation]);
        assert!(store.lock().start_handoff().is_some());
        assert!(!store.set_editor_dictating(false));
        let edit = store.lock().listening.take().unwrap();
        assert!(edit.dictating);
        assert_eq!(edit.with_words("Alex").0, "reply to Alex warmly");
    }

    #[test]
    fn a_failed_dictation_start_keeps_the_same_editor_request_and_selection() {
        let store = WriteStore::default();
        assert!(!store.keep_editor_on_failed_start(None, |_| panic!("no editor to notify")));
        let (_, opened) = store
            .open_editor(EditRequest::default(), Previous::default(), |_| {})
            .unwrap();
        let caret = WriteCaret { start: 9, end: 12 };
        store
            .lock()
            .update_editor(opened, 1, "reply to Sam warmly".into(), caret);
        let run = store.lock().run;
        for reason in [
            None,
            Some(WriteNotice::NotReady),
            Some(WriteNotice::NeedsModel),
        ] {
            assert!(store.set_editor_dictating(true));
            let mut notices = Vec::new();
            assert!(store.keep_editor_on_failed_start(reason, |notice| notices.push(notice)));
            assert_eq!(notices, [reason]);
            let state = store.lock();
            assert_eq!(state.run, run);
            assert!(state.card.is_none());
            let editor = state.editor.as_ref().unwrap();
            assert_eq!(editor.opened, opened);
            assert!(!editor.edit.dictating);
            assert_eq!(editor.edit.request, "reply to Sam warmly");
            assert_eq!(editor.edit.caret, Some(caret));
        }
        store.lock().update_editor(
            opened,
            2,
            "reply to Alex warmly".into(),
            WriteCaret { start: 13, end: 13 },
        );
        assert_eq!(
            store.lock().take_editor(opened).unwrap().edit.request,
            "reply to Alex warmly"
        );
    }

    #[test]
    fn returning_to_the_editor_ends_transcribing_and_keeps_the_request_and_caret() {
        for words in ["", &"a".repeat(rules::LONGEST_REQUEST)] {
            let store = WriteStore::default();
            store.lock().card = Some(WriteCard::Working {
                request: None,
                selection: false,
            });
            let mut edit = typed_at("reply |here");
            if !words.is_empty() {
                let (combined, caret) = edit.with_words(words);
                edit.request = combined;
                edit.caret = Some(caret);
            }
            let edit = prepare_editor(edit, || Err(WriteNotice::NotReady)).unwrap();
            assert!(!edit.dictating);
            let mut tray = TrayIconState::Transcribing;
            let mut restore = |state| tray = state;
            assert_eq!(
                store.open_editor(edit.clone(), Previous::default(), &mut restore),
                Some((true, 1))
            );
            assert_eq!(tray, TrayIconState::Idle);
            let mut state = store.lock();
            assert!(state.card.is_none());
            let restored = state.take_editor(1).unwrap().edit;
            assert_eq!(restored.request, edit.request);
            assert_eq!(restored.caret, edit.caret);
        }
    }

    #[test]
    fn only_the_listening_card_needs_microphone_levels() {
        let store = WriteStore::default();
        assert!(!store.listening_for_levels());
        store.lock().card = Some(WriteCard::Listening {
            selection: false,
            speaking: false,
            adds_to: None,
        });
        assert!(store.listening_for_levels());
        store.lock().card = Some(WriteCard::Working {
            selection: false,
            request: None,
        });
        assert!(!store.listening_for_levels());
        store.lock().discard();
        assert!(!store.listening_for_levels());
    }

    #[test]
    fn only_results_and_notices_take_the_cards_keys() {
        assert!(takes_keys(&WriteCard::Result {
            request: String::new(),
            text: "Text".into(),
            action: WriteAction::Copy,
            answer: false,
        }));
        assert!(takes_keys(&WriteCard::Notice {
            reason: WriteNotice::NotPasted,
            detail: None,
            text: Some("Text".into()),
            request: None,
        }));
        // While listening or writing, Tab and Enter stay the app's.
        assert!(!takes_keys(&WriteCard::Listening {
            selection: true,
            speaking: true,
            adds_to: None,
        }));
        assert!(!takes_keys(&WriteCard::Working {
            request: None,
            selection: false,
        }));
    }

    #[test]
    fn a_request_to_say_instead_is_forgotten_if_its_recording_never_starts() {
        let edit = EditRequest {
            request: "make it shorter".into(),
            ..EditRequest::default()
        };
        let revising = Revising::new(edit);
        let started = revising.at;
        let kept = Revising {
            edit: revising.edit.clone(),
            ..revising
        }
        .fresh(started + Duration::from_millis(500));
        assert_eq!(
            kept.map(|edit| edit.request).as_deref(),
            Some("make it shorter")
        );
        assert!(revising.fresh(started + REVISING_FOR).is_none());
    }
}
