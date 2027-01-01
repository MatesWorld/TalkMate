//! The Swift bridge to `talkmate-core`: each function hands its arguments to
//! one rule and returns the result. No rule lives here.

use std::sync::{Arc, Mutex};

use talkmate_core::cleanup::{self, CleanupPrompt, ContextualCleanup, CursorCleanupContext};
use talkmate_core::formatter::TextInsertionFormatter;
use talkmate_core::notes::{self, Note};
use talkmate_core::sync::merge;
use talkmate_core::sync::payloads;
use talkmate_core::{
    casing, expander, full_stop, recognition, seams, spoken_formatting, vocabulary,
};
use talkmate_core::{CleanupDecision, FocusedTextContext, PersonalVocabularyEntry, VoiceShortcut};

mod lists;
mod peer;

uniffi::setup_scaffolding!();

/// A Vocabulary word with its misspellings.
#[derive(uniffi::Record)]
pub struct Word {
    pub term: String,
    pub aliases: Vec<String>,
}

/// A Shortcut with its misspellings.
#[derive(uniffi::Record)]
pub struct Shortcut {
    pub abbreviation: String,
    pub replacement: String,
    pub aliases: Vec<String>,
}

/// The terms matched against a transcript: saved words, then Shortcut
/// abbreviations, each with its misspellings.
#[uniffi::export]
pub fn recognition_vocabulary(words: Vec<Word>, shortcuts: Vec<Shortcut>) -> Vec<Word> {
    recognition::recognition_vocabulary(&entries(words), &voice_shortcuts(shortcuts))
        .into_iter()
        .map(|term| Word {
            term: term.text,
            aliases: term.aliases,
        })
        .collect()
}

/// Writes saved words into a transcript: close spellings become the word,
/// then misspellings and capitals are written as saved. Runs before cleanup.
#[uniffi::export]
pub fn match_vocabulary(text: String, words: Vec<Word>, shortcuts: Vec<Shortcut>) -> String {
    let (words, shortcuts) = (entries(words), voice_shortcuts(shortcuts));
    let close = vocabulary::apply(
        &text,
        &recognition::recognition_vocabulary(&words, &shortcuts),
    );
    expander::correct_spellings(&close, &words, &shortcuts)
}

/// Writes out spoken numbers, punctuation, symbols and line breaks. Runs before cleanup.
#[uniffi::export]
pub fn apply_spoken_formatting(text: String) -> String {
    spoken_formatting::apply(&text)
}

#[uniffi::export]
pub fn numeric_dictation(
    spoken: String,
    text: String,
    decimal_separator: Option<String>,
) -> Option<String> {
    spoken_formatting::numeric_field(&spoken, &text, decimal_separator.as_deref())
}

/// A word the user corrected in a dictation, worth learning: as heard, as
/// meant, and whether it is a new word (else a new misspelling of a saved one).
#[derive(uniffi::Record)]
pub struct VocabularyCorrection {
    pub heard_text: String,
    pub term: String,
    pub new_term: bool,
}

/// The word the user corrected between `inserted` (the dictation as it went
/// in) and `corrected` (as they left it), when it has something to teach.
#[uniffi::export]
pub fn vocabulary_correction(
    inserted: String,
    corrected: String,
    starts_sentence: bool,
    words: Vec<Word>,
    shortcuts: Vec<Shortcut>,
) -> Option<VocabularyCorrection> {
    use vocabulary::learning;
    let correction = learning::detect_correction(&inserted, &corrected, starts_sentence)?;
    let kind = learning::learnable(&correction, &entries(words), &voice_shortcuts(shortcuts))?;
    Some(VocabularyCorrection {
        heard_text: correction.heard_text,
        term: correction.term,
        new_term: kind == learning::LearnedKind::NewTerm,
    })
}

/// Whether to learn a correction now, and the policy's state to save after it.
#[derive(uniffi::Record)]
pub struct VocabularyLearning {
    pub learn: bool,
    pub state: String,
}

/// Records one correction in the saved policy `state` at `now_ms`. The iPhone
/// learns without asking, so a correction that is due is accepted at once.
#[uniffi::export]
pub fn vocabulary_learning_due(
    state: String,
    heard_text: String,
    term: String,
    now_ms: i64,
) -> VocabularyLearning {
    use vocabulary::learning::{SuggestionOutcome, SuggestionPolicy};
    let mut policy = SuggestionPolicy::from_json(&state);
    let learn = policy.should_show_at(&heard_text, &term, now_ms);
    if learn {
        policy.record_at(&heard_text, &term, SuggestionOutcome::Accepted, now_ms);
    }
    VocabularyLearning {
        learn,
        state: policy.to_json(),
    }
}

