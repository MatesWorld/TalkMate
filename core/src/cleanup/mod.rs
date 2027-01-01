//! AI Text Cleanup around the model. Each app runs the model itself (llama.cpp
//! and its cache stay there) and hands [`clean`] a function that generates one
//! model turn; everything else is decided here: what the model is shown, when
//! its reply is complete, how the reply is checked, and what happens when it
//! cannot be trusted.
//!
//! With cursor context, the model sees the document around the cursor and
//! continues it from the cursor; the dictated span is recovered from its
//! reply. When that reply cannot be trusted, a second, context-free pass
//! cleans the transcript alone. A dictation longer than its model reads
//! reliably is cleaned in pieces (see `clean_in_pieces`), and a reply that
//! runs on past the text it cleans is stopped (see [`reply_token_limit`]).

pub mod chat;
pub mod chat_instructions;
pub mod context;
mod finished_turns;
pub mod masker;
mod passages;
mod pieces;
pub mod policy;
pub mod practice;
pub mod prompt;
pub mod read_ahead;

pub use chat::{clean_with_chat, ChatCleanupSettings, ChatTurn, CompleteChat};
pub use context::{ContextualCleanup, CursorCleanupContext, ResumeWatch};
pub use finished_turns::FinishedTurns;
pub use policy::CleanupOutputPolicy;
pub use prompt::CleanupPrompt;

use crate::{CleanupDecision, CleanupModel, CleanupResult, CleanupStyle, WritingFormat};
use masker::VocabularyMasker;
use pieces::{
    join_continued, join_separate, open_end, own_text, split_into_pieces, split_steadily,
};

/// What one cleanup is run with.
#[derive(Debug, Clone, Copy)]
pub struct CleanupSettings<'a> {
    /// The loaded model, which picks the prompt and the piece size.
    pub model: CleanupModel,
    /// The imported model's chat template on either side of the transcript.
    pub template: Option<(&'a str, &'a str)>,
    pub style: CleanupStyle,
    /// Shapes a whole message, so it only applies to a dictation that fits
    /// one pass into an empty field: a greeting and sign-off would otherwise
    /// land in the middle of text.
    pub format: WritingFormat,
    /// Terms the model must keep as dictated.
    pub vocabulary: &'a [String],
}

impl CleanupSettings<'_> {
    fn prompt(&self, text: &str, format: WritingFormat) -> String {
        if let (CleanupModel::Custom, Some((start, end))) = (self.model, self.template) {
            return format!("{start}{text}{end}");
        }
        CleanupPrompt::rendered_prompt(self.model, text, self.style, format)
    }
}

/// One model turn for the app to generate.
pub struct ModelTurn<'a> {
    /// The exact text the model is fed; it writes what follows.
    pub prompt: &'a str,
    /// The text being cleaned, which a cleaned reply mostly copies. The app
    /// may draft the reply from it.
    pub draft_source: &'a str,
    /// The text the reply should hold, which bounds its length (see
    /// [`reply_token_limit`]).
    pub reply_source: &'a str,
    /// Ends the turn early: the app shows it the text generated so far, after
    /// each token, and stops with that text once it returns true.
    pub stop: ResumeWatch,
}

/// How a model turn ended.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Completion {
    /// The model ended its turn, or [`ModelTurn::stop`] accepted the text so far.
    Finished(String),
    /// The model's context ran out.
    ContextLimit,
    /// The reply grew well past the text it cleans (see [`reply_token_limit`]).
    RanOn,
}

impl Completion {
    /// The turn's text as a result still to be checked, or `transcript` with
    /// the reason the turn gave none.
    pub fn candidate(self, transcript: &str) -> CleanupResult {
        match self {
            Self::Finished(text) => CleanupOutputPolicy::candidate(transcript, &text, false),
            Self::ContextLimit => {
                log::warn!("AI Text Cleanup reached its context limit; using original transcript");
                CleanupOutputPolicy::candidate(transcript, "", true)
            }
            Self::RanOn => {
                log::warn!("AI Text Cleanup ran on past its input; using original transcript");
                CleanupOutputPolicy::candidate(transcript, "", true)
            }
        }
    }
}

