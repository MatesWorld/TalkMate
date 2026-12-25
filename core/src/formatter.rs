use std::collections::HashSet;

use crate::FocusedTextContext;

pub struct TextInsertionFormatter;

impl TextInsertionFormatter {
    /// Mechanical joining only: spacing and deduplication of punctuation
    /// already beside the cursor. Never recases the model's wording and never
    /// edits text already in the focused field. A field whose text can't be
    /// read is treated as empty.
    pub fn prepare(text: &str, context: Option<&FocusedTextContext>) -> String {
        let (before, after) = context.map_or(("", ""), |context| {
            (
                context.text_before_cursor.as_str(),
                context.text_after_cursor.as_str(),
            )
        });
        let mut prepared = remove_conflicting_terminal_punctuation(
            &remove_space_before_terminal_punctuation(text),
            before,
            after,
        );

        if should_add_leading_space(before, &prepared) {
            prepared.insert(0, ' ');
        }
        if should_add_trailing_space(&prepared, after, before) {
            prepared.push(' ');
        }
        prepared
    }

    pub fn is_clearly_sentence_start(text_before_cursor: &str) -> bool {
        for character in text_before_cursor.chars().rev() {
            if character == '\n' || character == '\r' {
                return true;
            }
            if character.is_whitespace() {
                continue;
            }
            return is_sentence_ending(character);
        }
        true
    }
}

fn should_add_leading_space(before: &str, insertion: &str) -> bool {
    let Some(previous) = before.chars().next_back() else {
        return false;
    };
    let Some(first) = insertion.chars().next() else {
        return false;
    };
    if previous.is_whitespace() || first.is_whitespace() || is_leading_punctuation(first) {
        return false;
    }
    let earlier = &before[..before.len() - previous.len_utf8()];
    if let Some(role) = quote_role(previous, earlier) {
        return role == QuoteRole::Closing;
    }
    // A straight apostrophe after a letter ends a word ("the teachers'");
    // anywhere else it opens a quote.
    if previous == '\'' {
        return earlier
            .chars()
            .next_back()
            .is_some_and(char::is_alphanumeric);
    }
    !is_opening(previous)
}

/// Every insertion ends in a space, ready for the next word. The exceptions
/// are a cursor already before a space, one before closing punctuation, which
/// stays against the last word, and an insertion ending in an opening bracket,
/// which stays against the next word.
fn should_add_trailing_space(insertion: &str, after: &str, before: &str) -> bool {
    let Some(last) = insertion.chars().next_back() else {
        return false;
    };
    if last.is_whitespace() || is_opening_bracket(last) {
        return false;
    }
    let Some(next) = after.chars().next() else {
        return true;
    };
    if next.is_whitespace() {
        // Line breaks, including the soft ones from Shift+Enter.
        return matches!(next, '\n' | '\r' | '\u{000B}' | '\u{2028}');
    }
    if let Some(role) = quote_role(next, before) {
        return role == QuoteRole::Opening;
    }
    !is_closing(next)
}