/// Starts a dictation that continues a sentence in lowercase. `cleaned` says
/// whether cleanup wrote `text`; a raw transcript is corrected more narrowly.
/// Runs after cleanup, before Shortcuts expand.
#[uniffi::export]
pub fn correct_initial_casing(
    text: String,
    cleaned: bool,
    before: String,
    after: String,
    protected_terms: Vec<String>,
) -> String {
    let decision = if cleaned {
        CleanupDecision::Cleaned
    } else {
        CleanupDecision::RawMode
    };
    casing::correct_initial_casing(
        &text,
        decision,
        Some(&context(before, after)),
        &protected_terms,
    )
}

/// Expands every Shortcut. Runs after cleanup.
#[uniffi::export]
pub fn expand_voice_shortcuts(text: String, shortcuts: Vec<Shortcut>) -> String {
    expander::expand_voice_shortcuts(&text, &voice_shortcuts(shortcuts))
}

/// Drops the full stop a dictation ends with.
#[uniffi::export]
pub fn drop_final_full_stop(text: String) -> String {
    full_stop::drop_final_full_stop(&text)
}

/// Joins a dictation to the text either side of the cursor.
#[uniffi::export]
pub fn format_insertion(text: String, before: String, after: String) -> String {
    TextInsertionFormatter::prepare(&text, Some(&context(before, after)))
}

/// One window of a long recording: its own transcript, and the transcript of
/// the same audio heard together with the speech after its cut.
#[derive(uniffi::Record)]
pub struct SpeechSpan {
    pub text: String,
    pub lookahead: Option<String>,
}

/// Joins the windows of a long recording into one transcript, without the
/// full stop and capital a mid-sentence cut would leave.
#[uniffi::export]
pub fn join_speech_spans(spans: Vec<SpeechSpan>) -> String {
    let spans: Vec<seams::Span> = spans
        .into_iter()
        .map(|span| seams::Span {
            text: span.text,
            lookahead: span.lookahead,
        })
        .collect();
    seams::join(&spans)
}

// MARK: AI Text Cleanup

/// The AI Text Cleanup model that is loaded.
#[derive(Clone, Copy, uniffi::Enum)]
pub enum CleanupModel {
    MiniDictate01,
    S1Mini,
    Emberon2,
    Custom,
}

/// The writing style setting.
#[derive(Clone, Copy, uniffi::Enum)]
pub enum CleanupStyle {
    SemiCasual,
    SemiFormal,
    Formal,
}

/// Flowing text, or a greeting, body and sign-off.
#[derive(Clone, Copy, uniffi::Enum)]
pub enum WritingFormat {
    General,
    Email,
}

/// What one cleanup is run with. `vocabulary` holds the terms the model must
/// keep as dictated.
#[derive(uniffi::Record)]
pub struct CleanupSettings {
    pub model: CleanupModel,
    pub prompt_start: Option<String>,
    pub prompt_end: Option<String>,
    pub style: CleanupStyle,
    pub format: WritingFormat,
    pub vocabulary: Vec<String>,
}

/// The sentence-sized text either side of the cursor.
#[derive(uniffi::Record)]
pub struct CleanupWindow {
    pub preceding: String,
    pub following: String,
}

/// How a model turn ended: with its text, out of room in the model's
/// context, or stopped for growing well past the text it cleans.
#[derive(uniffi::Enum)]
pub enum TurnEnd {
    Finished { text: String },
    ContextLimit,
    RanOn,
}

/// Why the text leaving cleanup looks the way it does.
#[derive(uniffi::Enum)]
pub enum CleanupReason {
    Cleaned,
    Truncated,
    InvalidOutput,
    VocabularyLost,
}

/// The text to insert, and why it left cleanup in that form.
#[derive(uniffi::Record)]
pub struct CleanedText {
    pub text: String,
    pub reason: CleanupReason,
}

/// The app's model runner failed or was cancelled. The app keeps the cause.
#[derive(Debug, uniffi::Error)]
pub enum RunnerError {
    Failed,
}

impl std::fmt::Display for RunnerError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str("the model runner failed")
    }
}

