use crate::formatter::is_known_abbreviation;
use crate::{CleanupDecision, FocusedTextContext};

/// Restore sentence-continuation casing after cleanup, before Voice Shortcuts
/// expand. Raw/failed cleanup keeps its narrower common-word correction.
pub fn correct_initial_casing(
    text: &str,
    decision: CleanupDecision,
    context: Option<&FocusedTextContext>,
    protected_terms: &[String],
) -> String {
    match decision {
        CleanupDecision::Cleaned
        | CleanupDecision::CleanedWithContext
        | CleanupDecision::CleanedContextFallback => {
            let Some(context) =
                context.filter(|context| clearly_continues_sentence(&context.text_before_cursor))
            else {
                return text.to_string();
            };
            lowercase_ordinary_sentence_starter(text, context, protected_terms)
        }
        _ => correct_fallback_casing(text, decision, context, protected_terms),
    }
}

fn lowercase_ordinary_sentence_starter(
    text: &str,
    context: &FocusedTextContext,
    protected_terms: &[String],
) -> String {
    let Some(first) = text.chars().next().filter(|first| first.is_uppercase()) else {
        return text.to_string();
    };
    let end = text
        .char_indices()
        .find_map(|(index, character)| (!character.is_alphabetic()).then_some(index))
        .unwrap_or(text.len());
    let word = &text[..end];
    let lowercase = word.to_lowercase();
    let token = text.split_whitespace().next().unwrap_or("");
    if word == "I"
        || (text[end..].starts_with('.') && is_known_abbreviation(&lowercase))
        || token.chars().skip(1).any(char::is_uppercase)
        || CALENDAR_WORDS
            .split_whitespace()
            .any(|word| word == lowercase)
        || appears_capitalized_near_cursor(word, context)
        || starts_with_protected_term(text, protected_terms)
    {
        return text.to_string();
    }
    let mut corrected = String::with_capacity(text.len());
    corrected.extend(first.to_lowercase());
    corrected.push_str(&text[first.len_utf8()..]);
    corrected
}

// The former formatter's exceptions: calendar words keep their capital,
// while common function words don't count as names just because they start
// a nearby sentence.
const CALENDAR_WORDS: &str = "monday tuesday wednesday thursday friday saturday sunday \
    january february march april june july august september october november december";
const FUNCTION_WORDS: &str = "a about actually after although also am an and are as at basically \
    be because been before being between but by can could did do does during finally first for \
    from had has have he her here him his how however if in into is it its might must next no now \
    of on onto or our over please shall she should so that the their them then there therefore \
    these they this those though to under unless us was we were what when where whereas which \
    while who why with without would yes yet you your";

fn appears_capitalized_near_cursor(word: &str, context: &FocusedTextContext) -> bool {
    let target = word.to_lowercase();
    if FUNCTION_WORDS.split_whitespace().any(|word| word == target) {
        return false;
    }
    [&context.text_before_cursor, &context.text_after_cursor]
        .into_iter()
        .flat_map(|surrounding| surrounding.split(|character: char| !character.is_alphabetic()))
        .any(|candidate| {
            candidate.chars().next().is_some_and(char::is_uppercase)
                && candidate.to_lowercase() == target
        })
}

/// Correct only common English starters in raw/fallback text. Run before
/// shortcut expansion so replacement text is never recased.
fn correct_fallback_casing(
    text: &str,
    decision: CleanupDecision,
    context: Option<&FocusedTextContext>,
    protected_terms: &[String],
) -> String {
    let uses_transcript = match decision {
        CleanupDecision::RawMode
        | CleanupDecision::NotEnglish
        | CleanupDecision::FallbackTruncated
        | CleanupDecision::FallbackOutputContract
        | CleanupDecision::FallbackVocabularyGuard
        | CleanupDecision::FallbackTimeout
        | CleanupDecision::FallbackModelError => true,
        CleanupDecision::Cleaned
        | CleanupDecision::CleanedWithContext
        | CleanupDecision::CleanedContextFallback
        | CleanupDecision::EmptyTranscript => false,
    };
    if !uses_transcript
        || !context.is_some_and(|context| clearly_continues_sentence(&context.text_before_cursor))
    {
        return text.to_string();
    }

    let first_token = text.split_whitespace().next().unwrap_or("");
    let word = first_token.trim_end_matches(['.', ',', '!', '?', ':', ';']);
    // Exact title case also leaves acronyms, mixed case, names, contractions,
    // and joined identifiers alone. Unknown words are deliberately untouched.
    if !matches!(
        word,
        "A" | "An"
            | "And"
            | "Are"
            | "Because"
            | "But"
            | "For"
            | "Or"
            | "That"
            | "The"
            | "To"
            | "With"
    ) || !text.starts_with(word)
        || starts_with_protected_term(text, protected_terms)
    {
        return text.to_string();
    }

    let mut corrected = text.to_string();
    // The allowlist guarantees a single ASCII capital at byte zero.
    corrected[..1].make_ascii_lowercase();
    corrected
}

fn starts_with_protected_term(text: &str, protected_terms: &[String]) -> bool {
    protected_terms.iter().any(|term| {
        let term = term.trim();
        // Protect a matching phrase at the start, with a whole-token end.
        let mut remaining = text.chars();
        !term.is_empty()
            && term.chars().all(|expected| {
                remaining
                    .next()
                    .is_some_and(|actual| actual.to_lowercase().eq(expected.to_lowercase()))
            })
            && remaining
                .next()
                .is_none_or(|next| !next.is_alphanumeric() && next != '_')
    })
}

