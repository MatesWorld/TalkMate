use std::ops::Range;

use crate::recognition::{RecognitionTerm, MINIMUM_TERM_LENGTH};

#[derive(Debug)]
pub struct Candidate {
    /// The heard words in the transcript, without edge punctuation or a
    /// possessive the saved term lacks.
    pub bytes: Range<usize>,
    pub original: String,
    pub canonical: String,
    pub similarity: f32,
    /// `original` is exactly one of the term's saved misspellings.
    pub alias: bool,
}

/// What the transcript holds for the saved terms.
pub struct Found {
    /// Spans whose spelling is close to a saved term or alias. Text alone
    /// only proposes them; the caller decides which may replace.
    pub candidates: Vec<Candidate>,
    /// Spans heard exactly as a term is saved.
    pub exact: Vec<Range<usize>>,
}

pub fn find(base: &str, vocabulary: &[RecognitionTerm]) -> Found {
    let terms: Vec<Term> = vocabulary
        .iter()
        .filter(|term| term.text.chars().count() >= MINIMUM_TERM_LENGTH)
        .map(Term::new)
        .collect();
    let widest = terms.iter().map(|term| term.max_words).max().unwrap_or(0);
    let spans = spans(base, widest);
    let mut result = Vec::new();
    let mut exact = Vec::new();
    for term in &terms {
        for span in spans.iter().filter(|span| span.width <= term.max_words) {
            // A saved name's spelling does not replace its possessive suffix.
            let heard = match &span.owner {
                Some(owner) if !term.has_possessive => owner,
                _ => &span.whole,
            };
            if heard.text.is_empty() {
                continue;
            }
            if heard.text == term.text {
                exact.push(heard.bytes.clone());
                continue;
            }
            // Most spans are too different to fit, so they stop here.
            if !term.surfaces.iter().any(|surface| {
                letters_fit(&heard.chars, &heard.counts, surface)
                    || letters_fit(&heard.joined, &heard.joined_counts, surface)
            }) {
                continue;
            }
            if heard.lower != term.lower && span.width == 1 && is_stopword(&heard.lower) {
                continue;
            }
            // Joining a split name must not swallow a neighbour of a name
            // that was already recognised as one complete word.
            if span.width > 1
                && !term.surfaces.iter().any(|s| s.lower == heard.lower)
                && heard
                    .lower
                    .split_whitespace()
                    .any(|word| term.surfaces.iter().any(|s| s.lower == word))
            {
                continue;
            }
            let best = best_similarity(heard, &term.surfaces, span.width);
            if best == 0.0 {
                continue;
            }
            result.push(Candidate {
                bytes: heard.bytes.clone(),
                original: heard.text.to_string(),
                canonical: term.text.to_string(),
                similarity: best,
                alias: term.aliases.contains(&heard.lower),
            });
        }
    }
    result.sort_by_key(|candidate| candidate.bytes.start);
    Found {
        candidates: result,
        exact,
    }
}

/// The lowest bar any span must clear.
const LOWEST_BAR: f32 = 0.70;

/// The best score that clears its bar, or 0.
fn best_similarity(heard: &Heard, surfaces: &[Surface], width: usize) -> f32 {
    let mut best = 0.0_f32;
    for surface in surfaces {
        let mut score = similarity_of(&heard.chars, &surface.chars);
        // Recognition may split a brand into two or three words; ignore
        // those spaces when comparing spellings.
        if width > 1 && surface.words == 1 && surface.chars.len() >= if width == 2 { 4 } else { 8 }
        {
            score = score.max(similarity_of(&heard.joined, &surface.chars));
        }
        // Short names require 80% similarity; phrases and spans with
        // function words require 85%.
        let mut bar: f32 = if surface.chars.len() <= 5 {
            0.80
        } else {
            LOWEST_BAR
        };
        if width > 1 || surface.words > 1 || heard.has_stopword {
            bar = bar.max(0.85);
        }
        if score >= bar {
            best = best.max(score);
        }
    }
    best
}

/// A saved term, worked out once rather than for every span.
struct Term<'a> {
    text: &'a str,
    lower: String,
    has_possessive: bool,
    /// The term, then its aliases.
    surfaces: Vec<Surface>,
    aliases: Vec<String>,
    /// The widest span its surfaces can match: a long single word may be
    /// heard split in three.
    max_words: usize,
}