impl From<uniffi::UnexpectedUniFFICallbackError> for RunnerError {
    fn from(_: uniffi::UnexpectedUniFFICallbackError) -> Self {
        Self::Failed
    }
}

/// Ends a model turn early, once the text after the cursor has resumed.
#[derive(uniffi::Object)]
pub struct TurnWatch(Mutex<cleanup::ResumeWatch>);

#[uniffi::export]
impl TurnWatch {
    /// Whether the turn can end with `reply`, the text generated so far. Call
    /// it after each token.
    pub fn resumed(&self, reply: String) -> bool {
        self.0
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .resumed(&reply)
    }
}

/// The app's model runner: llama.cpp and its cache stay in Swift.
#[uniffi::export(callback_interface)]
pub trait ModelRunner {
    /// Generates the model's turn after `prompt`. `draft_source` is the text
    /// being cleaned, to draft the reply from; `reply_source` is the text the
    /// reply should hold, which bounds its length. With a `watch`, the turn
    /// ends as soon as it accepts the text so far.
    fn complete(
        &self,
        prompt: String,
        draft_source: String,
        reply_source: String,
        watch: Option<Arc<TurnWatch>>,
    ) -> Result<TurnEnd, RunnerError>;
}

/// A live recording's stable words, marked before applying transcript rules.
#[derive(uniffi::Object, Default)]
pub struct LiveCleanupPrefix(Mutex<cleanup::read_ahead::LivePrefix>);

#[uniffi::export]
impl LiveCleanupPrefix {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::default()
    }

    pub fn update(&self, snapshot: String) -> Option<String> {
        self.0
            .lock()
            .ok()?
            .update(&snapshot)
            .map(|heard| cleanup::read_ahead::marked(&heard))
    }
}

#[uniffi::export]
pub fn cleanup_read_ahead(
    marked: String,
    settings: CleanupSettings,
    window: Option<CleanupWindow>,
) -> Option<String> {
    let context = window.map(|window| CursorCleanupContext {
        preceding_text: window.preceding,
        following_text: window.following,
    });
    cleanup::read_ahead::prompt_start(&marked, &settings.options(), context.as_ref())
}

impl CleanupSettings {
    fn options(&self) -> cleanup::CleanupSettings<'_> {
        cleanup::CleanupSettings {
            model: self.model.into(),
            template: self.prompt_start.as_deref().zip(self.prompt_end.as_deref()),
            style: self.style.into(),
            format: self.format.into(),
            vocabulary: &self.vocabulary,
        }
    }
}

/// AI Text Cleanup around the model: cleans `text`, continuing the document
/// from the cursor when `window` is given. `runner` generates each model turn.
#[uniffi::export]
pub fn clean_text(
    text: String,
    settings: CleanupSettings,
    window: Option<CleanupWindow>,
    runner: Box<dyn ModelRunner>,
) -> Result<CleanedText, RunnerError> {
    let context = window.map(|window| CursorCleanupContext {
        preceding_text: window.preceding,
        following_text: window.following,
    });
    let settings = settings.options();
    let result =
        cleanup::clean::<RunnerError>(text.trim(), &settings, context.as_ref(), &mut |turn| {
            let watch = turn
                .stop
                .can_resume()
                .then(|| Arc::new(TurnWatch(Mutex::new(turn.stop))));
            let end = runner.complete(
                turn.prompt.to_string(),
                turn.draft_source.to_string(),
                turn.reply_source.to_string(),
                watch,
            )?;
            Ok(match end {
                TurnEnd::Finished { text } => cleanup::Completion::Finished(text),
                TurnEnd::ContextLimit => cleanup::Completion::ContextLimit,
                TurnEnd::RanOn => cleanup::Completion::RanOn,
            })
        })?;
    Ok(cleaned(result))
}

/// A chat model the app reaches, such as the one a plan gives the user's
/// computer.
#[uniffi::export(callback_interface)]
pub trait ChatRunner {
    /// The model's reply to `input`, told to follow `instructions`.
    fn reply(&self, instructions: String, input: String) -> Result<String, RunnerError>;
}

/// Cleans spelling hints for online speech APIs that accept a keyword list.
#[uniffi::export]
pub fn speech_keywords(terms: Vec<String>) -> Vec<String> {
    recognition::speech_keywords(&terms)
}