/// Drop terminal punctuation that collides with what already follows the
/// cursor: a sentence-ender meeting an existing sentence-ender, a period that
/// interrupts a continuing sentence, or a duplicated `,` `;` `:`. Deliberate
/// runs ("...", "?!") and paired characters (quotes, brackets) are never
/// touched.
fn remove_conflicting_terminal_punctuation(insertion: &str, before: &str, after: &str) -> String {
    let Some(last) = insertion.chars().next_back() else {
        return insertion.to_string();
    };
    let head = &insertion[..insertion.len() - last.len_utf8()];
    if head
        .chars()
        .next_back()
        .is_some_and(|previous| is_sentence_ending(previous) || previous == '…')
    {
        return insertion.to_string();
    }
    let next = first_same_line_non_space(after);
    let strip = match last {
        // An abbreviation's dot doubles as a following period ("p.m." +
        // "."), but stays before "?" or "!" ("etc.?").
        '.' => {
            next == Some('.')
                || (!ends_in_known_abbreviation(insertion)
                    && (next.is_some_and(is_sentence_ending)
                        || (is_clearly_mid_sentence(before) && has_same_line_continuation(after))))
        }
        '?' | '!' => next.is_some_and(is_sentence_ending),
        ',' | ';' | ':' => next == Some(last),
        _ => false,
    };
    if strip {
        head.to_string()
    } else {
        insertion.to_string()
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum QuoteRole {
    Opening,
    Closing,
}

fn quote_role(character: char, before: &str) -> Option<QuoteRole> {
    match character {
        '“' | '‘' => Some(QuoteRole::Opening),
        '”' | '’' => Some(QuoteRole::Closing),
        '"' => Some(
            if before.chars().filter(|character| *character == '"').count() % 2 == 0 {
                QuoteRole::Opening
            } else {
                QuoteRole::Closing
            },
        ),
        _ => None,
    }
}

fn remove_space_before_terminal_punctuation(insertion: &str) -> String {
    let Some(last) = insertion.chars().next_back() else {
        return insertion.to_string();
    };
    if !is_continuation_punctuation(last) {
        return insertion.to_string();
    }
    let head_end = insertion.len() - last.len_utf8();
    let head = &insertion[..head_end];
    let trimmed = head.trim_end_matches([' ', '\t']);
    if trimmed.len() == head.len() {
        insertion.to_string()
    } else {
        format!("{trimmed}{last}")
    }
}

fn first_same_line_non_space(text: &str) -> Option<char> {
    for character in text.chars() {
        if character == '\n' || character == '\r' {
            return None;
        }
        if !character.is_whitespace() {
            return Some(character);
        }
    }
    None
}

fn has_same_line_continuation(text: &str) -> bool {
    for character in text.chars() {
        if character == '\n' || character == '\r' {
            return false;
        }
        if character.is_whitespace() {
            continue;
        }
        return character.is_alphanumeric() || is_continuation_punctuation(character);
    }
    false
}

/// Whether the insertion's final period belongs to its last word: a listed
/// abbreviation ("etc.") or a dotted one ("p.m.", "e.g.", "U.S."). A domain
/// ("example.com.", "t.co.") ends in a longer part, so its period still ends
/// the sentence.
pub fn ends_in_known_abbreviation(insertion: &str) -> bool {
    let without_period = insertion.strip_suffix('.').unwrap_or(insertion);
    // Whole word, so an ordinal ("1st") or unit ("100ms") is not read as
    // "st" or "ms".
    let final_word: String = without_period
        .chars()
        .rev()
        .take_while(|character| character.is_alphanumeric())
        .collect::<Vec<_>>()
        .into_iter()
        .rev()
        .collect();
    if abbreviations().contains(final_word.to_lowercase().as_str()) {
        return true;
    }
    let token = without_period
        .rsplit(char::is_whitespace)
        .next()
        .unwrap_or_default()
        .trim_start_matches(|character: char| !character.is_alphanumeric());
    token.contains('.')
        && token
            .rsplit('.')
            .next()
            .is_some_and(|last| last.chars().count() == 1)
        && token.split('.').all(|part| {
            (1..=2).contains(&part.chars().count()) && part.chars().all(char::is_alphabetic)
        })
}

fn is_clearly_mid_sentence(before: &str) -> bool {
    let mut trailing_newline = false;
    for character in before.chars().rev() {
        if character.is_whitespace() {
            trailing_newline |= character == '\n' || character == '\r';
            continue;
        }
        if trailing_newline {
            return false;
        }
        return !is_sentence_ending(character) && !is_opening(character);
    }
    false
}

fn is_opening(character: char) -> bool {
    matches!(character, '(' | '[' | '{' | '"' | '\'' | '“' | '‘')
}

fn is_opening_bracket(character: char) -> bool {
    matches!(character, '(' | '[' | '{')
}

fn is_closing(character: char) -> bool {
    matches!(
        character,
        ')' | ']' | '}' | '.' | ',' | '!' | '?' | ':' | ';'
    )
}

fn is_leading_punctuation(character: char) -> bool {
    matches!(
        character,
        ')' | ']' | '}' | '.' | ',' | '!' | '?' | ':' | ';'
    )
}

fn is_continuation_punctuation(character: char) -> bool {
    matches!(character, '.' | ',' | '!' | '?' | ':' | ';')
}

fn is_sentence_ending(character: char) -> bool {
    matches!(character, '.' | '!' | '?')
}

fn abbreviations() -> HashSet<&'static str> {
    [
        "dr", "jr", "mr", "mrs", "ms", "prof", "sr", "st", "vs", "etc", "eg", "ie", "ave", "blvd",
        "rd", "dept", "fig", "approx",
    ]
    .into_iter()
    .collect()
}

/// Shared abbreviation check for sentence-boundary detection (cleanup
/// context windows) and period handling.
pub fn is_known_abbreviation(word: &str) -> bool {
    abbreviations().contains(word)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn context(before: &str, selected: &str, after: &str) -> FocusedTextContext {
        FocusedTextContext {
            text_before_cursor: before.into(),
            selected_text: selected.into(),
            text_after_cursor: after.into(),
        }
    }

    #[test]
    fn straight_apostrophe_ends_a_word_or_opens_a_quote() {
        for (before, expected) in [
            ("the teachers'", " lounge "),
            ("He said '", "lounge "),
            ("'", "lounge "),
        ] {
            assert_eq!(
                TextInsertionFormatter::prepare("lounge", Some(&context(before, "", ""))),
                expected,
                "{before}"
            );
        }
    }

    #[test]
    fn adds_only_required_boundary_whitespace() {
        assert_eq!(
            TextInsertionFormatter::prepare("there", Some(&context("Hello", "", "world"))),
            " there "
        );
    }

    #[test]
    fn leaves_a_space_for_typing_at_the_end_of_the_field() {
        for before in ["", "Earlier text. ", "Earlier text.\n"] {
            for text in [
                "Hello",
                "Hello.",
                "Really?",
                "Thanks!",
                "She said \"hello.\"",
            ] {
                assert_eq!(
                    TextInsertionFormatter::prepare(text, Some(&context(before, "", ""))),
                    format!("{text} ")
                );
            }
        }
        assert_eq!(
            TextInsertionFormatter::prepare("Replacement.", Some(&context("", "Old text", ""))),
            "Replacement. "
        );
    }

    #[test]
    fn ends_in_a_space_in_unreadable_fields_and_at_line_ends() {
        assert_eq!(TextInsertionFormatter::prepare("Hello.", None), "Hello. ");
        for after in ["\n", "\r\n", "\nNext line", "\u{000B}", "\u{2028}"] {
            assert_eq!(
                TextInsertionFormatter::prepare("Hello", Some(&context("", "", after))),
                "Hello "
            );
        }
    }

    #[test]
    fn ends_in_a_space_after_a_closing_quote_before_a_word() {
        assert_eq!(
            TextInsertionFormatter::prepare("\"Hello\"", Some(&context("", "", "world"))),
            "\"Hello\" "
        );
    }

    #[test]
    fn keeps_an_opening_bracket_against_the_next_word() {
        for text in ["see (", "see [", "see {"] {
            for after in ["", "world", "\n"] {
                assert_eq!(
                    TextInsertionFormatter::prepare(text, Some(&context("", "", after))),
                    text
                );
            }
            assert_eq!(TextInsertionFormatter::prepare(text, None), text);
        }
    }

    #[test]
    fn keeps_existing_whitespace_and_closing_punctuation() {
        for text in ["", "Hello ", "Hello\t", "Hello\n"] {
            assert_eq!(
                TextInsertionFormatter::prepare(text, Some(&context("", "", ""))),
                text
            );
        }
        for after in [" next", "\tnext", ")", ", next"] {
            assert_eq!(
                TextInsertionFormatter::prepare("Hello", Some(&context("", "", after))),
                "Hello"
            );
        }
    }

    #[test]
    fn keeps_pipeline_capitalization_mid_sentence() {
        // First-word casing is handled before insertion formatting.
        assert_eq!(
            TextInsertionFormatter::prepare("Going on?", Some(&context("What is ", "", ""))),
            "Going on? "
        );
        assert_eq!(
            TextInsertionFormatter::prepare("Name.", Some(&context("Hey what's your ", "", ""))),
            "Name. "
        );
    }

    #[test]
    fn removes_period_before_existing_sentence_text() {
        // The pipeline's casing stays; the conflicting period
        // is still dropped because the sentence continues after the cursor.
        assert_eq!(
            TextInsertionFormatter::prepare(
                "Are.",
                Some(&context("How", "", "you going, Martina?"))
            ),
            " Are "
        );
    }

    #[test]
    fn keeps_dotted_abbreviations_before_continuing_text() {
        for (before, text, after) in [
            ("Meet at ", "8 p.m.", " tomorrow."),
            ("Bring snacks, ", "e.g.", " chips and fruit."),
        ] {
            assert_eq!(
                TextInsertionFormatter::prepare(text, Some(&context(before, "", after))),
                text
            );
        }
        // A domain's final period still ends the sentence.
        for domain in ["example.com.", "t.co."] {
            assert_eq!(
                TextInsertionFormatter::prepare(
                    domain,
                    Some(&context("Send it to ", "", " today."))
                ),
                domain.trim_end_matches('.')
            );
        }
        // Before an existing period, the abbreviation's dot is the period;
        // before "?" or "!", it stays.
        for (text, after, expected) in [
            ("8 p.m.", ".", "8 p.m"),
            ("etc.", ".", "etc"),
            ("etc.", "?", "etc."),
        ] {
            assert_eq!(
                TextInsertionFormatter::prepare(text, Some(&context("Bring chips, ", "", after))),
                expected
            );
        }
    }

    #[test]
    fn removes_sentence_ender_meeting_an_existing_stop() {
        // Replacing "Panel" in "…for Panel?" with a cleanup result of
        // "paddle?" must not double the question mark.
        assert_eq!(
            TextInsertionFormatter::prepare(
                "paddle?",
                Some(&context("Okay, what do I need to do for ", "Panel", "?"))
            ),
            "paddle"
        );
        assert_eq!(
            TextInsertionFormatter::prepare("wait!", Some(&context("", "", "."))),
            "wait"
        );
    }

    #[test]
    fn dedupes_repeated_separators_but_keeps_deliberate_runs() {
        assert_eq!(
            TextInsertionFormatter::prepare("first,", Some(&context("", "", ", second"))),
            "first"
        );
        assert_eq!(
            TextInsertionFormatter::prepare("what?!", Some(&context("", "", "?"))),
            "what?!"
        );
        assert_eq!(
            TextInsertionFormatter::prepare("wait...", Some(&context("", "", "."))),
            "wait..."
        );
    }

    #[test]
    fn preserves_model_casing_without_vocabulary_exceptions() {
        let middle = context("Plug in the ", "", "");
        for text in [
            "USB stick.",
            "TalkMate settings.",
            "O'Brien tomorrow.",
            "Monday morning.",
        ] {
            assert_eq!(
                TextInsertionFormatter::prepare(text, Some(&middle)),
                format!("{text} ")
            );
        }
    }

    #[test]
    fn removes_stray_space_before_terminal_punctuation_without_context() {
        assert_eq!(
            TextInsertionFormatter::prepare("in terms .", None),
            "in terms. "
        );
        assert_eq!(
            TextInsertionFormatter::prepare("line \n.", None),
            "line \n. "
        );
    }
}
