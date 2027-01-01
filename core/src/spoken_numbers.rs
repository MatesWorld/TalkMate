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
use std::sync::LazyLock;

use regex::Regex;

use crate::hex;

const DIGITS: &[&str] = &[
    "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "oh",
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

/// Unicode decimal digits come in ordered sets of ten. Adjacent sets
/// (such as the mathematical digits) restart at zero every ten characters.
fn ascii_digit(c: char) -> char {
    static DECIMAL: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"\p{Nd}").unwrap());
    let decimal = |ch: char| DECIMAL.is_match(ch.encode_utf8(&mut [0; 4]));
    if c.is_ascii() || !decimal(c) {
        return c;
    }
    let mut start = c as u32;
    while char::from_u32(start - 1).is_some_and(decimal) {
        start -= 1;
    }
    char::from_digit((c as u32 - start) % 10, 10).unwrap()
}

/// A keypad takes even a single spoken digit. Keep digit groups as strings so
/// that leading zeros and long codes survive, and never apply prose spacing.
pub fn numeric_field(
    spoken: &str,
    delivered: &str,
    decimal_separator: Option<&str>,
) -> Option<String> {
    // Formatting or a cleaner can lose a leading zero or change "point"
    // to a grouping mark. Prefer the speech result, including for combined
    // providers. A Shortcut may supply a number when no number was spoken.
    let digits = keypad_digits(spoken, decimal_separator)?;
    if !digits.is_empty() {
        return Some(digits);
    }
    if spoken == delivered {
        return None;
    }
    keypad_digits(delivered, decimal_separator).filter(|s| !s.is_empty())
}

/// An empty string means no number. None means an unsafe conversion, so
/// even an apparently valid cleaned version should not be pasted.
fn keypad_digits(text: &str, decimal_separator: Option<&str>) -> Option<String> {
    // A comma followed by a space separates spoken items, not a fraction.
    static TOKEN: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"\p{L}+|[.,٫]?[0-9]+").unwrap());
    let text: String = text
        .chars()
        .map(ascii_digit)
        .map(|c| c.to_ascii_lowercase())
        .collect();
    // Keypads without a minus key must never turn a negative into a positive.
    static NEGATIVE: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(
            r"(?:^|[\s(:$€£])[-−－﹣]\s*[$€£]?\s*(?:[.,٫]?[0-9]|[a-z])|\b(?:negative|minus)\b",
        )
        .unwrap()
    });
    if NEGATIVE.is_match(&text) {
        return None;
    }
    // Give mixed cardinals ("one thousand 2 hundred") to the same grammar
    // as their spoken forms. Keep multi-digit runs intact, including zeros.
    let tokens: Vec<&str> = TOKEN
        .find_iter(&text)
        .map(|m| {
            let word = m.as_str();
            match word.as_bytes() {
                [d @ b'0'..=b'9'] => DIGITS[(d - b'0') as usize],
                _ => word,
            }
        })
        .collect();
    let cents =
        decimal_separator.is_some() && tokens.iter().any(|w| matches!(*w, "cent" | "cents"));
    let mut words = tokens.as_slice();
    let mut digits = String::new();
    let mut point = None;
    while let Some((&word, rest)) = words.split_first() {
        let mut count = 1;
        let next = rest.first().copied();
        if let Some(fraction) = word.strip_prefix(['.', ',', '٫']) {
            // In a US field 1,234 is grouped, but 1,25 can be a dictated
            // decimal from a recognizer using a different locale.
            if let Some(separator) = decimal_separator {
                let grouping = !word.starts_with(separator)
                    && fraction.len() == 3
                    && !digits.is_empty()
                    && digits != "0";
                if !grouping && point.replace(digits.len()).is_some() {
                    return None;
                }
            }
            digits.push_str(fraction);
        } else if cents && CURRENCIES.contains(&word) {
            if point.replace(digits.len()).is_some() {
                return None;
            }
        } else if cents && matches!(word, "cent" | "cents") {
            let at = *point.get_or_insert(0);
            match digits.len() - at {
                1 => digits.insert(at, '0'),
                2 => {}
                _ => return None,
            }
        } else if matches!(word, "point" | "dot" | "decimal" | "comma") {
            if word == "decimal" && next == Some("point") {
                count = 2;
            }
            if decimal_separator.is_some() && point.replace(digits.len()).is_some() {
                return None;
            }
        } else if matches!(word, "double" | "triple") {
            let repeats = if word == "double" { 2 } else { 3 };
            if let Some(group) = next.filter(|w| w.as_bytes()[0].is_ascii_digit()) {
                // Some providers join the following digits, as in "double 012".
                digits.push_str(&group[..1].repeat(repeats - 1));
            } else if let Some(digit) = next.filter(|w| kind(w) == Some(Kind::Digit)) {
                let digit = if digit == "oh" { "zero" } else { digit };
                digits.push_str(&hex::number(&[digit])?.repeat(repeats));
                count = 2;
            }
        } else if word == "oh" {
            // Ignore an interjection such as "oh no" outside a digit sequence.
            let repeated = matches!(next, Some("double" | "triple"))
                && rest.get(1).is_some_and(|word| is_number_token(word));
            if !digits.is_empty() || next.is_some_and(is_number_token) || repeated {
                digits.push('0');
            }
        } else if word == "zero" {
            digits.push('0');
        } else if is_number_token(word) {
            count = cardinal_length(words);
            if count == 1 && word.as_bytes()[0].is_ascii_digit() {
                digits.push_str(word);
            } else {
                let number = hex::number(&words[..count])?;
                if !number.bytes().all(|b| b.is_ascii_digit()) {
                    return None;
                }
                digits.push_str(&number);
                // "One hundred and 5" can come back partly written.
                let last = words[count - 1];
                let tail = count + usize::from(words.get(count) == Some(&"and"));
                if matches!(kind(last), Some(Kind::Scale | Kind::Ten))
                    && let Some(value) =
                        words.get(tail).filter(|s| s.as_bytes()[0].is_ascii_digit())
                {
                    let places = match last {
                        "hundred" => 2,
                        "thousand" => 3,
                        "million" => 6,
                        "billion" => 9,
                        _ => 1,
                    };
                    if value.len() > places || !number.ends_with(&"0".repeat(value.len())) {
                        return None;
                    }
                    digits.truncate(digits.len() - value.len());
                    digits.push_str(value);
                    count = tail + 1;
                }
            }
        }
        words = &words[count..];
    }
    if let (Some(at), Some(separator)) = (point, decimal_separator)
        && at < digits.len()
    {
        digits.insert_str(at, separator);
        if at == 0 {
            digits.insert(0, '0');
        }
    }
    Some(digits)
}