/// Filters language codes to ISO-639-1 codes and OpenAI's Chinese tags.
#[uniffi::export]
pub fn speech_languages(codes: Vec<String>) -> Vec<String> {
    recognition::speech_languages(&codes)
}

/// The same chat instructions used by clean_text_with_chat, before the user finishes speaking.
#[uniffi::export]
pub fn chat_cleanup_instructions(style: CleanupStyle, format: WritingFormat) -> String {
    cleanup::chat::instructions(style.into(), format.into())
}

/// Whether the raw text around the cursor (including any selected text) holds
/// private or omitted content (passwords, keys, tokens, card numbers, URLs
/// with queries, or placeholders) that must never be sent to a cloud model.
/// Check this on the full untrimmed field BEFORE 350-char or sentence trimming
/// so a secret label in the selection or earlier text is never dropped first.
#[uniffi::export]
pub fn context_is_private(before: String, selected: String, after: String) -> bool {
    talkmate_core::vocabulary::screen::private_context(&before, &selected, &after)
        || talkmate_core::vocabulary::screen::omit_cursor(&format!("{before}{selected}"), &after)
}

/// Ordinary links are useful clipboard entries. Keep credentials and codes out of automatic capture.
#[uniffi::export]
pub fn clipboard_holds_secret(text: String) -> bool {
    talkmate_core::vocabulary::screen::holds_secret(&text)
        || (4..=8).contains(&text.chars().filter(char::is_ascii_digit).count())
            && text
                .chars()
                .all(|c| c.is_ascii_digit() || c.is_whitespace() || c == '-')
}

/// One-pass audio dictation instructions (for models like GPT-Realtime-2.1).
#[uniffi::export]
pub fn audio_cleanup_instructions(
    style: CleanupStyle,
    format: WritingFormat,
    vocabulary: Vec<String>,
    window: Option<CleanupWindow>,
) -> String {
    let context = window
        .filter(|window| {
            !talkmate_core::vocabulary::screen::private_context(
                &window.preceding,
                "",
                &window.following,
            ) && !talkmate_core::vocabulary::screen::omit_cursor(
                &window.preceding,
                &window.following,
            )
        })
        .map(|window| CursorCleanupContext {
            preceding_text: window.preceding,
            following_text: window.following,
        });
    cleanup::chat::audio_instructions(
        style.into(),
        format.into(),
        &vocabulary,
        context.as_ref(),
        "",
    )
}

/// Cleans the reply to [`audio_cleanup_instructions`], dropping echoed tags
/// and text already around the cursor.
#[uniffi::export]
pub fn audio_cleanup_text(reply: String, window: Option<CleanupWindow>) -> String {
    let context = window.map(|window| CursorCleanupContext {
        preceding_text: window.preceding,
        following_text: window.following,
    });
    cleanup::chat::audio_text(&reply, context.as_ref())
}

#[uniffi::export]
pub fn server_cleanup_instructions(
    prompt: String,
    style: CleanupStyle,
    defaults: std::collections::HashMap<String, String>,
    customized: Vec<String>,
) -> String {
    cleanup::chat::ServerPrompts::new(defaults, customized)
        .adapt(&prompt, style.into())
        .into_owned()
}

/// AI Text Cleanup with a chat model: cleans `text`. The model is given the
/// text around the cursor when `window` is given, to fit its reply to, and
/// `vocabulary`, the terms it must write as saved. `runner` asks the model.
#[uniffi::export]
pub fn clean_text_with_chat(
    text: String,
    style: CleanupStyle,
    format: WritingFormat,
    vocabulary: Vec<String>,
    window: Option<CleanupWindow>,
    runner: Box<dyn ChatRunner>,
) -> Result<CleanedText, RunnerError> {
    let context = window.map(|window| CursorCleanupContext {
        preceding_text: window.preceding,
        following_text: window.following,
    });
    let settings = cleanup::ChatCleanupSettings {
        style: style.into(),
        format: format.into(),
        vocabulary: &vocabulary,
    };
    let result = cleanup::clean_with_chat::<RunnerError>(
        text.trim(),
        &settings,
        context.as_ref(),
        &mut |turn| runner.reply(turn.instructions.to_string(), turn.input.to_string()),
    )?;
    Ok(cleaned(result))
}

