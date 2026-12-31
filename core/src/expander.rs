//! Exact whole-word replacement: Personal Vocabulary spellings before
//! cleanup, Voice Shortcuts after it.

use std::collections::HashSet;
use std::ops::Range;

use unicode_segmentation::UnicodeSegmentation;

use crate::vocabulary::casing_alone_rewrites;
use crate::{PersonalVocabularyEntry, VoiceShortcut};

/// Writes saved words the way they were saved, with every speech model:
/// each misspelling becomes its word, and a word heard in other capitals
/// takes its own, unless [`casing_alone_rewrites`] keeps a plain common word.
/// Runs before cleanup, so the cleanup model only ever sees the right word.
///
/// Voice Shortcut abbreviations take part as rules that keep themselves, so a
/// misspelling never eats into one that expands later. A misspelling that is
/// also a saved word is skipped: files from before each spelling had one
/// owner may still hold one.
pub fn correct_spellings(
    text: &str,
    vocabulary: &[PersonalVocabularyEntry],
    voice_shortcuts: &[VoiceShortcut],
) -> String {
    let words: HashSet<String> = vocabulary
        .iter()
        .map(|entry| entry.term.to_lowercase())
        .collect();
    let abbreviations = voice_shortcuts.iter().map(|shortcut| {
        (
            shortcut.abbreviation.as_str(),
            shortcut.abbreviation.as_str(),
        )
    });
    let capitals = vocabulary
        .iter()
        .filter(|entry| casing_alone_rewrites(&entry.term))
        .map(|entry| (entry.term.as_str(), entry.term.as_str()));
    let misspellings = vocabulary.iter().flat_map(|entry| {
        entry
            .aliases
            .iter()
            .filter(|alias| !words.contains(alias.as_str()))
            .map(|alias| (alias.as_str(), entry.term.as_str()))
    });
    // A misheard trigger becomes its abbreviation here, so it expands later.
    let shortcut_misspellings = voice_shortcuts.iter().flat_map(|shortcut| {
        shortcut
            .aliases
            .iter()
            .filter(|alias| !words.contains(alias.as_str()))
            .map(|alias| (alias.as_str(), shortcut.abbreviation.as_str()))
    });
    replace_whole_words(
        text,
        abbreviations
            .chain(capitals)
            .chain(misspellings)
            .chain(shortcut_misspellings),
    )
}

/// Expands every Voice Shortcut abbreviation. Runs after cleanup.
pub fn expand_voice_shortcuts(text: &str, voice_shortcuts: &[VoiceShortcut]) -> String {
    replace_whole_words(
        text,
        voice_shortcuts.iter().map(|shortcut| {
            (
                shortcut.abbreviation.as_str(),
                shortcut.replacement.as_str(),
            )
        }),
    )
}

/// Where Voice Shortcut abbreviations stand in `text`, exactly as
/// [`expand_voice_shortcuts`] finds them.
pub(crate) fn voice_shortcut_spans<'phrase>(
    text: &str,
    abbreviations: impl IntoIterator<Item = &'phrase str>,
) -> Vec<Range<usize>> {
    let rules = sorted_rules(abbreviations.into_iter().map(|phrase| (phrase, "")));
    whole_word_matches(text, &rules)
        .into_iter()
        .map(|(bytes, _)| bytes)
        .collect()
}

/// Replaces every `(phrase, replacement)` rule in one pass over the original
/// text, matching whole words case-insensitively. Replacement text is never
/// rescanned, so one rule's output cannot trigger another, and where phrases
/// overlap the longest match wins regardless of the order rules were created
/// in.
fn replace_whole_words<'rule>(
    text: &str,
    rules: impl IntoIterator<Item = (&'rule str, &'rule str)>,
) -> String {
    let rules = sorted_rules(rules);
    let mut result = String::with_capacity(text.len());
    let mut position = 0;
    for (bytes, replacement) in whole_word_matches(text, &rules) {
        // Splicing the replacement in manually keeps it literal: "$0" or "\"
        // is never a template reference.
        result.push_str(&text[position..bytes.start]);
        result.push_str(replacement);
        position = bytes.end;
    }
    result.push_str(&text[position..]);
    result
}

