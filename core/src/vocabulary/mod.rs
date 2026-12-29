//! Personal Vocabulary for the Parakeet models, the same on every platform:
//! the transcript is rewritten where its spelling is close to a saved term.
//! No audio model is involved. Qwen3-ASR takes the terms in its prompt
//! instead. In benchmarks, spelling alone matched the CTC audio check's
//! recall with a third of its false insertions.

mod candidates;
pub mod learning;
pub mod screen;

use std::collections::{HashMap, HashSet};
use std::ops::Range;
use std::sync::OnceLock;

use crate::expander::voice_shortcut_spans;
use crate::recognition::RecognitionTerm;

/// Rewrites `base` where saved terms fit its spelling:
/// - a recorded alias always becomes its term;
/// - common words stay as heard, unless [`keeps_heard_words`] finds evidence
///   of a name or brand;
/// - other close spellings become the closest term, unless two terms fit
///   equally well.
///
/// Two things are never rewritten. A word heard exactly as saved stays, so
/// "Anshu" never becomes a saved "Anshy" beside a saved "Anshu"; only a
/// longer term containing it may replace it. And a Voice Shortcut
/// abbreviation stays, so it still expands after cleanup.
pub fn apply(base: &str, vocabulary: &[RecognitionTerm]) -> String {
    if vocabulary.is_empty() || base.trim().is_empty() {
        return base.to_string();
    }
    let found = candidates::find(base, vocabulary);
    let shortcuts = voice_shortcut_spans(
        base,
        vocabulary
            .iter()
            .filter(|term| term.shortcut)
            .map(|term| term.text.as_str()),
    );
    let shown: HashMap<&str, bool> = vocabulary
        .iter()
        .filter(|term| term.shown)
        .map(|term| (term.text.as_str(), term.code))
        .collect();
    let mut accepted = Vec::new();
    for candidate in found.candidates {
        let span = &candidate.bytes;
        let overlaps = |other: &Range<usize>| other.start < span.end && span.start < other.end;
        let extends = |other: &Range<usize>| {
            span.start <= other.start && other.end <= span.end && span != other
        };
        if shortcuts.iter().any(overlaps)
            || found
                .exact
                .iter()
                .any(|exact| overlaps(exact) && !extends(exact))
            || keeps_heard_words(&candidate, base)
            || shown
                .get(candidate.canonical.as_str())
                .is_some_and(|&code| keeps_screen_words(&candidate, code))
        {
            continue;
        }
        let score = if candidate.original.to_lowercase() == candidate.canonical.to_lowercase() {
            // Casing alone: the saved spelling wins over any other term.
            f32::MAX
        } else if candidate.alias {
            2.0
        } else if letters(&candidate.original) == letters(&candidate.canonical) {
            1.0
        } else {
            candidate.similarity
        };
        accepted.push((candidate, score));
    }
    candidates::apply(base, accepted)
}

/// Only a non-code compound brand can join or recase the same letters. Keep
/// code symbols ("FastPath" from a struct), ordinary words ("Sigma" beside
/// "Figma") and fragments ("timeout" inside "setTimeout") untouched.
fn keeps_screen_words(candidate: &candidates::Candidate, code: bool) -> bool {
    let heard = letters(&candidate.original);
    let shown = letters(&candidate.canonical);
    if heard == shown {
        return code || !screen::compound_brand(&candidate.canonical);
    }
    is_common_phrase(&candidate.original) || shown.contains(&heard)
}

