//! The vocabulary checked against each transcript: Personal Vocabulary terms
//! plus Voice Shortcut abbreviations with their misspellings. Abbreviations
//! ride along automatically so they are spelled right before expansion; they
//! never appear in the user-facing Personal Vocabulary list.

use std::collections::HashSet;

use crate::{PersonalVocabularyEntry, VoiceShortcut};

/// Recognition ignores shorter terms: a one- or two-character term fires on
/// ordinary speech ("or" → "VR"), so the vocabulary check skips them. Both
/// sides of that contract read this value — the vocabulary store refuses
/// terms the check would drop — so a saved term always reaches it.
pub const MINIMUM_TERM_LENGTH: usize = 3;

/// One term checked against transcripts, with its misspellings. A misspelling
/// always becomes its term, so it is the most direct way to describe a
/// confusion the recognizer actually made.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RecognitionTerm {
    pub text: String,
    pub aliases: Vec<String>,
    /// A Voice Shortcut abbreviation. Where the transcript holds it, no other
    /// term may rewrite it, so it still expands after cleanup.
    pub shortcut: bool,
    /// Read from the window the dictation goes into, not saved by the user.
    /// The window shows where a word is written, not that the user says it
    /// as a name: such a term corrects a spelling and nothing else.
    pub shown: bool,
    /// Extracted only from a line of source code on screen, never from prose
    /// or headings. Kept out of exact-letter brand joining so code symbols
    /// do not turn ordinary speech into PascalCase.
    pub code: bool,
}

impl RecognitionTerm {
    pub fn new(text: impl Into<String>) -> Self {
        Self {
            text: text.into(),
            aliases: Vec::new(),
            shortcut: false,
            shown: false,
            code: false,
        }
    }
}

/// Vocabulary terms followed by every shortcut abbreviation, each with its
/// misspellings, de-duplicated case-insensitively with the first spelling
/// winning.
pub fn recognition_vocabulary(
    entries: &[PersonalVocabularyEntry],
    voice_shortcuts: &[VoiceShortcut],
) -> Vec<RecognitionTerm> {
    let mut seen = HashSet::new();
    entries
        .iter()
        .map(|entry| RecognitionTerm {
            aliases: entry.aliases.clone(),
            ..RecognitionTerm::new(entry.term.as_str())
        })
        .chain(voice_shortcuts.iter().map(|shortcut| RecognitionTerm {
            aliases: shortcut.aliases.clone(),
            shortcut: true,
            ..RecognitionTerm::new(shortcut.abbreviation.as_str())
        }))
        .filter(|term| seen.insert(term.text.to_lowercase()))
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn entry(term: &str) -> PersonalVocabularyEntry {
        PersonalVocabularyEntry::new(term, Vec::new(), false)
    }

    fn texts(terms: &[RecognitionTerm]) -> Vec<&str> {
        terms.iter().map(|term| term.text.as_str()).collect()
    }

    // Ported from VoiceShortcutExpanderTests.testRecognitionVocabularyAppendsAbbreviationsAfterTerms.
    #[test]
    fn appends_abbreviations_after_terms() {
        let voice_shortcuts = [
            VoiceShortcut::new("brb", "be right back"),
            VoiceShortcut::new("omw", "on my way"),
        ];

        let merged = recognition_vocabulary(&[entry("TalkMate"), entry("Rhea")], &voice_shortcuts);

        assert_eq!(texts(&merged), ["TalkMate", "Rhea", "brb", "omw"]);
    }

    // Ported from VoiceShortcutExpanderTests.testRecognitionVocabularyDropsAbbreviationsAlreadyInTermsCaseInsensitively.
    #[test]
    fn drops_abbreviations_already_in_terms_case_insensitively() {
        let voice_shortcuts = [
            VoiceShortcut::new("TALKMATE", "TalkMate the app"),
            VoiceShortcut::new("brb", "be right back"),
        ];

        let merged = recognition_vocabulary(&[entry("TalkMate")], &voice_shortcuts);

        assert_eq!(texts(&merged), ["TalkMate", "brb"]);
    }

    #[test]
    fn carries_aliases_on_vocabulary_terms_and_abbreviations() {
        let mut nvidia = entry("NVIDIA");
        nvidia.aliases = vec!["en vidia".into()];
        let mut brb = VoiceShortcut::new("brb", "be right back");
        brb.aliases = vec!["bee are bee".into()];

        let merged = recognition_vocabulary(&[nvidia], &[brb]);

        assert_eq!(merged[0].aliases, ["en vidia"]);
        assert_eq!(merged[1].aliases, ["bee are bee"]);
    }
}
