use super::masker::{contains_term, relevant_vocabulary, whole_token_ranges};
use crate::{CleanupDecision, CleanupResult};
use regex::Regex;
use std::sync::LazyLock;
use unicode_segmentation::UnicodeSegmentation;

pub struct CleanupOutputPolicy;

impl CleanupOutputPolicy {
    pub fn candidate(input: &str, model_output: &str, was_truncated: bool) -> CleanupResult {
        let transcript = input.trim();
        let output = model_output.trim();
        if was_truncated {
            return CleanupResult::new(transcript, CleanupDecision::FallbackTruncated);
        }
        if !satisfies_output_contract(output) {
            return CleanupResult::new(transcript, CleanupDecision::FallbackOutputContract);
        }
        CleanupResult::new(output, CleanupDecision::Cleaned)
    }

    pub fn apply(input: &str, candidate: CleanupResult, vocabulary: &[String]) -> CleanupResult {
        if candidate.decision != CleanupDecision::Cleaned {
            return candidate;
        }
        if candidate.text.trim().is_empty() {
            return CleanupResult::new(input.trim(), CleanupDecision::FallbackOutputContract);
        }
        let preserves_vocabulary = relevant_vocabulary(input, vocabulary).iter().all(|term| {
            contains_term(&candidate.text, term)
                || corrected_term(input, term, Some(&candidate.text))
        });
        if !preserves_vocabulary {
            return CleanupResult::new(input.trim(), CleanupDecision::FallbackVocabularyGuard);
        }
        candidate
    }
}

/// Only unmask a saved term if *every* occurrence has evidence of a correction.
/// After cleanup, require evidence that the replacement survived in its place.
pub(super) fn corrected_term(input: &str, term: &str, output: Option<&str>) -> bool {
    let ranges = whole_token_ranges(input, term);
    !ranges.is_empty()
        && ranges.into_iter().all(|range| {
            let prefix = input[..range.start]
                .unicode_words()
                .rev()
                .find(|w| !matches!(w.to_ascii_lowercase().as_str(), "um" | "uh" | "er"));
            let Some(replacement) = replacement_after(&input[range.end..]) else {
                return confirmed_compound(input, term, range.start, output);
            };
            let mut words = replacement.unicode_words();
            let Some(mut first) = words.next() else {
                return false;
            };
            // "Use X, sorry, use Y" repeats the word before X.
            if prefix.is_some_and(|p| first.eq_ignore_ascii_case(p)) {
                let Some(next) = words.next() else {
                    return false;
                };
                first = next;
            }
            // An apology to the reader is not a replacement.
            if [
                "i", "i'm", "i'll", "we", "you", "it", "that", "for", "about", "please", "um",
                "uh", "no", "sorry",
            ]
            .contains(&first.to_ascii_lowercase().as_str())
            {
                return false;
            }
            let Some(output) = output else { return true };
            let version = words.next().filter(|w| w.starts_with(char::is_numeric));
            let mut cleaned = output.unicode_words().peekable();
            let mut previous: Option<&str> = None;
            while let Some(word) = cleaned.next() {
                if word.eq_ignore_ascii_case(first)
                    && prefix.is_none_or(|p| previous.is_some_and(|v| v.eq_ignore_ascii_case(p)))
                    && version
                        .is_none_or(|v| cleaned.peek().is_some_and(|w| w.eq_ignore_ascii_case(v)))
                {
                    return true;
                }
                previous = Some(word);
            }
            false
        })
}

/// "tail skill" can be a split name even when "skill" is saved. Require
/// the name to be spelled out elsewhere in this dictation and to occur
/// *again* in the result. A lone missing word never qualifies.
fn confirmed_compound(input: &str, term: &str, start: usize, output: Option<&str>) -> bool {
    if term.len() < 4
        || !term.bytes().all(|b| b.is_ascii_lowercase())
        || crate::vocabulary::casing_alone_rewrites(term)
    {
        return false;
    }
    let Some(left) = input[..start].split_whitespace().next_back() else {
        return false;
    };
    if left.len() < 4 || !left.bytes().all(|b| b.is_ascii_alphabetic()) {
        return false;
    }
    let joined = format!("{left}{term}").to_ascii_lowercase();
    input.unicode_words().any(|name| {
        if !name.starts_with(char::is_uppercase)
            || name.len().abs_diff(joined.len()) > 1
            || !name
                .to_ascii_lowercase()
                .starts_with(&joined[..left.len() + 1])
        {
            return false;
        }
        output.is_none_or(|out| {
            whole_token_ranges(out, name).len() > whole_token_ranges(input, name).len()
        })
    })
}

