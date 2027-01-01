use anyhow::Result;

use crate::cleanup::{
    CleanupDecision, CleanupModel, CleanupProvider, CleanupResult, CursorCleanupContext, Styling,
    TextCleanupService,
};
use crate::dictation_session::DictationSession;
use talkmate_core::cleanup::{read_ahead, CleanupSettings};

use talkmate_core::casing::correct_initial_casing;
use talkmate_core::expander::{correct_spellings, expand_voice_shortcuts};
use talkmate_core::full_stop::drop_final_full_stop;
use talkmate_core::spoken_formatting;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ProcessedDictation {
    pub text: String,
    pub cleanup_decision: CleanupDecision,
}

/// Saved spellings, Spoken Formatting, cleanup, sentence-continuation
/// casing, the final full stop, then Voice Shortcuts.
/// Mechanical insertion formatting uses a fresh focus snapshot immediately
/// before paste.
pub fn process_dictation<P: CleanupProvider>(
    transcript: &str,
    session: &DictationSession,
    provider: P,
) -> Result<ProcessedDictation> {
    let insertion_context = session.cursor_text();
    let cleanup_context = session.model_cursor();
    let styling = session.cleanup_styling();
    // Corrected first, so cleanup sees the saved word as a protected term.
    let transcript = correct_spellings(transcript, &session.vocabulary, &session.voice_shortcuts);
    // Live and batch API speech take audio alone. Apply the same local
    // spelling check as an on-device recognizer that cannot accept hints.
    let transcript = if matches!(
        session.cloud_speech,
        Some(crate::settings::CloudSpeech::OpenaiApi | crate::settings::CloudSpeech::GeminiApi)
    ) && session.recognition_vocabulary.iter().any(|term| term.shown)
    {
        talkmate_core::vocabulary::apply(&transcript, &session.recognition_vocabulary)
    } else {
        transcript
    };
    // Chat also sees the full list of screen hints. Only names actually
    // heard earn protection from masking and output checks.
    let mut protected_terms = session.protected_terms();
    protected_terms.extend(
        session
            .screen_hints()
            .filter(|term| crate::cleanup::masker::heard_spelling(&transcript, term))
            .cloned(),
    );
    // Before cleanup, so cleanup sees the written marks and line breaks
    // rather than words it might reword or drop, as Hex does.
    let transcript = if session.spoken_formatting {
        spoken_formatting::apply(&transcript)
    } else {
        transcript
    };
    let cleanup = TextCleanupService::new(provider).process(
        &transcript,
        session.mode,
        &session.languages,
        styling,
        &protected_terms,
        cleanup_context.as_ref(),
    )?;
    // One-pass providers deliver finished text through the raw pipeline.
    // Lay it out before expanding shortcuts, which are always literal.
    let layout = session
        .practice
        .filter(|_| {
            cleanup.decision == CleanupDecision::Cleaned
                || session.cloud.combined(session.cloud_speech)
        })
        .and_then(|round| talkmate_core::cleanup::practice::layout(round, &cleanup.text));
    let casing_terms: Vec<_> = session
        .recognition_vocabulary
        .iter()
        .filter(|term| talkmate_core::vocabulary::screen::protects_initial(term))
        .map(|term| term.text.clone())
        .collect();
    let corrected = correct_initial_casing(
        layout.as_deref().unwrap_or(&cleanup.text),
        cleanup.decision,
        insertion_context,
        &casing_terms,
    );
    // Before expansion, so a Voice Shortcut's own full stop stays.
    let corrected = if session.end_with_full_stop {
        corrected
    } else {
        drop_final_full_stop(&corrected)
    };
    let expanded = expand_voice_shortcuts(&corrected, &session.voice_shortcuts);
    Ok(ProcessedDictation {
        text: expanded,
        cleanup_decision: cleanup.decision,
    })
}

/// What cleanup is given to clean.
pub struct CleanupInput {
    pub text: String,
    pub styling: Styling,
    pub vocabulary: Vec<String>,
    pub context: Option<CursorCleanupContext>,
}

impl CleanupInput {
    pub fn settings(&self, model: CleanupModel) -> CleanupSettings<'_> {
        CleanupSettings {
            model,
            template: None,
            style: self.styling.style,
            format: self.styling.format,
            vocabulary: &self.vocabulary,
        }
    }
}

