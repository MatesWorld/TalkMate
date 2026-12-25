//! Stop Phrase: a phrase the user says to end a hands-free dictation. The
//! matching and stripping rules are Hex's (`crate::hex::stop_phrase`); the
//! app feeds the detector its live transcript and ends the dictation.

use crate::hex::stop_phrase;

/// One dictation's detector. It fires once, when two live transcripts in a
/// row end with the phrase, so a dictation that goes on after the words
/// ("over and out of time") does not end.
///
/// Hex's detector also fires at once on words its model has committed. A
/// TalkMate live transcript decodes the speech again each time and commits
/// nothing, so every word is passed as tentative.
#[derive(Debug, Default)]
pub struct StopPhraseDetector(stop_phrase::Detector);

impl StopPhraseDetector {
    pub fn new() -> Self {
        Self(stop_phrase::Detector::new())
    }

    /// Reads one live transcript, which must cover all the speech heard so
    /// far. True once, when this one and the one before end with `phrase`.
    pub fn observe(&mut self, transcript: &str, phrase: &str) -> bool {
        self.0.observe("", transcript, phrase)
    }
}

/// `transcript` without the `phrase` that ended its dictation. A transcript
/// that does not end with it stays as it is; one that is only the phrase
/// becomes empty.
pub fn strip(transcript: String, phrase: &str) -> String {
    stop_phrase::strip_finished(transcript, Some(phrase))
}

/// `phrase` as it is saved: trimmed, with single spaces between its words.
pub fn normalize(phrase: &str) -> String {
    phrase.split_whitespace().collect::<Vec<_>>().join(" ")
}

#[cfg(test)]
mod tests {
    use super::*;

    const PHRASE: &str = "over and out";

    #[test]
    fn the_phrase_fires_once_two_transcripts_in_a_row_end_with_it() {
        let mut detector = StopPhraseDetector::new();
        assert!(!detector.observe("we ship friday", PHRASE));
        assert!(!detector.observe("we ship friday over and out.", PHRASE));
        assert!(detector.observe("We ship Friday. Over and out.", PHRASE));
        assert!(!detector.observe("We ship Friday. Over and out.", PHRASE));
    }

    #[test]
    fn speech_that_goes_on_after_the_phrase_does_not_fire() {
        let mut detector = StopPhraseDetector::new();
        assert!(!detector.observe("we are over and out", PHRASE));
        assert!(!detector.observe("we are over and out of time", PHRASE));
        assert!(!detector.observe("we are over and out of time over", PHRASE));
    }

    #[test]
    fn stripping_leaves_the_words_before_the_phrase() {
        assert_eq!(
            strip("We ship Friday. Over and out.".into(), PHRASE),
            "We ship Friday."
        );
        assert_eq!(strip("Over and out.".into(), PHRASE), "");
        assert_eq!(strip("We ship Friday.".into(), PHRASE), "We ship Friday.");
    }

    #[test]
    fn a_saved_phrase_has_single_spaces() {
        assert_eq!(normalize("  over   and\tout "), "over and out");
        assert_eq!(normalize("   "), "");
    }
}