/// A cleanup's result as the app reads it.
fn cleaned(result: talkmate_core::CleanupResult) -> CleanedText {
    CleanedText {
        text: result.text,
        reason: match result.decision {
            CleanupDecision::FallbackTruncated => CleanupReason::Truncated,
            CleanupDecision::FallbackOutputContract => CleanupReason::InvalidOutput,
            CleanupDecision::FallbackVocabularyGuard => CleanupReason::VocabularyLost,
            // Cleanup gives no other reason for keeping the transcript.
            _ => CleanupReason::Cleaned,
        },
    }
}

/// The sentence-sized text either side of the cursor that cleanup sees, or
/// nothing when both sides are empty.
#[uniffi::export]
pub fn cleanup_window(before: String, after: String) -> Option<CleanupWindow> {
    ContextualCleanup::window(&context(before, after)).map(|window| CleanupWindow {
        preceding: window.preceding_text,
        following: window.following_text,
    })
}

/// How many characters either side of the cursor cleanup can use.
#[uniffi::export]
pub fn cleanup_context_characters() -> u32 {
    ContextualCleanup::CONTEXT_CHARS_PER_SIDE as u32
}

/// The prompt up to the transcript, the same for every dictation in `style`,
/// so the app can evaluate it while the user is still speaking.
#[uniffi::export]
pub fn cleanup_prompt_prefix(model: CleanupModel, style: CleanupStyle) -> String {
    CleanupPrompt::rendered_prompt_prefix(
        model.into(),
        style.into(),
        talkmate_core::WritingFormat::General,
    )
}

/// The text that ends the model's turn.
#[uniffi::export]
pub fn cleanup_turn_end_marker() -> String {
    CleanupPrompt::TURN_END_MARKER.to_string()
}

/// The most tokens a reply may hold, for `source_tokens` tokens of text to
/// clean. A longer reply has run on.
#[uniffi::export]
pub fn cleanup_reply_token_limit(source_tokens: u64) -> u64 {
    cleanup::reply_token_limit(source_tokens as usize) as u64
}

impl From<CleanupModel> for talkmate_core::CleanupModel {
    fn from(model: CleanupModel) -> Self {
        match model {
            CleanupModel::MiniDictate01 => Self::MiniDictate01,
            CleanupModel::S1Mini => Self::S1Mini,
            CleanupModel::Emberon2 => Self::Emberon2,
            CleanupModel::Custom => Self::Custom,
        }
    }
}

impl From<CleanupStyle> for talkmate_core::CleanupStyle {
    fn from(style: CleanupStyle) -> Self {
        match style {
            CleanupStyle::SemiCasual => Self::SemiCasual,
            CleanupStyle::SemiFormal => Self::SemiFormal,
            CleanupStyle::Formal => Self::Formal,
        }
    }
}

impl From<WritingFormat> for talkmate_core::WritingFormat {
    fn from(format: WritingFormat) -> Self {
        match format {
            WritingFormat::General => Self::General,
            WritingFormat::Email => Self::Email,
        }
    }
}

/// The kinds of synced item.
#[derive(Clone, Copy, uniffi::Enum)]
pub enum SyncItemKind {
    Shortcut,
    Vocabulary,
    Note,
    Dictation,
    Clipboard,
}

impl From<SyncItemKind> for merge::Kind {
    fn from(kind: SyncItemKind) -> Self {
        match kind {
            SyncItemKind::Shortcut => merge::Kind::Shortcut,
            SyncItemKind::Vocabulary => merge::Kind::Vocabulary,
            SyncItemKind::Note => merge::Kind::Note,
            SyncItemKind::Dictation => merge::Kind::Dictation,
            SyncItemKind::Clipboard => merge::Kind::Clipboard,
        }
    }
}

impl SyncItemKind {
    /// The kind as Swift knows it. The phone keeps no screenshots: the
    /// engine asks for that kind's items, and gets none, without asking
    /// Swift. Every other kind reaches Swift only from Swift's own lists.
    pub(crate) fn of(kind: merge::Kind) -> Option<Self> {
        Some(match kind {
            merge::Kind::Shortcut => SyncItemKind::Shortcut,
            merge::Kind::Vocabulary => SyncItemKind::Vocabulary,
            merge::Kind::Note => SyncItemKind::Note,
            merge::Kind::Dictation => SyncItemKind::Dictation,
            merge::Kind::Clipboard => SyncItemKind::Clipboard,
            merge::Kind::Screenshot | merge::Kind::NoteScreenshot => return None,
        })
    }
}

/// An item's id with its version.
#[derive(uniffi::Record)]
pub struct SyncItemVersion {
    pub id: String,
    pub version: String,
}