fn is_number_token(word: &str) -> bool {
    word.as_bytes()[0].is_ascii_digit() || kind(word).is_some()
}

/// Only join words that build a cardinal. "Twenty three four" is 23
/// followed by 4, and "one two" is always two separate digits.
fn cardinal_length(words: &[&str]) -> usize {
    let mut end = 1;
    while let Some(&next) = words.get(end) {
        let previous = kind(words[end - 1]);
        match (previous, kind(next)) {
            (Some(Kind::Ten), Some(Kind::Digit)) if !matches!(next, "zero" | "oh") => {}
            (_, Some(Kind::Scale)) => {}
            (Some(Kind::Scale), Some(_)) if !matches!(next, "zero" | "oh") => {}
            (Some(Kind::Scale), None)
                if next == "and" && words.get(end + 1).and_then(|w| kind(w)).is_some() =>
            {
                end += 1
            }
            _ => break,
        }
        end += 1;
    }
    end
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
    use super::{apply, numeric_field};

    #[test]
    fn keypad_keeps_only_digits_in_spoken_order() {
        for (spoken, expected) in [
            ("1 2 3 4 5.", "12345"),
            ("٠١२３𝟜", "01234"),
            ("One, two, three, four, five!", "12345"),
            ("My code is zero oh 12-three, 04.", "0012304"),
            ("eight", "8"),
            ("five six", "56"),
            ("double zero triple 7", "00777"),
            ("double 012", "0012"),
            ("oh double four one two", "04412"),
            ("oh triple 7", "0777"),
            ("one hundred and twenty-three", "123"),
            ("2 hundred and five", "205"),
            ("one hundred and 5", "105"),
            ("one thousand 230", "1230"),
            ("one thousand 2 hundred", "1200"),
            ("twenty 5", "25"),
            ("twenty five forty two", "2542"),
            ("+61 (0) 412-345-678", "610412345678"),
            (
                "00001234567890123456789012345678901234567890",
                "00001234567890123456789012345678901234567890",
            ),
        ] {
            assert_eq!(
                numeric_field(spoken, spoken, None).as_deref(),
                Some(expected),
                "{spoken}"
            );
        }
        for spoken in ["", "No digits here.", "someone", "oh no", "…?"] {
            assert_eq!(numeric_field(spoken, spoken, None), None);
        }
    }

    #[test]
    fn keypad_preserves_speech_before_prose_formatting_and_cleanup() {
        for (speech, cleaned, expected) in [
            ("double zero one two", "double 012", "0012"),
            ("one point two three four", "1.234", "1,234"),
            ("zero one two", "12", "012"),
            ("my mobile", "0412 345 678", "0412345678"),
        ] {
            assert_eq!(
                numeric_field(speech, cleaned, Some(",")).as_deref(),
                Some(expected)
            );
        }
        for negative in [
            "-12.50",
            "−5",
            "－１２",
            "minus twelve point five",
            "negative one",
        ] {
            assert_eq!(numeric_field(negative, "12.50", Some(".")), None);
            assert_eq!(numeric_field(negative, "1250", None), None);
        }
    }

    #[test]
    fn decimal_keypad_keeps_one_local_separator() {
        for (spoken, separator, expected) in [
            ("12.50.", ",", "12,50"),
            ("forty two dollars and fifty cents", ".", "42.50"),
            ("2 dollars 5 cents", ",", "2,05"),
            ("five cents", ".", "0.05"),
            ("one point zero five", ".", "1.05"),
            ("point five", ",", "0,5"),
            ("0.125", ",", "0,125"),
            ("1, 2, 3.", ".", "123"),
            ("$1,234.50", ".", "1234.50"),
            ("1.234,56", ",", "1234,56"),
            ("twenty-three decimal point five", ".", "23.5"),
        ] {
            assert_eq!(
                numeric_field(spoken, spoken, Some(separator)).as_deref(),
                Some(expected),
                "{spoken}"
            );
        }
        assert_eq!(numeric_field("1.2.3", "123", Some(".")), None);
    }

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