/// Lowercased phrase → replacement, first-wins on duplicates, longest first.
fn sorted_rules<'rule>(
    rules: impl IntoIterator<Item = (&'rule str, &'rule str)>,
) -> Vec<(String, &'rule str)> {
    let mut replacements: Vec<(String, &str)> = Vec::new();
    let mut seen = HashSet::new();
    for (phrase, replacement) in rules {
        if phrase.is_empty() {
            continue;
        }
        let key = phrase.to_lowercase();
        if seen.insert(key.clone()) {
            replacements.push((key, replacement));
        }
    }
    // Matching tries candidates in order, so sorting longest-first makes
    // "sig work" beat "sig". The length tie-break is lexicographic only to
    // keep replacement deterministic.
    replacements.sort_by(|left, right| {
        right
            .0
            .chars()
            .count()
            .cmp(&left.0.chars().count())
            .then_with(|| left.0.cmp(&right.0))
    });
    replacements
}

/// Each place a rule's phrase stands in `text` as a whole word, left to
/// right and never overlapping, as (bytes, replacement).
fn whole_word_matches<'rule>(
    text: &str,
    rules: &[(String, &'rule str)],
) -> Vec<(Range<usize>, &'rule str)> {
    let mut matches = Vec::new();
    if rules.is_empty() {
        return matches;
    }
    let chars: Vec<char> = text.chars().collect();
    let offsets: Vec<usize> = text
        .char_indices()
        .map(|(offset, _)| offset)
        .chain([text.len()])
        .collect();
    let breaks = WordBreaks::new(text);
    let mut index = 0;
    while index < chars.len() {
        // Whole tokens only: a phrase directly preceded by a letter, number,
        // or underscore sits inside a larger identifier.
        if breaks.starts_word(&chars, index) {
            if let Some((length, replacement)) = match_at(&chars, &breaks, index, rules) {
                // Stepping past the match means it is never rescanned.
                matches.push((offsets[index]..offsets[index + length], replacement));
                index += length;
                continue;
            }
        }
        index += 1;
    }
    matches
}

fn is_token_character(character: char) -> bool {
    character.is_alphanumeric() || character == '_'
}

/// Where a word may start or end. A letter and the marks written onto it are
/// one unit, so a word never breaks inside "म्र" or an accented "é" spelled
/// as two characters.
struct WordBreaks {
    /// Per character: it begins a unit.
    starts_unit: Vec<bool>,
    /// Per character: its unit holds a letter, number or underscore.
    in_word: Vec<bool>,
}

impl WordBreaks {
    fn new(text: &str) -> Self {
        let mut breaks = Self {
            starts_unit: Vec::new(),
            in_word: Vec::new(),
        };
        for unit in text.graphemes(true) {
            let in_word = unit.chars().any(is_token_character);
            for (index, _) in unit.chars().enumerate() {
                breaks.starts_unit.push(index == 0);
                breaks.in_word.push(in_word);
            }
        }
        breaks
    }

    fn starts_word(&self, chars: &[char], index: usize) -> bool {
        // An apostrophe attached to a word introduces a suffix, while an
        // opening quote still allows the quoted word to match.
        let suffix = index >= 2
            && self.in_word[index]
            && matches!(chars[index - 1], '\'' | '’')
            && self.in_word[index - 2];
        index == 0 || (self.starts_unit[index] && !self.in_word[index - 1] && !suffix)
    }

    /// Whether the character at `index` keeps the word before it going.
    fn continues_word(&self, index: usize) -> bool {
        !self.starts_unit[index] || self.in_word[index]
    }
}

/// The first (longest, thanks to the sort) phrase matching
/// case-insensitively at `index` with a valid right-hand token boundary, as
/// (matched length in chars, replacement).
fn match_at<'replacement>(
    chars: &[char],
    breaks: &WordBreaks,
    index: usize,
    replacements: &[(String, &'replacement str)],
) -> Option<(usize, &'replacement str)> {
    replacements.iter().find_map(|(phrase, replacement)| {
        // Most phrases differ in their first letters, so they stop here.
        let mut heard = chars[index..].iter().flat_map(|c| c.to_lowercase());
        if !phrase
            .chars()
            .all(|c| heard.next().is_some_and(|h| any_sigma(h) == any_sigma(c)))
        {
            return None;
        }
        // One original character can take up several lowercased characters.
        // Only a complete original character can end the match.
        let mut remaining = phrase.chars().count();
        let mut end = index;
        while remaining > 0 {
            remaining = remaining.checked_sub(chars.get(end)?.to_lowercase().count())?;
            end += 1;
        }
        let candidate: String = chars[index..end].iter().collect::<String>().to_lowercase();
        if candidate != *phrase {
            return None;
        }
        if end < chars.len() && (breaks.continues_word(end) || continues_word(&chars[end..])) {
            return None;
        }
        Some((end - index, *replacement))
    })
}

/// Lowercasing a whole word writes a sigma that ends it as "ς"; lowercasing
/// one letter at a time always writes "σ".
fn any_sigma(c: char) -> char {
    if c == 'ς' {
        'σ'
    } else {
        c
    }
}

/// Whether text after a match keeps the word going: a contraction ("don" is
/// not inside "don't"), but not a possessive ("Sarah's").
fn continues_word(rest: &[char]) -> bool {
    match rest {
        ['\'' | '’', 's' | 'S', after @ ..] => {
            after.first().is_some_and(|c| is_token_character(*c))
        }
        ['\'' | '’', letter, ..] => letter.is_alphabetic(),
        _ => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn shortcut(abbreviation: &str, replacement: &str) -> VoiceShortcut {
        VoiceShortcut::new(abbreviation, replacement)
    }

    #[test]
    fn a_word_never_breaks_inside_a_letter_and_its_marks() {
        // "म्र" is one unit, so "नम" is not a whole word inside "नम्र".
        let result = expand_voice_shortcuts("नम्र नम", &[shortcut("नम", "X")]);
        assert_eq!(result, "नम्र X");

        // An accent spelled as its own character belongs to its letter.
        let result = expand_voice_shortcuts("cafe\u{301} cafe", &[shortcut("cafe", "X")]);
        assert_eq!(result, "cafe\u{301} X");
    }

    #[test]
    fn expands_whole_words_only() {
        let voice_shortcuts = [shortcut("addr", "123 Main Street")];

        let result = expand_voice_shortcuts("Send addr to myaddr list.", &voice_shortcuts);

        assert_eq!(result, "Send 123 Main Street to myaddr list.");
    }

    #[test]
    fn replacement_containing_template_metacharacters_is_inserted_literally() {
        let voice_shortcuts = [shortcut("price", "$0.99 (use \\n for newline)")];

        let result = expand_voice_shortcuts("The price applies.", &voice_shortcuts);

        assert_eq!(result, "The $0.99 (use \\n for newline) applies.");
    }

    #[test]
    fn replacement_text_is_never_rescanned_by_other_shortcuts() {
        let voice_shortcuts = [shortcut("btw", "by the way"), shortcut("way", "Willow Ave")];
        let mut reversed_shortcuts = voice_shortcuts.to_vec();
        reversed_shortcuts.reverse();

        let result = expand_voice_shortcuts("btw take way home", &voice_shortcuts);
        let reversed = expand_voice_shortcuts("btw take way home", &reversed_shortcuts);

        assert_eq!(result, "by the way take Willow Ave home");
        assert_eq!(reversed, result);
    }

    #[test]
    fn longest_abbreviation_wins_regardless_of_creation_order() {
        let voice_shortcuts = [
            shortcut("sig", "Thanks, Anshuman"),
            shortcut("sig work", "Kind regards, Anshuman Mander"),
        ];

        assert_eq!(
            expand_voice_shortcuts("add sig work please", &voice_shortcuts),
            "add Kind regards, Anshuman Mander please"
        );
        assert_eq!(
            expand_voice_shortcuts("add sig please", &voice_shortcuts),
            "add Thanks, Anshuman please"
        );
    }

    #[test]
    fn expands_case_insensitively() {
        let voice_shortcuts = [shortcut("brb", "be right back")];

        let result = expand_voice_shortcuts("BRB in five.", &voice_shortcuts);

        assert_eq!(result, "be right back in five.");
    }

    #[test]
    fn a_shortcut_can_be_quoted_but_cannot_start_inside_a_contraction() {
        let shortcuts = [shortcut("re", "reply"), shortcut("s", "send")];
        assert_eq!(
            expand_voice_shortcuts("we're we’re 're' ‘re’ Sam's Sam’s re", &shortcuts),
            "we're we’re 'reply' ‘reply’ Sam's Sam’s reply"
        );
    }

    #[test]
    fn lowercase_expansion_preserves_the_original_match_boundaries() {
        let text = "İstanbul, i\u{307}stanbul! İstanbullu";
        for spelling in ["İstanbul", "i\u{307}stanbul"] {
            assert_eq!(
                expand_voice_shortcuts(text, &[shortcut(spelling, "city")]),
                "city, city! İstanbullu"
            );
            let spans = voice_shortcut_spans(text, [spelling]);
            assert_eq!(
                spans
                    .iter()
                    .map(|range| &text[range.clone()])
                    .collect::<Vec<_>>(),
                ["İstanbul", "i\u{307}stanbul"]
            );
        }
    }

    #[test]
    fn underscores_and_digits_are_token_characters_on_both_sides() {
        let voice_shortcuts = [shortcut("brb", "be right back")];

        assert_eq!(
            expand_voice_shortcuts("my_brb brb2 2brb brb_now (brb)", &voice_shortcuts),
            "my_brb brb2 2brb brb_now (be right back)"
        );
    }

    #[test]
    fn expands_at_text_boundaries_and_around_punctuation() {
        let voice_shortcuts = [shortcut("brb", "be right back")];

        assert_eq!(
            expand_voice_shortcuts("brb, then brb", &voice_shortcuts),
            "be right back, then be right back"
        );
    }

    #[test]
    fn duplicate_abbreviations_keep_the_first_replacement() {
        // The store rejects duplicates, but expansion must still be
        // deterministic if it ever receives them.
        let voice_shortcuts = [shortcut("sig", "first"), shortcut("SIG", "second")];

        assert_eq!(
            expand_voice_shortcuts("add sig", &voice_shortcuts),
            "add first"
        );
    }

    fn word(term: &str, misspellings: &[&str]) -> PersonalVocabularyEntry {
        PersonalVocabularyEntry::new(
            term,
            misspellings.iter().map(|alias| alias.to_string()).collect(),
            false,
        )
    }

    #[test]
    fn misspellings_become_the_saved_word_in_its_casing() {
        let vocabulary = [
            word("Sarah", &["sara", "sera"]),
            word("iPhone", &["eye phone"]),
        ];

        assert_eq!(
            correct_spellings("SERA and sara got an Eye Phone.", &vocabulary, &[]),
            "Sarah and Sarah got an iPhone."
        );
    }

    #[test]
    fn misspellings_match_whole_words_and_keep_what_surrounds_them() {
        let vocabulary = [word("Sarah", &["sera"])];

        assert_eq!(
            correct_spellings("serafina, sera's (sera) sera-led", &vocabulary, &[]),
            "serafina, Sarah's (Sarah) Sarah-led"
        );
    }

    #[test]
    fn the_longest_misspelling_wins() {
        let vocabulary = [word("Anshu", &["and shoe"]), word("Anshy", &["and she"])];

        assert_eq!(
            correct_spellings("thanks and she and shoe", &vocabulary, &[]),
            "thanks Anshy Anshu"
        );
        let vocabulary = [word("TalkMate", &["talk mate"]), word("Talkie", &["talk"])];
        assert_eq!(
            correct_spellings("talk mate or talk", &vocabulary, &[]),
            "TalkMate or Talkie"
        );
    }

    #[test]
    fn saved_words_take_their_own_capitals() {
        let vocabulary = [word("Anshy", &[]), word("iPhone", &[]), word("NASA", &[])];

        assert_eq!(
            correct_spellings("ANSHY's iphone, at nasa.", &vocabulary, &[]),
            "Anshy's iPhone, at NASA."
        );
    }

    #[test]
    fn multi_word_and_hyphenated_words_take_their_capitals() {
        let vocabulary = [word("Will Smith", &[]), word("Wi-Fi", &[])];

        assert_eq!(
            correct_spellings("will smith fixed the wi-fi", &vocabulary, &[]),
            "Will Smith fixed the Wi-Fi"
        );
    }

    #[test]
    fn plain_common_words_keep_the_heard_capitals() {
        let vocabulary = [word("Will", &[]), word("Apple", &[])];

        assert_eq!(
            correct_spellings("it will work, apple pie", &vocabulary, &[]),
            "it will work, apple pie"
        );
    }

    #[test]
    fn words_without_misspellings_leave_the_text_unchanged() {
        assert_eq!(
            correct_spellings("sara said hi", &[word("Sarah", &[])], &[]),
            "sara said hi"
        );
    }

    #[test]
    fn contractions_stay_whole_but_possessives_take_the_word() {
        let vocabulary = [word("Dawn", &["don"])];

        assert_eq!(
            correct_spellings("don't ask don’s don", &vocabulary, &[]),
            "don't ask Dawn’s Dawn"
        );
    }

    #[test]
    fn misspellings_never_eat_into_voice_shortcuts() {
        let vocabulary = [word("TalkMate", &["talk mate"]), word("Barb", &["brb"])];
        let voice_shortcuts = [
            shortcut("talk mate link", "https://gettalkmate.com"),
            shortcut("brb", "be right back"),
        ];

        let corrected = correct_spellings(
            "talk mate link, brb, talk mate",
            &vocabulary,
            &voice_shortcuts,
        );

        assert_eq!(corrected, "talk mate link, brb, TalkMate");
        assert_eq!(
            expand_voice_shortcuts(&corrected, &voice_shortcuts),
            "https://gettalkmate.com, be right back, TalkMate"
        );
    }

    #[test]
    fn a_misspelling_that_is_also_a_saved_word_is_skipped() {
        let vocabulary = [word("Sarah", &["sara", "sera"]), word("Sara", &[])];

        assert_eq!(
            correct_spellings("Sara and sera", &vocabulary, &[]),
            "Sara and Sarah"
        );
    }

    #[test]
    fn shortcut_misspellings_become_the_abbreviation_and_expand() {
        let mut linkedin = shortcut("my LinkedIn", "linkedin.com/in/anshy");
        linkedin.aliases = vec!["my linkdin".into(), "my linked in".into()];
        let voice_shortcuts = [linkedin];

        let corrected = correct_spellings(
            "Here is my linkdin and My Linked In.",
            &[],
            &voice_shortcuts,
        );

        assert_eq!(
            expand_voice_shortcuts(&corrected, &voice_shortcuts),
            "Here is linkedin.com/in/anshy and linkedin.com/in/anshy."
        );
    }

    #[test]
    fn letters_that_lowercase_unusually_still_match() {
        for (saved, heard) in [
            // The last sigma of a word lowercases to its own letter.
            ("ΟΔΟΣ", "οδος"),
            ("οδος", "ΟΔΟΣ"),
            ("ΣΑΣ ΣΑ", "σας σα"),
            // "İ" lowercases to two characters.
            ("İstanbul", "i\u{307}stanbul"),
            ("i\u{307}stanbul", "İSTANBUL"),
            ("STRAẞE", "straße"),
            ("CAFE\u{301}", "cafe\u{301}"),
            ("नम्र", "नम्र"),
        ] {
            assert_eq!(
                expand_voice_shortcuts(&format!("a {heard} b"), &[shortcut(saved, "X")]),
                "a X b",
                "{saved} {heard}"
            );
        }
        for (saved, heard) in [("οδος", "οδοσ"), ("Istanbul", "İstanbul"), ("ß", "ss")] {
            assert_eq!(
                expand_voice_shortcuts(heard, &[shortcut(saved, "X")]),
                heard,
                "{saved} {heard}"
            );
        }
    }
}