/// An item's id with the name that can exist only once in its list.
#[derive(uniffi::Record)]
pub struct SyncNamed {
    pub id: String,
    pub name: String,
    pub typed_name: Option<String>,
}

/// `keep` are positions in the incoming list of the items to store; `losers`
/// are ids, incoming or local, that must go from this device and the paired computer.
#[derive(uniffi::Record)]
pub struct SyncDeduplicated {
    pub keep: Vec<u32>,
    pub losers: Vec<String>,
}

/// Takes incoming items into a list where a name can exist only once: of two
/// items with one name, the smaller id survives.
#[uniffi::export]
pub fn sync_deduplicate(incoming: Vec<SyncNamed>, local: Vec<SyncNamed>) -> SyncDeduplicated {
    let numbered = |items: Vec<SyncNamed>| -> Vec<(u32, SyncNamed)> {
        items
            .into_iter()
            .enumerate()
            .map(|(position, item)| (position as u32, item))
            .collect()
    };
    let shortcuts = incoming
        .iter()
        .chain(&local)
        .any(|item| item.typed_name.is_some());
    let incoming = numbered(incoming);
    let local = numbered(local);
    let merged = if shortcuts {
        merge::deduplicate_shortcuts(
            incoming,
            &local,
            |item| &item.1.id,
            |item| item.1.name.clone(),
            |item| {
                item.1
                    .typed_name
                    .clone()
                    .unwrap_or_else(|| item.1.name.clone())
            },
        )
    } else {
        merge::deduplicate(
            incoming,
            &local,
            |item| &item.1.id,
            |item| item.1.name.clone(),
        )
    };
    SyncDeduplicated {
        keep: merged.keep.into_iter().map(|item| item.0).collect(),
        losers: merged.losers,
    }
}

/// The name a Shortcut holds: of two shortcuts with one name, sync
/// keeps one.
#[uniffi::export]
pub fn sync_shortcut_name(phrase: String) -> String {
    let shortcut = Shortcut {
        abbreviation: phrase,
        replacement: String::new(),
        aliases: Vec::new(),
    };
    merge::shortcut_name(&voice_shortcuts(vec![shortcut])[0])
}

/// The name a Vocabulary word holds: of two words with one name,
/// sync keeps one.
#[uniffi::export]
pub fn sync_vocabulary_name(term: String) -> String {
    let word = Word {
        term,
        aliases: Vec::new(),
    };
    merge::vocabulary_name(&entries(vec![word])[0])
}

/// A Shortcut as sync sends it.
#[derive(uniffi::Record)]
pub struct SyncedShortcut {
    pub id: String,
    pub typed_version: Option<String>,
    pub abbreviation: String,
    pub replacement: String,
    pub aliases: Vec<String>,
    pub created_at: String,
    pub updated_at: String,
}

/// A Vocabulary word as sync sends it.
#[derive(uniffi::Record)]
pub struct SyncedWord {
    pub id: String,
    pub term: String,
    pub aliases: Vec<String>,
    pub added_from_suggestion: bool,
    pub created_at: String,
    pub updated_at: String,
}

/// A note as sync sends it.
#[derive(uniffi::Record)]
pub struct SyncedNote {
    pub id: String,
    pub html: String,
    pub created_at: String,
    pub updated_at: String,
}

/// A dictation as sync sends it: text only.
#[derive(uniffi::Record)]
pub struct SyncedDictation {
    pub id: String,
    pub timestamp: i64,
    pub text: String,
    pub cleaned_text: Option<String>,
    pub cleanup_requested: bool,
}

impl From<SyncedShortcut> for VoiceShortcut {
    fn from(item: SyncedShortcut) -> Self {
        Self {
            id: item.id,
            typed_version: item.typed_version,
            abbreviation: item.abbreviation,
            replacement: item.replacement,
            aliases: item.aliases,
            created_at: item.created_at,
            updated_at: item.updated_at,
        }
    }
}

/// Keep the keyboard's shortcut list in Rust between keystrokes.
#[derive(uniffi::Object)]
pub struct KeyboardShortcuts(talkmate_core::typed_shortcuts::Matcher);

#[derive(uniffi::Record)]
pub struct KeyboardShortcutMatch {
    pub typed: String,
    pub replacement: String,
}