/// What cleanup would be given if `transcript` were the whole dictation;
/// `None` wherever cleanup would not run.
pub fn cleanup_input(transcript: &str, session: &DictationSession) -> Option<CleanupInput> {
    /// Takes the input, and cleans nothing.
    #[derive(Default)]
    struct Take(std::sync::Mutex<Option<CleanupInput>>);
    impl CleanupProvider for Take {
        fn clean(
            &self,
            text: &str,
            styling: Styling,
            vocabulary: &[String],
            context: Option<&CursorCleanupContext>,
        ) -> Result<CleanupResult> {
            *self.0.lock().unwrap_or_else(|e| e.into_inner()) = Some(CleanupInput {
                text: text.to_owned(),
                styling,
                vocabulary: vocabulary.to_vec(),
                context: context.cloned(),
            });
            anyhow::bail!("only the input is wanted")
        }
    }
    let provider = std::sync::Arc::new(Take::default());
    let _ = process_dictation(transcript, session, provider.clone());
    let input = provider.0.lock().unwrap_or_else(|e| e.into_inner()).take();
    input
}

/// How the prompt `model` gets to clean this dictation will start, given
/// the words `heard` so far, for the model to read ahead (see
/// [`talkmate_core::cleanup::read_ahead`]). The words go through the same
/// steps as at release, so `None` too wherever cleanup would not run.
pub fn cleanup_prompt_start(
    heard: &str,
    session: &DictationSession,
    model: CleanupModel,
) -> Option<String> {
    // Once the first pass is full, the dictation is cleaned in pieces.
    if !fits_one_pass(heard, model) {
        return None;
    }
    let input = cleanup_input(&read_ahead::marked(heard), session)?;
    read_ahead::prompt_start(&input.text, &input.settings(model), input.context.as_ref())
}

/// Whether `model` cleans `transcript` in one pass, rather than in pieces.
pub fn fits_one_pass(transcript: &str, model: CleanupModel) -> bool {
    transcript
        .split_whitespace()
        .nth(model.words_per_pass())
        .is_none()
}

#[cfg(test)]
mod tests {
    use crate::cleanup::{CleanupResult, CursorCleanupContext, TextMode};
    use crate::insertion::{
        FocusedInsertionSnapshot, FocusedTextContext, FocusedTextSelection,
        FocusedTextTargetIdentifier,
    };
    use crate::stores::shortcuts::new_shortcut;
    use crate::stores::vocabulary::new_entry;
    use talkmate_core::recognition::recognition_vocabulary;
    use talkmate_core::WritingFormat;

    use super::*;

    struct UppercaseCleanup;

    impl CleanupProvider for UppercaseCleanup {
        fn clean(
            &self,
            _text: &str,
            _styling: crate::cleanup::Styling,
            _vocabulary: &[String],
            _context: Option<&CursorCleanupContext>,
        ) -> Result<CleanupResult> {
            Ok(CleanupResult::new(
                "BRB TalkMate works .",
                CleanupDecision::Cleaned,
            ))
        }
    }

