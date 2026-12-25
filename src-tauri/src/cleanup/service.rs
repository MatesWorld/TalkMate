use anyhow::Result;
use serde::{Deserialize, Serialize};
use specta::Type;
use std::sync::Arc;

use super::language::is_english;
use super::{CleanupDecision, CleanupResult, CursorCleanupContext, Styling};
use crate::asr::DictationLanguage;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Type)]
#[serde(rename_all = "snake_case")]
pub enum TextMode {
    Raw,
    Clean,
}

pub trait CleanupProvider: Send + Sync {
    fn clean(
        &self,
        text: &str,
        styling: Styling,
        vocabulary: &[String],
        context: Option<&CursorCleanupContext>,
    ) -> Result<CleanupResult>;
}

impl<T: CleanupProvider + ?Sized> CleanupProvider for Arc<T> {
    fn clean(
        &self,
        text: &str,
        styling: Styling,
        vocabulary: &[String],
        context: Option<&CursorCleanupContext>,
    ) -> Result<CleanupResult> {
        (**self).clean(text, styling, vocabulary, context)
    }
}

/// Cleans nothing: the provider of a dictation that goes in as transcribed.
pub struct NoCleanup;

impl CleanupProvider for NoCleanup {
    fn clean(
        &self,
        _text: &str,
        _styling: Styling,
        _vocabulary: &[String],
        _context: Option<&CursorCleanupContext>,
    ) -> Result<CleanupResult> {
        anyhow::bail!("this dictation is not cleaned")
    }
}

pub struct TextCleanupService<P> {
    provider: P,
}

impl<P: CleanupProvider> TextCleanupService<P> {
    pub fn new(provider: P) -> Self {
        Self { provider }
    }

    /// Cleans `text` in Clean mode, unless it is not in English: the user
    /// dictates in `languages`, and the model knows only English.
    pub fn process(
        &self,
        text: &str,
        mode: TextMode,
        languages: &[DictationLanguage],
        styling: Styling,
        vocabulary: &[String],
        context: Option<&CursorCleanupContext>,
    ) -> Result<CleanupResult> {
        let trimmed = text.trim();
        if trimmed.is_empty() {
            return Ok(CleanupResult::new("", CleanupDecision::EmptyTranscript));
        }
        match mode {
            TextMode::Raw => Ok(CleanupResult::new(trimmed, CleanupDecision::RawMode)),
            TextMode::Clean if !is_english(trimmed, languages) => {
                Ok(CleanupResult::new(trimmed, CleanupDecision::NotEnglish))
            }
            TextMode::Clean => self.provider.clean(trimmed, styling, vocabulary, context),
        }
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Mutex;

    use super::*;

    struct Spy {
        calls: Mutex<Vec<(String, Styling, Vec<String>, Option<CursorCleanupContext>)>>,
        result: CleanupResult,
    }

    impl CleanupProvider for Spy {
        fn clean(
            &self,
            text: &str,
            styling: Styling,
            vocabulary: &[String],
            context: Option<&CursorCleanupContext>,
        ) -> Result<CleanupResult> {
            self.calls.lock().unwrap().push((
                text.into(),
                styling,
                vocabulary.to_vec(),
                context.cloned(),
            ));
            Ok(self.result.clone())
        }
    }

    fn formal_email() -> Styling {
        Styling {
            style: talkmate_core::CleanupStyle::Formal,
            format: talkmate_core::WritingFormat::Email,
        }
    }

    fn service(result: CleanupResult) -> TextCleanupService<Spy> {
        TextCleanupService::new(Spy {
            calls: Mutex::new(Vec::new()),
            result,
        })
    }

    #[test]
    fn raw_mode_only_trims_and_never_calls_the_provider() {
        let service = service(CleanupResult::new("unused", CleanupDecision::Cleaned));
        let result = service
            .process(
                "  um I I use A P I. \n",
                TextMode::Raw,
                &[DictationLanguage::En],
                Styling::default(),
                &[],
                None,
            )
            .unwrap();
        assert_eq!(
            result,
            CleanupResult::new("um I I use A P I.", CleanupDecision::RawMode)
        );
        assert!(service.provider.calls.lock().unwrap().is_empty());
    }

    #[test]
    fn text_in_another_language_is_left_as_transcribed() {
        let service = service(CleanupResult::new("unused", CleanupDecision::Cleaned));
        let result = service
            .process(
                " Ich bin morgen im Büro, lass uns dann sprechen. ",
                TextMode::Clean,
                &[DictationLanguage::En, DictationLanguage::De],
                Styling::default(),
                &[],
                None,
            )
            .unwrap();
        assert_eq!(
            result,
            CleanupResult::new(
                "Ich bin morgen im Büro, lass uns dann sprechen.",
                CleanupDecision::NotEnglish
            )
        );
        assert!(service.provider.calls.lock().unwrap().is_empty());
    }

    #[test]
    fn empty_clean_text_never_calls_the_provider() {
        let service = service(CleanupResult::new("unused", CleanupDecision::Cleaned));
        assert_eq!(
            service
                .process(
                    " \n\t ",
                    TextMode::Clean,
                    &[DictationLanguage::En],
                    Styling::default(),
                    &[],
                    None
                )
                .unwrap(),
            CleanupResult::new("", CleanupDecision::EmptyTranscript)
        );
        assert!(service.provider.calls.lock().unwrap().is_empty());
    }

    #[test]
    fn clean_mode_forwards_trimmed_text_styling_vocabulary_and_context() {
        let service = service(CleanupResult::new(
            "TalkMate works.",
            CleanupDecision::Cleaned,
        ));
        let vocabulary = vec!["TalkMate".into()];
        let context = CursorCleanupContext {
            preceding_text: "I think".into(),
            following_text: "today".into(),
        };
        let result = service
            .process(
                "  talkmate works  ",
                TextMode::Clean,
                &[DictationLanguage::En],
                formal_email(),
                &vocabulary,
                Some(&context),
            )
            .unwrap();
        assert_eq!(result.text, "TalkMate works.");
        assert_eq!(
            *service.provider.calls.lock().unwrap(),
            vec![(
                "talkmate works".into(),
                formal_email(),
                vocabulary,
                Some(context)
            )]
        );
    }
}
