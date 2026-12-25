//! Spoken numbers written as digits, a part of Spoken Formatting: "twenty
//! five" becomes "25", "five dollars" "$5", "seven thirty pm" "7:30 pm".
//!
//! The grammar that writes a number is Hex's (`crate::hex::number`). In Hex
//! a model marks the words that are a number; TalkMate has no such model, so
//! the rules here find them: a run of English number words, with the
//! ordinal, currency, percent or clock word that ends it. A run the grammar
//! does not accept stays as heard.
//!
//! Number words that are often plain words stay words: one or two bare
//! digit words ("one", "two three"), a leading "hundred" or "million" ("a
//! hundred"), and a "one" before a number it does not join ("that one
//! twenty times").

use std::ops::Range;

use crate::hex;

const DIGITS: &[&str] = &[
    "zero", "oh", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine",
];
const TEENS: &[&str] = &[
    "ten",
    "eleven",
    "twelve",
    "thirteen",
    "fourteen",
    "fifteen",
    "sixteen",
    "seventeen",
    "eighteen",
    "nineteen",
];
const TENS: &[&str] = &[
    "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety",
];
const SCALES: &[&str] = &["hundred", "thousand", "million", "billion"];
/// The ordinals that follow a tens word: "twenty first".
const ORDINALS: &[&str] = &[
    "first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth",
];
const CURRENCIES: &[&str] = &["dollar", "dollars", "buck", "bucks", "euro", "euros"];
const CLOCK: &[&str] = &["am", "pm", "a.m", "p.m"];

#[derive(Clone, Copy, PartialEq)]
enum Kind {
    Digit,
    Teen,
    Ten,
    Scale,
}

fn kind(word: &str) -> Option<Kind> {
    [
        (DIGITS, Kind::Digit),
        (TEENS, Kind::Teen),
        (TENS, Kind::Ten),
        (SCALES, Kind::Scale),
    ]
    .into_iter()
    .find_map(|(words, kind)| words.contains(&word).then_some(kind))
}

/// One spoken word: a whitespace-separated token, or one part of a
/// hyphenated number ("twenty-five").
struct Piece<'a> {
    text: &'a str,
    /// Where it is in the transcript.
    range: Range<usize>,
    /// Lowercased, without the punctuation around it.
    word: String,
    /// Punctuation before or after it, or a line break before it, which
    /// ends a run of number words.
    opens: bool,
    closes: bool,
}

impl<'a> Piece<'a> {
    fn new(text: &'a str, start: usize) -> Self {
        let edge = |c: Option<char>| c.is_some_and(|c| !c.is_alphanumeric());
        Self {
            text,
            range: start..start + text.len(),
            word: text
                .trim_matches(|c: char| !c.is_alphanumeric())
                .to_lowercase(),
            opens: edge(text.chars().next()),
            closes: edge(text.chars().next_back()),
        }
    }
}

fn pieces(transcript: &str) -> Vec<Piece<'_>> {
    let mut pieces: Vec<Piece<'_>> = Vec::new();
    for token in transcript.split_whitespace() {
        let start = token.as_ptr() as usize - transcript.as_ptr() as usize;
        let before = pieces.last().map_or(0, |piece| piece.range.end);
        let new_line = transcript[before..start].contains('\n');
        let first = pieces.len();
        let mut parts = Vec::new();
        let mut at = start;
        for part in token.split('-') {
            parts.push(Piece::new(part, at));
            at += part.len() + 1;
        }
        let number =
            |piece: &Piece| kind(&piece.word).is_some() || ORDINALS.contains(&piece.word.as_str());
        if parts.len() > 1 && parts.iter().all(number) {
            pieces.extend(parts);
        } else {
            pieces.push(Piece::new(token, start));
        }
        pieces[first].opens |= new_line;
    }
    pieces
}