#[uniffi::export]
impl KeyboardShortcuts {
    #[uniffi::constructor]
    pub fn new(items: Vec<SyncedShortcut>) -> Arc<Self> {
        Arc::new(Self(talkmate_core::typed_shortcuts::Matcher::new(
            items.into_iter().map(Into::into).collect(),
        )))
    }

    pub fn find(&self, before: String, after: String) -> Option<KeyboardShortcutMatch> {
        let found = self.0.find(&before, &after)?;
        Some(KeyboardShortcutMatch {
            typed: found.typed.to_owned(),
            replacement: found.shortcut.replacement.clone(),
        })
    }
}

/// The shortcut's payload, as JSON.
#[uniffi::export]
pub fn sync_shortcut_payload(item: SyncedShortcut) -> String {
    payload_json(&VoiceShortcut::from(item))
}

/// The shortcut the paired computer filed under `id`, or `None` when this version
/// cannot read it.
#[uniffi::export]
pub fn sync_read_shortcut(id: String, payload: String) -> Option<SyncedShortcut> {
    let item = read_payload(id, payload, |item: &mut VoiceShortcut| &mut item.id)?;
    Some(SyncedShortcut {
        id: item.id,
        typed_version: item.typed_version,
        abbreviation: item.abbreviation,
        replacement: item.replacement,
        aliases: item.aliases,
        created_at: item.created_at,
        updated_at: item.updated_at,
    })
}

/// The word's payload, as JSON.
#[uniffi::export]
pub fn sync_word_payload(item: SyncedWord) -> String {
    payload_json(&PersonalVocabularyEntry {
        id: item.id,
        term: item.term,
        aliases: item.aliases,
        added_from_suggestion: item.added_from_suggestion,
        created_at: item.created_at,
        updated_at: item.updated_at,
    })
}

/// The word the paired computer filed under `id`, or `None` when this version cannot
/// read it.
#[uniffi::export]
pub fn sync_read_word(id: String, payload: String) -> Option<SyncedWord> {
    let item = read_payload(id, payload, |item: &mut PersonalVocabularyEntry| {
        &mut item.id
    })?;
    Some(SyncedWord {
        id: item.id,
        term: item.term,
        aliases: item.aliases,
        added_from_suggestion: item.added_from_suggestion,
        created_at: item.created_at,
        updated_at: item.updated_at,
    })
}

/// The note's payload, as JSON.
#[uniffi::export]
pub fn sync_note_payload(item: SyncedNote) -> String {
    payload_json(&Note {
        id: item.id,
        html: item.html,
        created_at: item.created_at,
        updated_at: item.updated_at,
    })
}

/// The note the paired computer filed under `id`, or `None` when this version cannot
/// read it.
#[uniffi::export]
pub fn sync_read_note(id: String, payload: String) -> Option<SyncedNote> {
    let item = read_payload(id, payload, |item: &mut Note| &mut item.id)?;
    Some(SyncedNote {
        id: item.id,
        html: item.html,
        created_at: item.created_at,
        updated_at: item.updated_at,
    })
}

/// The dictation's payload, as JSON.
#[uniffi::export]
pub fn sync_dictation_payload(item: SyncedDictation) -> String {
    payload_json(&payloads::SyncedDictation {
        id: item.id,
        timestamp: item.timestamp,
        text: item.text,
        cleaned_text: item.cleaned_text,
        cleanup_requested: item.cleanup_requested,
    })
}

/// The dictation the paired computer filed under `id`, or `None` when this version
/// cannot read it.
#[uniffi::export]
pub fn sync_read_dictation(id: String, payload: String) -> Option<SyncedDictation> {
    let item = read_payload(id, payload, |item: &mut payloads::SyncedDictation| {
        &mut item.id
    })?;
    Some(SyncedDictation {
        id: item.id,
        timestamp: item.timestamp,
        text: item.text,
        cleaned_text: item.cleaned_text,
        cleanup_requested: item.cleanup_requested,
    })
}

/// Dictated plain text as a note's HTML: one paragraph per line.
#[uniffi::export]
pub fn note_html_from_plain_text(text: String) -> String {
    notes::plain_text_to_html(&text)
}

fn payload_json(item: &impl serde::Serialize) -> String {
    serde_json::to_string(item).unwrap_or_default()
}

fn read_payload<T: serde::de::DeserializeOwned>(
    id: String,
    payload: String,
    id_of: impl Fn(&mut T) -> &mut String,
) -> Option<T> {
    payloads::read(id, serde_json::from_str(&payload).ok()?, id_of)
}

