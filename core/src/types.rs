//! The plain data the text rules read. Each app stores and syncs these its
//! own way; the serialized shape is the same everywhere.

use serde::{Deserialize, Serialize};

/// One Personal Vocabulary entry as stored in `personal-vocabulary.json`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "specta", derive(specta::Type))]
#[serde(rename_all = "camelCase")]
pub struct PersonalVocabularyEntry {
    pub id: String,
    pub term: String,
    /// Misspellings, lowercased: typed by the user or recorded from accepted
    /// post-paste corrections. Each one always becomes `term` before cleanup,
    /// and on Parakeet also steers close spellings toward it. `default` keeps
    /// files written before the field existed loadable.
    #[serde(default)]
    pub aliases: Vec<String>,
    /// True when the term arrived by accepting a post-paste dictation
    /// suggestion rather than being typed in. Drives the "learned
    /// automatically" badge in the vocabulary list.
    #[serde(default)]
    pub added_from_suggestion: bool,
    pub created_at: String,
    pub updated_at: String,
}

/// One Voice Shortcut as stored in `voice-shortcuts.json`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "specta", derive(specta::Type))]
#[serde(rename_all = "camelCase")]
pub struct VoiceShortcut {
    pub id: String,
    pub abbreviation: String,
    pub replacement: String,
    /// When absent, the spoken phrase is also the typed shortcut.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub typed_version: Option<String>,
    /// Misspellings, lowercased. Each one becomes `abbreviation` before
    /// expansion, so a misheard trigger still expands. `default` keeps files
    /// written before the field existed loadable.
    #[serde(default)]
    pub aliases: Vec<String>,
    pub created_at: String,
    pub updated_at: String,
}

/// Text around the selection at capture time.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "specta", derive(specta::Type))]
pub struct FocusedTextContext {
    pub text_before_cursor: String,
    pub selected_text: String,
    pub text_after_cursor: String,
}

/// Why the text leaving cleanup looks the way it does. Clean mode returns the
/// trimmed transcript whenever the model cannot be trusted, which is
/// indistinguishable from Raw mode in the inserted text — this is the only
/// record of which one the customer got, and why.
///
/// Reasons are counts, never content: nothing here carries dictated text.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "specta", derive(specta::Type))]
#[serde(rename_all = "snake_case")]
pub enum CleanupDecision {
    /// The model's output was accepted and inserted.
    Cleaned,
    /// The same, from a pass that also sent the text around the cursor: the
    /// dictated span was recovered from the output and inserted.
    CleanedWithContext,
    /// The context pass could not be trusted — an anchor no longer matched, or
    /// a guard rejected the span — so the context-free pass produced the text.
    /// This is the rate that says whether context-aware cleanup is earning its
    /// second completion.
    CleanedContextFallback,
    /// Cleanup was not requested; the transcript is the product.
    RawMode,
    /// Nothing to clean.
    EmptyTranscript,
    /// The transcript is not English, the one language the model knows.
    NotEnglish,
    FallbackTruncated,
    FallbackOutputContract,
    FallbackVocabularyGuard,
    FallbackTimeout,
    FallbackModelError,
}

/// The text to insert and the reason it left cleanup in that form.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "specta", derive(specta::Type))]
pub struct CleanupResult {
    pub text: String,
    pub decision: CleanupDecision,
}

impl CleanupResult {
    pub fn new(text: impl Into<String>, decision: CleanupDecision) -> Self {
        Self {
            text: text.into(),
            decision,
        }
    }
}

/// The `[Styling: …]` value in S1-mini's control line — the four styling
/// settings the model was trained with. `SemiFormal` is the value TalkMate
/// always sent before the setting existed.
///
/// The desktop and ServeMate offer three of them, least formal first
/// ([`CleanupStyle::OFFERED`]), each named in its own style: "very casual"
/// (`SemiCasual`), "Casual" (`SemiFormal`) and "Formal." (`Formal`).
/// `Casual` is no longer offered there: a saved one cleans as `SemiCasual`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[cfg_attr(feature = "specta", derive(specta::Type))]
#[serde(rename_all = "snake_case")]
pub enum CleanupStyle {
    Casual,
    SemiCasual,
    #[default]
    SemiFormal,
    Formal,
}

impl CleanupStyle {
    /// The styles the desktop and ServeMate offer, least formal first.
    pub const OFFERED: [Self; 3] = [Self::SemiCasual, Self::SemiFormal, Self::Formal];

    /// The style as one of [`Self::OFFERED`]: the old lowest style, no
    /// longer offered, is read as the lowest one that is.
    pub fn offered(self) -> Self {
        match self {
            Self::Casual => Self::SemiCasual,
            style => style,
        }
    }

    /// The exact token the model card uses for this styling setting.
    pub fn control_value(self) -> &'static str {
        match self {
            CleanupStyle::Casual => "casual",
            CleanupStyle::SemiCasual => "semi-casual",
            CleanupStyle::SemiFormal => "semi-formal",
            CleanupStyle::Formal => "formal",
        }
    }
}