/// Generates the model's turn after `turn.prompt`.
pub type Complete<'a, E> = dyn FnMut(ModelTurn<'_>) -> Result<Completion, E> + 'a;

/// The most tokens a reply may hold, for `source_tokens` tokens of text to
/// clean. A cleaned copy is about as long as its source: over 2,000 measured
/// passes, list layout included, the longest reply was 8 tokens longer. A
/// model that loops (Emberon-2 on a spoken list of look-alike steps) repeats
/// itself up to its context limit, tens of thousands of tokens later; this
/// stops it early instead.
pub fn reply_token_limit(source_tokens: usize) -> usize {
    source_tokens + source_tokens / 2 + 32
}

/// Cleans `text`, a trimmed transcript, continuing the document from the
/// cursor when `context` is given.
pub fn clean<E>(
    text: &str,
    settings: &CleanupSettings,
    context: Option<&CursorCleanupContext>,
    complete: &mut Complete<E>,
) -> Result<CleanupResult, E> {
    clean_whole(text, settings, context, split_into_pieces, complete)
}

/// [`clean`] for a dictation of which [`clean_ahead`] cleaned a part: it is
/// cut in the same places, so the turns done ahead are asked for again.
/// Both also turn down a reply that lost or repeated a passage.
pub fn clean_after_ahead<E>(
    text: &str,
    settings: &CleanupSettings,
    context: Option<&CursorCleanupContext>,
    complete: &mut Complete<E>,
) -> Result<CleanupResult, E> {
    clean_whole(
        text,
        settings,
        context,
        split_steadily,
        &mut whole_passages(context, complete),
    )
}