/// One item as it is sent, with the version it was read at. `payload` is
/// its JSON.
#[derive(uniffi::Record)]
pub struct SyncOutgoingItem {
    pub id: String,
    pub version: String,
    pub payload: String,
}

/// One item as it arrives from the paired computer. `payload` is its JSON.
#[derive(uniffi::Record)]
pub struct SyncIncomingItem {
    pub id: String,
    pub payload: String,
}

/// What became of items taken from the paired computer: each stored item's version
/// here, and the ids that lost a name to another item and were removed.
#[derive(uniffi::Record)]
pub struct SyncAppliedItems {
    pub stored: Vec<SyncItemVersion>,
    pub losers: Vec<String>,
}

/// A step the app could not do. The app keeps the reason; the sync stops.
#[derive(Debug, uniffi::Error)]
pub enum SyncFailure {
    Failed,
}

impl std::fmt::Display for SyncFailure {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str("a sync step failed")
    }
}

impl std::error::Error for SyncFailure {}

impl From<uniffi::UnexpectedUniFFICallbackError> for SyncFailure {
    fn from(_: uniffi::UnexpectedUniFFICallbackError) -> Self {
        SyncFailure::Failed
    }
}

fn context(before: String, after: String) -> FocusedTextContext {
    FocusedTextContext {
        text_before_cursor: before,
        selected_text: String::new(),
        text_after_cursor: after,
    }
}

// The rules read only the spellings, so ids and times stay empty.
fn entries(words: Vec<Word>) -> Vec<PersonalVocabularyEntry> {
    words
        .into_iter()
        .map(|word| PersonalVocabularyEntry {
            id: String::new(),
            term: word.term,
            aliases: word.aliases,
            added_from_suggestion: false,
            created_at: String::new(),
            updated_at: String::new(),
        })
        .collect()
}

fn voice_shortcuts(shortcuts: Vec<Shortcut>) -> Vec<VoiceShortcut> {
    shortcuts
        .into_iter()
        .map(|shortcut| VoiceShortcut {
            id: String::new(),
            typed_version: None,
            abbreviation: shortcut.abbreviation,
            replacement: shortcut.replacement,
            aliases: shortcut.aliases,
            created_at: String::new(),
            updated_at: String::new(),
        })
        .collect()
}

#[derive(uniffi::Object, Default)]
pub struct StableWords(Mutex<talkmate_core::draft::Draft>);

#[uniffi::export]
impl StableWords {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::new(Self::default())
    }

    pub fn hear(&self, text: String, milliseconds: u64) -> Option<String> {
        self.0.lock().unwrap().hear(&text, milliseconds)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn private_cursor_check_catches_multiline_and_selected_secrets_before_trimming() {
        assert!(context_is_private(
            "Password:\nExampleValue ".into(),
            String::new(),
            String::new()
        ));
        assert!(context_is_private(
            "Password:\n".into(),
            String::new(),
            "ExampleValue".into()
        ));
        // Selecting the label while its value follows after the selection.
        assert!(context_is_private(
            String::new(),
            "Password:".into(),
            "\nExampleValue".into()
        ));
        // Label more than 350 chars before cursor.
        assert!(context_is_private(
            format!("Password: {}", "a".repeat(400)),
            String::new(),
            String::new()
        ));
        assert!(context_is_private(
            "https://example.com/?token=abc ".into(),
            String::new(),
            String::new()
        ));
        assert!(!context_is_private(
            "Hi Sarah.\nPlease send ".into(),
            String::new(),
            " before Friday.".into()
        ));
    }
}

#[derive(uniffi::Record)]
pub struct RewritePreset {
    pub name: String,
    pub prompt: String,
}

#[uniffi::export]
pub fn writing_models(
    provider: String,
    offered: Vec<String>,
    standard: Option<String>,
) -> Vec<String> {
    talkmate_core::rewrite::writing_models(&provider, &offered, standard.as_deref())
}

#[uniffi::export]
pub fn rewrite_presets() -> Vec<RewritePreset> {
    talkmate_core::rewrite::PRESETS
        .iter()
        .map(|&(name, prompt)| RewritePreset {
            name: name.to_owned(),
            prompt: prompt.to_owned(),
        })
        .collect()
}

#[uniffi::export]
pub fn rewrite_instructions(task: String) -> String {
    talkmate_core::rewrite::instructions(&task)
}