impl<'a> Term<'a> {
    fn new(term: &'a RecognitionTerm) -> Self {
        let lower = term.text.to_lowercase();
        let surfaces = || std::iter::once(&term.text).chain(term.aliases.iter());
        Self {
            text: &term.text,
            has_possessive: lower.ends_with("'s") || lower.ends_with("’s"),
            max_words: surfaces()
                .map(|surface| {
                    let count = surface.split_whitespace().count();
                    if count == 1 && surface.chars().count() >= 8 {
                        3
                    } else {
                        count + 1
                    }
                })
                .max()
                .unwrap_or(1)
                .min(8),
            surfaces: surfaces().map(|surface| Surface::new(surface)).collect(),
            aliases: term.aliases.iter().map(|a| a.to_lowercase()).collect(),
            lower,
        }
    }
}

/// One lowercased spelling of a term.
struct Surface {
    lower: String,
    chars: Vec<char>,
    counts: LetterCounts,
    words: usize,
}

impl Surface {
    fn new(text: &str) -> Self {
        let lower = text.to_lowercase();
        let chars: Vec<char> = lower.chars().collect();
        Self {
            counts: letter_counts(&chars),
            chars,
            words: lower.split_whitespace().count(),
            lower,
        }
    }
}

/// A run of heard words that could be a term, without edge punctuation.
struct Span<'a> {
    width: usize,
    whole: Heard<'a>,
    /// `whole` without a possessive, for terms that lack one.
    owner: Option<Heard<'a>>,
}

/// Heard words, worked out once rather than for every saved term.
struct Heard<'a> {
    bytes: Range<usize>,
    text: &'a str,
    lower: String,
    chars: Vec<char>,
    /// `chars` without the spaces between words.
    joined: Vec<char>,
    counts: LetterCounts,
    joined_counts: LetterCounts,
    has_stopword: bool,
}

impl<'a> Heard<'a> {
    fn new(base: &'a str, bytes: Range<usize>) -> Self {
        let text = &base[bytes.clone()];
        let lower = text.to_lowercase();
        let chars: Vec<char> = lower.chars().collect();
        let joined: Vec<char> = lower.split_whitespace().flat_map(str::chars).collect();
        Self {
            bytes,
            text,
            counts: letter_counts(&chars),
            joined_counts: letter_counts(&joined),
            chars,
            joined,
            has_stopword: lower.split_whitespace().any(is_stopword),
            lower,
        }
    }
}

/// Every run of up to `widest` words in `base`.
fn spans(base: &str, widest: usize) -> Vec<Span<'_>> {
    let words = words(base);
    let mut spans = Vec::new();
    for first in 0..words.len() {
        for width in 1..=widest.min(words.len() - first) {
            let span = words[first].start..words[first + width - 1].end;
            let phrase = &base[span.clone()];
            let core = phrase.trim_matches(|c: char| !c.is_alphanumeric());
            // Never consume interior punctuation across clauses or quotations.
            if core.chars().any(|c| {
                !c.is_alphanumeric() && !c.is_whitespace() && !matches!(c, '\'' | '’' | '-')
            }) {
                continue;
            }
            let start = span.start + phrase.len()
                - phrase
                    .trim_start_matches(|c: char| !c.is_alphanumeric())
                    .len();
            let owner = core
                .strip_suffix("'s")
                .or_else(|| core.strip_suffix("’s"))
                .map(|owner| Heard::new(base, start..start + owner.len()));
            spans.push(Span {
                width,
                whole: Heard::new(base, start..start + core.len()),
                owner,
            });
        }
    }
    spans
}