/// The `[Context: …]` value in S1-mini's control line: flowing text, or a
/// greeting, body and sign-off. iOS offers the choice; the desktop sends
/// `Email` for a dictation into an email app or website (see `styling`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum WritingFormat {
    #[default]
    General,
    Email,
}

impl WritingFormat {
    /// The exact token the model card uses for this context setting.
    pub fn control_value(self) -> &'static str {
        match self {
            WritingFormat::General => "general",
            WritingFormat::Email => "email",
        }
    }
}

/// The AI Text Cleanup models, run by llama.cpp on every platform. Each is
/// fed the prompt it was trained with (see `CleanupPrompt`).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "specta", derive(specta::Type))]
pub enum CleanupModel {
    /// MiniDictate 01 by MiniDictate contributors, a fine-tune of S1-mini by
    /// Superwhisper. It takes S1-mini's prompt and runs as S1-mini does. The
    /// default.
    #[default]
    #[serde(rename = "minidictate_01")]
    MiniDictate01,
    /// S1-mini by Superwhisper. The default before MiniDictate 01.
    #[serde(rename = "s1_mini")]
    S1Mini,
    /// S1-ASR-Cleanup by Daniel Rosehill, a fine-tune of S1-mini on cased,
    /// punctuated transcripts. It rejoins sentences broken at a pause and
    /// splits long dictation into paragraphs, but follows the writing style
    /// less closely and drops words S1-mini keeps more often.
    #[serde(rename = "s1_asr_cleanup")]
    S1AsrCleanup,
    /// Emberon-2 by Promethic Labs, a dictation-cleanup fine-tune of
    /// LFM2.5-350M. Half the memory of the S1-mini checkpoints and about twice
    /// as fast, with better punctuation on short dictation, but it ignores the
    /// writing style and never formats lists.
    #[serde(rename = "emberon_2")]
    Emberon2,
    #[serde(rename = "custom")]
    Custom,
}

impl CleanupModel {
    /// Picker order: the lightest first, then the default.
    pub const ALL: [Self; 5] = [
        Self::Emberon2,
        Self::MiniDictate01,
        Self::S1Mini,
        Self::S1AsrCleanup,
        Self::Custom,
    ];

    /// The most words the model reads reliably in one pass. A longer
    /// dictation is cleaned in pieces of half this size, each in a pass that
    /// also holds the piece before it (see `cleanup::clean`).
    ///
    /// The sizes come from 166 transcribed recordings of 25 to 2,000 words,
    /// counting the ones where a model dropped or repeated whole passages:
    /// - S1-mini: one pass 5, all of 700 words or more; in pieces none.
    /// - S1-ASR-Cleanup, fine-tuned on 405 short examples: one pass 28, from
    ///   300 words up; in pieces none. At twice this size, 5.
    /// - Emberon-2: one pass 33; in pieces 3, each a repeated sentence or two.
    ///
    /// MiniDictate 01 is a fine-tune of S1-mini and keeps its size.
    pub fn words_per_pass(self) -> usize {
        match self {
            Self::MiniDictate01 | Self::S1Mini => 300,
            Self::S1AsrCleanup | Self::Emberon2 | Self::Custom => 150,
        }
    }
}

// Test fixtures. The apps stamp a real id and time when they create one.
#[cfg(test)]
impl PersonalVocabularyEntry {
    pub(crate) fn new(
        term: impl Into<String>,
        aliases: Vec<String>,
        added_from_suggestion: bool,
    ) -> Self {
        Self {
            id: String::new(),
            term: term.into(),
            aliases,
            added_from_suggestion,
            created_at: String::new(),
            updated_at: String::new(),
        }
    }
}

#[cfg(test)]
impl VoiceShortcut {
    pub(crate) fn new(abbreviation: impl Into<String>, replacement: impl Into<String>) -> Self {
        Self {
            id: String::new(),
            abbreviation: abbreviation.into(),
            typed_version: None,
            replacement: replacement.into(),
            aliases: Vec::new(),
            created_at: String::new(),
            updated_at: String::new(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::CleanupModel;

    /// A new choice gets MiniDictate 01. A saved S1-mini reads as S1-mini,
    /// so no one who chose it moves.
    #[test]
    fn minidictate_01_is_the_default_and_s1_mini_keeps_its_name() {
        assert_eq!(CleanupModel::default(), CleanupModel::MiniDictate01);
        let name = |model| serde_json::to_value(model).unwrap();
        assert_eq!(name(CleanupModel::MiniDictate01), "minidictate_01");
        assert_eq!(name(CleanupModel::S1Mini), "s1_mini");
        let saved: CleanupModel = serde_json::from_str("\"s1_mini\"").unwrap();
        assert_eq!(saved, CleanupModel::S1Mini);
    }
}