fn clearly_continues_sentence(before: &str) -> bool {
    for character in before.chars().rev() {
        match character {
            '\n' | '\r' | '\u{2028}' | '\u{2029}' => return false,
            c if c.is_whitespace() => continue,
            // Quotes, brackets, colons and other ambiguous boundaries do not
            // provide enough evidence to change the transcription's casing.
            c => return c.is_alphanumeric() || c == ',',
        }
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;

    fn context(before: &str) -> FocusedTextContext {
        FocusedTextContext {
            text_before_cursor: before.into(),
            selected_text: String::new(),
            text_after_cursor: " tomorrow.".into(),
        }
    }

    #[test]
    fn corrects_common_starters_only_for_raw_and_failed_cleanup() {
        let context = context("I think ");
        for decision in [
            CleanupDecision::RawMode,
            CleanupDecision::FallbackTruncated,
            CleanupDecision::FallbackOutputContract,
            CleanupDecision::FallbackVocabularyGuard,
            CleanupDecision::FallbackTimeout,
            CleanupDecision::FallbackModelError,
        ] {
            for (input, expected) in [
                ("The plan works.", "the plan works."),
                ("Are.", "are."),
                ("And then Sarah leaves.", "and then Sarah leaves."),
                ("Because it helps", "because it helps"),
            ] {
                assert_eq!(
                    correct_initial_casing(input, decision, Some(&context), &[]),
                    expected,
                    "{decision:?}: {input}"
                );
            }
        }
    }

    #[test]
    fn corrects_ordinary_starters_on_every_accepted_cleanup_path() {
        for decision in [
            CleanupDecision::Cleaned,
            CleanupDecision::CleanedWithContext,
            CleanupDecision::CleanedContextFallback,
        ] {
            for (before, input, expected) in [
                ("I think ", "The plan works.", "the plan works."),
                ("What is ", "Going on?", "going on?"),
                ("Hey what's your ", "Name.", "name."),
                ("I want ", "Éclair today", "éclair today"),
            ] {
                assert_eq!(
                    correct_initial_casing(input, decision, Some(&context(before)), &[]),
                    expected,
                    "{decision:?}: {input}"
                );
            }
        }
    }

    #[test]
    fn preserves_sentence_starts_and_uncertain_boundaries() {
        for decision in [
            CleanupDecision::RawMode,
            CleanupDecision::CleanedWithContext,
        ] {
            for before in [
                "",
                " ",
                "Done. ",
                "Really? ",
                "Yes! ",
                "Earlier\n ",
                "Earlier\r\n",
                "Earlier\u{2028}",
                "Earlier\u{2029}",
                "He said: ",
                "He said \"",
                "(",
                "[",
                "… ",
            ] {
                assert_eq!(
                    correct_initial_casing("The plan", decision, Some(&context(before)), &[]),
                    "The plan",
                    "{before:?}"
                );
            }
            assert_eq!(
                correct_initial_casing("The plan", decision, None, &[]),
                "The plan"
            );
        }
        assert_eq!(
            correct_initial_casing("The plan", CleanupDecision::RawMode, None, &[]),
            "The plan"
        );
        assert_eq!(
            correct_initial_casing(
                "The plan",
                CleanupDecision::RawMode,
                Some(&context("Actually, ")),
                &[]
            ),
            "the plan"
        );
    }

    #[test]
    fn preserves_names_acronyms_and_non_allowlisted_tokens() {
        for input in [
            "Sarah",
            "May",
            "Monday",
            "I",
            "I'm ready",
            "USB",
            "THE plan",
            "TalkMate",
            "O'Brien",
            "Dr. Smith",
            "The.NET",
            "The_plan",
            "The2",
            "Thé",
            "The's",
            "\"The plan\"",
            "the plan",
            " The plan",
            "",
            "?!",
        ] {
            assert_eq!(
                correct_initial_casing(
                    input,
                    CleanupDecision::RawMode,
                    Some(&context("Meet ")),
                    &[]
                ),
                input
            );
        }
    }

    #[test]
    fn protects_whole_terms_and_phrases_at_the_start() {
        for decision in [
            CleanupDecision::RawMode,
            CleanupDecision::CleanedWithContext,
        ] {
            for (input, term, expected) in [
                ("The Who", "the who", "The Who"),
                ("The Who!", "The Who", "The Who!"),
                ("The plan", "The", "The plan"),
                ("The plan", "Th", "the plan"),
                ("The plan", "", "the plan"),
                ("The whole plan", "The Who", "the whole plan"),
                ("The plan for The Who", "The Who", "the plan for The Who"),
            ] {
                assert_eq!(
                    correct_initial_casing(
                        input,
                        decision,
                        Some(&context("Meet ")),
                        &[term.into()]
                    ),
                    expected
                );
            }
        }
    }

    #[test]
    fn cleaned_text_keeps_capitalization_exceptions() {
        let mut context = context("I asked Sarah about ");
        context.text_after_cursor = " with Martina".into();
        for input in [
            "Sarah tomorrow",
            "Martina tomorrow",
            "Monday morning",
            "January first",
            "I agree",
            "I'm ready",
            "USB drive",
            "TalkMate works",
            "O'Brien tomorrow",
            "Dr. Smith",
            "Prof. Jones",
            "\"The plan\"",
            "the plan",
            "",
            "?!",
        ] {
            assert_eq!(
                correct_initial_casing(
                    input,
                    CleanupDecision::CleanedWithContext,
                    Some(&context),
                    &[]
                ),
                input
            );
        }
        // A common word at the start of a nearby sentence isn't a name.
        context.text_before_cursor = "The budget is approved. Please send ".into();
        assert_eq!(
            correct_initial_casing(
                "The plan",
                CleanupDecision::CleanedWithContext,
                Some(&context),
                &[]
            ),
            "the plan"
        );
    }
}
