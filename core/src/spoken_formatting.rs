//! Spoken Formatting: spoken numbers, punctuation, symbols and line breaks
//! written out, with no AI. "twenty five" becomes "25", "done comma thanks"
//! "done, thanks", "hashtag release" "#release", and "new line" a line
//! break. The rules are Hex's (`crate::hex`). Line breaks, quotes and
//! symbols run in Hex's order; numbers run first, on the words as heard.

use crate::hex::{spoken_formatting, spoken_symbols};
use crate::spoken_numbers;

/// `transcript` with its spoken formatting applied: numbers, then line
/// breaks and quotes, then symbols.
pub fn apply(transcript: &str) -> String {
    spoken_symbols::apply(&spoken_formatting::apply(&spoken_numbers::apply(
        transcript,
    )))
}

#[cfg(test)]
mod tests {
    use super::apply;

    #[test]
    fn spoken_symbols_and_line_breaks_become_text() {
        assert_eq!(apply("done comma thanks"), "done, thanks");
        assert_eq!(
            apply("twenty five comma new line fifty percent"),
            "25,
50%"
        );
        assert_eq!(apply("hashtag release"), "#release");
        assert_eq!(
            apply("Hello. New line. Next comma please"),
            "Hello.\nNext, please"
        );
        assert_eq!(
            apply("He said open quote hi close quote."),
            "He said \"hi\"."
        );
    }

    #[test]
    fn plain_speech_is_unchanged() {
        for text in [
            "Plain text, nothing to do.",
            "The newline character",
            "commas",
            "",
        ] {
            assert_eq!(apply(text), text);
        }
    }
}
