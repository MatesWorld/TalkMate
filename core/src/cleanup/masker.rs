//! Hides Personal Vocabulary terms from the cleanup model behind serial-style
//! IDs, then restores each exactly as dictated. The model cannot rewrite a
//! word it never sees, and casing stops depending on the model at all: the
//! transcript already carries each word's saved casing where it applies
//! (`correct_spellings`), and keeps a plain word ("will" beside a saved
//! "Will") as heard. Measured against the shipped GGUF: uppercase
//! consonant+digit IDs survived every sentence position verbatim, while bare
//! terms came back with unstable casing.

use std::cmp::Reverse;
use std::ops::Range;

use crate::formatter::TextInsertionFormatter;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Insertion {
    /// What the ID restores to: the term as it was dictated.
    pub term: String,
    pub id: String,
    /// Occurrences replaced, which is also the most times the ID may appear
    /// in the model's output.
    pub count: usize,
    /// A lowercase spelling of a capitalized saved word ("will" for "Will").
    /// The model never sees it, so it cannot capitalize it where its edits
    /// make it open a sentence; restore does that instead.
    pub sentence_start_capital: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Masked {
    pub text: String,
    pub insertions: Vec<Insertion>,
}

pub struct VocabularyMasker;

/// Every masking ID starts with this; see [`VocabularyMasker::mask`].
const ID_PREFIX: &str = "ZQ48";

impl VocabularyMasker {
    /// IDs are `ZQ48` plus a per-term counter: distinct by construction inside
    /// one dictation, unpronounceable so no spoken English becomes one, and
    /// discarded when the dictation finishes. Every occurrence of a term shares
    /// its ID — they all restore to the same string, and a shared ID lets the
    /// model delete a stuttered repeat without tripping the count check.
    ///
    /// Number-ending IDs are kept deliberately: a comparison with predictable
    /// letter-ending codes beside numbers (e.g. `Anshy 7`) showed no clear
    /// improvement with the shipped model, so the switch was not made. IDs
    /// stay deterministic, never random.
    pub fn mask(text: &str, vocabulary: &[String]) -> Masked {
        let mut masked = text.to_string();
        let mut insertions = Vec::new();
        // Longest term first, so a term nested inside another ("Talk" inside
        // "TalkMate") cannot mask a fragment of the longer match. Ties keep
        // vocabulary order, so the ID a term gets never depends on the run.
        let mut relevant = relevant_vocabulary(text, vocabulary);
        relevant.retain(|term| !super::policy::corrected_term(text, term, None));
        let mut order: Vec<usize> = (0..relevant.len()).collect();
        order.sort_by_key(|&index| (Reverse(relevant[index].chars().count()), index));

        let mut masked_term_index: Vec<bool> = vec![false; relevant.len()];
        // Every term takes at least one number, so a term's IDs never depend
        // on whether an earlier term masked.
        let mut next_id = 1;
        for &index in order.iter() {
            let term = &relevant[index];
            let ranges = whole_token_ranges(&masked, term);
            // A plain term inside a symbol-joined token (`Anshy` in
            // `email@anshy`) must not split the token: partial masking would
            // leave `email@` visible to the model. Fall through to
            // whole-token protection instead. Merely punctuation-attached
            // matches (`Anshy!`, `(brb)`) still mask partially.
            let mut surfaces: Vec<String> = Vec::new();
            if !ranges
                .iter()
                .any(|range| match_needs_whole_token(&masked, range, term))
            {
                for range in &ranges {
                    let surface = &masked[range.clone()];
                    if !surfaces.iter().any(|kept| kept == surface) {
                        surfaces.push(surface.to_string());
                    }
                }
            }
            let first_id = next_id;
            next_id += surfaces.len().max(1);
            // Each spelling gets its own ID and comes back exactly as dictated.
            // The transcript already carries the saved casing wherever it
            // applies, so a saved "Will" stays a name and "will" stays a verb.
            masked_term_index[index] = !surfaces.is_empty();
            for (offset, surface) in surfaces.into_iter().enumerate() {
                let id = format!("{ID_PREFIX}{:02}", first_id + offset);
                let ranges: Vec<Range<usize>> = whole_token_ranges(&masked, term)
                    .into_iter()
                    .filter(|range| masked[range.clone()] == surface)
                    .collect();
                let count = ranges.len();
                let replaced = replace_ranges(&masked, &ranges, &id);
                // Masking commits only when the ID is provably restorable, else
                // the term falls through to joined-token protection below. Two
                // independent preconditions: the ID must not already occur in
                // the text (a literal `zq48xx` the user somehow dictated must
                // never be rewritten into a vocabulary term), and every
                // replacement must stand alone as a whole token. Checked
                // separately so one cannot pad over the other.
                if !whole_token_ranges(&masked, &id).is_empty()
                    || whole_token_ranges(&replaced, &id).len() != count
                {
                    masked_term_index[index] = false;
                    continue;
                }
                masked = replaced;
                insertions.push(Insertion {
                    sentence_start_capital: starts_lowercase(&surface)
                        && term.chars().next().is_some_and(char::is_uppercase),
                    term: surface,
                    id,
                    count,
                });
            }
        }
        // Joined-token fallback: a term that matched but could not be masked
        // safely because it sits flush against nearby text (e.g. `@anshy` in
        // `hi@anshy`, `C++` in `C++17`) protects the smallest complete
        // whitespace-delimited token instead, restored verbatim. Pure
        // letter-buried matches ("cat" in "concatenate", "brb" in "my_brb")
        // are ignored: they are different identifiers, not joined terms.
        for &index in order.iter() {
            if masked_term_index[index] {
                continue;
            }
            let term = &relevant[index];
            // Group by exact surface so differently-cased tokens each restore
            // to exactly what was dictated.
            let mut surfaces: Vec<String> = whole_token_ranges(&masked, term)
                .into_iter()
                .map(|range| {
                    let (start, end) = token_range_around(&masked, range.start, range.end);
                    masked[start..end].to_string()
                })
                .filter(|token| {
                    token_contains_joining_symbol(token)
                        && !token.to_uppercase().contains(ID_PREFIX)
                })
                .collect();
            surfaces.sort();
            surfaces.dedup();
            for surface in surfaces {
                let id = format!("{ID_PREFIX}{:02}", next_id);
                next_id += 1;
                // Found again for each surface: masking the one before moved
                // everything after it.
                let surface_ranges: Vec<Range<usize>> = whole_token_ranges(&masked, &surface)
                    .into_iter()
                    .filter(|range| masked[range.clone()] == surface)
                    .collect();
                if surface_ranges.is_empty() {
                    continue;
                }
                if !whole_token_ranges(&masked, &id).is_empty() {
                    continue;
                }
                let count = surface_ranges.len();
                let replaced = replace_ranges(&masked, &surface_ranges, &id);
                if whole_token_ranges(&replaced, &id).len() != count {
                    continue;
                }
                masked = replaced;
                insertions.push(Insertion {
                    term: surface,
                    id,
                    count,
                    sentence_start_capital: false,
                });
            }
        }
        Masked {
            text: masked,
            insertions,
        }
    }

    /// Puts the vocabulary terms back, or `None` when the output cannot be
    /// trusted. Fewer IDs than inserted is legitimate — cleanup deletes
    /// stuttered repeats and resolves self-corrections — but zero means the
    /// term was dropped, and more means the model invented copies, so the
    /// caller falls back to the transcript. The match is a case-insensitive
    /// whole token, so a mangled or split ID is never restored into the wrong
    /// place; any trace of an ID left behind after restoring (fused to a word
    /// as in `XZQ4802`, or split as in `ZQ48 02`) means the output cannot be
    /// trusted. `preceding` is the document text before `output`, empty when
    /// the output stands alone.
    pub fn restore(output: &str, insertions: &[Insertion], preceding: &str) -> Option<String> {
        let mut restored = output.to_string();
        for insertion in insertions {
            let ranges = whole_token_ranges(&restored, &insertion.id);
            if ranges.is_empty() || ranges.len() > insertion.count {
                return None;
            }
            let mut out = String::with_capacity(restored.len());
            let mut cursor = 0;
            for range in ranges {
                out.push_str(&restored[cursor..range.start]);
                if insertion.sentence_start_capital
                    && opens_sentence(preceding, &restored[..range.start])
                {
                    let mut letters = insertion.term.chars();
                    out.extend(letters.next().into_iter().flat_map(char::to_uppercase));
                    out.push_str(letters.as_str());
                } else {
                    out.push_str(&insertion.term);
                }
                cursor = range.end;
            }
            out.push_str(&restored[cursor..]);
            restored = out;
        }
        let compact: String = restored
            .chars()
            .filter(|character| character.is_alphanumeric())
            .flat_map(char::to_uppercase)
            .collect();
        (insertions.is_empty() || !compact.contains(ID_PREFIX)).then_some(restored)
    }
}

/// The vocabulary terms actually present in `text`: trimmed, de-duplicated
/// case-insensitively (first entry wins), in vocabulary order.
pub fn relevant_vocabulary(text: &str, vocabulary: &[String]) -> Vec<String> {
    let mut relevant: Vec<String> = Vec::new();
    for term in vocabulary {
        let term = term.trim();
        if term.is_empty() {
            continue;
        }
        let duplicate = relevant
            .iter()
            .any(|kept| kept.to_lowercase() == term.to_lowercase());
        if !duplicate && contains_term(text, term) {
            relevant.push(term.to_string());
        }
    }
    relevant
}

/// Case-insensitive whole-token presence: no letter or digit may touch either
/// end of the match, so a term buried inside another word does not count.
pub fn contains_term(text: &str, term: &str) -> bool {
    !whole_token_ranges(text, term).is_empty()
}

/// A name from a window earns protection only after recognition wrote
/// that exact name. Seeing "Will" must not turn "will" into a name.
pub fn heard_spelling(text: &str, term: &str) -> bool {
    text.contains(term)
        && whole_token_ranges(text, term).into_iter().any(|range| {
            &text[range.clone()] == term
                && (!crate::vocabulary::is_common_word(term)
                    || !crate::vocabulary::starts_sentence(&text[..range.start]))
        })
}

#[test]
fn ordinary_sentence_starters_are_not_evidence_of_a_name() {
    assert!(!heard_spelling("Will it work?", "Will"));
    assert!(!heard_spelling("Thanks. Mark it done.", "Mark"));
    assert!(heard_spelling("Ask Mark about it.", "Mark"));
    assert!(heard_spelling("Priyanka replied.", "Priyanka"));
}

/// Byte ranges of the non-overlapping, left-to-right, case-insensitive
/// whole-token occurrences of `term` in `text`. A boundary is required only on
/// an end where the term itself is alphanumeric, so a symbol-edged term
/// ("@anshy") may sit flush against a word on that side — the same shape as
/// the reference `(?<![\p{L}\p{N}])term(?![\p{L}\p{N}])` regex, done as a
/// manual scan because the `regex` crate has no lookaround.
pub(super) fn whole_token_ranges(text: &str, term: &str) -> Vec<Range<usize>> {
    let term_chars: Vec<char> = term.chars().collect();
    if term_chars.is_empty() {
        return Vec::new();
    }
    let text_chars: Vec<(usize, char)> = text.char_indices().collect();
    let needs_leading = term_chars[0].is_alphanumeric();
    let needs_trailing = term_chars[term_chars.len() - 1].is_alphanumeric();

    let mut ranges = Vec::new();
    let mut i = 0;
    while i + term_chars.len() <= text_chars.len() {
        let matched = term_chars
            .iter()
            .enumerate()
            .all(|(k, &tc)| chars_eq_ignore_case(text_chars[i + k].1, tc));
        if matched {
            let end = i + term_chars.len();
            // Underscores count as word characters to match Voice Shortcut
            // expansion: `brb` in `my_brb` is a different identifier.
            let leading_ok = !needs_leading || i == 0 || (!is_word_char(text_chars[i - 1].1));
            let trailing_ok =
                !needs_trailing || end == text_chars.len() || (!is_word_char(text_chars[end].1));
            if leading_ok && trailing_ok {
                let start_byte = text_chars[i].0;
                let end_byte = text_chars.get(end).map_or(text.len(), |&(byte, _)| byte);
                ranges.push(start_byte..end_byte);
                i = end;
                continue;
            }
        }
        i += 1;
    }
    ranges
}

fn chars_eq_ignore_case(a: char, b: char) -> bool {
    a == b || a.to_lowercase().eq(b.to_lowercase())
}

fn is_word_char(c: char) -> bool {
    c.is_alphanumeric() || c == '_'
}

/// Smallest whitespace-delimited token containing `start..end` (byte
/// indices). Used when a term sits flush against nearby text.
fn token_range_around(text: &str, start: usize, end: usize) -> (usize, usize) {
    let bytes = text.as_bytes();
    let mut token_start = start;
    while token_start > 0 && !bytes[token_start - 1].is_ascii_whitespace() {
        // Step back over UTF-8 continuation bytes to a char boundary.
        token_start -= 1;
        while token_start > 0 && !text.is_char_boundary(token_start) {
            token_start -= 1;
        }
    }
    let mut token_end = end;
    while token_end < bytes.len() && !bytes[token_end].is_ascii_whitespace() {
        token_end += 1;
        while token_end < bytes.len() && !text.is_char_boundary(token_end) {
            token_end += 1;
        }
    }
    // Non-ASCII whitespace (e.g. NBSP) also bounds tokens.
    let token: &str = &text[token_start..token_end];
    let leading_ws = token
        .char_indices()
        .take_while(|(_, c)| c.is_whitespace())
        .last()
        .map(|(i, c)| i + c.len_utf8());
    if let Some(offset) = leading_ws {
        token_start += offset;
    }
    let token: &str = &text[token_start..token_end];
    if let Some((offset, _)) = token.char_indices().find(|(_, c)| c.is_whitespace()) {
        token_end = token_start + offset;
    }
    (token_start, token_end)
}

/// True when the match sits inside a larger symbol-joined token whose core
/// is more than attached punctuation (`email@anshy` vs term `Anshy`).
/// Punctuation-attached matches (`Anshy!`, `(brb)`) return false so they
/// keep masking partially.
fn match_needs_whole_token(text: &str, range: &Range<usize>, term: &str) -> bool {
    let (start, end) = token_range_around(text, range.start, range.end);
    if start == range.start && end == range.end {
        return false;
    }
    let token = &text[start..end];
    if strip_attached_punct(token).to_lowercase() == term.trim().to_lowercase() {
        return false;
    }
    token_contains_joining_symbol(token)
}

/// Leading/trailing punctuation that merely attaches to a token, never a
/// joining symbol (`@`, `+`, `/`, …) which stays intact for the comparison.
fn strip_attached_punct(token: &str) -> &str {
    token.trim_matches([
        '.', ',', '!', '?', ';', ':', '…', '"', '“', '”', '\'', '‘', '’', '(', ')', '[', ']', '{',
        '}', '–', '—', '-',
    ])
}

/// True when the token joins parts with a real symbol (`@`, `+`, `.`, …).
/// Underscores count as word characters here to match Voice Shortcut
/// expansion, so `my_brb` stays a single identifier and is never protected.
/// (`$` is likewise excluded to avoid splitting template-like tokens; the
/// expander treats `$` as a boundary, but both paths verified safe.)
fn token_contains_joining_symbol(token: &str) -> bool {
    token
        .chars()
        .any(|c| !c.is_alphanumeric() && !c.is_whitespace() && c != '_' && c != '$')
}

/// `ranges` must be ascending and non-overlapping, which `whole_token_ranges`
/// guarantees.
fn starts_lowercase(text: &str) -> bool {
    text.chars().next().is_some_and(char::is_lowercase)
}

/// Whether a restored word opens a sentence: what comes before it, in the
/// output and then the document, ends a sentence or a line, ignoring opening
/// quotes and brackets.
fn opens_sentence(preceding: &str, output_before: &str) -> bool {
    let trim = |text: &str| -> String {
        text.trim_end_matches(|character: char| {
            (character.is_whitespace() && !matches!(character, '\n' | '\r'))
                || matches!(character, '(' | '[' | '{' | '"' | '“' | '‘')
        })
        .to_string()
    };
    let inside = trim(output_before);
    let before = if inside.is_empty() {
        trim(preceding)
    } else {
        inside
    };
    TextInsertionFormatter::is_clearly_sentence_start(&before)
}

fn replace_ranges(text: &str, ranges: &[Range<usize>], replacement: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut cursor = 0;
    for range in ranges {
        out.push_str(&text[cursor..range.start]);
        out.push_str(replacement);
        cursor = range.end;
    }
    out.push_str(&text[cursor..]);
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn vocab(terms: &[&str]) -> Vec<String> {
        terms.iter().map(|t| t.to_string()).collect()
    }

    #[test]
    fn masks_present_terms_and_restores_them_as_dictated() {
        let masked = VocabularyMasker::mask("i use TalkMate daily", &vocab(&["TalkMate"]));
        assert_eq!(masked.text, "i use ZQ4801 daily");
        assert_eq!(
            masked.insertions,
            vec![Insertion {
                term: "TalkMate".into(),
                id: "ZQ4801".into(),
                count: 1,
                sentence_start_capital: false,
            }]
        );
        assert_eq!(
            VocabularyMasker::restore("I use ZQ4801 daily.", &masked.insertions, ""),
            Some("I use TalkMate daily.".into())
        );
    }

    #[test]
    fn each_spelling_of_a_term_comes_back_as_dictated() {
        let masked = VocabularyMasker::mask("I will call Will", &vocab(&["Will"]));
        assert_eq!(masked.text, "I ZQ4801 call ZQ4802");
        assert_eq!(
            VocabularyMasker::restore("I ZQ4801 call ZQ4802.", &masked.insertions, ""),
            Some("I will call Will.".into())
        );
    }

    #[test]
    fn a_lowercase_spelling_takes_a_capital_where_it_opens_a_sentence() {
        let masked = VocabularyMasker::mask("um, will you come? I will.", &vocab(&["Will"]));
        assert_eq!(masked.text, "um, ZQ4801 you come? I ZQ4801.");
        let restore = |output: &str, preceding: &str| {
            VocabularyMasker::restore(output, &masked.insertions, preceding)
        };
        assert_eq!(
            restore("ZQ4801 you come? I ZQ4801.", ""),
            Some("Will you come? I will.".into())
        );
        assert_eq!(
            restore("I'm home. \"ZQ4801 you come?\"", ""),
            Some("I'm home. \"Will you come?\"".into())
        );
        assert_eq!(
            restore("ZQ4801 you come?", "Done.\n"),
            Some("Will you come?".into())
        );
        assert_eq!(
            restore("ZQ4801 you come?", "I wonder "),
            Some("will you come?".into())
        );

        // A word saved in lowercase keeps it everywhere.
        let masked = VocabularyMasker::mask("npm runs", &vocab(&["npm"]));
        assert_eq!(
            VocabularyMasker::restore("ZQ4801 runs.", &masked.insertions, ""),
            Some("npm runs.".into())
        );
    }

    #[test]
    fn ignores_terms_buried_inside_other_words() {
        let masked = VocabularyMasker::mask("please concatenate this", &vocab(&["cat"]));
        assert_eq!(masked.text, "please concatenate this");
        assert!(masked.insertions.is_empty());
    }

    #[test]
    fn all_occurrences_of_a_spelling_share_one_id() {
        let masked = VocabularyMasker::mask("TalkMate loves TalkMate", &vocab(&["TalkMate"]));
        assert_eq!(masked.text, "ZQ4801 loves ZQ4801");
        assert_eq!(masked.insertions[0].count, 2);
    }

    #[test]
    fn longest_term_masks_first_with_stable_ids() {
        let masked = VocabularyMasker::mask("TalkMate and Talk", &vocab(&["Talk", "TalkMate"]));
        // "TalkMate" wins the sort, so it takes ZQ4801 and "Talk" cannot mask a
        // fragment of it.
        assert_eq!(masked.text, "ZQ4801 and ZQ4802");
        assert_eq!(masked.insertions[0].term, "TalkMate");
        assert_eq!(masked.insertions[1].term, "Talk");
    }

    #[test]
    fn refuses_to_mask_when_the_id_already_occurs_in_the_text() {
        let masked = VocabularyMasker::mask("zq4801 says hello", &vocab(&["hello"]));
        assert_eq!(masked.text, "zq4801 says hello");
        assert!(masked.insertions.is_empty());
    }

    #[test]
    fn symbol_edged_term_flush_against_a_word_protects_the_whole_token() {
        // "@anshy" in "hi@anshy" cannot mask alone (its ID would fuse into
        // "hiZQ4801"), so the smallest complete token is protected instead.
        let masked = VocabularyMasker::mask("say hi@anshy now", &vocab(&["@anshy"]));
        assert_eq!(masked.text, "say ZQ4802 now");
        assert_eq!(masked.insertions[0].term, "hi@anshy");
        assert_eq!(
            VocabularyMasker::restore("say ZQ4802 now", &masked.insertions, ""),
            Some("say hi@anshy now".into())
        );
    }

    #[test]
    fn joined_tokens_restore_exactly() {
        // Symbol-joined terms protect the whole token verbatim, whether the
        // vocab entry itself is symbol-edged (`@anshy`) or plain (`Anshy`
        // in `email@anshy`, `C++` in `C++17`).
        for (text, term, token) in [
            ("email me at hi@anshy today", "@anshy", "hi@anshy"),
            ("email me at email@anshy today", "Anshy", "email@anshy"),
            ("compile with C++17 today", "C++", "C++17"),
        ] {
            let masked = VocabularyMasker::mask(text, &vocab(&[term]));
            assert!(
                masked.text.contains("ZQ48"),
                "expected {text} with term {term} to be masked, got {}",
                masked.text
            );
            assert!(
                masked.insertions.iter().any(|i| i.term == token),
                "expected token {token} protected in {:?}",
                masked.insertions
            );
            let restored = VocabularyMasker::restore(&masked.text, &masked.insertions, "").unwrap();
            assert!(restored.contains(token), "restore lost {token}: {restored}");
        }
    }

    #[test]
    fn every_joined_token_of_a_term_is_protected() {
        // Masking the first token moves the second; both must still mask,
        // also around letters that take more than one byte.
        let text = "sag hi@anshy für yo@anshy की jetzt";
        let masked = VocabularyMasker::mask(text, &vocab(&["@anshy"]));
        assert_eq!(masked.text, "sag ZQ4802 für ZQ4803 की jetzt");
        assert_eq!(
            VocabularyMasker::restore(&masked.text, &masked.insertions, ""),
            Some(text.into())
        );
    }

    #[test]
    fn punctuation_attached_terms_still_mask_partially() {
        // `Anshy!` and `(brb)` are the term plus attached punctuation, not
        // joined tokens: the term masks alone and the punctuation stays
        // visible to the model.
        let masked = VocabularyMasker::mask("go Anshy! now", &vocab(&["Anshy"]));
        assert_eq!(masked.text, "go ZQ4801! now");
        assert_eq!(
            VocabularyMasker::restore("go ZQ4801! now", &masked.insertions, ""),
            Some("go Anshy! now".into())
        );
        let masked = VocabularyMasker::mask("run (brb) now", &vocab(&["brb"]));
        assert_eq!(masked.text, "run (ZQ4801) now");
    }

    #[test]
    fn underscore_joined_identifiers_stay_unmasked() {
        // `my_brb` is a different identifier, not a joined `brb` trigger.
        let masked = VocabularyMasker::mask("run my_brb now", &vocab(&["brb"]));
        assert_eq!(masked.text, "run my_brb now");
        assert!(masked.insertions.is_empty());
    }

    #[test]
    fn placeholder_ids_stay_usable_beside_numbers() {
        // `Anshy 7`: the number-ending ID must survive beside a digit and
        // restore exactly. Letter-ending codes showed no clear improvement
        // with the shipped model, so number-ending IDs are kept.
        let masked = VocabularyMasker::mask("Anshy 7 wins", &vocab(&["Anshy"]));
        assert_eq!(masked.text, "ZQ4801 7 wins");
        assert_eq!(
            VocabularyMasker::restore("ZQ4801 7 wins", &masked.insertions, ""),
            Some("Anshy 7 wins".into())
        );
    }

    #[test]
    fn symbol_edged_term_standing_alone_still_masks() {
        let masked = VocabularyMasker::mask("ping @anshy today", &vocab(&["@anshy"]));
        assert_eq!(masked.text, "ping ZQ4801 today");
        assert_eq!(masked.insertions[0].count, 1);
    }

    #[test]
    fn restore_refuses_a_dropped_id() {
        let insertions = vec![Insertion {
            term: "TalkMate".into(),
            id: "ZQ4801".into(),
            count: 1,
            sentence_start_capital: false,
        }];
        assert_eq!(
            VocabularyMasker::restore("nothing left", &insertions, ""),
            None
        );
    }

    #[test]
    fn restore_refuses_invented_ids_but_allows_fewer() {
        let insertions = vec![Insertion {
            term: "TalkMate".into(),
            id: "ZQ4801".into(),
            count: 2,
            sentence_start_capital: false,
        }];
        // Two inserted, one back: a deleted stutter, fine.
        assert_eq!(
            VocabularyMasker::restore("Only ZQ4801 remains.", &insertions, ""),
            Some("Only TalkMate remains.".into())
        );
        // Two inserted, three back: the model invented a copy.
        assert_eq!(
            VocabularyMasker::restore("ZQ4801 ZQ4801 ZQ4801", &insertions, ""),
            None
        );
    }

    #[test]
    fn restore_ignores_a_fused_id_and_reads_it_as_missing() {
        let insertions = vec![Insertion {
            term: "TalkMate".into(),
            id: "ZQ4801".into(),
            count: 1,
            sentence_start_capital: false,
        }];
        assert_eq!(
            VocabularyMasker::restore("wordZQ4801", &insertions, ""),
            None
        );
    }

    #[test]
    fn restore_refuses_a_fused_id_beside_a_restorable_one() {
        // "the good X skill … Claude skill": the model fused "X" onto one
        // `skill` ID. The intact copy restoring must not let the fused one
        // reach the document.
        let masked = VocabularyMasker::mask(
            "the good X skill whereas Claude skill cannot",
            &vocab(&["Claude", "skill"]),
        );
        assert_eq!(
            masked.text,
            "the good X ZQ4802 whereas ZQ4801 ZQ4802 cannot"
        );
        assert_eq!(
            VocabularyMasker::restore(
                "The good XZQ4802, whereas ZQ4801 ZQ4802 cannot.",
                &masked.insertions,
                ""
            ),
            None
        );
        for split in ["ZQ48 02", "zq-4802", "Z Q 4802"] {
            assert_eq!(
                VocabularyMasker::restore(
                    &format!("The good X {split}, whereas ZQ4801 ZQ4802 cannot."),
                    &masked.insertions,
                    ""
                ),
                None,
                "{split}"
            );
        }
    }

    #[test]
    fn relevant_vocabulary_trims_dedupes_and_filters_by_presence() {
        let relevant = relevant_vocabulary(
            "talkmate is here",
            &vocab(&[" TalkMate ", "talkmate", "absent"]),
        );
        assert_eq!(relevant, vec!["TalkMate".to_string()]);
    }
}