/// Highest-scoring nonoverlapping replacements, preserving original spacing
/// and punctuation. Equal-scoring competing terms leave the original untouched.
pub fn apply(base: &str, mut accepted: Vec<(Candidate, f32)>) -> String {
    accepted.sort_by(|(a, x), (b, y)| {
        y.total_cmp(x)
            .then(b.similarity.total_cmp(&a.similarity))
            .then(b.bytes.len().cmp(&a.bytes.len()))
    });
    let mut winners: Vec<&Candidate> = Vec::new();
    for (candidate, score) in &accepted {
        // A replacement must beat every other spelling for this span by
        // the margin, even when the leading spellings tie.
        if accepted.iter().any(|(other, other_score)| {
            other.bytes == candidate.bytes
                && other.canonical != candidate.canonical
                && score - other_score < 0.1
        }) {
            continue;
        }
        if !winners
            .iter()
            .any(|w| w.bytes.start < candidate.bytes.end && w.bytes.end > candidate.bytes.start)
        {
            winners.push(candidate);
        }
    }
    winners.sort_by_key(|w| w.bytes.start);
    let mut text = String::new();
    let mut position = 0;
    for word in winners {
        text.push_str(&base[position..word.bytes.start]);
        text.push_str(&word.canonical);
        position = word.bytes.end;
    }
    text.push_str(&base[position..]);
    text
}

/// Byte ranges of the whitespace-separated words of `text`.
fn words(text: &str) -> Vec<Range<usize>> {
    let mut words = Vec::new();
    let mut cursor = 0;
    for word in text.split_whitespace() {
        let start = cursor + text[cursor..].find(word).expect("word of text");
        cursor = start + word.len();
        words.push(start..cursor);
    }
    words
}

/// Function words that make multi-word spans risky to rewrite.
fn is_stopword(word: &str) -> bool {
    matches!(
        word,
        "a" | "an"
            | "the"
            | "and"
            | "or"
            | "to"
            | "of"
            | "in"
            | "on"
            | "for"
            | "with"
            | "is"
            | "it"
            | "that"
            | "this"
    )
}

/// One minus the character edit distance over the longer length, ignoring case.
#[cfg(test)]
fn similarity(a: &str, b: &str) -> f32 {
    let a: Vec<char> = a.to_lowercase().chars().collect();
    let b: Vec<char> = b.to_lowercase().chars().collect();
    similarity_of(&a, &b)
}

/// Whether spellings of these lengths can be close enough to clear
/// `LOWEST_BAR`: they differ by at least the difference in length.
fn lengths_fit(a: usize, b: usize) -> bool {
    let longest = a.max(b);
    longest == 0 || 1.0 - (longest - a.min(b)) as f32 / longest as f32 >= LOWEST_BAR
}

/// How often each letter occurs. Letters share a few slots, which can only
/// hide a difference between two spellings, never add one.
type LetterCounts = [u8; 32];

fn letter_counts(chars: &[char]) -> LetterCounts {
    let mut counts = [0_u8; 32];
    for &c in chars {
        let count = &mut counts[c as usize % 32];
        *count = count.saturating_add(1);
    }
    counts
}

/// Whether `lengths_fit`, and the letters could too, without working out the
/// edit distance. An insertion or deletion changes one count by one and a
/// substitution changes two, so the distance is at least half the difference.
fn letters_fit(heard: &[char], counts: &LetterCounts, surface: &Surface) -> bool {
    if !lengths_fit(heard.len(), surface.chars.len()) {
        return false;
    }
    let difference: usize = counts
        .iter()
        .zip(&surface.counts)
        .map(|(a, b)| usize::from(a.abs_diff(*b)))
        .sum();
    let longest = heard.len().max(surface.chars.len());
    longest == 0 || 1.0 - difference.div_ceil(2) as f32 / longest as f32 >= LOWEST_BAR
}

/// One minus the edit distance over the longer length.
fn similarity_of(a: &[char], b: &[char]) -> f32 {
    let longest = a.len().max(b.len());
    if longest == 0 {
        return 1.0;
    }
    // Long transcripts compare a great many spans, and most stop here.
    if !lengths_fit(a.len(), b.len()) {
        return 0.0;
    }
    let mut previous: Vec<usize> = (0..=b.len()).collect();
    let mut current = previous.clone();
    for (i, x) in a.iter().enumerate() {
        current[0] = i + 1;
        for (j, y) in b.iter().enumerate() {
            current[j + 1] = (previous[j] + usize::from(x != y))
                .min(previous[j + 1] + 1)
                .min(current[j] + 1);
        }
        std::mem::swap(&mut previous, &mut current);
    }
    1.0 - previous[b.len()] as f32 / longest as f32
}

#[cfg(test)]
mod tests {
    use super::*;

    fn candidates(base: &str, vocabulary: &[RecognitionTerm]) -> Vec<Candidate> {
        find(base, vocabulary).candidates
    }

