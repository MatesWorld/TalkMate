//! TalkMate's shared rules: what happens to a transcript between the speech
//! model and the cursor, what a note is, and how sync merges two devices'
//! data. Every
//! platform loads this crate, so a rule is written once.
//!
//! The crate is pure: text and plain data in, text and plain data out. It has no file,
//! network, clock or platform access, and must keep compiling for iOS.
//! Storage, model runners and the dictation session stay with each app.

pub mod casing;
pub mod cleanup;
pub mod draft;
pub mod expander;
pub mod formatter;
pub mod full_stop;
pub mod hex;
pub mod notes;
pub mod prices;
pub mod recognition;
pub mod rewrite;
pub mod seams;
pub mod spoken_formatting;
mod spoken_numbers;
pub mod stop_phrase;
pub mod styling;
pub mod sync;
pub mod typed_shortcuts;
mod types;
pub mod vocabulary;
pub mod write;

pub use types::{
    CleanupDecision, CleanupModel, CleanupResult, CleanupStyle, FocusedTextContext,
    PersonalVocabularyEntry, VoiceShortcut, WritingFormat,
};
