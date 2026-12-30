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

/// Maximum number of spelling hints sent to an online speech API.
pub const MAXIMUM_SPEECH_KEYWORDS: usize = 100;
/// Maximum character length of a single spelling hint sent to an online speech API.
pub const MAXIMUM_SPEECH_KEYWORD_CHARS: usize = 80;
/// Maximum number of language hints sent to an online speech API.
pub const MAXIMUM_SPEECH_LANGUAGES: usize = 20;

/// Cleans vocabulary and screen terms for online speech APIs that accept a
/// keyword list (such as OpenAI's `gpt-live-transcribe` and `gpt-transcribe`).
/// Strips characters that Realtime session updates reject (`<`, `>`, newlines
/// and control characters), collapses whitespace, drops empty or overly long
/// entries, de-duplicates case-insensitively (keeping the first spelling), and
/// bounds the list length.
pub fn speech_keywords(terms: &[String]) -> Vec<String> {
    let mut seen = HashSet::new();
    let mut out = Vec::new();
    for raw in terms {
        let cleaned: String = raw
            .chars()
            .map(|c| {
                if matches!(c, '<' | '>') || c.is_control() {
                    ' '
                } else {
                    c
                }
            })
            .collect();
        let normalized = cleaned.split_whitespace().collect::<Vec<_>>().join(" ");
        if normalized.is_empty() || normalized.chars().count() > MAXIMUM_SPEECH_KEYWORD_CHARS {
            continue;
        }
        if seen.insert(normalized.to_lowercase()) {
            out.push(normalized);
            if out.len() >= MAXIMUM_SPEECH_KEYWORDS {
                break;
            }
        }
    }
    out
}

/// Filters language codes to ISO-639-1 two-letter codes and OpenAI's
/// supported regional Chinese tags (`zh-cn`, `zh-tw`, `zh-hk`),
/// de-duplicated in order.
pub fn speech_languages(codes: &[String]) -> Vec<String> {
    let mut seen = HashSet::new();
    let mut out = Vec::new();
    for raw in codes {
        let code = raw.trim().to_ascii_lowercase();
        let valid = (code.len() == 2 && code.bytes().all(|b| b.is_ascii_lowercase()))
            || matches!(code.as_str(), "zh-cn" | "zh-tw" | "zh-hk");
        if valid && seen.insert(code.clone()) {
            out.push(code);
            if out.len() >= MAXIMUM_SPEECH_LANGUAGES {
                break;
            }
        }
    }
    out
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

    #[test]
    fn speech_keywords_sanitizes_deduplicates_and_bounds() {
        let raw: Vec<String> = [
            "  TalkMate ",
            "talkmate",
            "Siobhan\nO'Connor",
            "bad<tag>\r\nname",
            "<>",
            "   ",
            &"a".repeat(MAXIMUM_SPEECH_KEYWORD_CHARS + 1),
            "C++",
            "Élodie",
        ]
        .into_iter()
        .map(String::from)
        .collect();
        assert_eq!(
            speech_keywords(&raw),
            [
                "TalkMate",
                "Siobhan O'Connor",
                "bad tag name",
                "C++",
                "Élodie"
            ]
        );
        let many: Vec<String> = (0..150).map(|i| format!("Term{i}")).collect();
        assert_eq!(speech_keywords(&many).len(), MAXIMUM_SPEECH_KEYWORDS);
    }

    #[test]
    fn speech_languages_keeps_iso_and_chinese_tags() {
        let raw: Vec<String> = [
            "EN", "fr", "en", "zh-CN", "zh-tw", "zh-hk", "english", "x", "12", "", "de ",
        ]
        .into_iter()
        .map(String::from)
        .collect();
        assert_eq!(
            speech_languages(&raw),
            ["en", "fr", "zh-cn", "zh-tw", "zh-hk", "de"]
        );
    }
}