fn replacement_after(mut tail: &str) -> Option<&str> {
    // A bare "actually" can be emphasis ("TalkMate actually works").
    // Require a pause for ambiguous markers, but allow "X no wait Y".
    static REPAIR: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(concat!(
            r"(?i)^(?:[\s,–—-]+(?:no\s+wait|scratch\s+that|i\s+mean)",
            r"|[,.–—-]\s*(?:(?:um|uh)[,\s]+)?(?:sorry|actually|no,))[,\s]+",
        ))
        .unwrap()
    });
    tail = &tail[REPAIR.find(tail)?.end()..];
    // "X, sorry, Y, sorry, Z" settles on Z.
    while let Some((start, word)) = tail.unicode_word_indices().next() {
        let rest = &tail[start + word.len()..];
        let Some(next) = REPAIR.find(rest) else { break };
        tail = &rest[next.end()..];
    }
    Some(tail)
}

fn satisfies_output_contract(candidate: &str) -> bool {
    // Never insert model control tokens or a reasoning block. A partial
    // block can contain private notes even if no closing marker arrived.
    static MODEL_MARKUP: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(r"(?i)<\|[^|\r\n]+\|>|</?(?:seed:)?(?:think|thinking|reasoning|analysis)(?:>|\s|$)|\[/?THINK\]").unwrap()
    });
    !candidate.is_empty()
        && !MODEL_MARKUP.is_match(candidate)
        && !candidate.starts_with("```")
        && !candidate.starts_with("~~~")
        && !candidate.contains("BEGIN TRANSCRIPT")
        && !candidate.contains("END TRANSCRIPT")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn contract_failures_return_the_complete_transcript() {
        let cases = [
            "",
            "```text\nHello\n```",
            "~~~\nHello\n~~~",
            "BEGIN TRANSCRIPT",
            "<think>internal notes</think>Hello",
            "<THINK>unfinished",
            "private notes</think> Hello",
            "<reasoning>notes</reasoning>",
            "<|channel|>analysis<|message|>Need to fix punctuation.<|end|><|start|>assistant<|channel|>final<|message|>Hello Sam.",
            "<seed:think>notes</seed:think>Hello",
            "[THINK]notes[/THINK]Hello",
            "<|begin_of_thought|>unfinished",
        ];
        for output in cases {
            assert_eq!(
                CleanupOutputPolicy::candidate("  um hello  ", output, false),
                CleanupResult::new("um hello", CleanupDecision::FallbackOutputContract)
            );
        }
        assert_eq!(
            CleanupOutputPolicy::candidate("um hello", "Hello", true).decision,
            CleanupDecision::FallbackTruncated
        );
    }

    #[test]
    fn vocabulary_presence_is_whole_token_and_case_insensitive() {
        let vocabulary = vec!["TalkMate".into()];
        let kept = CleanupOutputPolicy::apply(
            "talkmate ships",
            CleanupResult::new("TALKMATE ships.", CleanupDecision::Cleaned),
            &vocabulary,
        );
        assert_eq!(kept.decision, CleanupDecision::Cleaned);

        let lost = CleanupOutputPolicy::apply(
            "TalkMate ships",
            CleanupResult::new("TalkMates ship.", CleanupDecision::Cleaned),
            &vocabulary,
        );
        assert_eq!(lost.text, "TalkMate ships");
        assert_eq!(lost.decision, CleanupDecision::FallbackVocabularyGuard);
    }

    #[test]
    fn existing_fallback_reason_wins() {
        let candidate = CleanupResult::new("raw", CleanupDecision::FallbackModelError);
        assert_eq!(
            CleanupOutputPolicy::apply("raw", candidate.clone(), &[]),
            candidate
        );
    }

    #[test]
    fn empty_model_output_falls_back_to_original_including_filler() {
        // Empty output is never valid; filler-only input falls back verbatim.
        for transcript in ["um uh", "  um hello  "] {
            let result = CleanupOutputPolicy::candidate(transcript, "   ", false);
            assert_eq!(result.text, transcript.trim());
            assert_eq!(result.decision, CleanupDecision::FallbackOutputContract);
        }
        let via_apply = CleanupOutputPolicy::apply(
            "um uh",
            CleanupResult::new("   ", CleanupDecision::Cleaned),
            &[],
        );
        assert_eq!(via_apply.text, "um uh");
        assert_eq!(via_apply.decision, CleanupDecision::FallbackOutputContract);
    }
}
