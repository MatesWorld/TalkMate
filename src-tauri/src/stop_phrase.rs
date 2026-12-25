//! Stop Phrase: saying the phrase ends a hands-free dictation the way the
//! hands-free shortcut's finishing press does, and the phrase is left out of
//! the text. Adapted from Hex's `src/recognition/stop_phrase.rs`.
//!
//! The live transcript feeds [`StopPhraseWatch::observe`]. When it fires, the
//! gesture coordinator finishes the dictation, but only while it records
//! hands-free: a push-to-talk hold reads the words as speech and records on.
//! The matching rules are in `talkmate_core::stop_phrase`.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

use talkmate_core::stop_phrase::{strip, StopPhraseDetector};

use crate::settings::AppSettings;

/// One dictation's Stop Phrase: the phrase as it was saved when the
/// dictation started, its detector, and whether the phrase ended it.
#[derive(Debug)]
pub struct StopPhraseWatch {
    phrase: String,
    detector: Mutex<StopPhraseDetector>,
    ended: AtomicBool,
}

impl StopPhraseWatch {
    /// A watch for a dictation that starts with `settings`, or `None` when
    /// the Stop Phrase is off.
    pub fn new(settings: &AppSettings) -> Option<Arc<Self>> {
        let phrase = talkmate_core::stop_phrase::normalize(&settings.stop_phrase);
        (settings.stop_phrase_enabled && !phrase.is_empty()).then(|| {
            Arc::new(Self {
                phrase,
                detector: Mutex::new(StopPhraseDetector::new()),
                ended: AtomicBool::new(false),
            })
        })
    }

    /// Reads a live transcript that covers all the speech heard so far.
    /// True once, when the phrase should end the dictation.
    pub fn observe(&self, transcript: &str) -> bool {
        self.detector
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .observe(transcript, &self.phrase)
    }

    /// The phrase ended the dictation, so its words leave the transcript.
    pub fn mark_ended(&self) {
        self.ended.store(true, Ordering::Release);
    }

    /// `transcript` without the phrase, when the phrase ended the dictation.
    /// A dictation the user ended by other means keeps every word.
    pub fn strip(&self, transcript: String) -> String {
        if self.ended.load(Ordering::Acquire) {
            strip(transcript, &self.phrase)
        } else {
            transcript
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn watch() -> Arc<StopPhraseWatch> {
        let settings = AppSettings {
            stop_phrase_enabled: true,
            stop_phrase: " Over  and out ".into(),
            ..AppSettings::default()
        };
        StopPhraseWatch::new(&settings).expect("the Stop Phrase is on")
    }

    #[test]
    fn there_is_no_watch_while_the_setting_is_off() {
        assert!(StopPhraseWatch::new(&AppSettings::default()).is_none());
        let empty = AppSettings {
            stop_phrase_enabled: true,
            stop_phrase: "  ".into(),
            ..AppSettings::default()
        };
        assert!(StopPhraseWatch::new(&empty).is_none());
    }

    #[test]
    fn only_a_dictation_the_phrase_ended_loses_it() {
        let watch = watch();
        assert!(!watch.observe("we ship friday over and out"));
        assert!(watch.observe("We ship Friday. Over and out."));
        assert_eq!(
            watch.strip("We ship Friday. Over and out.".into()),
            "We ship Friday. Over and out.",
            "a phrase that did not end the dictation stays"
        );
        watch.mark_ended();
        assert_eq!(
            watch.strip("We ship Friday. Over and out.".into()),
            "We ship Friday."
        );
    }
}