/// Whether heard words that are all common must stay as heard. A spelling
/// close to a saved term is not enough: "more" is far likelier than a saved
/// "Moore". Some evidence lets the term replace them:
/// - a misspelling the user saved;
/// - a word the speech model capitalized mid-sentence, so it heard a name
///   ("Sara" for a saved "Sarah");
/// - the same letters as a term with inner capitals, which marks a brand
///   ("fluid audio" or "javascript" for "FluidAudio" or "JavaScript").
///
/// Common words that join into a plain term ("ray cast" for "Raycast") stay
/// split, and casing alone never rewrites a plain word ("will" for "Will").
fn keeps_heard_words(candidate: &candidates::Candidate, base: &str) -> bool {
    let heard = &candidate.original;
    if candidate.alias || !is_common_phrase(heard) {
        return false;
    }
    if letters(heard) == letters(&candidate.canonical) {
        return !has_inner_capitals(&candidate.canonical);
    }
    // Not an all-caps word, which marks emphasis or an acronym.
    let heard_name = starts_capitalized(heard)
        && heard.chars().any(char::is_lowercase)
        && !starts_sentence(&base[..candidate.bytes.start]);
    !heard_name
}

/// Whether a saved term's own capitals replace the speech model's, which
/// holds for every speech model. A plain common word keeps the model's
/// ("will" for a saved "Will"); an uncommon word or a brand or acronym takes
/// the term's ("anshy" for "Anshy", "iphone" for "iPhone", "nasa" for "NASA").
pub fn casing_alone_rewrites(term: &str) -> bool {
    !is_common_phrase(term) || has_inner_capitals(term)
}

/// Capitals after the first letter, which mark a brand or acronym.
fn has_inner_capitals(term: &str) -> bool {
    term.chars().skip(1).any(char::is_uppercase)
}

/// Lowercase letters and digits only, so spacing, casing and punctuation
/// cannot tell two spellings apart.
fn letters(text: &str) -> String {
    text.chars()
        .filter(|c| c.is_alphanumeric())
        .flat_map(char::to_lowercase)
        .collect()
}

/// Whether every word the speech model heard is common ("co-pilot" counts
/// as two words).
fn is_common_phrase(heard: &str) -> bool {
    heard
        .split(|c: char| c.is_whitespace() || c == '-')
        .filter(|word| !word.is_empty())
        .all(is_common_word)
}

/// Whether `word` is among the 20,000 most frequent English words. A list
/// from modern text, not audiobooks, so "email" and "okay" count.
pub(crate) fn is_common_word(word: &str) -> bool {
    static WORDS: OnceLock<HashSet<&'static str>> = OnceLock::new();
    WORDS
        .get_or_init(|| {
            include_str!("common_words.txt")
                .lines()
                .filter(|line| !line.starts_with('#'))
                .collect()
        })
        .contains(word.to_lowercase().replace('’', "'").as_str())
}

fn starts_capitalized(text: &str) -> bool {
    text.chars().next().is_some_and(char::is_uppercase)
}

/// Whether text following `before` begins a sentence, where capitals say
/// nothing about names.
pub(crate) fn starts_sentence(before: &str) -> bool {
    let before = before
        .trim_end()
        .trim_end_matches(['"', '\'', '“', '”', '‘', '’', '(', ')']);
    before.is_empty() || before.ends_with(['.', '!', '?', ':', '…'])
}

#[cfg(test)]
mod tests {
    use super::*;

    fn term(text: &str, aliases: &[&str]) -> RecognitionTerm {
        RecognitionTerm {
            aliases: aliases.iter().map(|alias| alias.to_string()).collect(),
            ..RecognitionTerm::new(text)
        }
    }

    fn shortcut(text: &str) -> RecognitionTerm {
        RecognitionTerm {
            shortcut: true,
            ..RecognitionTerm::new(text)
        }
    }

    // Screen Vocabulary: what the window shows is not what the user saved.
    #[test]
    fn screen_brands_join_and_recase_only_matching_letters() {
        for (brand, split) in [
            ("TalkMate", "talk mate"),
            ("GitHub", "git hub"),
            ("FluidVoice", "fluid voice"),
            ("ServeMate", "serve mate"),
            ("OpenAI", "open ai"),
            ("FastMail", "fast mail"),
        ] {
            let window = screen::context_terms("", brand, &[]);
            assert_eq!(apply(split, &window), brand);
            assert_eq!(apply(&brand.to_lowercase(), &window), brand);
        }
        let window = screen::context_terms("", "TalkMate", &[]);
        assert_eq!(apply("talk late", &window), "talk late");
        assert_eq!(
            apply("talk mate", &[window[0].clone(), shortcut("talk mate")]),
            "talk mate"
        );
        // A PascalCase symbol seen only in code never joins ordinary speech.
        let code = screen::context_terms("", "pub struct FastPath {\nstruct UserProfile {", &[]);
        assert_eq!(apply("take the fast path", &code), "take the fast path");
        assert_eq!(apply("open user profile", &code), "open user profile");
    }