/// `complete`, but a reply that lost or repeated a passage counts as one that
/// ran on: the piece is cleaned again on its own, or else keeps its
/// transcript.
fn whole_passages<'a, E>(
    context: Option<&'a CursorCleanupContext>,
    complete: &'a mut Complete<E>,
) -> impl FnMut(ModelTurn<'_>) -> Result<Completion, E> + 'a {
    move |turn| {
        // The model is stopped before it writes the text after the cursor.
        let source = context
            .and_then(|context| turn.reply_source.strip_suffix(&*context.following_text))
            .unwrap_or(turn.reply_source)
            .to_owned();
        let reply = complete(turn)?;
        Ok(match reply {
            Completion::Finished(text) if passages::differ(&source, &text) => {
                log::warn!("AI Text Cleanup lost or repeated a passage of a piece");
                Completion::RanOn
            }
            reply => reply,
        })
    }
}

fn clean_whole<E>(
    text: &str,
    settings: &CleanupSettings,
    context: Option<&CursorCleanupContext>,
    split: fn(&str, usize) -> Vec<&str>,
    complete: &mut Complete<E>,
) -> Result<CleanupResult, E> {
    // The ASR transcript reaches the model with capitalization and punctuation
    // intact. The model's cleaned wording and internal punctuation are trusted
    // as-is; sentence-continuation casing is corrected downstream before
    // Voice Shortcuts expand. No word-by-word faithfulness check.
    let max_words = settings.model.words_per_pass();
    if text.split_whitespace().count() > max_words {
        // Each pass holds the piece before and the piece it cleans.
        let pieces = split(text, max_words / 2);
        return clean_in_pieces(text, &pieces, settings, context, complete);
    }
    clean_pass(text, settings, settings.format, context, complete)
}

/// Cleans what is settled of a dictation still being spoken: the pieces of
/// `heard`, the start of its transcript, that more words cannot change. The
/// turns are the ones [`clean_after_ahead`] asks for once it is whole, so an
/// app that keeps their replies ([`FinishedTurns`]) has only the end left to
/// clean. It asks for none while the dictation may still fit one pass.
pub fn clean_ahead<E>(
    heard: &str,
    settings: &CleanupSettings,
    context: Option<&CursorCleanupContext>,
    complete: &mut Complete<E>,
) -> Result<(), E> {
    let max_words = settings.model.words_per_pass();
    if heard.split_whitespace().count() <= max_words {
        return Ok(());
    }
    // The last piece is still being spoken, and only it reads the text after
    // the cursor.
    let context = context.map(|context| CursorCleanupContext {
        following_text: String::new(),
        ..context.clone()
    });
    let mut pieces = split_steadily(heard, max_words / 2);
    pieces.pop();
    let complete = &mut whole_passages(context.as_ref(), complete);
    clean_in_pieces(heard, &pieces, settings, context.as_ref(), complete).map(drop)
}

/// Cleans `text` in one pass: inside `context` when there is one, and without
/// it when that pass cannot be trusted.
fn clean_pass<E>(
    text: &str,
    settings: &CleanupSettings,
    format: WritingFormat,
    context: Option<&CursorCleanupContext>,
    complete: &mut Complete<E>,
) -> Result<CleanupResult, E> {
    let Some(context) = context else {
        return context_free_pass(text, settings, format, "", complete);
    };
    if let Some(pass) = contextual_pass(text, settings, context, None, complete)? {
        return Ok(pass.result);
    }
    let fallback = context_free_pass(
        text,
        settings,
        WritingFormat::General,
        &context.preceding_text,
        complete,
    )?;
    Ok(if fallback.decision == CleanupDecision::Cleaned {
        // The context-blind model may still add punctuation the
        // surroundings already supply; trim it against them.
        let trimmed = ContextualCleanup::trim_context_punctuation(
            &fallback.text,
            &context.preceding_text,
            &context.following_text,
            text,
        );
        CleanupResult::new(trimmed, CleanupDecision::CleanedContextFallback)
    } else {
        fallback
    })
}

/// Cleans a dictation too long for one pass piece by piece and joins the
/// results. A piece whose output cannot be trusted keeps its transcript, so
/// one bad piece does not undo the rest.
///
/// A piece cleaned alone starts over: the model lays out the rest of a list
/// as sentences, and cannot join a sentence cut between two pieces. So each
/// piece is cleaned as the continuation of the one before. The model is given
/// both pieces as spoken, and its reply opens with the earlier one as already
/// cleaned, so it carries on in the same layout. The first piece is cleaned
/// after the text before the cursor, and the last one up to the text after it.
///
/// Pieces are always cleaned as flowing text: the email format shapes one
/// whole message, which no single piece is.
fn clean_in_pieces<E>(
    text: &str,
    pieces: &[&str],
    settings: &CleanupSettings,
    context: Option<&CursorCleanupContext>,
    complete: &mut Complete<E>,
) -> Result<CleanupResult, E> {
    let mut joined = String::new();
    // The piece before, as cleaned, when it can open the next reply.
    let mut previous: Option<String> = None;
    let mut failure = None;
    let mut any_cleaned = false;
    let mut missed_context = false;
    for (index, piece) in pieces.iter().enumerate() {
        let following_text = match context {
            Some(context) if index + 1 == pieces.len() => context.following_text.clone(),
            _ => String::new(),
        };
        let continued = match &previous {
            Some(previous) => {
                let surroundings = CursorCleanupContext {
                    preceding_text: open_end(previous).to_string(),
                    following_text: following_text.clone(),
                };
                contextual_pass(
                    piece,
                    settings,
                    &surroundings,
                    Some(pieces[index - 1]),
                    complete,
                )?
                .filter(|pass| pass.result.decision == CleanupDecision::CleanedWithContext)
            }
            None => None,
        };
        let result = match continued {
            Some(pass) => {
                join_continued(&mut joined, &pass.gap, &pass.result.text);
                pass.result
            }
            None => {
                // The continuation could not be trusted, or there is no
                // cleaned piece to continue: clean this piece on its own.
                let surroundings = CursorCleanupContext {
                    preceding_text: match context {
                        Some(context) if index == 0 => context.preceding_text.clone(),
                        _ => String::new(),
                    },
                    following_text,
                };
                let surrounded = !surroundings.preceding_text.trim().is_empty()
                    || !surroundings.following_text.trim().is_empty();
                let result = clean_pass(
                    piece,
                    settings,
                    WritingFormat::General,
                    surrounded.then_some(&surroundings),
                    complete,
                )?;
                join_separate(&mut joined, &result.text);
                result
            }
        };
        match result.decision {
            CleanupDecision::Cleaned | CleanupDecision::CleanedWithContext => any_cleaned = true,
            CleanupDecision::CleanedContextFallback => {
                any_cleaned = true;
                missed_context = true;
            }
            decision => {
                log::warn!(
                    "AI Text Cleanup kept the transcript for piece {} of {} ({decision:?})",
                    index + 1,
                    pieces.len(),
                );
                failure.get_or_insert(decision);
            }
        }
        previous = matches!(
            result.decision,
            CleanupDecision::Cleaned
                | CleanupDecision::CleanedWithContext
                | CleanupDecision::CleanedContextFallback
        )
        .then(|| own_text(&result.text).to_string());
    }
    Ok(match (failure, context) {
        // Nothing was cleaned: the transcript goes back exactly as it came.
        (Some(decision), _) if !any_cleaned => CleanupResult::new(text.trim(), decision),
        (_, Some(_)) if missed_context => {
            CleanupResult::new(joined, CleanupDecision::CleanedContextFallback)
        }
        (_, Some(_)) => CleanupResult::new(joined, CleanupDecision::CleanedWithContext),
        (_, None) => CleanupResult::new(joined, CleanupDecision::Cleaned),
    })
}

fn context_free_pass<E>(
    text: &str,
    settings: &CleanupSettings,
    format: WritingFormat,
    // The document text before the cursor, which decides whether the output
    // opens a sentence; empty when there is no surrounding text.
    preceding: &str,
    complete: &mut Complete<E>,
) -> Result<CleanupResult, E> {
    let vocabulary = settings.vocabulary;
    let masked = VocabularyMasker::mask(text, vocabulary);
    let completion = complete(ModelTurn {
        prompt: &settings.prompt(&masked.text, format),
        draft_source: &masked.text,
        reply_source: &masked.text,
        stop: ResumeWatch::never(),
    })?;
    let candidate = completion.candidate(text);
    if candidate.decision != CleanupDecision::Cleaned {
        return Ok(CleanupOutputPolicy::apply(text, candidate, vocabulary));
    }
    let Some(restored) = VocabularyMasker::restore(&candidate.text, &masked.insertions, preceding)
    else {
        return Ok(CleanupResult::new(
            text.trim(),
            CleanupDecision::FallbackVocabularyGuard,
        ));
    };
    Ok(CleanupOutputPolicy::apply(
        text,
        CleanupResult::new(restored, CleanupDecision::Cleaned),
        vocabulary,
    ))
}

/// A cleaned span from [`contextual_pass`], and the whitespace the model put
/// between the text before it and the span.
struct ContextualPass {
    result: CleanupResult,
    gap: String,
}

/// Cleans `text` inside `context`: the model is given the document around the
/// cursor, and its reply opens with the text before the cursor.
///
/// `spoken_before` is that text as it was spoken, when it is the dictation's
/// own previous piece. The model then reads the transcript of both pieces and
/// continues its cleaned copy of the first, as in one unbroken pass.
fn contextual_pass<E>(
    text: &str,
    settings: &CleanupSettings,
    context: &CursorCleanupContext,
    spoken_before: Option<&str>,
    complete: &mut Complete<E>,
) -> Result<Option<ContextualPass>, E> {
    let vocabulary = settings.vocabulary;
    let masked = VocabularyMasker::mask(text, vocabulary);
    let document = match spoken_before {
        Some(spoken) => ContextualCleanup::document(
            &CursorCleanupContext {
                preceding_text: spoken.to_string(),
                following_text: context.following_text.clone(),
            },
            &masked.text,
        ),
        None => ContextualCleanup::document(context, &masked.text),
    };
    // The reply opens with the text before the cursor, so the model continues
    // from the cursor instead of regenerating (and possibly rewording) it.
    let prompt = format!(
        "{}{}",
        settings.prompt(&document, WritingFormat::General),
        ContextualCleanup::reply_prefill(context)
    );
    let completion = complete(ModelTurn {
        prompt: &prompt,
        draft_source: &document,
        // The reply holds the dictation, then the text after the cursor.
        reply_source: &format!("{} {}", masked.text, context.following_text),
        // Generation stops once the text after the cursor resumes.
        stop: ResumeWatch::new(&context.following_text, &masked.text),
    })?;
    let gap = match &completion {
        Completion::Finished(continuation) => {
            if !ContextualCleanup::continues_cleanly(
                continuation,
                &context.preceding_text,
                &masked.text,
            ) {
                return Ok(None);
            }
            let text_start = continuation.trim_start().len();
            continuation[..continuation.len() - text_start].to_string()
        }
        // The pass without the surroundings may not run on.
        Completion::RanOn => return Ok(None),
        Completion::ContextLimit => String::new(),
    };
    let candidate = completion.candidate(text);
    // A hard limit ends cleanup; a second pass must not hide that failure.
    if candidate.decision == CleanupDecision::FallbackTruncated {
        return Ok(Some(ContextualPass {
            result: candidate,
            gap,
        }));
    }
    if candidate.decision != CleanupDecision::Cleaned {
        return Ok(None);
    }
    let Some(span) = ContextualCleanup::continuation_span(
        &candidate.text,
        &context.following_text,
        &masked.text,
    ) else {
        return Ok(None);
    };
    let Some(restored) =
        VocabularyMasker::restore(&span, &masked.insertions, &context.preceding_text)
    else {
        return Ok(None);
    };
    let trimmed = ContextualCleanup::trim_context_punctuation(
        &restored,
        &context.preceding_text,
        &context.following_text,
        text,
    );
    let cased = ContextualCleanup::keep_sentence_start_capital(
        &trimmed,
        &context.preceding_text,
        text,
        vocabulary,
    );
    let guarded = CleanupOutputPolicy::apply(
        text,
        CleanupResult::new(cased, CleanupDecision::Cleaned),
        vocabulary,
    );
    if guarded.decision == CleanupDecision::Cleaned {
        Ok(Some(ContextualPass {
            result: CleanupResult::new(guarded.text, CleanupDecision::CleanedWithContext),
            gap,
        }))
    } else {
        Ok(None)
    }
}

#[cfg(test)]
mod tests {
    use std::collections::VecDeque;

    use super::*;

    /// Runs [`clean`] against scripted model replies, recording each prompt
    /// and draft source.
    fn run(
        text: &str,
        model: CleanupModel,
        format: WritingFormat,
        vocabulary: &[&str],
        context: Option<(&str, &str)>,
        replies: Vec<Completion>,
    ) -> (CleanupResult, Vec<(String, String)>) {
        let vocabulary: Vec<String> = vocabulary.iter().map(|term| term.to_string()).collect();
        let context = context.map(|(before, after)| CursorCleanupContext {
            preceding_text: before.into(),
            following_text: after.into(),
        });
        let settings = CleanupSettings {
            template: None,
            model,
            style: CleanupStyle::SemiFormal,
            format,
            vocabulary: &vocabulary,
        };
        let mut replies = VecDeque::from(replies);
        let mut calls = Vec::new();
        let result = clean::<()>(text, &settings, context.as_ref(), &mut |turn| {
            calls.push((turn.prompt.to_string(), turn.draft_source.to_string()));
            Ok(replies.pop_front().expect("a scripted reply"))
        })
        .unwrap();
        (result, calls)
    }

    fn finished(text: &str) -> Completion {
        Completion::Finished(text.into())
    }

    fn prompt(text: &str) -> String {
        CleanupPrompt::rendered_prompt(
            CleanupModel::S1AsrCleanup,
            text,
            CleanupStyle::SemiFormal,
            WritingFormat::General,
        )
    }

    const POLISHED: CleanupModel = CleanupModel::S1AsrCleanup;
    const GENERAL: WritingFormat = WritingFormat::General;

    #[test]
    fn local_cleanup_can_replace_a_saved_term_but_must_keep_the_new_one() {
        let input = "Use Opus 5.5, sorry, Fable for the draft.";
        let (result, calls) = run(
            input,
            POLISHED,
            GENERAL,
            &["Opus 5.5", "Fable"],
            None,
            vec![finished("Use ZQ4801 for the draft.")],
        );
        assert_eq!(calls[0].1, "Use Opus 5.5, sorry, ZQ4801 for the draft.");
        assert_eq!(
            result,
            CleanupResult::new("Use Fable for the draft.", CleanupDecision::Cleaned)
        );
        let (lost, _) = run(
            input,
            POLISHED,
            GENERAL,
            &["Opus 5.5"],
            None,
            vec![finished("Use something for the draft.")],
        );
        assert_eq!(lost.decision, CleanupDecision::FallbackVocabularyGuard);
    }

    /// Splitting 200 words at sentence boundaries rounds each 67-word
    /// share up to 14 sentences, giving pieces of 70, 70 and 60 words.
    fn speech_pieces() -> [String; 3] {
        [0..14, 14..28, 28..40].map(|sentences| {
            sentences
                .map(|index| format!("um sentence number {index} ends."))
                .collect::<Vec<_>>()
                .join(" ")
        })
    }

    #[test]
    fn email_shapes_only_a_dictation_into_an_empty_field() {
        let email = WritingFormat::Email;
        let (_, calls) = run(
            "hi sarah",
            POLISHED,
            email,
            &[],
            None,
            vec![finished("Hi Sarah,")],
        );
        assert!(calls[0].0.contains("[Context: email]"));
        let (_, calls) = run(
            "hi sarah",
            POLISHED,
            email,
            &[],
            Some(("Hello. ", "")),
            // An empty reply cannot be trusted, so the transcript is cleaned alone.
            vec![finished(""), finished("Hi Sarah")],
        );
        assert_eq!(calls.len(), 2);
        assert!(calls
            .iter()
            .all(|call| call.0.contains("[Context: general]")));
    }

    #[test]
    fn contextual_cleanup_continues_the_document_from_the_cursor() {
        let (result, calls) = run(
            "um the updated proposal",
            POLISHED,
            GENERAL,
            &[],
            Some((". Please send ", " before Friday.")),
            vec![finished(" the updated proposal before Friday.")],
        );
        assert_eq!(
            result,
            CleanupResult::new("the updated proposal", CleanupDecision::CleanedWithContext)
        );
        let document = ". Please send um the updated proposal before Friday.";
        assert_eq!(
            calls,
            [(
                format!("{}. Please send", prompt(document)),
                document.to_string()
            )]
        );
    }

    #[test]
    fn an_untrusted_continuation_falls_back_to_the_transcript_alone() {
        // The reply repeats the prefill's last word, so a context-free pass
        // cleans the transcript, trimmed against the surroundings.
        let (result, calls) = run(
            "paddle",
            POLISHED,
            GENERAL,
            &[],
            Some(("Okay, what do I need to do for", "?")),
            vec![finished(" for paddle?"), finished("Paddle?")],
        );
        assert_eq!(
            result,
            CleanupResult::new("Paddle", CleanupDecision::CleanedContextFallback)
        );
        assert_eq!(calls[1], (prompt("paddle"), "paddle".to_string()));
    }

    #[test]
    fn a_context_limit_ends_cleanup_without_a_second_pass() {
        let (result, calls) = run(
            "um hi",
            POLISHED,
            GENERAL,
            &[],
            Some(("Hello ", "")),
            vec![Completion::ContextLimit],
        );
        assert_eq!(
            result,
            CleanupResult::new("um hi", CleanupDecision::FallbackTruncated)
        );
        assert_eq!(calls.len(), 1);
    }

    #[test]
    fn vocabulary_stays_hidden_from_the_model_and_comes_back() {
        let (result, calls) = run(
            "TalkMate daily",
            POLISHED,
            GENERAL,
            &["TalkMate"],
            Some(("I use ", "")),
            vec![finished(" ZQ4801 daily.")],
        );
        assert_eq!(calls[0].1, "I use ZQ4801 daily");
        assert_eq!(result.text, "TalkMate daily.");
        // A reply that loses the term keeps the transcript.
        let (result, _) = run(
            "TalkMate daily",
            POLISHED,
            GENERAL,
            &["TalkMate"],
            None,
            vec![finished("Talk mate daily.")],
        );
        assert_eq!(
            result,
            CleanupResult::new("TalkMate daily", CleanupDecision::FallbackVocabularyGuard)
        );
    }

    #[test]
    fn a_long_dictation_is_cleaned_in_pieces_that_continue_each_other() {
        let pieces = speech_pieces();
        let raw = pieces.join(" ");
        let cleaned: Vec<String> = pieces
            .iter()
            .map(|piece| piece.replace("um sentence", "Sentence"))
            .collect();
        let (result, calls) = run(
            &raw,
            POLISHED,
            WritingFormat::Email,
            &[],
            Some(("My notes. ", " That is all for today.")),
            vec![
                finished(&format!(" {}", cleaned[0])),
                // The second piece closes the first and starts a paragraph.
                finished(&format!(".\n\n{}", cleaned[1])),
                finished(&format!(". {} That is all for today.", cleaned[2])),
            ],
        );
        assert_eq!(result.decision, CleanupDecision::CleanedWithContext);
        assert_eq!(calls.len(), 3);
        assert_eq!(
            result.text,
            format!("{}\n\n{} {}", cleaned[0], cleaned[1], cleaned[2])
        );
        // The first piece follows the text before the cursor. Each later one
        // is shown with the piece before it as spoken, after a reply that
        // opens with that piece as cleaned; only the last runs up to the text
        // after the cursor.
        assert_eq!(calls[0].1, format!("My notes. {}", pieces[0]));
        assert_eq!(calls[1].1, format!("{} {}", pieces[0], pieces[1]));
        assert!(calls[1].0.ends_with(cleaned[0].trim_end_matches('.')));
        assert_eq!(
            calls[2].1,
            format!("{} {} That is all for today.", pieces[1], pieces[2])
        );
        assert!(calls[2].0.ends_with(cleaned[1].trim_end_matches('.')));
        assert!(calls
            .iter()
            .all(|call| call.0.contains("[Context: general]")));
    }

    #[test]
    fn a_piece_that_cannot_be_cleaned_keeps_its_transcript() {
        let pieces = speech_pieces();
        let raw = pieces.join(" ");
        let cleaned: Vec<String> = pieces
            .iter()
            .map(|piece| piece.replace("um sentence", "Sentence"))
            .collect();
        // The second piece runs on as a continuation and again alone, so the
        // third starts over.
        let (result, calls) = run(
            &raw,
            POLISHED,
            GENERAL,
            &[],
            None,
            vec![
                finished(&cleaned[0]),
                Completion::RanOn,
                Completion::RanOn,
                finished(&cleaned[2]),
            ],
        );
        assert_eq!(calls.len(), 4);
        assert_eq!(calls[0].1, pieces[0]);
        assert_eq!(calls[1].1, format!("{} {}", pieces[0], pieces[1]));
        assert_eq!(calls[2].1, pieces[1]);
        assert_eq!(calls[3].1, pieces[2]);
        assert_eq!(
            result,
            CleanupResult::new(
                [cleaned[0].as_str(), &pieces[1], cleaned[2].as_str()].join(" "),
                CleanupDecision::Cleaned
            )
        );
        // When no piece is cleaned, the transcript goes back as it came.
        let (result, _) = run(
            &raw,
            POLISHED,
            GENERAL,
            &[],
            None,
            vec![Completion::RanOn; 3],
        );
        assert_eq!(
            result,
            CleanupResult::new(raw.as_str(), CleanupDecision::FallbackTruncated)
        );
    }

    /// Cleans `heard` ahead and then `whole` with a model that writes "um"
    /// away, and returns the result and the prompts asked for at release.
    fn ahead_then_release(
        heard: &[&str],
        whole: &str,
        context: Option<&CursorCleanupContext>,
        vocabulary: &[String],
    ) -> (CleanupResult, usize, usize) {
        fn reply(turn: ModelTurn) -> Result<Completion, ()> {
            Ok(finished(&format!(
                " {}",
                turn.reply_source.replace("um sentence", "Sentence").trim()
            )))
        }
        let settings = CleanupSettings {
            template: None,
            model: POLISHED,
            style: CleanupStyle::SemiFormal,
            format: GENERAL,
            vocabulary,
        };
        let turns = FinishedTurns::default();
        let mut ahead = 0;
        for heard in heard {
            clean_ahead(heard, &settings, context, &mut |turn| {
                turns.write_ahead(POLISHED, turn, |turn| {
                    ahead += 1;
                    reply(turn)
                })
            })
            .unwrap();
        }
        let mut at_release = 0;
        let result = clean_after_ahead(whole, &settings, context, &mut |turn| {
            if let Some(reply) = turns.take(POLISHED, turn.prompt, || Ok(()))? {
                return Ok(reply);
            }
            at_release += 1;
            reply(turn)
        })
        .unwrap();
        let alone = clean_after_ahead(whole, &settings, context, &mut reply).unwrap();
        assert_eq!(result, alone, "cleaning ahead must not change the text");
        (result, ahead, at_release)
    }

    #[test]
    fn pieces_cleaned_ahead_leave_only_the_end_for_release() {
        let vocabulary = ["number 3 ends".to_string()];
        let context = CursorCleanupContext {
            preceding_text: "My notes. ".into(),
            following_text: " That is all for today.".into(),
        };
        let sentences = |count: usize| {
            (0..count)
                .map(|index| format!("um sentence number {index} ends."))
                .collect::<Vec<_>>()
                .join(" ")
        };
        // 600 words in pieces of 70, heard 35 words at a time.
        let whole = sentences(120);
        let heard: Vec<String> = (1..=17).map(|step| sentences(step * 7)).collect();
        let heard: Vec<&str> = heard.iter().map(String::as_str).collect();
        for context in [None, Some(&context)] {
            let (_, ahead, at_release) = ahead_then_release(&heard, &whole, context, &vocabulary);
            assert_eq!((ahead, at_release), (8, 1));
        }
        // What may still fit one pass is left to release.
        let (_, ahead, at_release) =
            ahead_then_release(&[&sentences(30)], &sentences(30), None, &vocabulary);
        assert_eq!((ahead, at_release), (0, 1));
    }

    #[test]
    fn a_piece_that_lost_a_passage_is_cleaned_on_its_own_or_kept() {
        let pieces = speech_pieces();
        let raw = pieces.join(" ");
        let settings = CleanupSettings {
            template: None,
            model: POLISHED,
            style: CleanupStyle::SemiFormal,
            format: GENERAL,
            vocabulary: &[],
        };
        // The second piece loses its first six sentences as a continuation,
        // and `alone` when it is cleaned on its own.
        for alone in [6, 0] {
            let mut calls = 0;
            let result = clean_after_ahead::<()>(&raw, &settings, None, &mut |turn| {
                calls += 1;
                let skipped = match calls {
                    2 => 6,
                    3 => alone,
                    _ => 0,
                };
                let sentences: Vec<&str> = turn.reply_source.split_inclusive(". ").collect();
                Ok(finished(&format!(" {}", sentences[skipped..].concat())))
            })
            .unwrap();
            assert_eq!(calls, 4);
            // All of it, whatever the stops where pieces join.
            assert_eq!(result.text.replace('.', ""), raw.replace('.', ""));
        }
    }

    #[test]
    fn a_word_corrected_after_its_piece_was_cleaned_is_cleaned_again() {
        let pieces = speech_pieces();
        let heard = pieces.join(" ");
        let whole = heard.replace("number 2 ends", "number two ended");
        let (result, ahead, at_release) = ahead_then_release(&[&heard], &whole, None, &[]);
        assert!(result.text.contains("number two ended"));
        assert!(!result.text.contains("number 2 ends"));
        // The first piece, and the second, which continues it.
        assert_eq!((ahead, at_release), (2, 3));
    }

    #[test]
    fn the_resume_watch_agrees_with_a_fresh_look_at_every_step() {
        let cases = [
            (
                " Friday, May 15 or May 1 deadline. Then more",
                " May 1 deadline.",
                "Friday, May 15 or",
            ),
            (
                " the updated proposal before Friday. Sarah will",
                " before Friday. Sarah will handle it",
                "um the updated proposal",
            ),
            (" I bought this for you and", " for you.", "I bought this"),
            (
                " send it before Friday morning and before Friday morning.",
                "before Friday morning.",
                "send it before Friday morning and",
            ),
            (
                " über café two days later and",
                " 2 days later",
                "über café",
            ),
        ];
        for (continuation, following, transcript) in cases {
            let mut watch = ResumeWatch::new(following, transcript);
            let mut resumed = false;
            for (end, character) in continuation.char_indices() {
                let so_far = &continuation[..end + character.len_utf8()];
                resumed |= watch.resumed(so_far);
                let settled = so_far
                    .rfind(char::is_whitespace)
                    .map_or("", |at| &so_far[..at]);
                assert_eq!(
                    resumed,
                    ContextualCleanup::following_resumes_at(settled, following, transcript)
                        .is_some(),
                    "{so_far:?}"
                );
            }
        }
    }
}