/// The pieces from `start` that make one number, as a count, or `None` when
/// the number words there stay words.
fn span(pieces: &[Piece<'_>], start: usize) -> Option<usize> {
    let word = |at: usize| pieces.get(at).map(|piece| piece.word.as_str());
    let kind_at = |at: usize| word(at).and_then(kind);
    // Whether the piece at `at` carries on the run that reached `at - 1`.
    let joins = |at: usize| at < pieces.len() && !pieces[at - 1].closes && !pieces[at].opens;

    let first = kind_at(start)?;
    if first == Kind::Scale || word(start) == Some("oh") {
        return None;
    }
    let mut end = start + 1;
    let mut fraction = false;
    while joins(end) {
        let next = kind_at(end + 1).filter(|_| joins(end + 1));
        match (word(end), kind_at(end)) {
            (_, Some(Kind::Digit)) => {}
            (_, Some(_)) if !fraction => {}
            (Some("and"), _)
                if !fraction && kind_at(end - 1) == Some(Kind::Scale) && next.is_some() => {}
            (Some("point"), _) if !fraction && next == Some(Kind::Digit) => fraction = true,
            _ => break,
        }
        end += 1;
    }
    let numbers = end;

    // The word that ends the number.
    let mut clock = false;
    if joins(end) {
        let ending = word(end).unwrap_or_default();
        if kind_at(end - 1) == Some(Kind::Ten) && ORDINALS.contains(&ending) {
            end += 1;
        } else if CURRENCIES.contains(&ending) {
            end += 1;
            end += cents(pieces, end).unwrap_or(0);
        } else if ending == "percent" || ending == "o'clock" {
            end += 1;
        } else if CLOCK.contains(&ending.trim_end_matches('.')) {
            clock = true;
            end += 1;
        }
    }

    let bare = end == numbers;
    let count = numbers - start;
    let digits_only = (start..numbers).all(|at| kind_at(at) == Some(Kind::Digit));
    if bare && digits_only && count <= 2 {
        return None;
    }
    // "one" before a number it does not join is the pronoun, not an hour.
    if !clock
        && word(start) == Some("one")
        && matches!(kind_at(start + 1), Some(Kind::Teen | Kind::Ten))
    {
        return None;
    }
    Some(end - start)
}

/// "and fifty cents" after a currency word, as a count of pieces.
fn cents(pieces: &[Piece<'_>], start: usize) -> Option<usize> {
    let word = |at: usize| pieces.get(at).map(|piece| piece.word.as_str());
    let mut end = start;
    if word(end) == Some("and") {
        end += 1;
    }
    let numbers = end;
    while matches!(
        word(end).and_then(kind),
        Some(Kind::Digit | Kind::Teen | Kind::Ten)
    ) {
        end += 1;
    }
    let joined =
        (start..=end).all(|at| at < pieces.len() && !pieces[at - 1].closes && !pieces[at].opens);
    (end > numbers && joined && matches!(word(end), Some("cent" | "cents")))
        .then_some(end + 1 - start)
}

/// `transcript` with its spoken numbers written as digits.
pub fn apply(transcript: &str) -> String {
    let pieces = pieces(transcript);
    let mut out = String::with_capacity(transcript.len());
    let mut copied = 0;
    let mut at = 0;
    while at < pieces.len() {
        let Some(count) = span(&pieces, at) else {
            at += 1;
            continue;
        };
        let run = &pieces[at..at + count];
        let words: Vec<&str> = run.iter().map(|piece| piece.text).collect();
        if let Some(written) = hex::number(&words) {
            out.push_str(&transcript[copied..run[0].range.start]);
            out.push_str(&written);
            copied = run[count - 1].range.end;
        }
        at += count;
    }
    out.push_str(&transcript[copied..]);
    out
}

#[cfg(test)]
mod tests {
    use super::apply;

    #[test]
    fn spoken_numbers_become_digits() {
        for (spoken, written) in [
            ("I have twenty five people", "I have 25 people"),
            ("Twenty-five people came.", "25 people came."),
            ("it costs five dollars.", "it costs $5."),
            ("forty two dollars and fifty cents", "$42.50"),
            ("about twenty percent, maybe", "about 20%, maybe"),
            ("three point five percent", "3.5%"),
            ("two hundred and fifty", "250"),
            ("call nine one one now", "call 911 now"),
            ("at seven thirty pm", "at 7:30 pm"),
            ("at five p.m. today", "at 5 pm. today"),
            ("the twenty first of May", "the 21st of May"),
            ("ten, eleven\ntwelve", "10, 11\n12"),
            ("(twenty)", "(20)"),
        ] {
            assert_eq!(apply(spoken), written, "{spoken}");
        }
    }

    #[test]
    fn number_words_that_are_plain_words_stay() {
        for text in [
            "I want one",
            "one or two of them",
            "this one five times",
            "a hundred times",
            "a million reasons",
            "oh no",
            "the first one, the second one",
            "one, two, three",
            "twenty twenty six",
            "my point five is this",
            "250 dollars",
            "",
        ] {
            assert_eq!(apply(text), text, "{text}");
        }
        // "one" is the pronoun here, never the hour of "1:20".
        assert_eq!(apply("that one twenty times"), "that one 20 times");
        assert_eq!(apply("that one twenty five times"), "that one 25 times");
        assert_eq!(apply("at one twenty five pm"), "at 1:25 pm");
    }
}