    #[test]
    fn screen_terms_leave_ordinary_words_identifiers_and_labels_alone() {
        let shown = |text: &str| RecognitionTerm {
            shown: true,
            ..RecognitionTerm::new(text)
        };
        let window = [
            shown("Retry"),
            shown("TODO"),
            shown("ToDo"),
            shown("UserProfile"),
            shown("UserSettings"),
            shown("AppSettings"),
            shown("PullRequest"),
            shown("MainWindow"),
            shown("DarkMode"),
            shown("SignIn"),
            shown("ONboarding"),
            shown("HeLlo"),
            shown("HomePage"),
            shown("setTimeout"),
            shown("Kubernetes"),
        ];
        for heard in [
            "I'll retry later",
            "a lot to do today",
            "timeout",
            "set timeout to five seconds",
            "user profile",
            "user settings",
            "app settings",
            "pull request",
            "main window",
            "dark mode",
            "sign in",
            "onboarding",
            "hello",
            "home page",
            "ask about kubernetes",
        ] {
            assert_eq!(apply(heard, &window), heard);
        }
        assert_eq!(
            apply("deploy it on Cubernetes today", &window),
            "deploy it on Kubernetes today"
        );
        // Common words stay, even capitalized mid-sentence, where a saved
        // term would take them as a name.
        let window = [shown("Figma"), shown("Sentry")];
        for heard in ["then I asked Sigma about it", "a Century of logs"] {
            assert_eq!(apply(heard, &window), heard);
        }
        assert_eq!(
            apply("then I asked Sigma about it", &[term("Figma", &[])]),
            "then I asked Figma about it"
        );
        // The same words saved by the user take the saved capitals.
        assert_eq!(
            apply("ask about kubernetes", &[term("Kubernetes", &[])]),
            "ask about Kubernetes"
        );
    }

    #[test]
    fn a_word_heard_as_saved_is_never_swapped_for_a_look_alike() {
        let names = [term("Anshy", &[]), term("Anshu", &[])];
        assert_eq!(apply("hi Anshu", &names), "hi Anshu");
        assert_eq!(
            apply(
                "ask Kristen and Kirsten",
                &[term("Kristen", &[]), term("Kirsten", &[])]
            ),
            "ask Kristen and Kirsten"
        );
        assert_eq!(
            apply("I met Sara's dog", &[term("Sarah", &[]), term("Sara", &[])]),
            "I met Sara's dog"
        );
        // A longer saved term may still contain it.
        assert_eq!(
            apply(
                "ask Anshy Kumarr",
                &[term("Anshy", &[]), term("Anshy Kumar", &[])]
            ),
            "ask Anshy Kumar"
        );
    }

    #[test]
    fn voice_shortcut_abbreviations_are_never_rewritten() {
        assert_eq!(
            apply(
                "send the standup notes",
                &[term("Standups", &[]), shortcut("standup")]
            ),
            "send the standup notes"
        );
        // Not by another term's misspelling, in any capitals.
        let vocabulary = [
            term("TalkMate", &["talk mate"]),
            term("Barb", &["brb"]),
            shortcut("talk mate link"),
            shortcut("brb"),
        ];
        assert_eq!(
            apply("Talk mate link, BRB, talk mate", &vocabulary),
            "Talk mate link, BRB, TalkMate"
        );
        // Punctuation inside an abbreviation does not hide it.
        assert_eq!(
            apply(
                "hi, there friend",
                &[term("Thare", &["there"]), shortcut("hi, there")]
            ),
            "hi, there friend"
        );
    }