    #[test]
    fn unfamiliar_name_is_only_a_candidate_and_spacing_survives() {
        let base = "  Hi, Anshi!";
        let found = candidates(base, &[RecognitionTerm::new("Anshy")]);
        assert_eq!(found.len(), 1);
        assert_eq!(apply(base, vec![]), base);
        assert_eq!(
            apply(base, found.into_iter().map(|c| (c, 1.0)).collect()),
            "  Hi, Anshy!"
        );
    }

    #[test]
    fn split_names_are_candidates_without_consuming_neighbours() {
        let vocabulary = [
            RecognitionTerm::new("TalkMate"),
            RecognitionTerm::new("FluidAudio"),
        ];
        for (base, term) in [("talk mat", "TalkMate"), ("flu id audio", "FluidAudio")] {
            assert!(candidates(base, &vocabulary)
                .iter()
                .any(|c| c.original == base && c.canonical == term));
        }
        for base in ["a TalkMate", "FluidAudio settings", "talk, mate"] {
            assert!(candidates(base, &vocabulary).is_empty(), "{base}");
        }
    }

    #[test]
    fn saved_casing_preserves_possessives() {
        for base in ["talkmate's bugs", "talkmate’s bugs"] {
            let found = candidates(base, &[RecognitionTerm::new("TalkMate")]);
            let actual = apply(base, found.into_iter().map(|c| (c, 1.0)).collect());
            assert_eq!(actual, base.replacen("talkmate", "TalkMate", 1));
        }
        for base in ["McDonald's", "mcdonald's", "MCDONALD'S"] {
            let found = candidates(base, &[RecognitionTerm::new("McDonald's")]);
            assert_eq!(
                apply(base, found.into_iter().map(|c| (c, 1.0)).collect()),
                "McDonald's"
            );
        }
    }

    #[test]
    fn exact_phrase_alias_takes_precedence_over_its_component_alias() {
        let vocabulary = [RecognitionTerm {
            aliases: vec!["talk".into(), "talk mate".into()],
            ..RecognitionTerm::new("TalkMate")
        }];
        assert!(candidates("talk mate", &vocabulary)
            .iter()
            .any(|c| c.original == "talk mate" && c.alias));
    }

    #[test]
    fn similarity_counts_character_edits() {
        assert_eq!(similarity("Anshi", "anshy"), 0.8);
        assert_eq!(similarity("", ""), 1.0);
        assert_eq!(similarity("café", "cafe"), 0.75);
    }

    #[test]
    fn the_letter_check_never_rejects_a_close_spelling() {
        // Small alphabets make close pairs common. "i̇" is what "İ"
        // lowercases to, and "A" shares a slot with "a".
        let alphabets = [
            "abcA",
            "i\u{307}ßs",
            "σςα\u{301}",
            "नम\u{94d}र",
            "👍é \u{200d}",
        ];
        let mut seed = 88_172_645_463_325_252_u64;
        let mut random = |below: usize| {
            seed ^= seed << 13;
            seed ^= seed >> 7;
            seed ^= seed << 17;
            (seed % below as u64) as usize
        };
        let (mut close, mut rejected) = (0, 0);
        for round in 0..20_000 {
            let letters: Vec<char> = alphabets[round % alphabets.len()].chars().collect();
            let heard: Vec<char> = (0..random(12))
                .map(|_| letters[random(letters.len())])
                .collect();
            let mut saved = heard.clone();
            for _ in 0..random(6) {
                let at = random(saved.len() + 1);
                match random(3) {
                    0 => saved.insert(at, letters[random(letters.len())]),
                    1 if at < saved.len() => drop(saved.remove(at)),
                    _ if at < saved.len() => saved[at] = letters[random(letters.len())],
                    _ => {}
                }
            }
            let surface = Surface {
                lower: String::new(),
                counts: letter_counts(&saved),
                chars: saved,
                words: 1,
            };
            let fits = letters_fit(&heard, &letter_counts(&heard), &surface);
            let score = similarity_of(&heard, &surface.chars);
            assert!(
                fits || score < LOWEST_BAR,
                "{heard:?} {:?} {score}",
                surface.chars
            );
            close += usize::from(score >= LOWEST_BAR);
            rejected += usize::from(!fits);
        }
        assert!(close > 1_000 && rejected > 1_000, "{close} {rejected}");
    }
}
