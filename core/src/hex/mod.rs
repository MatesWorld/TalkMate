//! Files copied unchanged from Hex (github.com/anomalyco/hex, MIT). See
//! `TALKMATE.md` here for where each came from, and `HEX_SOURCES.md` at the
//! repo root. TalkMate's own code that uses them lives outside this folder.

pub mod spoken_formatting;
pub mod spoken_symbols;
pub mod stop_phrase;
// Only the two word helpers the Stop Phrase needs; the rest of Hex's
// voice_prompt.rs is another feature. `Word::end` is never read here.
#[allow(dead_code)]
mod voice_prompt;
// Only the number grammar is used; the file's unit, email, link and code
// grammars are for the model that marks such words in Hex.
#[allow(dead_code)]
mod itn;

/// The words of one spoken number, written as digits with the punctuation
/// around them kept, or `None` when Hex's grammar does not accept them.
/// `itn.rs` is unchanged, so its items are private to this folder.
pub(crate) fn number(words: &[&str]) -> Option<String> {
    itn::format_with_punctuation(itn::Kind::Number, words)
}