    #[test]
    fn close_spellings_of_uncommon_words_become_the_term() {
        let vocabulary = [term("Thorkel", &[]), term("Anshy", &[])];
        assert_eq!(apply("ask torkel now", &vocabulary), "ask Thorkel now");
        assert_eq!(apply("Hi, Anshi!", &vocabulary), "Hi, Anshy!");
    }

    #[test]
    fn common_words_stay_as_heard() {
        assert_eq!(apply("tell me more", &[term("Moore", &[])]), "tell me more");
        assert_eq!(apply("it will work", &[term("Will", &[])]), "it will work");
        assert_eq!(apply("ray cast it", &[term("Raycast", &[])]), "ray cast it");
        assert_eq!(apply("talk later", &[term("TalkMate", &[])]), "talk later");
        // All capitals mark emphasis, not a name.
        assert_eq!(apply("I want MORE", &[term("Moore", &[])]), "I want MORE");
    }

    #[test]
    fn evidence_lets_a_term_replace_common_words() {
        // A recorded alias.
        assert_eq!(
            apply("thanks and she", &[term("Anshy", &["and she"])]),
            "thanks Anshy"
        );
        // A name the model capitalized mid-sentence, but not at a sentence start.
        assert_eq!(
            apply("I met Sara today", &[term("Sarah", &[])]),
            "I met Sarah today"
        );
        assert_eq!(
            apply("Done. Sara left", &[term("Sarah", &[])]),
            "Done. Sara left"
        );
        // Brands spelled with inner capitals.
        assert_eq!(
            apply("use fluid audio here", &[term("FluidAudio", &[])]),
            "use FluidAudio here"
        );
        assert_eq!(apply("my iphone", &[term("iPhone", &[])]), "my iPhone");
    }

    #[test]
    fn terms_that_fit_equally_leave_the_words_alone() {
        let vocabulary = [term("Anshy", &[]), term("Anshu", &[])];
        assert_eq!(apply("hi anshi", &vocabulary), "hi anshi");
    }

    #[test]
    fn tied_terms_never_fall_back_to_a_weaker_match() {
        let mut vocabulary = [
            term("Kubernator", &[]),
            term("Kubernetes", &[]),
            term("Kubernetix", &[]),
            term("Anshy", &[]),
        ];
        assert_eq!(apply("Kubernetis", &vocabulary[..2]), "Kubernetes");
        for _ in 0..2 {
            assert_eq!(
                apply("Anshi, try Kubernetis!", &vocabulary),
                "Anshy, try Kubernetis!"
            );
            vocabulary.reverse();
        }
    }

    #[test]
    fn screen_vocabulary_hears_the_window_and_corrects_only_misspellings() {
        let saved = [term("Figma", &["fig ma"])];
        let shown = screen::screen_terms(
            "// TODO: ask Priyanka why yOU see Kubernetes fail in Figma\n\
             Couldn't reach the Sentry server. Retry\n\
             Retry\nSnooze\nDismiss\nTHE END\n\
             Mark it done or Snooze, then Retry",
            &saved,
        );
        // UI labels, tags and common words do not reach the speech step.
        let spellings: Vec<&str> = shown.iter().map(|term| term.text.as_str()).collect();
        assert_eq!(spellings, ["Priyanka", "Kubernetes", "Sentry"]);
        let vocabulary: Vec<RecognitionTerm> = saved.into_iter().chain(shown).collect();
        let correct = |heard: &str| apply(heard, &vocabulary);
        // Misspelled names become the window's spelling.
        assert_eq!(
            correct("ask Priyanca about Cubernetes"),
            "ask Priyanka about Kubernetes"
        );
        // Ordinary English stays, even capitalized mid-sentence.
        assert_eq!(
            correct("a Century ago, I'll retry it"),
            "a Century ago, I'll retry it"
        );
        // A saved term keeps its own evidence.
        assert_eq!(correct("open it in fig ma"), "open it in Figma");
    }
}