    fn session(mode: TextMode) -> DictationSession {
        let vocabulary = vec![new_entry("TalkMate", Vec::new(), false)];
        let voice_shortcuts = vec![new_shortcut("brb", "be right back")];
        let recognition_vocabulary = recognition_vocabulary(&vocabulary, &voice_shortcuts);
        DictationSession {
            history_entry_id: None,
            practice: None,
            mode,
            styling: crate::cleanup::Styling::default(),
            languages: vec![crate::asr::DictationLanguage::En],
            cloud_languages: vec!["en".into()],
            vocabulary,
            voice_shortcuts,
            recognition_vocabulary,
            reused_hints: Vec::new(),
            conversation: Some(String::new()),
            screen_image: None,
            end_with_full_stop: false,
            spoken_formatting: false,
            cloud_speech: None,
            cloud: Default::default(),
            api_stream: None,
            stop_phrase: None,
            live_transcription: None,
            cleaned_ahead: Default::default(),
            speech: crate::audio_toolkit::audio::SpeechRanges::UNKNOWN,
            choices_pending: false,
            draw: false,
            draw_target: None,
            send_after_paste: false,
            write: false,
            promoted_to_write: std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false)),
            screen_revoked: std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false)),
            insertion_snapshot: Some(FocusedInsertionSnapshot {
                target_identifier: FocusedTextTargetIdentifier {
                    process_identifier: 1,
                    element_identifier: vec![1],
                },
                selection: Some(FocusedTextSelection {
                    location: 5,
                    length: 0,
                }),
                context: Some(FocusedTextContext {
                    text_before_cursor: "Hello".into(),
                    selected_text: String::new(),
                    text_after_cursor: "today".into(),
                }),
                secure: false,
                destination: None,
                numeric: None,
                unverified: false,
            }),
        }
    }

    #[test]
    fn clean_then_expand_run_in_that_order() {
        let result =
            process_dictation("ignored", &session(TextMode::Clean), UppercaseCleanup).unwrap();

        assert_eq!(result.text, "be right back TalkMate works");
        assert_eq!(result.cleanup_decision, CleanupDecision::Cleaned);
    }

    #[test]
    fn cleanup_receives_only_the_surrounding_sentence() {
        struct CheckContext;
        impl CleanupProvider for CheckContext {
            fn clean(
                &self,
                text: &str,
                _: crate::cleanup::Styling,
                _: &[String],
                context: Option<&CursorCleanupContext>,
            ) -> Result<CleanupResult> {
                let context = context.expect("sentence context");
                assert_eq!(context.preceding_text, ". Please send ");
                assert_eq!(context.following_text, " before Friday.");
                Ok(CleanupResult::new(
                    text,
                    CleanupDecision::CleanedWithContext,
                ))
            }
        }
        let mut session = session(TextMode::Clean);
        let context = session
            .insertion_snapshot
            .as_mut()
            .unwrap()
            .context
            .as_mut()
            .unwrap();
        context.text_before_cursor = "The budget is approved. Please send ".into();
        context.text_after_cursor = " before Friday. Sarah will handle delivery.".into();
        let result = process_dictation("the updated proposal", &session, CheckContext).unwrap();
        assert_eq!(result.text, "the updated proposal");
    }

    #[test]
    fn saved_spellings_are_corrected_before_cleanup_in_every_mode() {
        struct CheckInput;
        impl CleanupProvider for CheckInput {
            fn clean(
                &self,
                text: &str,
                _: crate::cleanup::Styling,
                _: &[String],
                _: Option<&CursorCleanupContext>,
            ) -> Result<CleanupResult> {
                assert_eq!(text, "ask Sarah about TalkMate");
                Ok(CleanupResult::new(text, CleanupDecision::Cleaned))
            }
        }
        for mode in [TextMode::Raw, TextMode::Clean] {
            let mut session = session(mode);
            session
                .vocabulary
                .push(new_entry("Sarah", vec!["sera".into()], false));
            session.recognition_vocabulary =
                recognition_vocabulary(&session.vocabulary, &session.voice_shortcuts);

            let result =
                process_dictation("ask sera about talkmate", &session, CheckInput).unwrap();

            assert_eq!(result.text, "ask Sarah about TalkMate");
        }
    }

    #[test]
    fn spoken_formatting_runs_before_cleanup_only_when_on() {
        struct CheckInput(&'static str);
        impl CleanupProvider for CheckInput {
            fn clean(
                &self,
                text: &str,
                _: crate::cleanup::Styling,
                _: &[String],
                _: Option<&CursorCleanupContext>,
            ) -> Result<CleanupResult> {
                assert_eq!(text, self.0);
                Ok(CleanupResult::new(text, CleanupDecision::Cleaned))
            }
        }
        let mut session = session(TextMode::Clean);
        session.insertion_snapshot = None;
        let spoken = "done comma thanks new line hashtag release";
        let result = process_dictation(spoken, &session, CheckInput(spoken)).unwrap();
        assert_eq!(result.text, spoken, "off by default: nothing changes");

        session.spoken_formatting = true;
        let written = "done, thanks\n#release";
        let result = process_dictation(spoken, &session, CheckInput(written)).unwrap();
        assert_eq!(result.text, written);
    }

    #[test]
    fn raw_mode_skips_cleanup_but_still_expands() {
        let result =
            process_dictation(" BRB works . ", &session(TextMode::Raw), UppercaseCleanup).unwrap();

        assert_eq!(result.text, "be right back works");
        assert_eq!(result.cleanup_decision, CleanupDecision::RawMode);
    }

    #[test]
    fn final_full_stop_follows_the_setting_and_spares_shortcut_text() {
        let mut session = session(TextMode::Raw);
        session.insertion_snapshot = None;
        session.voice_shortcuts = vec![new_shortcut("sig", "Best regards.")];
        session.recognition_vocabulary =
            recognition_vocabulary(&session.vocabulary, &session.voice_shortcuts);
        for (end_with_full_stop, input, expected) in [
            (false, "See you then.", "See you then"),
            (true, "See you then.", "See you then."),
            (false, "Thanks, sig.", "Thanks, Best regards."),
        ] {
            session.end_with_full_stop = end_with_full_stop;
            assert_eq!(
                process_dictation(input, &session, UppercaseCleanup)
                    .unwrap()
                    .text,
                expected
            );
        }
    }

    struct RejectedCleanup;

    struct AcceptedCleanup(CleanupDecision);

    #[test]
    fn context_off_keeps_cursor_formatting_local() {
        struct NoDocument;
        impl CleanupProvider for NoDocument {
            fn clean(
                &self,
                text: &str,
                _: crate::cleanup::Styling,
                _: &[String],
                context: Option<&CursorCleanupContext>,
            ) -> Result<CleanupResult> {
                assert!(context.is_none());
                Ok(CleanupResult::new(text, CleanupDecision::Cleaned))
            }
        }
        let mut session = session(TextMode::Clean);
        session.conversation = None;
        assert!(session.model_cursor().is_none());
        assert_eq!(
            process_dictation("The plan", &session, NoDocument)
                .unwrap()
                .text,
            "the plan"
        );
    }

    #[test]
    fn excluded_targets_cannot_supply_conversation_or_cursor_text() {
        use talkmate_core::styling::{Destination, Place};
        for (app, host, secure, before) in [
            ("chrome.exe", "www.chase.com", false, "private draft"),
            ("chrome.exe", "", false, "address bar"),
            ("slack.exe", "", true, "private draft"),
            ("slack.exe", "", false, "Password: HiddenWord"),
        ] {
            let mut session = session(TextMode::Clean);
            let snapshot = session.insertion_snapshot.as_mut().unwrap();
            snapshot.destination = Some(Destination::new(Place::app(app, app)).with_website(host));
            snapshot.secure = secure;
            snapshot.context.as_mut().unwrap().text_before_cursor = before.into();
            session.read_context(None);
            assert!(session.conversation.is_none(), "{app} {host} {before}");
            assert!(session.model_cursor().is_none());
            assert_eq!(session.spellings(), session.protected_terms());
        }
    }

    #[test]
    fn a_placeholder_or_an_ordinary_link_keeps_the_conversation_available() {
        use talkmate_core::styling::{Destination, Place};
        for draft in [
            "Message Priyanka Sharma",
            "Type a message",
            "See https://example.com/docs?page=2 — ",
        ] {
            let mut session = session(TextMode::Clean);
            let snapshot = session.insertion_snapshot.as_mut().unwrap();
            snapshot.destination = Some(Destination::new(Place::app("slack.exe", "Slack")));
            let field = snapshot.context.as_mut().unwrap();
            field.text_before_cursor = draft.into();
            field.text_after_cursor.clear();
            session.read_context(None);
            assert!(session.conversation.is_some(), "{draft}");
            assert!(session.model_cursor().is_none());
            assert_eq!(session.spellings(), session.protected_terms());
        }
    }

    #[test]
    fn only_exactly_heard_screen_names_are_protected_during_cleanup() {
        struct CheckTerms;
        impl CleanupProvider for CheckTerms {
            fn clean(
                &self,
                text: &str,
                _: Styling,
                protected: &[String],
                _: Option<&CursorCleanupContext>,
            ) -> Result<CleanupResult> {
                assert_eq!(protected, ["TalkMate", "brb", "Anshy"]);
                Ok(CleanupResult::new(text, CleanupDecision::Cleaned))
            }
        }
        let mut session = session(TextMode::Clean);
        session
            .recognition_vocabulary
            .extend(talkmate_core::vocabulary::screen::context_terms(
                "",
                "Hi Will,\nHi Anshy,\nHi Sara,\nFluidVoice",
                &[],
            ));
        assert_eq!(session.screen_hints().count(), 4);
        process_dictation(
            "Will Anshy ask sara about fluid voice",
            &session,
            CheckTerms,
        )
        .unwrap();
    }

    #[test]
    fn a_person_in_the_chat_does_not_capitalize_an_ordinary_verb() {
        let mut session = session(TextMode::Clean);
        session
            .insertion_snapshot
            .as_mut()
            .unwrap()
            .context
            .as_mut()
            .unwrap()
            .text_before_cursor = "I think we ".into();
        let terms = talkmate_core::vocabulary::screen::context_terms("", "Hi Will,", &[]);
        assert!(terms.iter().any(|term| term.text == "Will"));
        session.recognition_vocabulary.extend(terms);
        let result = process_dictation(
            "Will go tomorrow",
            &session,
            AcceptedCleanup(CleanupDecision::Cleaned),
        )
        .unwrap();
        assert_eq!(result.text, "will go tomorrow");
    }

    #[test]
    fn only_slack_or_editor_hints_survive_for_the_same_app() {
        use crate::dictation_session::DictationSessionStore;
        use talkmate_core::styling::{Destination, Place};
        let store = DictationSessionStore::default();
        let capture = |app: &str, draft: &str| {
            let mut session = session(TextMode::Clean);
            let snapshot = session.insertion_snapshot.as_mut().unwrap();
            snapshot.destination = Some(Destination::new(Place::app(app, app)));
            let context = snapshot.context.as_mut().unwrap();
            context.text_before_cursor = draft.into();
            context.text_after_cursor.clear();
            session.read_context(None);
            store.reuse_terms(&mut session);
            session
        };
        let slack = "slack.exe";
        capture(slack, "Hi Priyanka,");
        let next = capture(slack, "");
        assert!(next.spellings().contains(&"Priyanka".to_owned()));
        assert_eq!(next.conversation.as_deref(), Some(""));
        capture(slack, "Hi Priyanka,");
        let other = capture("code.exe", "Hi Priya, see auth_service.rs");
        assert!(!other.spellings().contains(&"Priyanka".to_owned()));
        let editor = capture("code.exe", "");
        assert!(editor.spellings().contains(&"auth_service.rs".to_owned()));
        assert!(!editor.spellings().contains(&"Priya".to_owned()));
        capture(slack, "Hi Priyanka,");
        store.forget_context();
        let off = capture(slack, "");
        assert_eq!(off.spellings(), off.protected_terms());
    }

    #[test]
    fn a_long_dictation_cleaned_ahead_has_only_its_end_left_at_release() {
        use talkmate_core::cleanup::{
            clean_after_ahead, clean_ahead, Completion, FinishedTurns, ModelTurn,
        };
        const MODEL: CleanupModel = CleanupModel::Emberon2;
        fn reply(turn: ModelTurn) -> Result<Completion> {
            Ok(Completion::Finished(format!(
                " {}",
                turn.reply_source.replace("um, ", "").trim()
            )))
        }
        /// Cleans with the turns kept, counting those still to be done.
        struct Release<'a>(&'a FinishedTurns, std::sync::atomic::AtomicUsize);
        impl CleanupProvider for std::sync::Arc<Release<'_>> {
            fn clean(
                &self,
                text: &str,
                styling: Styling,
                vocabulary: &[String],
                context: Option<&CursorCleanupContext>,
            ) -> Result<CleanupResult> {
                let settings = CleanupSettings {
                    model: MODEL,
                    template: None,
                    style: styling.style,
                    format: styling.format,
                    vocabulary,
                };
                clean_after_ahead(text, &settings, context, &mut |turn| {
                    if let Some(reply) = self.0.take(MODEL, turn.prompt, || anyhow::Ok(()))? {
                        return Ok(reply);
                    }
                    self.1.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                    reply(turn)
                })
            }
        }
        let spoken = |count: usize| {
            (0..count)
                .map(|index| format!("Um, talkmate took note {index} new line"))
                .collect::<Vec<_>>()
                .join(". ")
        };
        let mut session = session(TextMode::Clean);
        session.spoken_formatting = true;
        let release = |turns: &FinishedTurns| {
            let provider = std::sync::Arc::new(Release(turns, Default::default()));
            let done = process_dictation(&spoken(60), &session, provider.clone()).unwrap();
            assert!(done.text.contains("TalkMate took note 59"));
            (
                done.text,
                provider.1.load(std::sync::atomic::Ordering::Relaxed),
            )
        };
        let turns = FinishedTurns::default();
        for heard in [20, 40, 58].map(spoken) {
            let input = cleanup_input(&heard, &session).unwrap();
            clean_ahead(
                &input.text,
                &input.settings(MODEL),
                input.context.as_ref(),
                &mut |turn| turns.write_ahead(MODEL, turn, reply),
            )
            .unwrap();
        }
        let (ahead, left) = release(&turns);
        let (alone, all) = release(&FinishedTurns::default());
        assert_eq!(ahead, alone);
        assert_eq!(left, 1);
        assert!(all > 3, "{all}");
        // Nothing is cleaned ahead where cleanup does not run.
        session.mode = TextMode::Raw;
        assert!(cleanup_input(&spoken(60), &session).is_none());
        session.mode = TextMode::Clean;
        session.languages = vec![crate::asr::DictationLanguage::Fr];
        assert!(cleanup_input(&spoken(60), &session).is_none());
    }

    #[test]
    fn api_speech_uses_local_hints_and_cleanup_keeps_the_name_mid_sentence() {
        use crate::settings::CloudSpeech;
        for route in [CloudSpeech::OpenaiApi, CloudSpeech::GeminiApi] {
            let mut session = session(TextMode::Clean);
            session.cloud_speech = Some(route);
            let transcribe = |session: &DictationSession| {
                process_dictation(
                    "Priyanca",
                    session,
                    AcceptedCleanup(CleanupDecision::Cleaned),
                )
                .unwrap()
                .text
            };
            assert_eq!(transcribe(&session), "priyanca");
            session.recognition_vocabulary.extend(
                talkmate_core::vocabulary::screen::context_terms(
                    "",
                    "Hi Priyanka, are you there?",
                    &[],
                ),
            );
            assert_eq!(transcribe(&session), "Priyanka");
            assert_eq!(
                process_dictation(
                    "The plan",
                    &session,
                    AcceptedCleanup(CleanupDecision::Cleaned)
                )
                .unwrap()
                .text,
                "the plan"
            );
        }
    }

    #[test]
    fn the_read_ahead_is_how_cleanups_first_prompt_starts() {
        /// Keeps the first prompt the model would be given.
        struct FirstPrompt(CleanupModel, std::sync::Mutex<Vec<String>>);
        impl CleanupProvider for FirstPrompt {
            fn clean(
                &self,
                text: &str,
                styling: Styling,
                vocabulary: &[String],
                context: Option<&CursorCleanupContext>,
            ) -> Result<CleanupResult> {
                let settings = CleanupSettings {
                    model: self.0,
                    template: None,
                    style: styling.style,
                    format: styling.format,
                    vocabulary,
                };
                talkmate_core::cleanup::clean(text, &settings, context, &mut |turn| {
                    self.1.lock().unwrap().push(turn.prompt.to_string());
                    anyhow::bail!("stop")
                })
            }
        }
        let heard = "so um brb I tried TalkMate today, no wait, yesterday. It went well and then";
        let whole = format!("{heard} we talked about the launch new line thanks");
        for model in [CleanupModel::MiniDictate01, CleanupModel::Emberon2] {
            for spoken_formatting in [false, true] {
                let mut session = session(TextMode::Clean);
                session.spoken_formatting = spoken_formatting;
                let start = cleanup_prompt_start(heard, &session, model).unwrap();
                let provider = std::sync::Arc::new(FirstPrompt(model, Default::default()));
                let _ = process_dictation(&whole, &session, provider.clone());
                let prompt = provider.1.lock().unwrap().remove(0);
                assert!(prompt.starts_with(&start), "{start:?}\n{prompt:?}");
                // The cursor's text and the heard words, but not the last two.
                assert!(start.contains("Hello"), "{start:?}");
                assert!(start.ends_with("went well"), "{start:?}");
                assert!(!start.contains("TalkMate"), "{start:?}");
            }
        }
        // Nothing is read ahead where cleanup does not run.
        let raw = session(TextMode::Raw);
        assert_eq!(
            cleanup_prompt_start(heard, &raw, CleanupModel::Emberon2),
            None
        );
        let mut french = session(TextMode::Clean);
        french.languages = vec![crate::asr::DictationLanguage::Fr];
        assert_eq!(
            cleanup_prompt_start(heard, &french, CleanupModel::Emberon2),
            None
        );
    }

    impl CleanupProvider for AcceptedCleanup {
        fn clean(
            &self,
            text: &str,
            _: crate::cleanup::Styling,
            _: &[String],
            _: Option<&CursorCleanupContext>,
        ) -> Result<CleanupResult> {
            Ok(CleanupResult::new(text, self.0))
        }
    }

    #[test]
    fn numeric_field_gets_digits_after_speech_and_cleanup() {
        use crate::insertion::NumericField;
        use crate::settings::CloudSpeech;

        for speech in [
            None,
            Some(CloudSpeech::OpenaiApi),
            Some(CloudSpeech::GeminiApi),
        ] {
            for mode in [TextMode::Raw, TextMode::Clean] {
                let mut session = session(mode);
                session.cloud_speech = speech;
                session.insertion_snapshot.as_mut().unwrap().numeric = Some(NumericField::Digits);
                let field = session.insertion_snapshot.as_ref().unwrap();
                // The test field has text on both sides. Neither side may add a space.
                let spoken = "Zero, one 2 three.";
                for decision in [
                    CleanupDecision::Cleaned,
                    CleanupDecision::FallbackModelError,
                ] {
                    let result =
                        process_dictation(spoken, &session, AcceptedCleanup(decision)).unwrap();
                    assert_eq!(
                        field.prepare_dictation(spoken, &result.text).as_deref(),
                        Some("0123")
                    );
                }
                assert_eq!(
                    field.prepare_dictation("Nothing heard.", "Nothing heard."),
                    None
                );
            }
        }
        let mut field = session(TextMode::Raw).insertion_snapshot.unwrap();
        field.numeric = Some(NumericField::Decimal(",".into()));
        assert_eq!(
            field.prepare_dictation("12.50.", "12.50.").as_deref(),
            Some("12,50")
        );
        assert_eq!(field.prepare_dictation("1.2.3", "123"), None);
    }

    #[test]
    fn accepted_cleanup_corrects_casing_before_joining_existing_text() {
        for decision in [
            CleanupDecision::Cleaned,
            CleanupDecision::CleanedWithContext,
            CleanupDecision::CleanedContextFallback,
        ] {
            let mut session = session(TextMode::Clean);
            let context = session
                .insertion_snapshot
                .as_mut()
                .unwrap()
                .context
                .as_mut()
                .unwrap();
            context.text_before_cursor = "How".into();
            context.text_after_cursor = "you going?".into();
            let result = process_dictation("Are.", &session, AcceptedCleanup(decision)).unwrap();
            let context = session
                .insertion_snapshot
                .as_ref()
                .unwrap()
                .context
                .as_ref()
                .unwrap();
            let insertion =
                crate::insertion::TextInsertionFormatter::prepare(&result.text, Some(context));
            assert_eq!(
                format!(
                    "{}{insertion}{}",
                    context.text_before_cursor, context.text_after_cursor
                ),
                "How are you going?"
            );
            assert_eq!(result.cleanup_decision, decision);
        }
    }

    impl CleanupProvider for RejectedCleanup {
        fn clean(
            &self,
            text: &str,
            _: crate::cleanup::Styling,
            _: &[String],
            _: Option<&CursorCleanupContext>,
        ) -> Result<CleanupResult> {
            Ok(crate::cleanup::CleanupOutputPolicy::candidate(
                text, "", false,
            ))
        }
    }

    #[test]
    fn raw_and_empty_cleanup_fallback_join_existing_text() {
        for mode in [TextMode::Raw, TextMode::Clean] {
            let mut session = session(mode);
            let context = session
                .insertion_snapshot
                .as_mut()
                .unwrap()
                .context
                .as_mut()
                .unwrap();
            context.text_before_cursor = "How".into();
            context.text_after_cursor = "you going?".into();
            let result = process_dictation("Are.", &session, RejectedCleanup).unwrap();
            let context = session
                .insertion_snapshot
                .as_ref()
                .unwrap()
                .context
                .as_ref()
                .unwrap();
            let insertion =
                crate::insertion::TextInsertionFormatter::prepare(&result.text, Some(context));
            assert_eq!(
                format!(
                    "{}{insertion}{}",
                    context.text_before_cursor, context.text_after_cursor
                ),
                "How are you going?"
            );
            assert_eq!(
                result.cleanup_decision,
                if mode == TextMode::Raw {
                    CleanupDecision::RawMode
                } else {
                    CleanupDecision::FallbackOutputContract
                }
            );
        }
    }

    #[test]
    fn casing_preserves_vocabulary_and_literal_shortcut_replacements() {
        for mode in [TextMode::Raw, TextMode::Clean] {
            let mut session = session(mode);
            session
                .vocabulary
                .push(new_entry("The Who", Vec::new(), false));
            session.voice_shortcuts = vec![new_shortcut("sig", "The TalkMate Team")];
            session.recognition_vocabulary =
                recognition_vocabulary(&session.vocabulary, &session.voice_shortcuts);
            for (input, expected) in [
                ("The Who", "The Who"),
                ("Sig", "The TalkMate Team"),
                ("The update from sig", "the update from The TalkMate Team"),
            ] {
                assert_eq!(
                    process_dictation(
                        input,
                        &session,
                        AcceptedCleanup(CleanupDecision::CleanedWithContext)
                    )
                    .unwrap()
                    .text,
                    expected
                );
            }
            session.voice_shortcuts = vec![new_shortcut("The sign off", "Best Regards")];
            session.recognition_vocabulary =
                recognition_vocabulary(&session.vocabulary, &session.voice_shortcuts);
            assert_eq!(
                process_dictation(
                    "The sign off",
                    &session,
                    AcceptedCleanup(CleanupDecision::CleanedWithContext)
                )
                .unwrap()
                .text,
                "Best Regards"
            );
        }
    }

    /// Says which layout cleanup was asked for.
    struct FormatCleanup;

    impl CleanupProvider for FormatCleanup {
        fn clean(
            &self,
            _: &str,
            styling: crate::cleanup::Styling,
            _: &[String],
            _: Option<&CursorCleanupContext>,
        ) -> Result<CleanupResult> {
            Ok(CleanupResult::new(
                format!("{:?}", styling.format),
                CleanupDecision::Cleaned,
            ))
        }
    }

    #[test]
    fn practice_keeps_its_layout_without_borrowing_the_focused_document() {
        use crate::talkmate_server::Selection;
        use talkmate_core::cleanup::practice::PracticeRound::*;
        use talkmate_core::styling::Category;

        struct CheckPractice(crate::cleanup::Styling);
        impl CleanupProvider for CheckPractice {
            fn clean(
                &self,
                text: &str,
                styling: crate::cleanup::Styling,
                _: &[String],
                context: Option<&CursorCleanupContext>,
            ) -> Result<CleanupResult> {
                assert_eq!(styling, self.0);
                assert!(context.is_none());
                Ok(CleanupResult::new(text, CleanupDecision::Cleaned))
            }
        }

        let mut selection = Selection::default();
        selection.styles.email = talkmate_core::CleanupStyle::SemiCasual;
        let general = selection.styling(None);
        let email = selection.styles.styling(Category::Email);
        // Even a stale accessibility snapshot with surrounding words cannot
        // turn setup into a continuation of an existing document.
        let mut recording = session(TextMode::Clean);
        recording.end_with_full_stop = true;
        let items = "For the trip: socks, shoes, and keys.";
        for (round, style, input, expected) in [
            (Question, general, items, items),
            (
                Email,
                email,
                "Hi Lee, I'll call. Cheers, Jo",
                "Hi Lee,\n\nI'll call.\n\nCheers,\nJo",
            ),
            (
                List,
                general,
                items,
                "For the trip:\n- socks\n- shoes\n- keys",
            ),
        ] {
            recording.practice = Some(round);
            recording.conversation = Some(String::new());
            assert!(recording.read_context(None).is_none());
            assert!(recording.conversation.is_none());
            recording.choices_pending = true;
            recording.read_pending_choices(&selection);
            assert_eq!(recording.cleanup_styling(), style);
            let result = process_dictation(input, &recording, CheckPractice(style)).unwrap();
            assert_eq!(result.text, expected);
        }
        // A fresh recording has no round and keeps ordinary list punctuation.
        let mut regular = session(TextMode::Clean);
        regular.insertion_snapshot = None;
        regular.end_with_full_stop = true;
        regular.select_styling(&selection);
        assert_eq!(
            process_dictation(items, &regular, CheckPractice(general))
                .unwrap()
                .text,
            items
        );
    }

    #[test]
    fn practice_leaves_raw_and_rejected_cleanup_alone() {
        let mut recording = session(TextMode::Raw);
        recording.practice = Some(talkmate_core::cleanup::practice::PracticeRound::List);
        let items = "For the trip: socks, shoes, and keys";
        let run = |recording: &DictationSession| {
            process_dictation(
                items,
                recording,
                AcceptedCleanup(CleanupDecision::FallbackVocabularyGuard),
            )
            .unwrap()
            .text
        };
        assert_eq!(run(&recording), items);
        recording.mode = TextMode::Clean;
        assert_eq!(run(&recording), items);
        recording.mode = TextMode::Raw;
        recording.cloud_speech = Some(crate::settings::CloudSpeech::Codex);
        assert_eq!(run(&recording), "For the trip:\n- socks\n- shoes\n- keys");
    }

    #[test]
    fn the_email_layout_goes_only_into_a_field_known_to_be_empty() {
        let mut session = session(TextMode::Clean);
        session.styling.format = WritingFormat::Email;
        // Lowercased: text after "Hello" continues its sentence.
        let layout = |session: &DictationSession| {
            process_dictation("hi sam", session, FormatCleanup)
                .unwrap()
                .text
                .to_lowercase()
        };
        assert_eq!(layout(&session), "general");
        let context = session
            .insertion_snapshot
            .as_mut()
            .unwrap()
            .context
            .as_mut()
            .unwrap();
        context.text_before_cursor = " ".into();
        context.text_after_cursor = String::new();
        assert_eq!(layout(&session), "email");
        // A field whose text could not be read may hold a draft.
        session.insertion_snapshot.as_mut().unwrap().context = None;
        assert_eq!(layout(&session), "general");
        session.insertion_snapshot = None;
        assert_eq!(layout(&session), "general");
    }

    #[test]
    fn casing_needs_available_nonsecure_context() {
        for mode in [TextMode::Raw, TextMode::Clean] {
            let mut session = session(mode);
            session.insertion_snapshot.as_mut().unwrap().secure = true;
            assert_eq!(
                process_dictation(
                    "The plan",
                    &session,
                    AcceptedCleanup(CleanupDecision::CleanedWithContext)
                )
                .unwrap()
                .text,
                "The plan"
            );
            session.insertion_snapshot = None;
            assert_eq!(
                process_dictation(
                    "The plan",
                    &session,
                    AcceptedCleanup(CleanupDecision::CleanedWithContext)
                )
                .unwrap()
                .text,
                "The plan"
            );
        }
    }
}
